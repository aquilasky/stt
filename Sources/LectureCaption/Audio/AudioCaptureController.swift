@preconcurrency import AVFoundation
import Foundation

final class AudioCaptureController: @unchecked Sendable {
    typealias OutputHandler = @MainActor @Sendable (AudioCaptureUpdate) -> Void

    private let lock = NSLock()
    private var pipeline = AudioPipeline()
    private var generationGate = CaptureGenerationGate()
    private var activeCapture: (any AudioCaptureService)?
    private var pendingDelivery: PendingDelivery?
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
        let capture = lock.withLock { () -> (any AudioCaptureService)? in
            generationGate.invalidate()
            pendingDelivery = nil
            defer {
                activeCapture = nil
            }
            return activeCapture
        }
        capture?.stop()
        lock.withLock {
            _ = pipeline.flush()
        }
    }

    func setManualThreshold(_ threshold: Float?) {
        lock.withLock { pipeline.setManualThreshold(threshold) }
    }

    private func prepareStart(manualThresholdDBFS: Float?) -> (generation: Int, pipeline: AudioPipeline) {
        lock.withLock {
            let generation = generationGate.begin()
            pipeline = AudioPipeline(manualThresholdDBFS: manualThresholdDBFS)
            pendingDelivery = nil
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
        guard let output = try? pipeline.process(buffer: buffer, startedAt: timestamp) else {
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

    private func publish(
        _ update: AudioCaptureUpdate,
        generation: Int,
        to handler: @escaping OutputHandler
    ) {
        let (shouldSchedule, overwritten) = lock.withLock { () -> (Bool, Bool) in
            guard generationGate.accepts(generation) else { return (false, false) }
            let overwritten = pendingDelivery != nil
            let scheduledAt = pendingDelivery?.publishedAt ?? RecognitionDiagnostics.now
            pendingDelivery = PendingDelivery(generation: generation, update: update, handler: handler, publishedAt: scheduledAt)
            guard !isDeliveryScheduled else { return (false, overwritten) }
            isDeliveryScheduled = true
            return (true, overwritten)
        }

        if overwritten { RecognitionDiagnostics.shared.record(.captureOverwrittenBatches, 1) }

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

    init(_ output: AudioPipelineOutput) {
        levelDBFS = output.levelDBFS
        isInputActive = output.isInputActive
        activityEvent = output.activityEvent
        preRollData = output.preRollData
        chunks = output.chunks
        endedAt = output.endedAt
    }
}
