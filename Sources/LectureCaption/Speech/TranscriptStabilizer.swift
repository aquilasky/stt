import Foundation

struct TranscriptStabilizer: Sendable {
    private struct ActiveUtterance: Sendable {
        var segmentIndex: Int?
        var rawUtterance: String
        var rawStableUtterance: String
        var consumedPrefixEnd: String.Index
        var activeStartedAt: TimeInterval
        var introPrefix: String?

        init(
            segmentIndex: Int?,
            rawUtterance: String,
            rawStableUtterance: String,
            startedAt: TimeInterval,
            introPrefix: String? = nil
        ) {
            self.segmentIndex = segmentIndex
            self.rawUtterance = rawUtterance
            self.rawStableUtterance = rawStableUtterance
            self.consumedPrefixEnd = rawUtterance.startIndex
            self.activeStartedAt = startedAt
            self.introPrefix = introPrefix
        }
    }

    private struct PendingMicroIntro: Sendable {
        var segmentIndex: Int
        var text: String
        var startedAt: TimeInterval
        var endedAt: TimeInterval
    }

    private(set) var segments: [CaptionSegment] = []
    private var activeUtterances: [String: ActiveUtterance] = [:]
    private var committedProviderIDs: Set<String> = []
    private var pendingMicroIntro: PendingMicroIntro?
    private var nextSequence = 0
    private let enablesMicroIntroMerge: Bool

    var hasPendingMicroIntro: Bool {
        pendingMicroIntro != nil
    }

    /// True when at least one active provisional utterance has zero speculative `stash`,
    /// ends with a true sentence boundary, and is substantial enough for `320ms` pause auto-commit.
    var hasPendingPunctuatedCommit: Bool {
        pendingPunctuatedCommitSignature != nil
    }

    /// Stable fingerprint of utterances currently eligible for Rule A2 (`320ms` pause auto-commit),
    /// used by `AppState` to avoid resetting the timer on identical re-emitted partials.
    var pendingPunctuatedCommitSignature: String? {
        let eligible = activeUtterances
            .filter { isEligibleForPunctuatedCommit($0.value) }
            .sorted { lhs, rhs in
                let li = lhs.value.segmentIndex ?? Int.max
                let ri = rhs.value.segmentIndex ?? Int.max
                if li != ri { return li < ri }
                return lhs.key < rhs.key
            }
        guard !eligible.isEmpty else { return nil }
        return eligible
            .map { "\($0.key):\(combinedUnconsumedText(for: $0.value))" }
            .joined(separator: "\u{1F}")
    }

    init(segments: [CaptionSegment] = [], enablesMicroIntroMerge: Bool = false) {
        self.segments = segments
        self.enablesMicroIntroMerge = enablesMicroIntroMerge
        nextSequence = (segments.map(\.sequence).max() ?? -1) + 1
    }

    @discardableResult
    mutating func beginProviderTask() -> [CaptionSegment] {
        finalizeProviderTask()
    }

    @discardableResult
    mutating func finalizeProviderTask() -> [CaptionSegment] {
        _ = promotePendingMicroIntro()
        for index in segments.indices.reversed() where segments[index].state == .provisional {
            if let text = normalized(segments[index].sourceText) {
                segments[index].sourceText = text
                segments[index].endedAt = max(segments[index].startedAt, segments[index].endedAt ?? segments[index].startedAt)
                segments[index].state = .committed
            } else {
                removeSegment(at: index)
            }
        }
        activeUtterances.removeAll()
        committedProviderIDs.removeAll()
        pendingMicroIntro = nil
        return segments
    }

    /// Promotes any parked micro-short intro to `.committed` immediately (called on 1.5s timeout or flush).
    /// - Returns: `true` if a pending micro-short intro was promoted.
    @discardableResult
    mutating func promotePendingMicroIntro() -> Bool {
        guard let intro = pendingMicroIntro else { return false }
        pendingMicroIntro = nil
        guard segments.indices.contains(intro.segmentIndex) else { return false }
        segments[intro.segmentIndex].sourceText = intro.text
        segments[intro.segmentIndex].startedAt = intro.startedAt
        segments[intro.segmentIndex].endedAt = max(intro.startedAt, intro.endedAt)
        segments[intro.segmentIndex].state = .committed
        return true
    }

    /// Promotes stabilized active utterances that end with a true sentence boundary and have zero
    /// speculative `stash` (called after the `320ms` pause window elapses with no new words).
    /// Keeps the provider utterance active with `consumedPrefixEnd = rawUtterance.endIndex` so
    /// subsequent ASR continuations or `.final` events on the same `sentence_id` never duplicate.
    @discardableResult
    mutating func promotePunctuatedUtterances(at currentTime: TimeInterval) -> Bool {
        let eligibleKeys = activeUtterances
            .filter { isEligibleForPunctuatedCommit($0.value) }
            .sorted { lhs, rhs in
                let li = lhs.value.segmentIndex ?? Int.max
                let ri = rhs.value.segmentIndex ?? Int.max
                if li != ri { return li < ri }
                return lhs.key < rhs.key
            }
            .map(\.key)
        guard !eligibleKeys.isEmpty else { return false }

        var promotedAny = false
        for key in eligibleKeys {
            guard var utterance = activeUtterances[key],
                  let index = utterance.segmentIndex,
                  segments.indices.contains(index),
                  segments[index].state == .provisional else {
                continue
            }
            let combined = combinedUnconsumedText(for: utterance)
            guard !combined.isEmpty else { continue }
            let commitTime = max(segments[index].startedAt, utterance.activeStartedAt, currentTime)
            segments[index].sourceText = combined
            segments[index].endedAt = commitTime
            segments[index].state = .committed

            utterance.segmentIndex = nil
            utterance.introPrefix = nil
            utterance.consumedPrefixEnd = utterance.rawUtterance.endIndex
            utterance.activeStartedAt = commitTime
            activeUtterances[key] = utterance
            promotedAny = true
        }
        return promotedAny
    }

    mutating func apply(_ event: TranscriptEvent, at currentTime: TimeInterval? = nil) -> [CaptionSegment] {
        switch event {
        case let .partial(providerSentenceID, text, startedAt, stablePrefixText):
            applyPartial(
                id: providerSentenceID,
                text: text,
                startedAt: startedAt,
                stablePrefixText: stablePrefixText,
                currentTime: currentTime
            )
        case let .final(providerSentenceID, text, startedAt, endedAt):
            applyFinal(id: providerSentenceID, text: text, startedAt: startedAt, endedAt: endedAt, currentTime: currentTime)
        default:
            break
        }
        return segments
    }

    private mutating func applyPartial(
        id: String,
        text: String,
        startedAt: TimeInterval,
        stablePrefixText: String?,
        currentTime: TimeInterval?
    ) {
        guard !committedProviderIDs.contains(id) else { return }
        guard let normalizedText = normalized(text) else { return }
        let resolvedStableUtterance = stablePrefixText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? normalizedText

        var utterance: ActiveUtterance
        if var existing = activeUtterances[id] {
            if existing.consumedPrefixEnd > existing.rawUtterance.startIndex {
                existing.consumedPrefixEnd = SmartSegmenter.remapConsumedPrefixIndex(
                    oldUtterance: existing.rawUtterance,
                    oldConsumed: existing.consumedPrefixEnd,
                    newUtterance: normalizedText
                )
            } else {
                existing.consumedPrefixEnd = normalizedText.startIndex
            }
            existing.rawUtterance = normalizedText
            existing.rawStableUtterance = resolvedStableUtterance
            utterance = existing
        } else {
            if let adopted = consumeOrPromotePendingMicroIntro(atTimeline: startedAt) {
                utterance = ActiveUtterance(
                    segmentIndex: adopted.segmentIndex,
                    rawUtterance: normalizedText,
                    rawStableUtterance: resolvedStableUtterance,
                    startedAt: adopted.startedAt,
                    introPrefix: adopted.text
                )
            } else {
                let newIndex = appendProvisionalSegment(sourceText: normalizedText, startedAt: startedAt)
                utterance = ActiveUtterance(
                    segmentIndex: newIndex,
                    rawUtterance: normalizedText,
                    rawStableUtterance: resolvedStableUtterance,
                    startedAt: startedAt
                )
            }
        }

        let effectiveNow = max(utterance.activeStartedAt, startedAt, currentTime ?? startedAt)
        splitIfNeeded(utterance: &utterance, effectiveEnd: effectiveNow, isFinal: false)

        let combined = combinedUnconsumedText(for: utterance)
        if !combined.isEmpty {
            if let index = utterance.segmentIndex, segments.indices.contains(index) {
                segments[index].sourceText = combined
            } else {
                utterance.segmentIndex = appendProvisionalSegment(
                    sourceText: combined,
                    startedAt: utterance.activeStartedAt
                )
            }
        } else if let index = utterance.segmentIndex, segments.indices.contains(index) {
            removeSegment(at: index)
            utterance.segmentIndex = nil
        }

        activeUtterances[id] = utterance
    }

    private mutating func applyFinal(
        id: String,
        text: String,
        startedAt: TimeInterval,
        endedAt: TimeInterval,
        currentTime: TimeInterval?
    ) {
        guard !committedProviderIDs.contains(id) else { return }

        guard let normalizedText = normalized(text) else {
            if let existing = activeUtterances.removeValue(forKey: id) {
                if let intro = existing.introPrefix, !intro.isEmpty,
                   let index = existing.segmentIndex, segments.indices.contains(index) {
                    // Never discard an already-finalized micro-intro attached to this utterance.
                    segments[index].sourceText = intro
                    segments[index].endedAt = max(segments[index].startedAt, endedAt)
                    segments[index].state = .committed
                } else if let index = existing.segmentIndex, segments.indices.contains(index) {
                    removeSegment(at: index)
                }
            }
            committedProviderIDs.insert(id)
            return
        }

        var utterance: ActiveUtterance
        if var existing = activeUtterances.removeValue(forKey: id) {
            if existing.consumedPrefixEnd > existing.rawUtterance.startIndex {
                existing.consumedPrefixEnd = SmartSegmenter.remapConsumedPrefixIndex(
                    oldUtterance: existing.rawUtterance,
                    oldConsumed: existing.consumedPrefixEnd,
                    newUtterance: normalizedText
                )
            } else {
                existing.consumedPrefixEnd = normalizedText.startIndex
            }
            existing.rawUtterance = normalizedText
            existing.rawStableUtterance = normalizedText
            utterance = existing
        } else if let adopted = consumeOrPromotePendingMicroIntro(atTimeline: startedAt) {
            utterance = ActiveUtterance(
                segmentIndex: adopted.segmentIndex,
                rawUtterance: normalizedText,
                rawStableUtterance: normalizedText,
                startedAt: adopted.startedAt,
                introPrefix: adopted.text
            )
        } else {
            utterance = ActiveUtterance(
                segmentIndex: nil,
                rawUtterance: normalizedText,
                rawStableUtterance: normalizedText,
                startedAt: startedAt
            )
        }

        let effectiveEnd = max(utterance.activeStartedAt, endedAt, currentTime ?? endedAt)
        splitIfNeeded(utterance: &utterance, effectiveEnd: effectiveEnd, isFinal: true)

        let combined = combinedUnconsumedText(for: utterance)
        if combined.isEmpty {
            if let index = utterance.segmentIndex, segments.indices.contains(index) {
                removeSegment(at: index)
            }
            committedProviderIDs.insert(id)
            return
        }

        // If micro-intro merging is enabled and this finalized text is a dangling micro-short intro
        // (< 4 Latin words / < 8 CJK chars, no terminal punctuation), keep it visible as `.provisional`
        // in the 1.5s merge slot so an immediate follow-up joins smoothly.
        if enablesMicroIntroMerge,
           activeUtterances.isEmpty,
           SmartSegmenter.analyzeText(combined).isMicroShortIntro {
            let introIndex: Int
            if let existingIndex = utterance.segmentIndex, segments.indices.contains(existingIndex) {
                segments[existingIndex].sourceText = combined
                segments[existingIndex].endedAt = max(segments[existingIndex].startedAt, endedAt)
                segments[existingIndex].state = .provisional
                introIndex = existingIndex
            } else {
                introIndex = appendProvisionalSegment(
                    sourceText: combined,
                    startedAt: utterance.activeStartedAt,
                    endedAt: max(utterance.activeStartedAt, endedAt)
                )
            }
            pendingMicroIntro = PendingMicroIntro(
                segmentIndex: introIndex,
                text: combined,
                startedAt: segments[introIndex].startedAt,
                endedAt: max(segments[introIndex].startedAt, endedAt)
            )
            committedProviderIDs.insert(id)
            return
        }

        // Normal commit.
        if let index = utterance.segmentIndex, segments.indices.contains(index) {
            segments[index].sourceText = combined
            segments[index].endedAt = max(segments[index].startedAt, endedAt)
            segments[index].state = .committed
        } else {
            segments.append(CaptionSegment(
                sequence: nextSequence,
                sourceText: combined,
                startedAt: utterance.activeStartedAt,
                endedAt: max(utterance.activeStartedAt, endedAt),
                state: .committed
            ))
            nextSequence += 1
        }
        committedProviderIDs.insert(id)
    }

    private mutating func splitIfNeeded(
        utterance: inout ActiveUtterance,
        effectiveEnd: TimeInterval,
        isFinal: Bool
    ) {
        var guardIterations = 0
        while guardIterations < 16 {
            guardIterations += 1
            let unconsumedRaw = unconsumedSuffix(for: utterance)
            let combined = combinedUnconsumedText(for: utterance)
            guard !combined.isEmpty else { break }

            let stableUnconsumed = stableUnconsumedSuffix(for: utterance)

            let split: SmartSegmenter.SplitResult?
            if !isFinal,
               let completedSentenceSplit = SmartSegmenter.findCompletedSentenceSplit(
                   in: stableUnconsumed,
                   fullUnconsumedText: unconsumedRaw,
                   introPrefix: utterance.introPrefix
               ) {
                split = completedSentenceSplit
            } else {
                let duration = max(0, effectiveEnd - utterance.activeStartedAt)
                let metrics = SmartSegmenter.analyzeText(combined)
                let reachesHard = duration >= SmartSegmenter.hardDurationLimit || metrics.reachesHardTextLimit
                let exceedsSoft = duration >= SmartSegmenter.softDurationLimit || metrics.exceedsSoftTextLimit

                guard reachesHard || exceedsSoft else { break }

                if reachesHard {
                    let stableMetrics = SmartSegmenter.analyzeText(stableUnconsumed)
                    let hasSubstantialStable = !stableUnconsumed.isEmpty
                        && (stableMetrics.latinWordCount >= 4 || stableMetrics.cjkCharCount >= 8)
                    if !isFinal, hasSubstantialStable,
                       let stableHardSplit = SmartSegmenter.findSplit(in: stableUnconsumed, hard: true) {
                        split = stableHardSplit
                    } else {
                        split = SmartSegmenter.findSplit(in: unconsumedRaw, hard: true)
                    }
                } else {
                    let softSource = isFinal ? unconsumedRaw : stableUnconsumed
                    let candidate = softSource.isEmpty ? nil : SmartSegmenter.findSplit(in: softSource, hard: false)
                    if isFinal, candidate?.remainderText.isEmpty == true {
                        split = nil
                    } else {
                        split = candidate
                    }
                }
            }

            guard let split else { break }
            let leadingFullText = SmartSegmenter.joinSegmentsSmoothly(
                utterance.introPrefix ?? "",
                split.leadingText
            )
            guard !leadingFullText.isEmpty else { break }

            // If we're on a `.final` and the split would commit the entire buffer anyway, let normal final commit handle it.
            if isFinal && split.remainderText.isEmpty {
                break
            }

            let totalChars = max(1, combined.count)
            let ratio = min(1.0, Double(leadingFullText.count) / Double(totalChars))
            let splitTime = utterance.activeStartedAt
                + max(0, effectiveEnd - utterance.activeStartedAt) * ratio

            // Commit the leading segment in place (preserving its stable CaptionSegment.id when possible).
            if let index = utterance.segmentIndex, segments.indices.contains(index) {
                segments[index].sourceText = leadingFullText
                segments[index].endedAt = max(segments[index].startedAt, splitTime)
                segments[index].state = .committed
                utterance.segmentIndex = nil
            } else {
                segments.append(CaptionSegment(
                    sequence: nextSequence,
                    sourceText: leadingFullText,
                    startedAt: utterance.activeStartedAt,
                    endedAt: max(utterance.activeStartedAt, splitTime),
                    state: .committed
                ))
                nextSequence += 1
            }

            // Advance `consumedPrefixEnd` monotonically inside `rawUtterance`.
            utterance.introPrefix = nil
            let previousConsumed = utterance.consumedPrefixEnd
            utterance.consumedPrefixEnd = advanceConsumedIndex(
                in: utterance.rawUtterance,
                from: utterance.consumedPrefixEnd,
                byTrimmedCharacters: split.splitCharacterOffset
            )
            utterance.activeStartedAt = max(utterance.activeStartedAt, splitTime)

            guard utterance.consumedPrefixEnd > previousConsumed else {
                break
            }
        }
    }

    private mutating func consumeOrPromotePendingMicroIntro(atTimeline timelineTime: TimeInterval) -> PendingMicroIntro? {
        guard let intro = pendingMicroIntro else { return nil }
        let gap = timelineTime - intro.endedAt
        if gap > SmartSegmenter.microIntroMergeWindow {
            _ = promotePendingMicroIntro()
            return nil
        }
        pendingMicroIntro = nil
        guard segments.indices.contains(intro.segmentIndex) else { return nil }
        return intro
    }

    private func unconsumedSuffix(for utterance: ActiveUtterance) -> String {
        let clamped = min(max(utterance.consumedPrefixEnd, utterance.rawUtterance.startIndex), utterance.rawUtterance.endIndex)
        return utterance.rawUtterance[clamped...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stableUnconsumedSuffix(for utterance: ActiveUtterance) -> String {
        guard !utterance.rawStableUtterance.isEmpty else { return "" }
        if utterance.rawStableUtterance == utterance.rawUtterance {
            return unconsumedSuffix(for: utterance)
        }
        let clamped = min(
            max(utterance.consumedPrefixEnd, utterance.rawUtterance.startIndex),
            utterance.rawUtterance.endIndex
        )
        if utterance.rawUtterance.hasPrefix(utterance.rawStableUtterance) {
            let stableEnd = utterance.rawUtterance.index(
                utterance.rawUtterance.startIndex,
                offsetBy: utterance.rawStableUtterance.count
            )
            guard clamped < stableEnd else { return "" }
            return utterance.rawUtterance[clamped..<stableEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if clamped == utterance.rawUtterance.startIndex {
            return utterance.rawStableUtterance
        }
        let mapped = SmartSegmenter.remapConsumedPrefixIndex(
            oldUtterance: utterance.rawUtterance,
            oldConsumed: clamped,
            newUtterance: utterance.rawStableUtterance
        )
        guard mapped < utterance.rawStableUtterance.endIndex else { return "" }
        return utterance.rawStableUtterance[mapped...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isEligibleForPunctuatedCommit(_ utterance: ActiveUtterance) -> Bool {
        guard let index = utterance.segmentIndex,
              segments.indices.contains(index),
              segments[index].state == .provisional else {
            return false
        }
        let unconsumedRaw = unconsumedSuffix(for: utterance)
        guard !unconsumedRaw.isEmpty else { return false }
        let stableUnconsumed = stableUnconsumedSuffix(for: utterance)
        guard stableUnconsumed == unconsumedRaw else { return false }
        let combined = SmartSegmenter.joinSegmentsSmoothly(utterance.introPrefix ?? "", unconsumedRaw)
        guard SmartSegmenter.endsWithRealSentenceBoundary(combined) else { return false }
        return SmartSegmenter.analyzeText(combined).isSubstantialSentenceForAutoCommit
    }

    private func combinedUnconsumedText(for utterance: ActiveUtterance) -> String {
        SmartSegmenter.joinSegmentsSmoothly(utterance.introPrefix ?? "", unconsumedSuffix(for: utterance))
    }

    private func advanceConsumedIndex(
        in raw: String,
        from start: String.Index,
        byTrimmedCharacters offset: Int
    ) -> String.Index {
        var cursor = min(max(start, raw.startIndex), raw.endIndex)
        while cursor < raw.endIndex, raw[cursor].isWhitespace {
            cursor = raw.index(after: cursor)
        }
        var remaining = offset
        while remaining > 0, cursor < raw.endIndex {
            cursor = raw.index(after: cursor)
            remaining -= 1
        }
        while cursor < raw.endIndex, raw[cursor].isWhitespace {
            cursor = raw.index(after: cursor)
        }
        return cursor
    }

    private mutating func appendProvisionalSegment(
        sourceText: String,
        startedAt: TimeInterval,
        endedAt: TimeInterval? = nil
    ) -> Int {
        let index = segments.endIndex
        segments.append(CaptionSegment(
            sequence: nextSequence,
            sourceText: sourceText,
            startedAt: startedAt,
            endedAt: endedAt,
            state: .provisional
        ))
        nextSequence += 1
        return index
    }

    private mutating func removeSegment(at removedIndex: Int) {
        segments.remove(at: removedIndex)
        for key in Array(activeUtterances.keys) {
            if let currentIndex = activeUtterances[key]?.segmentIndex {
                if currentIndex == removedIndex {
                    activeUtterances[key]?.segmentIndex = nil
                } else if currentIndex > removedIndex {
                    activeUtterances[key]?.segmentIndex = currentIndex - 1
                }
            }
        }
        if var intro = pendingMicroIntro {
            if intro.segmentIndex == removedIndex {
                pendingMicroIntro = nil
            } else if intro.segmentIndex > removedIndex {
                intro.segmentIndex -= 1
                pendingMicroIntro = intro
            }
        }
    }

    private func normalized(_ text: String) -> String? {
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
