import Foundation

struct TranscriptStabilizer: Sendable {
    private struct ActiveUtterance: Sendable {
        var segmentIndex: Int?
        var rawUtterance: String
        var consumedPrefixEnd: String.Index
        var activeStartedAt: TimeInterval
        var introPrefix: String?

        init(
            segmentIndex: Int?,
            rawUtterance: String,
            startedAt: TimeInterval,
            introPrefix: String? = nil
        ) {
            self.segmentIndex = segmentIndex
            self.rawUtterance = rawUtterance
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

    mutating func apply(_ event: TranscriptEvent, at currentTime: TimeInterval? = nil) -> [CaptionSegment] {
        switch event {
        case let .partial(providerSentenceID, text, startedAt):
            applyPartial(id: providerSentenceID, text: text, startedAt: startedAt, currentTime: currentTime)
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
        currentTime: TimeInterval?
    ) {
        guard !committedProviderIDs.contains(id) else { return }
        guard let normalizedText = normalized(text) else { return }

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
            utterance = existing
        } else {
            if let adopted = consumeOrPromotePendingMicroIntro(atTimeline: startedAt) {
                utterance = ActiveUtterance(
                    segmentIndex: adopted.segmentIndex,
                    rawUtterance: normalizedText,
                    startedAt: adopted.startedAt,
                    introPrefix: adopted.text
                )
            } else {
                let newIndex = appendProvisionalSegment(sourceText: normalizedText, startedAt: startedAt)
                utterance = ActiveUtterance(
                    segmentIndex: newIndex,
                    rawUtterance: normalizedText,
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
            utterance = existing
        } else if let adopted = consumeOrPromotePendingMicroIntro(atTimeline: startedAt) {
            utterance = ActiveUtterance(
                segmentIndex: adopted.segmentIndex,
                rawUtterance: normalizedText,
                startedAt: adopted.startedAt,
                introPrefix: adopted.text
            )
        } else {
            utterance = ActiveUtterance(
                segmentIndex: nil,
                rawUtterance: normalizedText,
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
        while guardIterations < 8 {
            guardIterations += 1
            let unconsumedRaw = unconsumedSuffix(for: utterance)
            let combined = combinedUnconsumedText(for: utterance)
            guard !combined.isEmpty else { break }

            let duration = max(0, effectiveEnd - utterance.activeStartedAt)
            let metrics = SmartSegmenter.analyzeText(combined)
            let reachesHard = duration >= SmartSegmenter.hardDurationLimit || metrics.reachesHardTextLimit
            let exceedsSoft = duration >= SmartSegmenter.softDurationLimit || metrics.exceedsSoftTextLimit

            guard reachesHard || exceedsSoft else { break }

            // On a `.final` event, only split if the segment exceeds the hard limit (or has an interior
            // natural split that leaves a real remainder), so normal sentences aren't split unnecessarily.
            let split: SmartSegmenter.SplitResult?
            if reachesHard {
                split = SmartSegmenter.findSplit(in: unconsumedRaw, hard: true)
            } else {
                let candidate = SmartSegmenter.findSplit(in: unconsumedRaw, hard: false)
                if isFinal, candidate?.remainderText.isEmpty == true {
                    split = nil
                } else {
                    split = candidate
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

            let totalChars = max(1, leadingFullText.count + split.remainderText.count)
            let ratio = Double(leadingFullText.count) / Double(totalChars)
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
            utterance.consumedPrefixEnd = advanceConsumedIndex(
                in: utterance.rawUtterance,
                from: utterance.consumedPrefixEnd,
                byTrimmedCharacters: split.splitCharacterOffset
            )
            utterance.activeStartedAt = max(utterance.activeStartedAt, splitTime)

            if split.remainderText.isEmpty {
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
