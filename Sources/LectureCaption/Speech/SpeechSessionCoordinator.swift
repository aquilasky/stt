import Foundation
import Network

enum SpeechSessionState: Equatable, Sendable {
    case idle
    case connecting
    case streaming
    case draining
    case reconnecting(attempt: Int)
}

enum NetworkPathChange: Equatable, Sendable {
    case satisfied(interfaceSignature: String)
    case unsatisfied
}

protocol NetworkPathMonitoring: Sendable {
    func start(onChange: @escaping @Sendable (NetworkPathChange) -> Void)
    func stop()
}

final class SystemNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.lecturecaption.network-path-monitor", qos: .utility)
    private var monitor: NWPathMonitor?

    func start(onChange: @escaping @Sendable (NetworkPathChange) -> Void) {
        lock.withLock {
            monitor?.cancel()
            let created = NWPathMonitor()
            created.pathUpdateHandler = { path in
                if path.status == .satisfied {
                    let signature = path.availableInterfaces
                        .map { "\($0.name):\($0.type)" }
                        .sorted()
                        .joined(separator: ",")
                    onChange(.satisfied(interfaceSignature: signature))
                } else {
                    onChange(.unsatisfied)
                }
            }
            monitor = created
            created.start(queue: queue)
        }
    }

    func stop() {
        let active = lock.withLock { () -> NWPathMonitor? in
            defer { monitor = nil }
            return monitor
        }
        active?.cancel()
    }

    deinit {
        stop()
    }
}

struct SpeechSessionPolicy: Equatable, Sendable {
    var sampleRate: Int = SampleRingBuffer.defaultSampleRate
    var ringBufferDurationSeconds: Int = SampleRingBuffer.defaultDurationSeconds
    var silenceAdvanceThresholdSeconds: Double = 2.0
    var silenceLeadInSeconds: Double = 1.0
    var coalesceQueueThreshold: Int = 3
    var coalesceBatchFrames: Int = 5 // 4–5 * 40ms = 160–200ms
    var maximumQueuedFrames: Int = 250
    var backoffDelays: [Duration] = [
        .milliseconds(300),
        .seconds(1),
        .milliseconds(2_500),
        .seconds(5),
        .seconds(12)
    ]
    var stabilityResetDuration: Duration = .seconds(15)
    var replayBacktrackSeconds: Double = 0.3
    var replayChunkDurationSeconds: Double = 0.1
    var replayChunkInterval: Duration = .milliseconds(25)
    var replayCatchUpLagSeconds: Double = 0.4
    var replayDedupeSentenceBudget: Int = 2
}

enum SpeechSessionCoordinatorEvent: Sendable {
    case stateChanged(SpeechSessionState)
    case beginProviderTask
    case transcript(TranscriptEvent)
    case finalizeProvisionals(persistIfActive: Bool)
    case taskFinishedCleanly
    case fatalError(String)
}

/// Off-`@MainActor` coordinator managing WebSocket lifecycle, outbound PCM adaptive coalescing,
/// 45s in-memory `SampleRingBuffer`, ladder-backoff reconnection with `NWPathMonitor` 0ms wakeup,
/// ~4x paced replay, `SessionTimeline` mapping, and post-replay `TranscriptDeduplicator`.
actor SpeechSessionCoordinator {
    typealias ProviderFactory = @Sendable (AliyunRealtimeSettings, APIUsageStore?, UUID?) -> AliyunRealtimeSTTProvider
    typealias EventHandler = @Sendable (SpeechSessionCoordinatorEvent) async -> Void

    private struct QueuedAudioFrame {
        let sequence: Int
        let startSample: Int64
        let endSample: Int64
        let startedAt: TimeInterval
        let data: Data

        var duration: TimeInterval {
            Double(data.count) / (16_000.0 * 2.0)
        }
    }

    private struct PendingActivation {
        let settings: AliyunRealtimeSettings
        let configuration: SpeechConfiguration
        let preRollData: Data?
        let preRollEndedAt: TimeInterval?
    }

    private enum Command: Sendable {
        case activate(
            settings: AliyunRealtimeSettings,
            configuration: SpeechConfiguration,
            preRollData: Data?,
            preRollEndedAt: TimeInterval?
        )
        case audio(chunks: [PCM16Frame], isInputActive: Bool)
        case finish(tailFrame: PCM16Frame?)
    }

    private final class CommandChannel: @unchecked Sendable {
        let stream: AsyncStream<Command>
        private let continuation: AsyncStream<Command>.Continuation

        init() {
            var captured: AsyncStream<Command>.Continuation?
            stream = AsyncStream { continuation in
                captured = continuation
            }
            continuation = captured!
        }

        func yield(_ command: Command) {
            continuation.yield(command)
        }

        func finish() {
            continuation.finish()
        }
    }

    private let policy: SpeechSessionPolicy
    private let providerFactory: ProviderFactory
    private let usageStore: APIUsageStore?
    private let sessionID: UUID?
    private let networkMonitor: any NetworkPathMonitoring
    private let onEvent: EventHandler
    private let commandChannel = CommandChannel()

    private(set) var state: SpeechSessionState = .idle
    private var ringBuffer: SampleRingBuffer
    private var timeline: SessionTimeline
    private var deduplicator = TranscriptDeduplicator()

    private var activeSettings: AliyunRealtimeSettings?
    private var activeConfiguration: SpeechConfiguration?
    private var currentProvider: AliyunRealtimeSTTProvider?
    private var commandTask: Task<Void, Never>?
    private var providerEventsTask: Task<Void, Never>?
    private var sendLoopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var stabilityResetTask: Task<Void, Never>?
    private var backoffTimerTask: Task<Void, Never>?
    private var backoffWaiterID: UUID?
    private var backoffContinuation: CheckedContinuation<Bool, Never>?
    private var drainWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var pendingFinishCommands = 0
    private var connectionGeneration = 0

    private var shouldMaintainConnection = false
    private var isProviderReady = false
    private var isCurrentConnectionReconnect = false
    private var isReplaying = false
    private var replayCursorSample: Int64 = 0
    private var taskAudioBaseSample: Int64 = 0
    private var latestSentSample: Int64 = 0
    private var hasBegunCurrentTaskTimeline = false
    private var reconnectAttempt = 0
    private var remainingReplayDedupeBudget = 0

    private var pendingInitialPreRollData: Data?
    private var pendingInitialPreRollEndedAt: TimeInterval?
    private var pendingInitialPreRollStartSample: Int64?
    private var outboundQueue: [QueuedAudioFrame] = []
    private var pendingRestartAfterDrain: PendingActivation?
    private var activeProvisionals: [String: String] = [:]
    private var lastNetworkChange: NetworkPathChange?
    private var isMonitoringNetwork = false

    init(
        timeline: SessionTimeline,
        policy: SpeechSessionPolicy = .init(),
        usageStore: APIUsageStore? = nil,
        sessionID: UUID? = nil,
        networkMonitor: any NetworkPathMonitoring = SystemNetworkPathMonitor(),
        providerFactory: @escaping ProviderFactory,
        onEvent: @escaping EventHandler
    ) {
        self.timeline = timeline
        self.policy = policy
        self.usageStore = usageStore
        self.sessionID = sessionID
        self.networkMonitor = networkMonitor
        self.providerFactory = providerFactory
        self.onEvent = onEvent
        self.ringBuffer = SampleRingBuffer(
            capacitySamples: policy.sampleRate * policy.ringBufferDurationSeconds,
            sampleRate: policy.sampleRate
        )
    }

    func startCommandProcessing() {
        guard commandTask == nil else { return }
        let stream = commandChannel.stream
        commandTask = Task { [weak self] in
            for await command in stream {
                guard let self, !Task.isCancelled else { return }
                await self.processCommand(command)
            }
        }
    }

    nonisolated func enqueueActivate(
        settings: AliyunRealtimeSettings,
        configuration: SpeechConfiguration,
        preRollData: Data?,
        preRollEndedAt: TimeInterval?
    ) {
        commandChannel.yield(.activate(
            settings: settings,
            configuration: configuration,
            preRollData: preRollData,
            preRollEndedAt: preRollEndedAt
        ))
    }

    nonisolated func enqueueAudio(chunks: [PCM16Frame], isInputActive: Bool) {
        commandChannel.yield(.audio(chunks: chunks, isInputActive: isInputActive))
    }

    nonisolated func enqueueFinish(tailFrame: PCM16Frame?) {
        commandChannel.yield(.finish(tailFrame: tailFrame))
    }

    func finishAndWait(tailFrame: PCM16Frame?, timeout: Duration) async -> Bool {
        startCommandProcessing()
        pendingFinishCommands += 1
        commandChannel.yield(.finish(tailFrame: tailFrame))
        return await waitForDrain(timeout: timeout)
    }

    private func processCommand(_ command: Command) async {
        switch command {
        case let .activate(settings, configuration, preRollData, preRollEndedAt):
            await activate(
                settings: settings,
                configuration: configuration,
                preRollData: preRollData,
                preRollEndedAt: preRollEndedAt
            )
        case let .audio(chunks, isInputActive):
            ingestAudio(chunks: chunks, isInputActive: isInputActive)
        case let .finish(tailFrame):
            if pendingFinishCommands > 0 {
                pendingFinishCommands -= 1
            }
            await requestFinish(tailFrame: tailFrame)
        }
    }

    func currentReconnectAttempt() -> Int {
        reconnectAttempt
    }

    func currentReplayStartSample() -> Int64 {
        ringBuffer.replayStartSample(
            backtrackSamples: Int64((policy.replayBacktrackSeconds * Double(policy.sampleRate)).rounded())
        )
    }

    func ringBufferWatermark() -> (earliest: Int64, latest: Int64, committed: Int64, silenceFloor: Int64) {
        (
            ringBuffer.earliestAvailableSample,
            ringBuffer.latestSeenSample,
            ringBuffer.committedUpToSample,
            ringBuffer.silenceFloorSample
        )
    }

    func activate(
        settings: AliyunRealtimeSettings,
        configuration: SpeechConfiguration,
        preRollData: Data?,
        preRollEndedAt: TimeInterval?
    ) async {
        switch state {
        case .connecting, .streaming, .reconnecting:
            return
        case .draining:
            pendingRestartAfterDrain = PendingActivation(
                settings: settings,
                configuration: configuration,
                preRollData: preRollData,
                preRollEndedAt: preRollEndedAt
            )
            return
        case .idle:
            break
        }

        activeSettings = settings
        activeConfiguration = configuration
        shouldMaintainConnection = true
        reconnectAttempt = 0
        pendingRestartAfterDrain = nil
        startNetworkMonitoringIfNeeded()

        await beginConnection(
            settings: settings,
            configuration: configuration,
            preRollData: preRollData,
            preRollEndedAt: preRollEndedAt,
            isReconnect: false
        )
    }

    func ingestAudio(
        chunks: [PCM16Frame],
        isInputActive: Bool
    ) {
        let nonEmptyChunks = chunks.filter { !$0.data.isEmpty }
        var totalSamples: Int64 = 0

        for chunk in nonEmptyChunks {
            let chunkEnd = chunk.startedAt + chunk.duration
            let startSample = ringBuffer.append(pcm16Data: chunk.data, endedAt: chunkEnd)
            let sampleCount = Int64((chunk.data.count / 2))
            let endSample = startSample + sampleCount
            totalSamples += sampleCount

            if state == .connecting || (state == .streaming && !isReplaying) {
                enqueueLiveFrame(
                    QueuedAudioFrame(
                        sequence: chunk.sequence,
                        startSample: startSample,
                        endSample: endSample,
                        startedAt: chunk.startedAt,
                        data: chunk.data
                    )
                )
            }
        }

        ringBuffer.updateSilenceProgress(
            sampleCount: totalSamples,
            isInputActive: isInputActive,
            hasUncommittedProvisional: !activeProvisionals.isEmpty,
            silenceThresholdSeconds: policy.silenceAdvanceThresholdSeconds,
            leadInSeconds: policy.silenceLeadInSeconds
        )

        if state == .streaming, isProviderReady, !isReplaying, !outboundQueue.isEmpty {
            ensureSendLoopRunning()
        }
    }

    func requestFinish(tailFrame: PCM16Frame?) async {
        pendingRestartAfterDrain = nil
        shouldMaintainConnection = false

        if let tailFrame, !tailFrame.data.isEmpty {
            let chunkEnd = tailFrame.startedAt + tailFrame.duration
            let startSample = ringBuffer.append(pcm16Data: tailFrame.data, endedAt: chunkEnd)
            let sampleCount = Int64(tailFrame.data.count / 2)
            if state == .connecting || (state == .streaming && !isReplaying) {
                enqueueLiveFrame(
                    QueuedAudioFrame(
                        sequence: tailFrame.sequence,
                        startSample: startSample,
                        endSample: startSample + sampleCount,
                        startedAt: tailFrame.startedAt,
                        data: tailFrame.data
                    )
                )
            }
        }

        switch state {
        case .idle, .draining:
            if state == .idle {
                resumeAllDrainWaiters(finished: true)
            }
            return
        case .reconnecting:
            connectionGeneration += 1
            cancelReconnectTasks()
            if let provider = currentProvider {
                await teardownProvider(provider)
            }
            await transition(to: .idle)
            await onEvent(.taskFinishedCleanly)
            resumeAllDrainWaiters(finished: true)
        case .connecting, .streaming:
            await transition(to: .draining)
            if isProviderReady {
                ensureSendLoopRunning()
            }
        }
    }

    func waitForDrain(timeout: Duration) async -> Bool {
        if state == .idle && pendingFinishCommands == 0 {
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
            await self?.finishDrainWaiter(id: waiterID, finished: false)
        }
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if state == .idle && pendingFinishCommands == 0 {
                    continuation.resume(returning: true)
                } else if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    drainWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.finishDrainWaiter(id: waiterID, finished: false)
            }
        }
        timeoutTask.cancel()
        return finished
    }

    func stopImmediately() async {
        connectionGeneration += 1
        shouldMaintainConnection = false
        pendingRestartAfterDrain = nil
        pendingFinishCommands = 0
        commandChannel.finish()
        commandTask?.cancel()
        commandTask = nil
        cancelReconnectTasks()
        stabilityResetTask?.cancel()
        stabilityResetTask = nil
        sendLoopTask?.cancel()
        sendLoopTask = nil
        providerEventsTask?.cancel()
        providerEventsTask = nil
        stopNetworkMonitoring()

        if let provider = currentProvider {
            currentProvider = nil
            await provider.stop()
        }
        resetTransientConnectionState()
        await transition(to: .idle)
        resumeAllDrainWaiters(finished: false)
    }

    private func beginConnection(
        settings: AliyunRealtimeSettings,
        configuration: SpeechConfiguration,
        preRollData: Data?,
        preRollEndedAt: TimeInterval?,
        isReconnect: Bool
    ) async {
        connectionGeneration += 1
        let generation = connectionGeneration

        stabilityResetTask?.cancel()
        stabilityResetTask = nil
        sendLoopTask?.cancel()
        sendLoopTask = nil
        providerEventsTask?.cancel()
        providerEventsTask = nil

        if let existing = currentProvider {
            currentProvider = nil
            await existing.stop()
        }

        guard !Task.isCancelled, shouldMaintainConnection, connectionGeneration == generation else {
            return
        }

        let provider = providerFactory(settings, usageStore, sessionID)
        currentProvider = provider
        isProviderReady = false
        isCurrentConnectionReconnect = isReconnect
        isReplaying = false
        hasBegunCurrentTaskTimeline = false
        activeProvisionals.removeAll()
        pendingInitialPreRollData = isReconnect ? nil : preRollData
        pendingInitialPreRollEndedAt = isReconnect ? nil : preRollEndedAt
        if !isReconnect, let preRollData, !preRollData.isEmpty, ringBuffer.latestSeenSample == 0 {
            pendingInitialPreRollStartSample = ringBuffer.append(pcm16Data: preRollData, endedAt: preRollEndedAt)
        } else {
            pendingInitialPreRollStartSample = nil
        }

        if !isReconnect {
            outboundQueue.removeAll(keepingCapacity: false)
            await transition(to: .connecting)
            guard !Task.isCancelled,
                  shouldMaintainConnection,
                  connectionGeneration == generation,
                  currentProvider === provider else {
                await teardownProvider(provider)
                return
            }
        }
        await onEvent(.beginProviderTask)
        guard !Task.isCancelled,
              shouldMaintainConnection,
              connectionGeneration == generation,
              currentProvider === provider else {
            await teardownProvider(provider)
            return
        }

        let events = provider.events()
        providerEventsTask = Task { [weak self] in
            do {
                try await provider.start(configuration: configuration)
                for try await event in events {
                    await self?.handleProviderEvent(event, from: provider)
                }
                await self?.handleProviderStreamEnded(from: provider)
            } catch is CancellationError {
                return
            } catch {
                await self?.handleProviderFailure(error, from: provider)
            }
        }
    }

    private func handleProviderEvent(
        _ event: TranscriptEvent,
        from provider: AliyunRealtimeSTTProvider
    ) async {
        guard currentProvider === provider else { return }

        switch event {
        case .ready:
            isProviderReady = true
            if state != .draining {
                await transition(to: .streaming)
                scheduleStabilityReset()
            }
            if isCurrentConnectionReconnect {
                prepareReconnectReplay()
            } else {
                prepareInitialPreRollIfNeeded()
            }
            ensureSendLoopRunning()

        case let .partial(sentenceID, rawText, startedAt, rawStablePrefixText):
            let processed = processIncomingPartial(rawText, stablePrefixText: rawStablePrefixText)
            guard let processed, !processed.text.isEmpty else { return }
            activeProvisionals[sentenceID] = processed.text
            let rawEvent = TranscriptEvent.partial(
                providerSentenceID: sentenceID,
                text: processed.text,
                startedAt: startedAt,
                stablePrefixText: processed.stablePrefixText
            )
            if let mapped = timeline.map(rawEvent) {
                await onEvent(.transcript(mapped))
            }

        case let .final(sentenceID, rawText, startedAt, endedAt):
            let hadActiveProvisional = activeProvisionals.removeValue(forKey: sentenceID) != nil
            if endedAt > 0 {
                let committedSample = taskAudioBaseSample + Int64((endedAt * Double(policy.sampleRate)).rounded())
                ringBuffer.markCommitted(upToSample: committedSample)
            }
            let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRaw.isEmpty {
                // Forward empty final so TranscriptStabilizer clears any residual provisional.
                let rawEvent = TranscriptEvent.final(
                    providerSentenceID: sentenceID,
                    text: "",
                    startedAt: startedAt,
                    endedAt: endedAt
                )
                if let mapped = timeline.map(rawEvent) {
                    await onEvent(.transcript(mapped))
                }
                return
            }

            if let processedText = processIncomingText(trimmedRaw, isFinal: true) {
                if processedText.isEmpty {
                    if hadActiveProvisional {
                        let clearEvent = TranscriptEvent.final(
                            providerSentenceID: sentenceID,
                            text: "",
                            startedAt: startedAt,
                            endedAt: endedAt
                        )
                        if let mapped = timeline.map(clearEvent) {
                            await onEvent(.transcript(mapped))
                        }
                    }
                    return
                }
                deduplicator.recordCommitted(processedText)
                let rawEvent = TranscriptEvent.final(
                    providerSentenceID: sentenceID,
                    text: processedText,
                    startedAt: startedAt,
                    endedAt: endedAt
                )
                if let mapped = timeline.map(rawEvent) {
                    await onEvent(.transcript(mapped))
                }
            }

        case let .failed(code, message):
            let error = AliyunServerError(code: code, message: message)
            await handleProviderFailure(error, from: provider)

        case .finished:
            await handleProviderFinished(from: provider)
        }
    }

    private func processIncomingPartial(
        _ text: String,
        stablePrefixText: String?
    ) -> (text: String, stablePrefixText: String?)? {
        guard remainingReplayDedupeBudget > 0 else {
            return (text, Self.clampStablePrefix(stablePrefixText, rawText: text, cleanedText: text, wasTrimmed: false))
        }
        let result = deduplicator.deduplicate(text)
        if result.isFullyDuplicate {
            return nil
        }
        let clampedStable = Self.clampStablePrefix(
            stablePrefixText,
            rawText: text,
            cleanedText: result.cleanedText,
            wasTrimmed: result.wasTrimmed
        )
        return (result.cleanedText, clampedStable)
    }

    static func clampStablePrefix(
        _ stablePrefixText: String?,
        rawText: String,
        cleanedText: String,
        wasTrimmed: Bool
    ) -> String? {
        guard let stablePrefixText else { return nil }
        let trimmedStable = stablePrefixText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStable.isEmpty else { return "" }

        let trimmedCleaned = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCleaned.isEmpty else { return "" }

        if !wasTrimmed {
            if trimmedCleaned.hasPrefix(trimmedStable) {
                return trimmedStable
            }
            let clampedLength = min(trimmedCleaned.count, trimmedStable.count)
            return String(trimmedCleaned.prefix(clampedLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrefixCount = max(0, trimmedRaw.count - trimmedCleaned.count)
        let remainingStableCount = trimmedStable.count - trimmedPrefixCount
        guard remainingStableCount > 0 else { return "" }
        let clampedLength = min(trimmedCleaned.count, remainingStableCount)
        return String(trimmedCleaned.prefix(clampedLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func processIncomingText(_ text: String, isFinal: Bool) -> String? {
        guard remainingReplayDedupeBudget > 0 else {
            return text
        }
        let result = deduplicator.deduplicate(text)
        if isFinal {
            remainingReplayDedupeBudget = max(0, remainingReplayDedupeBudget - 1)
        }
        if result.isFullyDuplicate {
            return isFinal ? "" : nil
        }
        return result.cleanedText
    }

    private func prepareInitialPreRollIfNeeded() {
        defer {
            pendingInitialPreRollData = nil
            pendingInitialPreRollEndedAt = nil
            pendingInitialPreRollStartSample = nil
        }
        guard let preRollData = pendingInitialPreRollData, !preRollData.isEmpty else {
            taskAudioBaseSample = outboundQueue.first?.startSample ?? ringBuffer.latestSeenSample
            return
        }

        discardOverlappingOutboundFrames(through: pendingInitialPreRollEndedAt)
        let preRollDuration = Double(preRollData.count) / (Double(policy.sampleRate) * 2.0)
        let preRollStartedAt = (pendingInitialPreRollEndedAt ?? 0) - preRollDuration

        let preRollStartSample: Int64
        if let mirroredStart = pendingInitialPreRollStartSample {
            preRollStartSample = mirroredStart
        } else if ringBuffer.latestSeenSample == 0 {
            preRollStartSample = ringBuffer.append(pcm16Data: preRollData, endedAt: pendingInitialPreRollEndedAt)
        } else {
            preRollStartSample = max(0, (outboundQueue.first?.startSample ?? ringBuffer.latestSeenSample) - Int64(preRollData.count / 2))
        }
        taskAudioBaseSample = preRollStartSample
        let preRollFrame = QueuedAudioFrame(
            sequence: -1,
            startSample: preRollStartSample,
            endSample: preRollStartSample + Int64(preRollData.count / 2),
            startedAt: preRollStartedAt,
            data: preRollData
        )
        outboundQueue.insert(preRollFrame, at: 0)
    }

    private func prepareReconnectReplay() {
        let backtrackSamples = Int64((policy.replayBacktrackSeconds * Double(policy.sampleRate)).rounded())
        let startSample = ringBuffer.replayStartSample(backtrackSamples: backtrackSamples)
        replayCursorSample = startSample
        taskAudioBaseSample = startSample
        remainingReplayDedupeBudget = policy.replayDedupeSentenceBudget
        outboundQueue.removeAll(keepingCapacity: false)
        isReplaying = startSample < ringBuffer.latestSeenSample
    }

    private func ensureSendLoopRunning() {
        guard sendLoopTask == nil, let provider = currentProvider, isProviderReady else {
            return
        }
        sendLoopTask = Task { [weak self] in
            await self?.runSendLoop(for: provider)
        }
    }

    private func runSendLoop(for provider: AliyunRealtimeSTTProvider) async {
        defer {
            if currentProvider === provider {
                sendLoopTask = nil
            }
        }

        // Phase 1: ~4x paced replay from SampleRingBuffer until lag <= 400ms.
        if isReplaying {
            let chunkSamples = max(1, Int64((policy.replayChunkDurationSeconds * Double(policy.sampleRate)).rounded()))
            let catchUpLagSamples = Int64((policy.replayCatchUpLagSeconds * Double(policy.sampleRate)).rounded())

            while !Task.isCancelled,
                  currentProvider === provider,
                  isProviderReady,
                  isReplaying {
                let lag = ringBuffer.latestSeenSample - replayCursorSample
                if lag <= 0 {
                    isReplaying = false
                    break
                }

                let targetEnd = min(replayCursorSample + chunkSamples, ringBuffer.latestSeenSample)
                let (actualStart, data) = ringBuffer.readPCM16(
                    fromSample: replayCursorSample,
                    toSampleExclusive: targetEnd
                )
                guard !data.isEmpty else {
                    isReplaying = false
                    break
                }

                let sentSampleCount = Int64(data.count / 2)
                replayCursorSample = actualStart + sentSampleCount
                if let startedAt = ringBuffer.audioStartedAt(forSample: actualStart) {
                    beginTimelineIfNeeded(audioStartedAt: startedAt)
                }

                do {
                    try await provider.send(audio: data)
                    latestSentSample = max(latestSentSample, replayCursorSample)
                } catch {
                    await handleProviderFailure(error, from: provider)
                    return
                }

                guard currentProvider === provider, isProviderReady else { return }

                let remainingLag = ringBuffer.latestSeenSample - replayCursorSample
                if remainingLag <= catchUpLagSamples {
                    // Hand off remaining <= 400ms tail atomically into outboundQueue and switch to live.
                    if remainingLag > 0 {
                        let (tailStart, tailData) = ringBuffer.readPCM16(
                            fromSample: replayCursorSample,
                            toSampleExclusive: ringBuffer.latestSeenSample
                        )
                        if !tailData.isEmpty {
                            let tailSamples = Int64(tailData.count / 2)
                            let tailStartedAt = ringBuffer.audioStartedAt(forSample: tailStart) ?? RecognitionDiagnostics.now
                            outboundQueue.insert(
                                QueuedAudioFrame(
                                    sequence: -1,
                                    startSample: tailStart,
                                    endSample: tailStart + tailSamples,
                                    startedAt: tailStartedAt,
                                    data: tailData
                                ),
                                at: 0
                            )
                            replayCursorSample = tailStart + tailSamples
                        }
                    }
                    isReplaying = false
                    break
                }

                if policy.replayChunkInterval > .zero {
                    do {
                        try await Task.sleep(for: policy.replayChunkInterval)
                    } catch {
                        return
                    }
                }
            }
        }

        // Phase 2: Live outbound queue with adaptive coalescing (> 3 frames -> 160–200ms).
        while !Task.isCancelled,
              currentProvider === provider,
              isProviderReady,
              let batch = popNextOutboundBatch() {
            if batch.sequence >= 0 {
                RecognitionDiagnostics.shared.record(
                    .queuedAudioAgeMS,
                    max(0, RecognitionDiagnostics.now - batch.startedAt) * 1000
                )
            }
            beginTimelineIfNeeded(audioStartedAt: batch.startedAt)
            do {
                try await provider.send(audio: batch.data)
                latestSentSample = max(latestSentSample, batch.endSample)
            } catch {
                await handleProviderFailure(error, from: provider)
                return
            }
        }

        guard currentProvider === provider,
              state == .draining,
              outboundQueue.isEmpty,
              !isReplaying else {
            return
        }
        do {
            try await provider.flush()
        } catch {
            await handleProviderFailure(error, from: provider)
        }
    }

    private func popNextOutboundBatch() -> (sequence: Int, startedAt: TimeInterval, data: Data, endSample: Int64)? {
        guard !outboundQueue.isEmpty else { return nil }
        if outboundQueue.count <= policy.coalesceQueueThreshold {
            let frame = outboundQueue.removeFirst()
            return (frame.sequence, frame.startedAt, frame.data, frame.endSample)
        }

        let batchCount = min(outboundQueue.count, max(1, policy.coalesceBatchFrames))
        let first = outboundQueue[0]
        var totalBytes = 0
        for i in 0..<batchCount {
            totalBytes += outboundQueue[i].data.count
        }
        var combined = Data()
        combined.reserveCapacity(totalBytes)
        for i in 0..<batchCount {
            combined.append(outboundQueue[i].data)
        }
        let lastEndSample = outboundQueue[batchCount - 1].endSample
        outboundQueue.removeFirst(batchCount)
        return (first.sequence, first.startedAt, combined, lastEndSample)
    }

    private func handleProviderFinished(from provider: AliyunRealtimeSTTProvider) async {
        guard currentProvider === provider else { return }

        // If the server closed cleanly with task-finished while we are NOT draining
        // and still want to stay connected, treat it as an unexpected server closure and reconnect!
        if state != .draining, shouldMaintainConnection {
            await handleReconnectableDisconnect(from: provider)
            return
        }

        await teardownProvider(provider)
        await onEvent(.finalizeProvisionals(persistIfActive: true))
        await transition(to: .idle)
        await onEvent(.taskFinishedCleanly)
        resumeAllDrainWaiters(finished: true)

        if let pending = pendingRestartAfterDrain {
            pendingRestartAfterDrain = nil
            await activate(
                settings: pending.settings,
                configuration: pending.configuration,
                preRollData: pending.preRollData,
                preRollEndedAt: pending.preRollEndedAt
            )
        }
    }

    private func handleProviderStreamEnded(from provider: AliyunRealtimeSTTProvider) async {
        guard currentProvider === provider else { return }
        if state != .draining, shouldMaintainConnection {
            await handleReconnectableDisconnect(from: provider)
            return
        }
        await teardownProvider(provider)
        await onEvent(.finalizeProvisionals(persistIfActive: true))
        await transition(to: .idle)
        await onEvent(.taskFinishedCleanly)
        resumeAllDrainWaiters(finished: true)
    }

    private func handleProviderFailure(_ error: Error, from provider: AliyunRealtimeSTTProvider) async {
        guard currentProvider === provider else { return }

        if Self.isFatalError(error) || !shouldMaintainConnection || state == .draining {
            let wasDraining = (state == .draining)
            await teardownProvider(provider)
            pendingRestartAfterDrain = nil
            shouldMaintainConnection = false
            await onEvent(.finalizeProvisionals(persistIfActive: true))
            await transition(to: .idle)
            if Self.isFatalError(error) || !wasDraining {
                await onEvent(.fatalError(error.localizedDescription))
            } else {
                await onEvent(.taskFinishedCleanly)
            }
            resumeAllDrainWaiters(finished: true)
            return
        }

        await handleReconnectableDisconnect(from: provider)
    }

    private func handleReconnectableDisconnect(from provider: AliyunRealtimeSTTProvider) async {
        // Record any provisional text that AppState is about to promote to committed
        // so post-replay deduplication trims repeated prefixes cleanly.
        for provisionalText in activeProvisionals.values {
            deduplicator.recordCommitted(provisionalText)
        }
        activeProvisionals.removeAll()

        let disconnectGeneration = await teardownProvider(provider)
        await onEvent(.finalizeProvisionals(persistIfActive: true))

        guard shouldMaintainConnection,
              currentProvider == nil,
              connectionGeneration == disconnectGeneration,
              let settings = activeSettings,
              let configuration = activeConfiguration else {
            if !shouldMaintainConnection && currentProvider == nil {
                await transition(to: .idle)
                resumeAllDrainWaiters(finished: true)
            }
            return
        }

        let delayIndex = min(reconnectAttempt, max(0, policy.backoffDelays.count - 1))
        let delay = policy.backoffDelays.isEmpty ? .milliseconds(300) : policy.backoffDelays[delayIndex]
        reconnectAttempt += 1
        await transition(to: .reconnecting(attempt: reconnectAttempt))

        guard shouldMaintainConnection,
              currentProvider == nil,
              connectionGeneration == disconnectGeneration else {
            return
        }

        cancelReconnectTasks()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            let shouldProceed = await self.waitForBackoff(delay)
            guard shouldProceed, !Task.isCancelled else { return }
            await self.resumeAfterBackoff(
                settings: settings,
                configuration: configuration,
                expectedGeneration: disconnectGeneration
            )
        }
    }

    private func resumeAfterBackoff(
        settings: AliyunRealtimeSettings,
        configuration: SpeechConfiguration,
        expectedGeneration: Int
    ) async {
        guard shouldMaintainConnection,
              connectionGeneration == expectedGeneration,
              case .reconnecting = state else { return }
        await beginConnection(
            settings: settings,
            configuration: configuration,
            preRollData: nil,
            preRollEndedAt: nil,
            isReconnect: true
        )
    }

    private func waitForBackoff(_ delay: Duration) async -> Bool {
        guard delay > .zero else { return !Task.isCancelled }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                resumeBackoff(id: nil, shouldProceed: false)
                backoffWaiterID = waiterID
                backoffContinuation = continuation
                backoffTimerTask?.cancel()
                backoffTimerTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                    await self?.resumeBackoff(id: waiterID, shouldProceed: true)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.resumeBackoff(id: waiterID, shouldProceed: false)
            }
        }
    }

    private func resumeBackoff(id: UUID?, shouldProceed: Bool) {
        if let id, backoffWaiterID != id {
            return
        }
        backoffTimerTask?.cancel()
        backoffTimerTask = nil
        backoffWaiterID = nil
        guard let continuation = backoffContinuation else { return }
        backoffContinuation = nil
        continuation.resume(returning: shouldProceed)
    }

    private func scheduleStabilityReset() {
        stabilityResetTask?.cancel()
        guard policy.stabilityResetDuration > .zero else { return }
        let duration = policy.stabilityResetDuration
        let provider = currentProvider
        stabilityResetTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            await self?.markConnectionStable(provider: provider)
        }
    }

    private func markConnectionStable(provider: AliyunRealtimeSTTProvider?) {
        guard state == .streaming, currentProvider === provider else { return }
        reconnectAttempt = 0
    }

    private func startNetworkMonitoringIfNeeded() {
        guard !isMonitoringNetwork else { return }
        isMonitoringNetwork = true
        networkMonitor.start { [weak self] change in
            Task { [weak self] in
                await self?.handleNetworkPathChange(change)
            }
        }
    }

    private func stopNetworkMonitoring() {
        guard isMonitoringNetwork else { return }
        isMonitoringNetwork = false
        networkMonitor.stop()
        lastNetworkChange = nil
    }

    private func handleNetworkPathChange(_ change: NetworkPathChange) {
        let previous = lastNetworkChange
        lastNetworkChange = change

        guard case let .satisfied(newSignature) = change else { return }
        guard backoffContinuation != nil, case .reconnecting = state else { return }

        let shouldWakeNow: Bool
        switch previous {
        case nil, .unsatisfied:
            shouldWakeNow = true
        case let .satisfied(oldSignature):
            shouldWakeNow = (oldSignature != newSignature)
        }
        if shouldWakeNow {
            resumeBackoff(id: nil, shouldProceed: true)
        }
    }

    @discardableResult
    private func teardownProvider(_ provider: AliyunRealtimeSTTProvider) async -> Int {
        if currentProvider === provider {
            connectionGeneration += 1
            currentProvider = nil
            stabilityResetTask?.cancel()
            stabilityResetTask = nil
            sendLoopTask?.cancel()
            sendLoopTask = nil
            providerEventsTask?.cancel()
            providerEventsTask = nil
            resetTransientConnectionState()
        }
        let generationBeforeStop = connectionGeneration
        await provider.stop()
        return generationBeforeStop
    }

    private func resetTransientConnectionState() {
        isProviderReady = false
        isReplaying = false
        hasBegunCurrentTaskTimeline = false
        outboundQueue.removeAll(keepingCapacity: false)
        pendingInitialPreRollData = nil
        pendingInitialPreRollEndedAt = nil
        pendingInitialPreRollStartSample = nil
        activeProvisionals.removeAll()
    }

    private func cancelReconnectTasks() {
        reconnectTask?.cancel()
        reconnectTask = nil
        resumeBackoff(id: nil, shouldProceed: false)
    }

    private func transition(to newState: SpeechSessionState) async {
        guard state != newState else { return }
        state = newState
        await onEvent(.stateChanged(newState))
    }

    private func beginTimelineIfNeeded(audioStartedAt: TimeInterval) {
        guard !hasBegunCurrentTaskTimeline else { return }
        hasBegunCurrentTaskTimeline = true
        timeline.beginProviderTask(audioStartedAt: audioStartedAt)
    }

    private func enqueueLiveFrame(_ frame: QueuedAudioFrame) {
        outboundQueue.append(frame)
        RecognitionDiagnostics.shared.record(.queuedChunks, Double(outboundQueue.count))
        if outboundQueue.count > policy.maximumQueuedFrames {
            let overflow = outboundQueue.count - policy.maximumQueuedFrames
            RecognitionDiagnostics.shared.record(.droppedChunks, Double(overflow))
            outboundQueue.removeFirst(overflow)
        }
    }

    private func discardOverlappingOutboundFrames(through endTime: TimeInterval?) {
        guard let endTime else { return }
        while let first = outboundQueue.first {
            let firstEnd = first.startedAt + first.duration
            if firstEnd <= endTime {
                outboundQueue.removeFirst()
                continue
            }
            if first.startedAt < endTime {
                let overlapDuration = endTime - first.startedAt
                let overlapSamples = Int64((overlapDuration * Double(policy.sampleRate)).rounded(.down))
                let overlapBytes = Int(overlapSamples) * 2
                let trimmedData = Data(first.data.dropFirst(min(overlapBytes, first.data.count)))
                outboundQueue[0] = QueuedAudioFrame(
                    sequence: first.sequence,
                    startSample: first.startSample + min(overlapSamples, first.endSample - first.startSample),
                    endSample: first.endSample,
                    startedAt: endTime,
                    data: trimmedData
                )
            }
            break
        }
    }

    private func finishDrainWaiter(id: UUID, finished: Bool) {
        guard let continuation = drainWaiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: finished)
    }

    private func resumeAllDrainWaiters(finished: Bool) {
        let waiters = drainWaiters
        drainWaiters.removeAll(keepingCapacity: false)
        for continuation in waiters.values {
            continuation.resume(returning: finished)
        }
    }

    static func isFatalError(_ error: Error) -> Bool {
        if let providerError = error as? AliyunRealtimeProviderError {
            return providerError.isFatalForReconnect
        }
        if let serverError = error as? AliyunServerError {
            return serverError.isFatalForReconnect
        }
        if let urlError = error as? URLError,
           urlError.code == .userAuthenticationRequired || urlError.code == .userCancelledAuthentication {
            return true
        }
        #if DEBUG
        if error is DebugFixtureError {
            return true
        }
        #endif
        return false
    }
}
