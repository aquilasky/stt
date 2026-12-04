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

actor LiveTranslationCoordinator {
    typealias ContextResolver = @Sendable (UUID) async -> [TranslationContextSegment]
    typealias EventHandler = @Sendable (LiveTranslationEvent) async -> Void

    private struct SegmentTracker {
        var revision: Int = 0
        var lastObservedSourceText: String = ""
        var isConfirmed: Bool = false
        var finalHandled: Bool = false

        var partialDebounceTask: Task<Void, Never>?
        var partialStreamTask: Task<Void, Never>?
        var activePartialRevision: Int?
        var activePartialSourceText: String?
        var completedPartialSourceText: String?
        var completedPartialText: String?

        var adoptedFinalRevision: Int?
        var adoptedFinalContext: LiveTranslationContextSnapshot?
        var isFinalQueuedOrRunning: Bool = false
    }

    private struct PendingFinalItem {
        let segmentID: UUID
        let revision: Int
        let request: TranslationRequest
    }

    private let provider: any TranslationProvider
    private let usageStore: APIUsageStore?
    private let sessionID: UUID?
    private let partialDebounceInterval: Duration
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
        partialDebounceInterval: Duration = .milliseconds(220),
        contextResolver: ContextResolver? = nil,
        onEvent: EventHandler? = nil
    ) {
        self.provider = provider
        self.usageStore = usageStore
        self.sessionID = sessionID
        self.partialDebounceInterval = partialDebounceInterval
        self.contextResolver = contextResolver
        self.onEvent = onEvent
    }

    /// Observes a read-only snapshot of caption segments without mutating source transcript state.
    /// Returns immediate synchronous transitions (such as exact-match draft promotions or
    /// authoritative final starts) so the caller can apply them atomically on `@MainActor`.
    func observe(
        segments: [CaptionSegment],
        context: LiveTranslationContextSnapshot,
        alreadyTranslatedSegmentIDs: Set<UUID> = []
    ) -> [LiveTranslationEvent] {
        var immediateEvents: [LiveTranslationEvent] = []
        let presentIDs = Set(segments.map(\.id))

        // Clean up any partial tasks for segments that disappeared from the stabilizer snapshot.
        for segmentID in Array(trackers.keys) where !presentIDs.contains(segmentID) {
            if let removed = trackers.removeValue(forKey: segmentID) {
                removed.partialDebounceTask?.cancel()
                removed.partialStreamTask?.cancel()
                if !removed.isConfirmed {
                    immediateEvents.append(.draftCleared(segmentID: segmentID))
                }
            }
        }

        let orderedSegments = segments.sorted { $0.sequence < $1.sequence }
        for segment in orderedSegments {
            var tracker = trackers[segment.id] ?? SegmentTracker()

            if segment.state == .provisional {
                guard !tracker.isConfirmed else {
                    trackers[segment.id] = tracker
                    continue
                }
                let trimmed = segment.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if tracker.partialDebounceTask != nil
                        || tracker.partialStreamTask != nil
                        || tracker.completedPartialText != nil
                        || !tracker.lastObservedSourceText.isEmpty {
                        tracker.revision += 1
                        tracker.lastObservedSourceText = ""
                        cancelPartialWork(&tracker)
                        immediateEvents.append(.draftCleared(segmentID: segment.id))
                    }
                    trackers[segment.id] = tracker
                    continue
                }

                if segment.sourceText != tracker.lastObservedSourceText {
                    tracker.revision += 1
                    tracker.lastObservedSourceText = segment.sourceText
                    cancelPartialWork(&tracker)
                    let scheduledRevision = tracker.revision
                    let scheduledSource = segment.sourceText
                    let activeGeneration = generation
                    let debounce = partialDebounceInterval
                    tracker.partialDebounceTask = Task { [weak self] in
                        if debounce > .zero {
                            do {
                                try await Task.sleep(for: debounce)
                            } catch {
                                return
                            }
                        }
                        guard !Task.isCancelled else { return }
                        await self?.startPartialStream(
                            segmentID: segment.id,
                            revision: scheduledRevision,
                            sourceText: scheduledSource,
                            context: context,
                            generation: activeGeneration
                        )
                    }
                }
                trackers[segment.id] = tracker
                continue
            }

            // Confirmed segment (`.committed`, `.translating`, `.completed`, `.translationFailed`).
            if segment.translatedText != nil
                || segment.state == .completed
                || segment.state == .translationFailed
                || alreadyTranslatedSegmentIDs.contains(segment.id) {
                tracker.isConfirmed = true
                tracker.finalHandled = true
                tracker.lastObservedSourceText = segment.sourceText
                if tracker.adoptedFinalRevision == nil {
                    cancelPartialWork(&tracker)
                }
                trackers[segment.id] = tracker
                continue
            }

            guard segment.state == .committed, !tracker.finalHandled else {
                trackers[segment.id] = tracker
                continue
            }

            tracker.isConfirmed = true
            tracker.finalHandled = true
            tracker.lastObservedSourceText = segment.sourceText
            tracker.partialDebounceTask?.cancel()
            tracker.partialDebounceTask = nil

            // Case 1: Exact-match completed partial draft -> instant zero-cost promotion.
            if tracker.completedPartialSourceText == segment.sourceText,
               let promotedText = tracker.completedPartialText,
               !promotedText.isEmpty {
                tracker.completedPartialSourceText = nil
                tracker.completedPartialText = nil
                tracker.activePartialRevision = nil
                tracker.activePartialSourceText = nil
                tracker.isFinalQueuedOrRunning = false
                trackers[segment.id] = tracker
                immediateEvents.append(.finalTranslated(segmentID: segment.id, text: promotedText))
                continue
            }

            // Case 2: Exact-match in-flight partial stream -> adopt it to avoid duplicate billing.
            if tracker.partialStreamTask != nil,
               tracker.activePartialSourceText == segment.sourceText,
               let activeRevision = tracker.activePartialRevision {
                tracker.adoptedFinalRevision = activeRevision
                tracker.adoptedFinalContext = context
                tracker.isFinalQueuedOrRunning = true
                trackers[segment.id] = tracker
                immediateEvents.append(.finalStarted(segmentID: segment.id))
                continue
            }

            // Case 3: Final text changed or no matching partial -> cancel partial & run authoritative final stream.
            tracker.revision += 1
            let finalRevision = tracker.revision
            cancelPartialWork(&tracker)
            tracker.isFinalQueuedOrRunning = true
            trackers[segment.id] = tracker

            immediateEvents.append(.finalStarted(segmentID: segment.id))
            immediateEvents.append(.draftUpdated(
                segmentID: segment.id,
                draft: LiveTranslationDraft(
                    text: "",
                    sourceText: segment.sourceText,
                    isAwaitingFirstToken: true,
                    revision: finalRevision
                )
            ))
            enqueueFinalItem(PendingFinalItem(
                segmentID: segment.id,
                revision: finalRevision,
                request: makeRequest(segmentID: segment.id, sourceText: segment.sourceText, context: context)
            ))
        }

        return immediateEvents
    }

    func enqueueFinalRetry(_ request: TranslationRequest) -> LiveTranslationEvent {
        var tracker = trackers[request.segmentID] ?? SegmentTracker()
        tracker.revision += 1
        let retryRevision = tracker.revision
        tracker.isConfirmed = true
        tracker.finalHandled = true
        tracker.lastObservedSourceText = request.sourceText
        cancelPartialWork(&tracker)
        tracker.adoptedFinalRevision = nil
        tracker.adoptedFinalContext = nil
        tracker.isFinalQueuedOrRunning = true
        trackers[request.segmentID] = tracker

        enqueueFinalItem(PendingFinalItem(
            segmentID: request.segmentID,
            revision: retryRevision,
            request: request
        ))
        return .draftUpdated(
            segmentID: request.segmentID,
            draft: LiveTranslationDraft(
                text: "",
                sourceText: request.sourceText,
                isAwaitingFirstToken: true,
                revision: retryRevision
            )
        )
    }

    /// Cancels unconfirmed partial debounce and stream tasks while preserving adopted and queued final translations.
    func cancelUnconfirmedPartials() {
        for segmentID in Array(trackers.keys) {
            guard var tracker = trackers[segmentID], !tracker.isConfirmed else { continue }
            tracker.revision += 1
            cancelPartialWork(&tracker)
            trackers[segmentID] = tracker
        }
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
        pendingFinals.removeAll(keepingCapacity: false)
        finalWorker?.cancel()
        finalWorker = nil
        for tracker in trackers.values {
            tracker.partialDebounceTask?.cancel()
            tracker.partialStreamTask?.cancel()
        }
        trackers.removeAll(keepingCapacity: false)
        resumeAllDrainWaiters(drained: false)
    }

    private var isIdleForFinals: Bool {
        finalWorker == nil
            && pendingFinals.isEmpty
            && !trackers.values.contains { $0.adoptedFinalRevision != nil || $0.isFinalQueuedOrRunning }
    }

    private func cancelPartialWork(_ tracker: inout SegmentTracker) {
        tracker.partialDebounceTask?.cancel()
        tracker.partialDebounceTask = nil
        tracker.partialStreamTask?.cancel()
        tracker.partialStreamTask = nil
        tracker.activePartialRevision = nil
        tracker.activePartialSourceText = nil
        tracker.completedPartialSourceText = nil
        tracker.completedPartialText = nil
    }

    private func startPartialStream(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        context: LiveTranslationContextSnapshot,
        generation expectedGeneration: Int
    ) async {
        guard generation == expectedGeneration,
              var tracker = trackers[segmentID],
              !tracker.isConfirmed,
              tracker.revision == revision,
              tracker.lastObservedSourceText == sourceText else {
            return
        }

        tracker.partialDebounceTask = nil
        tracker.activePartialRevision = revision
        tracker.activePartialSourceText = sourceText
        trackers[segmentID] = tracker

        let awaitingDraft = LiveTranslationDraft(
            text: "",
            sourceText: sourceText,
            isAwaitingFirstToken: true,
            revision: revision
        )
        await onEvent?(.draftUpdated(segmentID: segmentID, draft: awaitingDraft))

        // Re-check after suspension before launching the network stream.
        guard generation == expectedGeneration,
              let currentTracker = trackers[segmentID],
              !currentTracker.isConfirmed,
              currentTracker.revision == revision else {
            return
        }

        let resolvedContext = await resolveRecentContext(for: segmentID)
        guard generation == expectedGeneration,
              var refreshedTracker = trackers[segmentID],
              !refreshedTracker.isConfirmed,
              refreshedTracker.revision == revision else {
            return
        }

        let request = makeRequest(
            segmentID: segmentID,
            sourceText: sourceText,
            context: context,
            recentContext: resolvedContext
        )
        let provider = self.provider
        let task = Task { [weak self] in
            guard let coordinator = self else { return }
            do {
                let result = try await provider.streamTranslate(request) { partialText in
                    await coordinator.handleStreamToken(
                        segmentID: segmentID,
                        revision: revision,
                        sourceText: sourceText,
                        partialText: partialText,
                        generation: expectedGeneration
                    )
                }
                await coordinator.handlePartialStreamResult(
                    segmentID: segmentID,
                    revision: revision,
                    sourceText: sourceText,
                    result: .success(result),
                    generation: expectedGeneration
                )
            } catch {
                await coordinator.handlePartialStreamResult(
                    segmentID: segmentID,
                    revision: revision,
                    sourceText: sourceText,
                    result: .failure(error),
                    generation: expectedGeneration
                )
            }
        }
        refreshedTracker.partialStreamTask = task
        trackers[segmentID] = refreshedTracker
    }

    private func handleStreamToken(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        partialText: String,
        generation expectedGeneration: Int
    ) async {
        guard generation == expectedGeneration,
              let tracker = trackers[segmentID],
              tracker.revision == revision || tracker.adoptedFinalRevision == revision else {
            return
        }
        let draft = LiveTranslationDraft(
            text: partialText,
            sourceText: sourceText,
            isAwaitingFirstToken: false,
            revision: revision
        )
        await onEvent?(.draftUpdated(segmentID: segmentID, draft: draft))
    }

    private func handlePartialStreamResult(
        segmentID: UUID,
        revision: Int,
        sourceText: String,
        result: Result<TranslationResult, Error>,
        generation expectedGeneration: Int
    ) async {
        // Record real supplier usage whenever a stream returned valid usage, even if superseded late.
        if case let .success(translation) = result {
            recordUsage(for: translation)
        }

        guard generation == expectedGeneration,
              var tracker = trackers[segmentID] else {
            return
        }

        let wasAdopted = tracker.adoptedFinalRevision == revision
        guard wasAdopted || tracker.revision == revision else {
            return
        }

        tracker.partialStreamTask = nil
        tracker.activePartialRevision = nil
        tracker.activePartialSourceText = nil

        switch result {
        case let .success(translation):
            if wasAdopted {
                tracker.adoptedFinalRevision = nil
                tracker.adoptedFinalContext = nil
                tracker.isFinalQueuedOrRunning = false
                trackers[segmentID] = tracker
                await onEvent?(.finalTranslated(segmentID: segmentID, text: translation.text))
                notifyDrainWaitersIfIdle()
            } else if !tracker.isConfirmed {
                tracker.completedPartialSourceText = sourceText
                tracker.completedPartialText = translation.text
                trackers[segmentID] = tracker
                let draft = LiveTranslationDraft(
                    text: translation.text,
                    sourceText: sourceText,
                    isAwaitingFirstToken: false,
                    revision: revision
                )
                await onEvent?(.draftUpdated(segmentID: segmentID, draft: draft))
            }

        case let .failure(error):
            if wasAdopted {
                let fallbackContext = tracker.adoptedFinalContext
                tracker.adoptedFinalRevision = nil
                tracker.adoptedFinalContext = nil
                if error is CancellationError || Task.isCancelled {
                    tracker.isFinalQueuedOrRunning = false
                    trackers[segmentID] = tracker
                    notifyDrainWaitersIfIdle()
                    return
                }
                // Adopted stream failed: fall back once to an authoritative final stream.
                if let fallbackContext {
                    tracker.revision += 1
                    let fallbackRevision = tracker.revision
                    tracker.isFinalQueuedOrRunning = true
                    trackers[segmentID] = tracker
                    let awaitingDraft = LiveTranslationDraft(
                        text: "",
                        sourceText: sourceText,
                        isAwaitingFirstToken: true,
                        revision: fallbackRevision
                    )
                    await onEvent?(.draftUpdated(segmentID: segmentID, draft: awaitingDraft))
                    enqueueFinalItem(PendingFinalItem(
                        segmentID: segmentID,
                        revision: fallbackRevision,
                        request: makeRequest(segmentID: segmentID, sourceText: sourceText, context: fallbackContext)
                    ))
                } else {
                    tracker.isFinalQueuedOrRunning = false
                    trackers[segmentID] = tracker
                    await onEvent?(.finalFailed(segmentID: segmentID))
                    notifyDrainWaitersIfIdle()
                }
            } else {
                // Partial failure isolation: only clear the draft, never mark `.translationFailed`.
                tracker.completedPartialSourceText = nil
                tracker.completedPartialText = nil
                trackers[segmentID] = tracker
                if !(error is CancellationError) {
                    await onEvent?(.draftCleared(segmentID: segmentID))
                }
            }
        }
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
            guard !Task.isCancelled,
                  expectedGeneration == self.generation,
                  trackers[item.segmentID]?.revision == item.revision else {
                return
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
                guard !Task.isCancelled,
                      expectedGeneration == self.generation,
                      var completedTracker = trackers[item.segmentID],
                      completedTracker.revision == item.revision else {
                    return
                }
                completedTracker.isFinalQueuedOrRunning = false
                trackers[item.segmentID] = completedTracker
                await onEvent?(.finalTranslated(segmentID: item.segmentID, text: translation.text))
            } catch {
                guard !Task.isCancelled,
                      expectedGeneration == self.generation,
                      var failedTracker = trackers[item.segmentID],
                      failedTracker.revision == item.revision else {
                    return
                }
                failedTracker.isFinalQueuedOrRunning = false
                trackers[item.segmentID] = failedTracker
                if !(error is CancellationError) {
                    await onEvent?(.finalFailed(segmentID: item.segmentID))
                }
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
}
