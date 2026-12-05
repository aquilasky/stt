import Foundation

struct LiveTranslationContextSnapshot: Sendable {
    let courseName: String
    let topic: String
    let glossary: [GlossaryEntry]
    let sourceLanguage: RecognitionLanguage
    let targetLanguage: TargetLanguage
}

enum LiveTranslationEvent: Sendable, Equatable {
    case draftUpdated(segmentID: UUID, draft: LiveTranslationDraft)
    case draftCleared(segmentID: UUID)
    case finalStarted(segmentID: UUID)
    case finalTranslated(segmentID: UUID, text: String)
    case finalFailed(segmentID: UUID)
}

/// Stabilized-prefix clause/chunk pre-translation & zero-`…` non-shrinking SSE coordinator.
/// - Ignores speculative `stash` completely; pre-translates only stabilized prefixes that pass
///   the clause/chunk gate with debounce and per-segment cooldown.
/// - Never cancels an in-flight partial SSE stream during provisional updates; re-evaluates on completion.
/// - Promotes exact-match completed or in-flight partials on `.committed` with 0 duplicate API calls.
/// - Never emits empty (`""`) drafts or shrinks visible draft text mid-stream during re-translation.
actor LiveTranslationCoordinator {
    typealias ContextResolver = @Sendable (UUID) async -> [TranslationContextSegment]
    typealias EventHandler = @Sendable (LiveTranslationEvent) async -> Void

    private struct SegmentTracker {
        var revision: Int = 0
        var latestStableSourceText: String = ""
        var lastDispatchedStableSourceText: String = ""
        var lastPartialStartedAt: ContinuousClock.Instant?

        var partialDebounceTask: Task<Void, Never>?
        var partialDebounceToken: Int = 0
        var partialStreamTask: Task<Void, Never>?
        var inFlightPartialRevision: Int?
        var inFlightPartialSourceText: String?

        var completedPartialSourceText: String?
        var completedPartialText: String?

        var adoptedFinalRevision: Int?
        var finalHandled: Bool = false
        var isFinalQueuedOrRunning: Bool = false

        var latestDisplayedDraftText: String = ""
        var latestContext: LiveTranslationContextSnapshot?
    }

    private struct PendingFinalItem {
        let segmentID: UUID
        let revision: Int
        let request: TranslationRequest
    }

    private struct TextCounts: Equatable {
        let latinWords: Int
        let cjkChars: Int
    }

    private static let clauseOrSentencePunctuation: Set<Character> = [
        ",", "，", "、", ";", "；", ":", "：", ".", "。", "?", "？", "!", "！", "—"
    ]
    private static let trailingClosers: Set<Character> = [
        "\"", "”", "’", "'", ")", "）", "]", "】", "》", "」", "』"
    ]

    private let provider: any TranslationProvider
    private let usageStore: APIUsageStore?
    private let sessionID: UUID?
    private let partialDebounceInterval: Duration
    private let partialCooldownInterval: Duration
    private let contextResolver: ContextResolver?
    private let onEvent: EventHandler?

    private var generation = 0
    private var trackers: [UUID: SegmentTracker] = [:]
    private var pendingFinals: [PendingFinalItem] = []
    private var finalWorker: Task<Void, Never>?
    private var drainWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(
        provider: any TranslationProvider,
        usageStore: APIUsageStore? = nil,
        sessionID: UUID? = nil,
        partialDebounceInterval: Duration = .milliseconds(350),
        partialCooldownInterval: Duration = .milliseconds(1_500),
        contextResolver: ContextResolver? = nil,
        onEvent: EventHandler? = nil
    ) {
        self.provider = provider
        self.usageStore = usageStore
        self.sessionID = sessionID
        self.partialDebounceInterval = partialDebounceInterval
        self.partialCooldownInterval = partialCooldownInterval
        self.contextResolver = contextResolver
        self.onEvent = onEvent
    }

    /// Evaluates whether `stableText` has grown enough past `lastDispatched` to schedule a partial pre-translation.
    static func shouldSchedulePartial(stableText: String, lastDispatched: String) -> Bool {
        let trimmedStable = stableText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLast = lastDispatched.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStable.isEmpty, trimmedStable != trimmedLast else {
            return false
        }

        let current = countText(trimmedStable)
        let endsAtBoundary = endsWithClauseOrSentencePunctuation(trimmedStable)

        if trimmedLast.isEmpty {
            if endsAtBoundary,
               current.latinWords >= 3
               || current.cjkChars >= 5
               || (current.latinWords > 0 && current.cjkChars > 0
                   && Double(current.latinWords) / 3.0 + Double(current.cjkChars) / 5.0 >= 1.0) {
                return true
            }
            return current.latinWords >= 6
                || current.cjkChars >= 10
                || (Double(current.latinWords) / 6.0 + Double(current.cjkChars) / 10.0 >= 1.0)
        }

        let previous = countText(trimmedLast)
        let deltaLatin = max(0, current.latinWords - previous.latinWords)
        let deltaCJK = max(0, current.cjkChars - previous.cjkChars)

        if endsAtBoundary,
           deltaLatin >= 4
           || deltaCJK >= 6
           || (deltaLatin > 0 && deltaCJK > 0
               && Double(deltaLatin) / 4.0 + Double(deltaCJK) / 6.0 >= 1.0) {
            return true
        }
        return deltaLatin >= 7
            || deltaCJK >= 12
            || (Double(deltaLatin) / 7.0 + Double(deltaCJK) / 12.0 >= 1.0)
    }

    /// Observes a read-only snapshot of caption segments without mutating source transcript state.
    func observe(
        segments: [CaptionSegment],
        stabilizedProvisionalTexts: [UUID: String] = [:],
        context: LiveTranslationContextSnapshot,
        alreadyTranslatedSegmentIDs: Set<UUID> = []
    ) -> [LiveTranslationEvent] {
        var immediateEvents: [LiveTranslationEvent] = []
        let presentIDs = Set(segments.map(\.id))

        var removedFinalTracker = false
        for segmentID in Array(trackers.keys) where !presentIDs.contains(segmentID) {
            if let removed = trackers.removeValue(forKey: segmentID) {
                removed.partialDebounceTask?.cancel()
                removed.partialStreamTask?.cancel()
                if removed.isFinalQueuedOrRunning {
                    removedFinalTracker = true
                }
                if !removed.latestDisplayedDraftText.isEmpty {
                    immediateEvents.append(.draftCleared(segmentID: segmentID))
                }
            }
        }
        if removedFinalTracker {
            notifyDrainWaitersIfIdle()
        }

        let orderedSegments = segments.sorted { $0.sequence < $1.sequence }
        for segment in orderedSegments {
            if segment.state == .provisional {
                handleProvisionalSegment(
                    segment,
                    stabilizedText: stabilizedProvisionalTexts[segment.id],
                    context: context
                )
                continue
            }

            var tracker = trackers[segment.id] ?? SegmentTracker()

            if segment.userEdited
                || segment.translatedText != nil
                || segment.state == .completed
                || segment.state == .translationFailed {
                let hadAdoptedFinal = (tracker.adoptedFinalRevision != nil)
                cancelPartialTasks(on: &tracker)
                tracker.finalHandled = true
                tracker.latestDisplayedDraftText = ""
                if hadAdoptedFinal {
                    tracker.isFinalQueuedOrRunning = false
                }
                trackers[segment.id] = tracker
                if hadAdoptedFinal {
                    notifyDrainWaitersIfIdle()
                }
                continue
            }

            if tracker.adoptedFinalRevision != nil {
                tracker.latestContext = context
                trackers[segment.id] = tracker
                continue
            }

            if alreadyTranslatedSegmentIDs.contains(segment.id) {
                cancelPartialTasks(on: &tracker)
                tracker.finalHandled = true
                trackers[segment.id] = tracker
                continue
            }

            guard segment.state == .committed, !tracker.finalHandled else {
                trackers[segment.id] = tracker
                continue
            }

            tracker.partialDebounceTask?.cancel()
            tracker.partialDebounceTask = nil
            tracker.partialDebounceToken &+= 1

            let trimmedSource = segment.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSource.isEmpty else {
                cancelPartialTasks(on: &tracker)
                trackers[segment.id] = tracker
                continue
            }

            tracker.finalHandled = true
            tracker.latestContext = context

            // Case 1: Completed partial matches final sourceText -> promote immediately (0 API calls, 0ms latency).
            if tracker.completedPartialSourceText == trimmedSource,
               let completedText = tracker.completedPartialText,
               !completedText.isEmpty {
                cancelPartialTasks(on: &tracker)
                tracker.revision += 1
                tracker.isFinalQueuedOrRunning = false
                tracker.latestDisplayedDraftText = ""
                trackers[segment.id] = tracker
                immediateEvents.append(.finalTranslated(segmentID: segment.id, text: completedText))
                continue
            }

            // Case 2: In-flight partial is already streaming the exact same final sourceText -> adopt it (0 duplicate calls).
            if tracker.partialStreamTask != nil,
               let inFlightRevision = tracker.inFlightPartialRevision,
               tracker.inFlightPartialSourceText == trimmedSource {
                tracker.adoptedFinalRevision = inFlightRevision
                tracker.isFinalQueuedOrRunning = true
                trackers[segment.id] = tracker
                immediateEvents.append(.finalStarted(segmentID: segment.id))
                continue
            }

            // Case 3: Final has new tail words or no partial ran -> cancel superseded partial and enqueue authoritative final.
            cancelPartialTasks(on: &tracker)
            tracker.revision += 1
            let finalRevision = tracker.revision
            tracker.isFinalQueuedOrRunning = true
            trackers[segment.id] = tracker

            immediateEvents.append(.finalStarted(segmentID: segment.id))
            enqueueFinalItem(PendingFinalItem(
                segmentID: segment.id,
                revision: finalRevision,
                request: makeRequest(segmentID: segment.id, sourceText: trimmedSource, context: context)
            ))
        }

        return immediateEvents
    }

    func enqueueFinalRetry(_ request: TranslationRequest) {
        var tracker = trackers[request.segmentID] ?? SegmentTracker()
        cancelPartialTasks(on: &tracker)
        tracker.revision += 1
        let retryRevision = tracker.revision
        tracker.finalHandled = true
        tracker.isFinalQueuedOrRunning = true
        trackers[request.segmentID] = tracker

        enqueueFinalItem(PendingFinalItem(
            segmentID: request.segmentID,
            revision: retryRevision,
            request: request
        ))
    }

    func drain(timeout: Duration) async -> Bool {
        if isIdleForFinals {
            return true
        }
        guard timeout > .zero else {
            return false
        }
        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.finishDrainWaiter(id: waiterID, drained: false)
        }
        let drained = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if isIdleForFinals {
                    continuation.resume(returning: true)
                } else if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    drainWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.finishDrainWaiter(id: waiterID, drained: false) }
        }
        timeoutTask.cancel()
        return drained
    }

    func cancelAll() {
        generation += 1
        for tracker in trackers.values {
            tracker.partialDebounceTask?.cancel()
            tracker.partialStreamTask?.cancel()
        }
        pendingFinals.removeAll(keepingCapacity: false)
        finalWorker?.cancel()
        finalWorker = nil
        trackers.removeAll(keepingCapacity: false)
        resumeAllDrainWaiters(drained: false)
    }

    private var isIdleForFinals: Bool {
        finalWorker == nil
            && pendingFinals.isEmpty
            && !trackers.values.contains { $0.isFinalQueuedOrRunning }
    }

    private func handleProvisionalSegment(
        _ segment: CaptionSegment,
        stabilizedText: String?,
        context: LiveTranslationContextSnapshot
    ) {
        let stableText = (stabilizedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Ignore speculative `stash` completely: when stabilized prefix is empty, do nothing.
        guard !stableText.isEmpty else {
            return
        }

        var tracker = trackers[segment.id] ?? SegmentTracker()
        guard !tracker.finalHandled else {
            return
        }

        let stableTextChanged = (stableText != tracker.latestStableSourceText)
        tracker.latestStableSourceText = stableText
        tracker.latestContext = context

        // Never kill an in-flight partial SSE stream; let it complete and re-evaluate afterwards.
        if tracker.partialStreamTask != nil {
            trackers[segment.id] = tracker
            return
        }

        if Self.shouldSchedulePartial(
            stableText: stableText,
            lastDispatched: tracker.lastDispatchedStableSourceText
        ) {
            if stableTextChanged || tracker.partialDebounceTask == nil {
                schedulePartialDebounce(for: segment.id, tracker: &tracker, generation: generation)
            }
        } else if stableTextChanged {
            tracker.partialDebounceTask?.cancel()
            tracker.partialDebounceTask = nil
            tracker.partialDebounceToken &+= 1
        }

        trackers[segment.id] = tracker
    }

    private func schedulePartialDebounce(
        for segmentID: UUID,
        tracker: inout SegmentTracker,
        generation expectedGeneration: Int
    ) {
        tracker.partialDebounceTask?.cancel()
        tracker.partialDebounceToken &+= 1
        let token = tracker.partialDebounceToken
        let delay = nextPartialDelay(lastPartialStartedAt: tracker.lastPartialStartedAt)
        tracker.partialDebounceTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.firePartialDebounce(segmentID: segmentID, token: token, generation: expectedGeneration)
        }
    }

    private func nextPartialDelay(lastPartialStartedAt: ContinuousClock.Instant?) -> Duration {
        let debounce = max(.zero, partialDebounceInterval)
        guard let lastPartialStartedAt, partialCooldownInterval > .zero else {
            return debounce
        }
        let elapsed = ContinuousClock.now - lastPartialStartedAt
        let remainingCooldown = elapsed < partialCooldownInterval
            ? (partialCooldownInterval - elapsed)
            : .zero
        return max(debounce, remainingCooldown)
    }

    private func firePartialDebounce(segmentID: UUID, token: Int, generation expectedGeneration: Int) {
        guard !Task.isCancelled,
              generation == expectedGeneration,
              var tracker = trackers[segmentID],
              tracker.partialDebounceToken == token else {
            return
        }
        tracker.partialDebounceTask = nil
        guard !tracker.finalHandled,
              tracker.partialStreamTask == nil,
              let context = tracker.latestContext else {
            trackers[segmentID] = tracker
            return
        }

        let sourceText = tracker.latestStableSourceText
        guard Self.shouldSchedulePartial(
            stableText: sourceText,
            lastDispatched: tracker.lastDispatchedStableSourceText
        ) else {
            trackers[segmentID] = tracker
            return
        }

        tracker.revision += 1
        let partialRevision = tracker.revision
        tracker.lastDispatchedStableSourceText = sourceText
        tracker.lastPartialStartedAt = ContinuousClock.now
        tracker.inFlightPartialRevision = partialRevision
        tracker.inFlightPartialSourceText = sourceText
        tracker.partialStreamTask = Task { [weak self] in
            await self?.runPartialStream(
                segmentID: segmentID,
                revision: partialRevision,
                sourceText: sourceText,
                context: context,
                generation: expectedGeneration
            )
        }
        trackers[segmentID] = tracker
    }

    private func runPartialStream(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        context: LiveTranslationContextSnapshot,
        generation expectedGeneration: Int
    ) async {
        let resolvedContext = await resolveRecentContext(for: segmentID)
        guard !Task.isCancelled, generation == expectedGeneration else { return }
        guard let currentTracker = trackers[segmentID],
              currentTracker.inFlightPartialRevision == revision
              || currentTracker.adoptedFinalRevision == revision else {
            return
        }

        let request = makeRequest(
            segmentID: segmentID,
            sourceText: sourceText,
            context: context,
            recentContext: resolvedContext
        )

        do {
            let translation = try await provider.streamTranslate(request) { partialText in
                await self.handleStreamToken(
                    segmentID: segmentID,
                    revision: revision,
                    sourceText: sourceText,
                    partialText: partialText,
                    generation: expectedGeneration
                )
            }
            recordUsage(for: translation)
            await handlePartialStreamResult(
                segmentID: segmentID,
                revision: revision,
                sourceText: sourceText,
                result: .success(translation),
                context: context,
                generation: expectedGeneration
            )
        } catch {
            await handlePartialStreamResult(
                segmentID: segmentID,
                revision: revision,
                sourceText: sourceText,
                result: .failure(error),
                context: context,
                generation: expectedGeneration
            )
        }
    }

    private func handlePartialStreamResult(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        result: Result<TranslationResult, Error>,
        context: LiveTranslationContextSnapshot,
        generation expectedGeneration: Int
    ) async {
        guard generation == expectedGeneration,
              var tracker = trackers[segmentID] else {
            return
        }

        // Adopted in-flight partial that now backs a `.committed` segment (Case 2).
        if tracker.adoptedFinalRevision == revision {
            tracker.partialStreamTask = nil
            tracker.inFlightPartialRevision = nil
            tracker.inFlightPartialSourceText = nil
            tracker.adoptedFinalRevision = nil

            switch result {
            case let .success(translation):
                guard !Task.isCancelled else { return }
                // Keep `isFinalQueuedOrRunning = true` across `await onEvent?` so `drain()` never
                // returns before `@MainActor` applies `.finalTranslated`.
                tracker.latestDisplayedDraftText = ""
                trackers[segmentID] = tracker
                await onEvent?(.finalTranslated(segmentID: segmentID, text: translation.text))
                if generation == expectedGeneration {
                    if var updated = trackers[segmentID], updated.revision == revision {
                        updated.isFinalQueuedOrRunning = false
                        trackers[segmentID] = updated
                    }
                    notifyDrainWaitersIfIdle()
                }

            case .failure:
                guard !Task.isCancelled else { return }
                // Authoritative 1x fallback on finalWorker without blanking any visible draft.
                tracker.revision += 1
                let fallbackRevision = tracker.revision
                tracker.isFinalQueuedOrRunning = true
                trackers[segmentID] = tracker
                let fallbackContext = tracker.latestContext ?? context
                enqueueFinalItem(PendingFinalItem(
                    segmentID: segmentID,
                    revision: fallbackRevision,
                    request: makeRequest(segmentID: segmentID, sourceText: sourceText, context: fallbackContext)
                ))
            }
            return
        }

        // Ignore superseded or cancelled partial stream results.
        guard tracker.inFlightPartialRevision == revision, !tracker.finalHandled else {
            return
        }

        tracker.partialStreamTask = nil
        tracker.inFlightPartialRevision = nil
        tracker.inFlightPartialSourceText = nil

        switch result {
        case let .success(translation):
            let finalPartialText = translation.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalPartialText.isEmpty {
                let previousDisplayed = tracker.latestDisplayedDraftText
                tracker.completedPartialSourceText = sourceText
                tracker.completedPartialText = finalPartialText
                // Unconditionally settle displayed draft on partial completion (even if slightly more concise).
                tracker.latestDisplayedDraftText = finalPartialText
                trackers[segmentID] = tracker
                if finalPartialText != previousDisplayed {
                    let draft = LiveTranslationDraft(
                        text: finalPartialText,
                        sourceText: sourceText,
                        isAwaitingFirstToken: false,
                        revision: revision
                    )
                    await onEvent?(.draftUpdated(segmentID: segmentID, draft: draft))
                }
            } else {
                trackers[segmentID] = tracker
            }

        case .failure:
            // Preserve existing visible draft on partial failure instead of blanking it out.
            trackers[segmentID] = tracker
        }

        // Re-evaluate latest stabilized prefix after stream completion to schedule follow-up if needed.
        guard generation == expectedGeneration,
              var fresh = trackers[segmentID],
              !fresh.finalHandled,
              fresh.partialStreamTask == nil,
              fresh.partialDebounceTask == nil else {
            return
        }
        if Self.shouldSchedulePartial(
            stableText: fresh.latestStableSourceText,
            lastDispatched: fresh.lastDispatchedStableSourceText
        ) {
            schedulePartialDebounce(for: segmentID, tracker: &fresh, generation: expectedGeneration)
            trackers[segmentID] = fresh
        }
    }

    private func handleStreamToken(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        partialText: String,
        generation expectedGeneration: Int
    ) async {
        guard generation == expectedGeneration,
              var tracker = trackers[segmentID],
              tracker.revision == revision else {
            return
        }
        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Non-shrinking smooth handoff: hold previous displayed draft steady until new stream catches up in length.
        if !tracker.latestDisplayedDraftText.isEmpty,
           trimmed.count < tracker.latestDisplayedDraftText.count {
            return
        }
        guard trimmed != tracker.latestDisplayedDraftText else { return }

        tracker.latestDisplayedDraftText = trimmed
        trackers[segmentID] = tracker
        let draft = LiveTranslationDraft(
            text: trimmed,
            sourceText: sourceText,
            isAwaitingFirstToken: false,
            revision: revision
        )
        await onEvent?(.draftUpdated(segmentID: segmentID, draft: draft))
    }

    private func cancelPartialTasks(on tracker: inout SegmentTracker) {
        tracker.partialDebounceTask?.cancel()
        tracker.partialDebounceTask = nil
        tracker.partialDebounceToken &+= 1
        tracker.partialStreamTask?.cancel()
        tracker.partialStreamTask = nil
        tracker.inFlightPartialRevision = nil
        tracker.inFlightPartialSourceText = nil
        tracker.adoptedFinalRevision = nil
    }

    private func enqueueFinalItem(_ item: PendingFinalItem) {
        pendingFinals.append(item)
        startFinalWorkerIfNeeded()
    }

    private func startFinalWorkerIfNeeded() {
        guard finalWorker == nil, !pendingFinals.isEmpty else { return }
        let activeGeneration = generation
        finalWorker = Task { [weak self] in
            await self?.processFinalQueue(generation: activeGeneration)
        }
    }

    private func processFinalQueue(generation expectedGeneration: Int) async {
        defer {
            if expectedGeneration == self.generation {
                finalWorker = nil
                if pendingFinals.isEmpty {
                    notifyDrainWaitersIfIdle()
                } else {
                    startFinalWorkerIfNeeded()
                }
            }
        }

        while !Task.isCancelled, expectedGeneration == self.generation, !pendingFinals.isEmpty {
            let item = pendingFinals.removeFirst()
            guard let tracker = trackers[item.segmentID], tracker.revision == item.revision else {
                continue
            }

            let resolvedContext = await resolveRecentContext(for: item.segmentID)
            guard !Task.isCancelled, expectedGeneration == self.generation else {
                return
            }
            guard trackers[item.segmentID]?.revision == item.revision else {
                continue
            }

            let resolvedRequest = item.request.replacingRecentContext(resolvedContext)
            do {
                let translation = try await provider.streamTranslate(resolvedRequest) { partialText in
                    await self.handleStreamToken(
                        segmentID: item.segmentID,
                        revision: item.revision,
                        sourceText: resolvedRequest.sourceText,
                        partialText: partialText,
                        generation: expectedGeneration
                    )
                }
                recordUsage(for: translation)
                guard !Task.isCancelled, expectedGeneration == self.generation else {
                    return
                }
                guard var completedTracker = trackers[item.segmentID],
                      completedTracker.revision == item.revision else {
                    continue
                }
                completedTracker.isFinalQueuedOrRunning = false
                completedTracker.latestDisplayedDraftText = ""
                trackers[item.segmentID] = completedTracker
                await onEvent?(.finalTranslated(segmentID: item.segmentID, text: translation.text))
            } catch {
                guard !Task.isCancelled, expectedGeneration == self.generation else {
                    return
                }
                guard var failedTracker = trackers[item.segmentID],
                      failedTracker.revision == item.revision else {
                    continue
                }
                failedTracker.isFinalQueuedOrRunning = false
                failedTracker.latestDisplayedDraftText = ""
                trackers[item.segmentID] = failedTracker
                await onEvent?(.finalFailed(segmentID: item.segmentID))
            }
        }
    }

    private func resolveRecentContext(for segmentID: UUID) async -> [TranslationContextSegment] {
        guard let contextResolver else { return [] }
        return await contextResolver(segmentID)
    }

    private func recordUsage(for result: TranslationResult) {
        if let usage = result.usage {
            usageStore?.submit(.translation(usage, sessionID: sessionID))
        }
        if let error = result.usageError {
            usageStore?.report(error)
        }
    }

    private func makeRequest(
        segmentID: UUID,
        sourceText: String,
        context: LiveTranslationContextSnapshot,
        recentContext: [TranslationContextSegment] = []
    ) -> TranslationRequest {
        TranslationRequest(
            segmentID: segmentID,
            sourceText: sourceText,
            recentContext: recentContext,
            courseName: context.courseName,
            topic: context.topic,
            glossary: context.glossary,
            sourceLanguage: context.sourceLanguage,
            targetLanguage: context.targetLanguage
        )
    }

    private func finishDrainWaiter(id: UUID, drained: Bool) {
        guard let continuation = drainWaiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: drained)
    }

    private func notifyDrainWaitersIfIdle() {
        guard isIdleForFinals else { return }
        resumeAllDrainWaiters(drained: true)
    }

    private func resumeAllDrainWaiters(drained: Bool) {
        let waiters = drainWaiters
        drainWaiters.removeAll(keepingCapacity: false)
        for continuation in waiters.values {
            continuation.resume(returning: drained)
        }
    }

    private static func endsWithClauseOrSentencePunctuation(_ text: String) -> Bool {
        let chars = Array(text)
        var index = chars.count - 1
        while index >= 0 {
            let ch = chars[index]
            if ch.isWhitespace || trailingClosers.contains(ch) {
                index -= 1
                continue
            }
            return clauseOrSentencePunctuation.contains(ch)
        }
        return false
    }

    private static func countText(_ text: String) -> TextCounts {
        let chars = Array(text)
        var cjkChars = 0
        var latinWords = 0
        var inLatinWord = false

        for index in chars.indices {
            let ch = chars[index]
            if isCJKCharacter(ch) {
                cjkChars += 1
                if inLatinWord {
                    latinWords += 1
                    inLatinWord = false
                }
            } else if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
                inLatinWord = true
            } else if ch == ".",
                      inLatinWord,
                      index > 0,
                      index + 1 < chars.count,
                      isASCIIDigit(chars[index - 1]),
                      isASCIIDigit(chars[index + 1]) {
                continue
            } else if inLatinWord {
                latinWords += 1
                inLatinWord = false
            }
        }
        if inLatinWord {
            latinWords += 1
        }
        return TextCounts(latinWords: latinWords, cjkChars: cjkChars)
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF,
                 0x3400...0x4DBF,
                 0x20000...0x2A6DF,
                 0x3040...0x309F,
                 0x30A0...0x30FF,
                 0xAC00...0xD7AF,
                 0xF900...0xFAFF:
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
    }
}
