@preconcurrency import AVFoundation
import Foundation

final class AudioCaptureController: @unchecked Sendable {
    typealias OutputHandler = @MainActor @Sendable (AudioCaptureUpdate) -> Void

    private let lock = NSLock()
    private var pipeline = AudioPipeline()
    private var generationGate = CaptureGenerationGate()
    private var activeCapture: (any AudioCaptureService)?
    private var pendingDelivery: PendingDelivery?
    private var flushedTailChunk: PCM16Frame?
    private var isDeliveryScheduled = false

    func startMicrophone(manualThresholdDBFS: Float? = nil, onOutput: @escaping OutputHandler) async throws {
        // Resolve opt-in defaults before installing the real-time microphone callback.
        let diagnostics = RecognitionDiagnostics.shared
        let (generation, activePipeline) = prepareStart(manualThresholdDBFS: manualThresholdDBFS)
        #if DEBUG
        if let fileCapture = try DebugFixtureHarness.makeFileAudioCapture() {
            install(fileCapture, for: generation)
            let startUptime = ProcessInfo.processInfo.systemUptime
            do {
                try await fileCapture.start(shouldContinue: { [weak self] in
                    self?.isCurrent(generation) == true
                }) { [weak self] buffer, time in
                    guard let self, self.isCurrent(generation) else { return }
                    let timestamp = time.isSampleTimeValid && time.sampleRate > 0
                        ? startUptime + (Double(time.sampleTime) / time.sampleRate)
                        : ProcessInfo.processInfo.systemUptime
                    self.processAndPublish(buffer, at: timestamp, pipeline: activePipeline, diagnostics: diagnostics, generation: generation, onOutput: onOutput)
                }
            } catch {
                if isCurrent(generation) {
                    stop()
                }
                throw error
            }
            guard isCurrent(generation) else { fileCapture.stop(); return }
            return
        }
        #endif
        let capture = MicrophoneCapture()
        install(capture, for: generation)

        try await capture.start(shouldContinue: { [weak self] in
            self?.isCurrent(generation) == true
        }) { [weak self] buffer, _ in
            guard let self, self.isCurrent(generation) else { return }
            let timestamp = ProcessInfo.processInfo.systemUptime
            self.processAndPublish(buffer, at: timestamp, pipeline: activePipeline, diagnostics: diagnostics, generation: generation, onOutput: onOutput)
        }

        guard isCurrent(generation) else {
            capture.stop()
            return
        }
    }

    func stop() {
        let (capture, activePipeline) = lock.withLock { () -> ((any AudioCaptureService)?, AudioPipeline) in
            generationGate.invalidate()
            pendingDelivery = nil
            flushedTailChunk = nil
            defer {
                activeCapture = nil
            }
            return (activeCapture, pipeline)
        }
        capture?.stop()
        let tail = activePipeline.flush()
        lock.withLock {
            if self.pipeline === activePipeline {
                flushedTailChunk = tail
            }
        }
    }

    func flushPendingChunk() -> PCM16Frame? {
        let (cachedTail, activePipeline) = lock.withLock { () -> (PCM16Frame?, AudioPipeline?) in
            if let tail = flushedTailChunk {
                flushedTailChunk = nil
                return (tail, nil)
            }
            return (nil, pipeline)
        }
        if let cachedTail {
            return cachedTail.data.isEmpty ? nil : cachedTail
        }
        guard let flushed = activePipeline?.flush(), !flushed.data.isEmpty else {
            return nil
        }
        return flushed
    }

    func setManualThreshold(_ threshold: Float?) {
        lock.withLock { pipeline.setManualThreshold(threshold) }
    }

    func prepareStart(manualThresholdDBFS: Float?) -> (generation: Int, pipeline: AudioPipeline) {
        lock.withLock {
            let generation = generationGate.begin()
            pipeline = AudioPipeline(manualThresholdDBFS: manualThresholdDBFS)
            pendingDelivery = nil
            flushedTailChunk = nil
            return (generation, pipeline)
        }
    }

    private func processAndPublish(
        _ buffer: AVAudioPCMBuffer,
        at timestamp: TimeInterval,
        pipeline: AudioPipeline,
        diagnostics: RecognitionDiagnostics,
        generation: Int,
        onOutput: @escaping OutputHandler
    ) {
        let conversionStarted = RecognitionDiagnostics.now
        let includePreRollWhenActive = hasPendingActivation(for: generation)
        guard let output = try? pipeline.process(
            buffer: buffer,
            startedAt: timestamp,
            includePreRollWhenActive: includePreRollWhenActive
        ) else {
            diagnostics.record(.captureConversionFailures, 1)
            return
        }
        diagnostics.record(.captureConversionMS, (RecognitionDiagnostics.now - conversionStarted) * 1000)
        publish(AudioCaptureUpdate(output), generation: generation, to: onOutput)
    }

    private func install(_ capture: any AudioCaptureService, for generation: Int) {
        lock.withLock {
            guard generationGate.accepts(generation) else { return }
            activeCapture = capture
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { generationGate.accepts(generation) }
    }

    private func hasPendingActivation(for generation: Int) -> Bool {
        lock.withLock {
            guard generationGate.accepts(generation),
                  let pendingDelivery,
                  pendingDelivery.generation == generation else {
                return false
            }
            return pendingDelivery.update.activityEvent == .started
        }
    }

    func publish(
        _ update: AudioCaptureUpdate,
        generation: Int,
        to handler: @escaping OutputHandler
    ) {
        let (shouldSchedule, coalesced) = lock.withLock { () -> (Bool, Bool) in
            guard generationGate.accepts(generation) else { return (false, false) }
            let mergedUpdate: AudioCaptureUpdate
            let coalesced: Bool
            let scheduledAt: TimeInterval
            if let existing = pendingDelivery, existing.generation == generation {
                mergedUpdate = existing.update.merging(update)
                coalesced = true
                scheduledAt = existing.publishedAt
            } else {
                mergedUpdate = update
                coalesced = false
                scheduledAt = RecognitionDiagnostics.now
            }
            pendingDelivery = PendingDelivery(generation: generation, update: mergedUpdate, handler: handler, publishedAt: scheduledAt)
            guard !isDeliveryScheduled else { return (false, coalesced) }
            isDeliveryScheduled = true
            return (true, coalesced)
        }

        if coalesced { RecognitionDiagnostics.shared.record(.captureOverwrittenBatches, 1) }

        guard shouldSchedule else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let delivery = self.lock.withLock { () -> PendingDelivery? in
                defer { self.isDeliveryScheduled = false }
                guard let pendingDelivery,
                      self.generationGate.accepts(pendingDelivery.generation) else {
                    self.pendingDelivery = nil
                    return nil
                }
                self.pendingDelivery = nil
                return pendingDelivery
            }
            if let delivery {
                RecognitionDiagnostics.shared.record(.captureDeliveryMS, (RecognitionDiagnostics.now - delivery.publishedAt) * 1000)
                delivery.handler(delivery.update)
            }
        }
    }
}

private struct PendingDelivery: @unchecked Sendable {
    let generation: Int
    let update: AudioCaptureUpdate
    let handler: AudioCaptureController.OutputHandler
    let publishedAt: TimeInterval
}

struct AudioCaptureUpdate: Sendable {
    let levelDBFS: Float
    let isInputActive: Bool
    let activityEvent: LocalActivityEvent
    let preRollData: Data?
    let chunks: [PCM16Frame]
    let endedAt: TimeInterval

    init(
        levelDBFS: Float,
        isInputActive: Bool,
        activityEvent: LocalActivityEvent,
        preRollData: Data?,
        chunks: [PCM16Frame],
        endedAt: TimeInterval
    ) {
        self.levelDBFS = levelDBFS
        self.isInputActive = isInputActive
        self.activityEvent = activityEvent
        self.preRollData = preRollData
        self.chunks = chunks
        self.endedAt = endedAt
    }

    init(_ output: AudioPipelineOutput) {
        levelDBFS = output.levelDBFS
        isInputActive = output.isInputActive
        activityEvent = output.activityEvent
        preRollData = output.preRollData
        chunks = output.chunks
        endedAt = output.endedAt
    }

    func merging(_ incoming: AudioCaptureUpdate) -> AudioCaptureUpdate {
        let mergedEvent = incoming.activityEvent == .none ? activityEvent : incoming.activityEvent
        let mergedPreRollData: Data?
        if let incomingPreRoll = incoming.preRollData {
            mergedPreRollData = incomingPreRoll
        } else if incoming.isInputActive, mergedEvent == .started {
            mergedPreRollData = preRollData
        } else {
            mergedPreRollData = nil
        }

        return AudioCaptureUpdate(
            levelDBFS: incoming.levelDBFS,
            isInputActive: incoming.isInputActive,
            activityEvent: mergedEvent,
            preRollData: mergedPreRollData,
            chunks: chunks + incoming.chunks,
            endedAt: incoming.endedAt
        )
    }
}
