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

/// Pure commit-driven single-pass SSE translation coordinator.
/// - Zero LLM requests while a segment is `.provisional`.
/// - Exactly one authoritative `provider.streamTranslate` SSE stream per `.committed` segment.
/// - Never overwrites non-empty visible draft text with an empty awaiting placeholder (`…`).
actor LiveTranslationCoordinator {
    typealias ContextResolver = @Sendable (UUID) async -> [TranslationContextSegment]
    typealias EventHandler = @Sendable (LiveTranslationEvent) async -> Void

    private struct SegmentTracker {
        var revision: Int = 0
        var lastObservedSourceText: String = ""
        var finalHandled: Bool = false
        var isFinalQueuedOrRunning: Bool = false
        var latestEmittedDraftText: String = ""
    }

    private struct PendingFinalItem {
        let segmentID: UUID
        let revision: Int
        let request: TranslationRequest
    }

    private let provider: any TranslationProvider
    private let usageStore: APIUsageStore?
    private let sessionID: UUID?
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
        contextResolver: ContextResolver? = nil,
        onEvent: EventHandler? = nil
    ) {
        self.provider = provider
        self.usageStore = usageStore
        self.sessionID = sessionID
        self.contextResolver = contextResolver
        self.onEvent = onEvent
    }

    /// Observes a read-only snapshot of caption segments without mutating source transcript state.
    /// Makes zero translation calls for `.provisional` segments; schedules one authoritative SSE
    /// stream immediately when a segment enters `.committed`.
    func observe(
        segments: [CaptionSegment],
        context: LiveTranslationContextSnapshot,
        alreadyTranslatedSegmentIDs: Set<UUID> = []
    ) -> [LiveTranslationEvent] {
        var immediateEvents: [LiveTranslationEvent] = []
        let presentIDs = Set(segments.map(\.id))

        for segmentID in Array(trackers.keys) where !presentIDs.contains(segmentID) {
            if let removed = trackers.removeValue(forKey: segmentID), !removed.latestEmittedDraftText.isEmpty {
                immediateEvents.append(.draftCleared(segmentID: segmentID))
            }
        }

        let orderedSegments = segments.sorted { $0.sequence < $1.sequence }
        for segment in orderedSegments {
            // Zero translation calls while a segment is still `.provisional`.
            if segment.state == .provisional {
                continue
            }

            var tracker = trackers[segment.id] ?? SegmentTracker()

            if segment.translatedText != nil
                || segment.state == .completed
                || segment.state == .translationFailed
                || alreadyTranslatedSegmentIDs.contains(segment.id) {
                tracker.finalHandled = true
                tracker.lastObservedSourceText = segment.sourceText
                trackers[segment.id] = tracker
                continue
            }

            guard segment.state == .committed, !tracker.finalHandled else {
                trackers[segment.id] = tracker
                continue
            }

            let trimmedSource = segment.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSource.isEmpty else {
                trackers[segment.id] = tracker
                continue
            }

            tracker.revision += 1
            let finalRevision = tracker.revision
            tracker.finalHandled = true
            tracker.lastObservedSourceText = segment.sourceText
            tracker.isFinalQueuedOrRunning = true
            trackers[segment.id] = tracker

            immediateEvents.append(.finalStarted(segmentID: segment.id))
            if tracker.latestEmittedDraftText.isEmpty {
                immediateEvents.append(.draftUpdated(
                    segmentID: segment.id,
                    draft: LiveTranslationDraft(
                        text: "",
                        sourceText: segment.sourceText,
                        isAwaitingFirstToken: true,
                        revision: finalRevision
                    )
                ))
            }
            enqueueFinalItem(PendingFinalItem(
                segmentID: segment.id,
                revision: finalRevision,
                request: makeRequest(segmentID: segment.id, sourceText: segment.sourceText, context: context)
            ))
        }

        return immediateEvents
    }

    func enqueueFinalRetry(_ request: TranslationRequest) -> LiveTranslationEvent? {
        var tracker = trackers[request.segmentID] ?? SegmentTracker()
        tracker.revision += 1
        let retryRevision = tracker.revision
        tracker.finalHandled = true
        tracker.lastObservedSourceText = request.sourceText
        tracker.isFinalQueuedOrRunning = true
        trackers[request.segmentID] = tracker

        enqueueFinalItem(PendingFinalItem(
            segmentID: request.segmentID,
            revision: retryRevision,
            request: request
        ))

        guard tracker.latestEmittedDraftText.isEmpty else {
            return nil
        }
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
        trackers.removeAll(keepingCapacity: false)
        resumeAllDrainWaiters(drained: false)
    }

    private var isIdleForFinals: Bool {
        finalWorker == nil
            && pendingFinals.isEmpty
            && !trackers.values.contains { $0.isFinalQueuedOrRunning }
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
        tracker.latestEmittedDraftText = trimmed
        trackers[segmentID] = tracker
        let draft = LiveTranslationDraft(
            text: trimmed,
            sourceText: sourceText,
            isAwaitingFirstToken: false,
            revision: revision
        )
        await onEvent?(.draftUpdated(segmentID: segmentID, draft: draft))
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
                completedTracker.latestEmittedDraftText = ""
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
                failedTracker.latestEmittedDraftText = ""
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
}
