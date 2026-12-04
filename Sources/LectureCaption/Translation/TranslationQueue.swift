import Foundation

enum TranslationQueueEvent: Sendable, Equatable {
    case translated(segmentID: UUID, text: String)
    case failed(segmentID: UUID)
}

actor TranslationQueue {
    typealias ContextResolver = @Sendable (UUID) async -> [TranslationContextSegment]
    typealias EventHandler = @Sendable (TranslationQueueEvent) async -> Void

    private let provider: any TranslationProvider
    private let eventChannel = TranslationQueueEventChannel()
    private var pending: [TranslationRequest] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    private let usageStore: APIUsageStore?
    private let sessionID: UUID?
    private let contextResolver: ContextResolver?
    private let onEvent: EventHandler?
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

    nonisolated func events() -> AsyncStream<TranslationQueueEvent> {
        eventChannel.stream
    }

    func enqueue(_ request: TranslationRequest) {
        enqueue([request])
    }

    func enqueue(_ requests: [TranslationRequest]) {
        guard !requests.isEmpty else { return }
        pending.append(contentsOf: requests)
        startWorkerIfNeeded()
    }

    func drain(timeout: Duration) async -> Bool {
        if worker == nil && pending.isEmpty {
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
                if worker == nil && pending.isEmpty {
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
        pending.removeAll(keepingCapacity: false)
        worker?.cancel()
        worker = nil
        resumeAllDrainWaiters(drained: false)
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, !pending.isEmpty else { return }
        let activeGeneration = generation
        worker = Task { [weak self] in
            await self?.process(generation: activeGeneration)
        }
    }

    private func finishDrainWaiter(id: UUID, drained: Bool) {
        guard let continuation = drainWaiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: drained)
    }

    private func resumeAllDrainWaiters(drained: Bool) {
        let waiters = drainWaiters
        drainWaiters.removeAll(keepingCapacity: false)
        for continuation in waiters.values {
            continuation.resume(returning: drained)
        }
    }

    private func process(generation: Int) async {
        defer {
            if generation == self.generation {
                worker = nil
                if pending.isEmpty {
                    resumeAllDrainWaiters(drained: true)
                } else {
                    startWorkerIfNeeded()
                }
            }
        }

        while !Task.isCancelled, generation == self.generation, !pending.isEmpty {
            let queuedRequest = pending.removeFirst()
            let request: TranslationRequest
            if let contextResolver {
                let resolvedContext = await contextResolver(queuedRequest.segmentID)
                guard !Task.isCancelled, generation == self.generation else { return }
                request = queuedRequest.replacingRecentContext(resolvedContext)
            } else {
                request = queuedRequest
            }

            do {
                let translation = try await provider.translate(request)
                guard !Task.isCancelled, generation == self.generation else { return }
                let event = TranslationQueueEvent.translated(segmentID: request.segmentID, text: translation.text)
                eventChannel.yield(event)
                if let onEvent {
                    await onEvent(event)
                }
                if let usage = translation.usage {
                    usageStore?.submit(.translation(usage, sessionID: sessionID))
                }
                if let error = translation.usageError { usageStore?.report(error) }
            } catch {
                guard !Task.isCancelled, generation == self.generation else { return }
                let event = TranslationQueueEvent.failed(segmentID: request.segmentID)
                eventChannel.yield(event)
                if let onEvent {
                    await onEvent(event)
                }
            }
        }
    }
}

private final class TranslationQueueEventChannel: @unchecked Sendable {
    let stream: AsyncStream<TranslationQueueEvent>
    private let continuation: AsyncStream<TranslationQueueEvent>.Continuation

    init() {
        var capturedContinuation: AsyncStream<TranslationQueueEvent>.Continuation?
        stream = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        continuation = capturedContinuation!
    }

    func yield(_ event: TranslationQueueEvent) {
        continuation.yield(event)
    }
}
