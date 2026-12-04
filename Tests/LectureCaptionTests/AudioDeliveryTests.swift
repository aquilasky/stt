import AVFoundation
import Foundation
import Testing
@testable import LectureCaption

@Test @MainActor func audioCaptureControllerCoalescesTenBatchesWithoutDroppingChunks() async throws {
    let controller = AudioCaptureController()
    let (generation, _) = controller.prepareStart(manualThresholdDBFS: nil)

    var delivered: [AudioCaptureUpdate] = []
    let handler: AudioCaptureController.OutputHandler = { update in
        delivered.append(update)
    }

    // Build 10 batches including empty-chunk taps (< 40ms) and multi-chunk taps.
    let chunkCountsPerBatch = [1, 0, 2, 0, 1, 1, 0, 2, 0, 1]
    var expectedChunks: [PCM16Frame] = []
    var nextSequence = 0

    for (batchIndex, chunkCount) in chunkCountsPerBatch.enumerated() {
        var batchChunks: [PCM16Frame] = []
        for _ in 0..<chunkCount {
            let sampleValue = Int16(100 + nextSequence)
            let frame = PCM16Frame(
                sequence: nextSequence,
                data: makePCM16Data(sampleCount: 640, value: sampleValue),
                sampleRate: 16_000,
                startedAt: Double(nextSequence) * 0.04
            )
            batchChunks.append(frame)
            expectedChunks.append(frame)
            nextSequence += 1
        }
        let update = AudioCaptureUpdate(
            levelDBFS: Float(-30 + batchIndex),
            isInputActive: true,
            activityEvent: batchIndex == 0 ? .started : .none,
            preRollData: batchIndex == 0 ? Data([1, 2, 3, 4]) : nil,
            chunks: batchChunks,
            endedAt: Double(batchIndex + 1) * 0.02
        )
        // Running synchronously on @MainActor prevents the scheduled delivery Task
        // from executing until we suspend below, deterministically exercising coalescing.
        controller.publish(update, generation: generation, to: handler)
    }

    try await waitUntilDelivered { !delivered.isEmpty }

    #expect(delivered.count == 1)
    let coalesced = try #require(delivered.first)
    #expect(coalesced.chunks.count == expectedChunks.count)
    #expect(coalesced.chunks.map(\.sequence) == Array(0..<expectedChunks.count))
    #expect(coalesced.chunks == expectedChunks)
    #expect(coalesced.chunks.reduce(0) { $0 + $1.data.count } == expectedChunks.count * 1_280)
    #expect(coalesced.levelDBFS == Float(-30 + 9))
    #expect(coalesced.isInputActive == true)
    #expect(coalesced.activityEvent == .started)
    #expect(coalesced.preRollData == Data([1, 2, 3, 4]))
    #expect(coalesced.endedAt == 0.2)
}

@Test func audioCaptureUpdateMergingPreservesTransitionsAndFreshestPreRoll() {
    let chunk0 = PCM16Frame(sequence: 0, data: makePCM16Data(sampleCount: 640, value: 10), sampleRate: 16_000, startedAt: 0)
    let chunk1 = PCM16Frame(sequence: 1, data: makePCM16Data(sampleCount: 640, value: 20), sampleRate: 16_000, startedAt: 0.04)
    let chunk2 = PCM16Frame(sequence: 2, data: makePCM16Data(sampleCount: 640, value: 30), sampleRate: 16_000, startedAt: 0.08)

    let started = AudioCaptureUpdate(
        levelDBFS: -25,
        isInputActive: true,
        activityEvent: .started,
        preRollData: Data([1, 2]),
        chunks: [chunk0],
        endedAt: 0.04
    )
    let activeWithFreshPreRoll = AudioCaptureUpdate(
        levelDBFS: -20,
        isInputActive: true,
        activityEvent: .none,
        preRollData: Data([1, 2, 3, 4]),
        chunks: [chunk1],
        endedAt: 0.08
    )
    let mergedActive = started.merging(activeWithFreshPreRoll)
    #expect(mergedActive.activityEvent == .started)
    #expect(mergedActive.preRollData == Data([1, 2, 3, 4]))
    #expect(mergedActive.chunks == [chunk0, chunk1])
    #expect(mergedActive.levelDBFS == -20)
    #expect(mergedActive.endedAt == 0.08)

    let stopped = AudioCaptureUpdate(
        levelDBFS: -70,
        isInputActive: false,
        activityEvent: .stopped,
        preRollData: Data([5, 6]),
        chunks: [chunk2],
        endedAt: 0.12
    )
    let mergedStopped = mergedActive.merging(stopped)
    #expect(mergedStopped.activityEvent == .stopped)
    #expect(!mergedStopped.isInputActive)
    #expect(mergedStopped.preRollData == Data([5, 6]))
    #expect(mergedStopped.chunks == [chunk0, chunk1, chunk2])

    let quietFollowUp = AudioCaptureUpdate(
        levelDBFS: -75,
        isInputActive: false,
        activityEvent: .none,
        preRollData: Data([7, 8]),
        chunks: [],
        endedAt: 0.14
    )
    let mergedQuiet = mergedStopped.merging(quietFollowUp)
    #expect(mergedQuiet.activityEvent == .stopped)
    #expect(mergedQuiet.chunks == [chunk0, chunk1, chunk2])
    #expect(mergedQuiet.endedAt == 0.14)
}

@Test @MainActor func audioCaptureControllerIgnoresStaleGenerationAndDropsPendingOnStop() async throws {
    let controller = AudioCaptureController()
    let (generation, _) = controller.prepareStart(manualThresholdDBFS: nil)

    var delivered: [AudioCaptureUpdate] = []
    let handler: AudioCaptureController.OutputHandler = { update in
        delivered.append(update)
    }

    let chunk = PCM16Frame(sequence: 0, data: makePCM16Data(sampleCount: 640, value: 42), sampleRate: 16_000, startedAt: 0)
    let update = AudioCaptureUpdate(
        levelDBFS: -20,
        isInputActive: true,
        activityEvent: .none,
        preRollData: nil,
        chunks: [chunk],
        endedAt: 0.04
    )
    controller.publish(update, generation: generation, to: handler)
    controller.stop()
    controller.publish(update, generation: generation, to: handler)

    await Task.yield()
    try await Task.sleep(for: .milliseconds(20))
    #expect(delivered.isEmpty)
}

@Test func audioCaptureControllerFlushesTailChunkBeforeAndAfterStop() throws {
    let controller = AudioCaptureController()
    let (_, pipeline) = controller.prepareStart(manualThresholdDBFS: -60)

    // 960 samples @ 16kHz = 60ms => 1 full 40ms chunk (1280 bytes) + 20ms tail (640 bytes).
    let output = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 960, value: 8_000), startedAt: 10))
    #expect(output.chunks.count == 1)
    #expect(output.chunks[0].sequence == 0)
    #expect(output.chunks[0].data.count == 1_280)

    let tailBeforeStop = try #require(controller.flushPendingChunk())
    #expect(tailBeforeStop.sequence == 1)
    #expect(tailBeforeStop.data.count == 640)
    #expect(tailBeforeStop.startedAt == 10.04)
    #expect(controller.flushPendingChunk() == nil)

    // Feed another 20ms remainder and stop() before flushing (mirrors AppState.stopSession()).
    let secondOutput = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 6_000), startedAt: 10.06))
    #expect(secondOutput.chunks.isEmpty)

    controller.stop()
    let tailAfterStop = try #require(controller.flushPendingChunk())
    #expect(tailAfterStop.sequence == 2)
    #expect(tailAfterStop.data.count == 640)
    #expect(controller.flushPendingChunk() == nil)

    // Starting a new capture clears any unconsumed tail from a prior stop().
    let (_, thirdPipeline) = controller.prepareStart(manualThresholdDBFS: -60)
    _ = try thirdPipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 6_000), startedAt: 20)
    controller.stop()
    _ = controller.prepareStart(manualThresholdDBFS: -60)
    #expect(controller.flushPendingChunk() == nil)
}

@Test func flushedTailChunkDeliversBeforeProviderFinishTask() async throws {
    let controller = AudioCaptureController()
    let (_, pipeline) = controller.prepareStart(manualThresholdDBFS: -60)
    let output = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 960, value: 12_000), startedAt: 1))
    let tail = try #require(controller.flushPendingChunk())

    let transport = RecordingAliyunTransport()
    let provider = AliyunRealtimeSTTProvider(
        settings: AliyunRealtimeSettings(workspaceID: "workspace"),
        apiKeyLoader: { "test-key" },
        transport: transport
    )
    let configuration = SpeechConfiguration(
        provider: .aliyunRealtime,
        sourceLanguage: .english,
        sampleRate: 16_000,
        glossary: []
    )

    let stream = provider.events()
    await transport.enqueue("{\"header\":{\"event\":\"task-started\"},\"payload\":{}}")
    try await provider.start(configuration: configuration)
    for try await event in stream {
        if case .ready = event { break }
    }
    for chunk in output.chunks {
        try await provider.send(audio: chunk.data)
    }
    try await provider.send(audio: tail.data)
    try await provider.flush()

    let events = await transport.events
    #expect(events.count == 4)
    #expect(events[0] == .textAction("run-task"))
    #expect(events[1] == .binary(output.chunks[0].data))
    #expect(events[2] == .binary(tail.data))
    #expect(events[3] == .textAction("finish-task"))
    await provider.stop()
}

@Test func preRollRingBufferHandlesPartialExactWrapOversizeSliceAndReset() {
    var buffer = PreRollAudioBuffer(maximumDuration: 0.01, sampleRate: 16_000) // 160 samples = 320 bytes
    #expect(buffer.data.isEmpty)
    #expect(buffer.duration == 0)

    // Partial fill: 100 bytes
    let f1 = PCM16Frame(sequence: 0, data: Data(0..<100), sampleRate: 16_000, startedAt: 0)
    buffer.append(f1)
    #expect(buffer.data == Data(0..<100))

    // Exact capacity fill: +220 bytes = 320 bytes
    let f2 = PCM16Frame(sequence: 1, data: Data(100...255) + Data(0..<64), sampleRate: 16_000, startedAt: 0.003)
    buffer.append(f2)
    #expect(buffer.data.count == 320)
    #expect(buffer.data == f1.data + f2.data)
    #expect(buffer.duration == 0.01)

    // Wrap around with a sliced Data having non-zero startIndex
    let rawSliceSource = Data(repeating: 0xAA, count: 10) + Data(repeating: 0x55, count: 120)
    let sliced = rawSliceSource[10..<130]
    #expect(sliced.startIndex == 10)
    let f3 = PCM16Frame(sequence: 2, data: sliced, sampleRate: 16_000, startedAt: 0.01)
    buffer.append(f3)
    let expectedWrapped = Data((f1.data + f2.data + sliced).suffix(320))
    #expect(buffer.data == expectedWrapped)

    // Single frame larger than ring capacity (500 bytes > 320 bytes)
    let oversizedBytes = Data((0..<500).map { UInt8($0 % 251) })
    let f4 = PCM16Frame(sequence: 3, data: oversizedBytes, sampleRate: 16_000, startedAt: 0.02)
    buffer.append(f4)
    #expect(buffer.data == Data(oversizedBytes.suffix(320)))

    // Subsequent small append wraps cleanly after oversize write
    let f5 = PCM16Frame(sequence: 4, data: Data([9, 8, 7, 6]), sampleRate: 16_000, startedAt: 0.04)
    buffer.append(f5)
    #expect(buffer.data == Data((oversizedBytes.suffix(320) + f5.data).suffix(320)))

    // Reset clears logical content and reuses ring cleanly
    buffer.removeAll()
    #expect(buffer.data.isEmpty)
    #expect(buffer.duration == 0)
    buffer.append(f5)
    #expect(buffer.data == f5.data)
}

@Test func audioPipelineOnlyMaterializesPreRollWhenNeeded() throws {
    let pipeline = AudioPipeline(
        activityConfiguration: LocalActivityConfiguration(
            activationHold: 0.04,
            releaseHold: 0.04,
            preRoll: 0.8
        )
    )

    // Inactive frame still provides pre-roll
    let inactive1 = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 0), startedAt: 0))
    #expect(!inactive1.isInputActive)
    #expect(inactive1.preRollData?.count == 640)

    // First loud frame before activationHold completes (still inactive)
    let warming = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 16_000), startedAt: 0.02))
    #expect(!warming.isInputActive)
    #expect(warming.activityEvent == .none)
    #expect(warming.preRollData?.count == 1_280)

    // Activation transition (.started) materializes full pre-roll
    let started = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 16_000), startedAt: 0.04))
    #expect(started.isInputActive)
    #expect(started.activityEvent == .started)
    #expect(started.preRollData?.count == 1_920)

    // Steady-state active frame omits preRollData copy
    let steadyActive = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 16_000), startedAt: 0.06))
    #expect(steadyActive.isInputActive)
    #expect(steadyActive.activityEvent == .none)
    #expect(steadyActive.preRollData == nil)

    // Explicit includePreRollWhenActive (pending activation coalescing) refreshes pre-roll
    let coalescedActive = try #require(try pipeline.process(
        buffer: makePCMBuffer(sampleCount: 320, value: 16_000),
        startedAt: 0.08,
        includePreRollWhenActive: true
    ))
    #expect(coalescedActive.isInputActive)
    #expect(coalescedActive.preRollData?.count == 3_200)

    // Transition back to inactive resumes materializing pre-roll
    _ = try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 0), startedAt: 0.10)
    let stopped = try #require(try pipeline.process(buffer: makePCMBuffer(sampleCount: 320, value: 0), startedAt: 0.12))
    #expect(!stopped.isInputActive)
    #expect(stopped.activityEvent == .stopped)
    #expect(stopped.preRollData != nil)
}

@Test func localActivityDetectorVDSPMatchesReferenceAcrossChangingFrameSizes() {
    var detector = LocalActivityDetector()

    let empty = detector.process(PCM16Frame(sequence: 0, data: Data(), sampleRate: 16_000, startedAt: 0))
    #expect(empty.levelDBFS == -96)

    let silence = detector.process(PCM16Frame(sequence: 1, data: makePCM16Data(sampleCount: 320, value: 0), sampleRate: 16_000, startedAt: 0.02))
    #expect(silence.levelDBFS == -96)

    // Grow scratch buffer to 1024 samples with loud signal
    let loudValue: Int16 = 16_000
    let loudMeasurement = detector.process(PCM16Frame(sequence: 2, data: makePCM16Data(sampleCount: 1_024, value: loudValue), sampleRate: 16_000, startedAt: 0.04))
    let expectedLoudDB = 20 * log10(Float(loudValue) / Float(Int16.max))
    #expect(abs(loudMeasurement.levelDBFS - expectedLoudDB) < 0.001)

    // Follow with a smaller 160-sample quiet frame to verify stale scratch tail is never included
    let quietValue: Int16 = 200
    let quietMeasurement = detector.process(PCM16Frame(sequence: 3, data: makePCM16Data(sampleCount: 160, value: quietValue), sampleRate: 16_000, startedAt: 0.104))
    let expectedQuietDB = 20 * log10(Float(quietValue) / Float(Int16.max))
    #expect(abs(quietMeasurement.levelDBFS - expectedQuietDB) < 0.001)

    // Negative full-scale samples
    let negativeMeasurement = detector.process(PCM16Frame(sequence: 4, data: makePCM16Data(sampleCount: 320, value: -8_000), sampleRate: 16_000, startedAt: 0.114))
    let expectedNegativeDB = 20 * log10(Float(8_000) / Float(Int16.max))
    #expect(abs(negativeMeasurement.levelDBFS - expectedNegativeDB) < 0.001)
}

private func makePCM16Data(sampleCount: Int, value: Int16) -> Data {
    let samples = Array(repeating: value.littleEndian, count: sampleCount)
    return samples.withUnsafeBytes { Data($0) }
}

private func makePCMBuffer(sampleCount: Int, value: Int16) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount))!
    buffer.frameLength = AVAudioFrameCount(sampleCount)
    for index in 0..<sampleCount {
        buffer.int16ChannelData![0][index] = value
    }
    return buffer
}

private func waitUntilDelivered(
    timeout: Duration = .seconds(1),
    predicate: @escaping @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else {
            throw DeliveryTimeoutError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private struct DeliveryTimeoutError: Error {}

private actor RecordingAliyunTransport: AliyunWebSocketTransport {
    enum Event: Equatable {
        case textAction(String)
        case binary(Data)
    }

    private(set) var events: [Event] = []
    private var incomingMessages: [String] = []

    func enqueue(_ message: String) {
        incomingMessages.append(message)
    }

    func connect(request: URLRequest) async throws {}

    func send(text: String) async throws {
        if let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           let header = root["header"] as? [String: Any],
           let action = header["action"] as? String {
            events.append(.textAction(action))
        }
    }

    func send(data: Data) async throws {
        events.append(.binary(data))
    }

    func receive() async throws -> String {
        while incomingMessages.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        return incomingMessages.removeFirst()
    }

    func close() async {}
}
