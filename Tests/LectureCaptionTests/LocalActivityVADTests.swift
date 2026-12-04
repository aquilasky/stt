@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import LectureCaption

@Test func sustainedQuietAndModerateModulatedSpeechStaysActiveForSixtySeconds() {
    for targetDBFS in [Float(-40), Float(-30)] {
        var detector = LocalActivityDetector()
        let sampleRate = 16_000.0
        let frameSamples = 320 // 20ms
        let frameDuration = Double(frameSamples) / sampleRate
        let frames = generateModulatedSpeechFrames(
            targetRMSDBFS: targetDBFS,
            durationSeconds: 60,
            sampleRate: sampleRate,
            frameSamples: frameSamples
        )

        var activatedAt: TimeInterval?
        var falseStops = 0
        var activeCountAfterStart = 0

        for (index, data) in frames.enumerated() {
            let measurement = detector.process(
                PCM16Frame(
                    sequence: index,
                    data: data,
                    sampleRate: sampleRate,
                    startedAt: Double(index) * frameDuration
                )
            )
            if measurement.event == .started, activatedAt == nil {
                activatedAt = Double(index + 1) * frameDuration
            }
            if activatedAt != nil {
                if measurement.event == .stopped {
                    falseStops += 1
                }
                if measurement.isActive {
                    activeCountAfterStart += 1
                }
            }
        }

        let startTime = activatedAt ?? -1
        #expect(startTime > 0 && startTime <= 0.5)
        #expect(falseStops == 0)
        #expect(detector.isActive)
        #expect(activeCountAfterStart >= frames.count - 25)
        #expect(detector.noiseFloorDBFS < targetDBFS - 10)
    }
}

@Test func broadbandSteadyNoiseStepUpAdaptsViaMinimumStatisticsAndReleases() {
    var detector = LocalActivityDetector(initialNoiseFloorDBFS: -60)
    let sampleRate = 16_000.0
    let frameSamples = 320
    let frameDuration = Double(frameSamples) / sampleRate

    // Deterministic PRNG for steady -42 dBFS broadband fan/ambient noise.
    var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15
    let noisePeak = Double(Int16.max) * pow(10.0, -42.0 / 20.0) * sqrt(3.0)

    var startedAt: TimeInterval?
    var stoppedAt: TimeInterval?

    for index in 0..<250 { // 5.0 seconds
        var samples = [Int16](repeating: 0, count: frameSamples)
        for sampleIndex in 0..<frameSamples {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let unit = Double((rngState >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF) // [0, 1]
            let centered = (unit * 2.0) - 1.0
            samples[sampleIndex] = Int16(max(-32768, min(32767, Int((centered * noisePeak).rounded()))))
        }
        let data = samples.withUnsafeBytes { Data($0) }
        let measurement = detector.process(
            PCM16Frame(
                sequence: index,
                data: data,
                sampleRate: sampleRate,
                startedAt: Double(index) * frameDuration
            )
        )
        let elapsed = Double(index + 1) * frameDuration
        if measurement.event == .started, startedAt == nil {
            startedAt = elapsed
        }
        if measurement.event == .stopped, stoppedAt == nil {
            stoppedAt = elapsed
        }
    }

    #expect(startedAt != nil)
    let releaseTime = stoppedAt ?? -1
    #expect(releaseTime >= 1.5 && releaseTime <= 3.2)
    #expect(!detector.isActive)
    #expect(detector.noiseFloorDBFS > -50)

    // Returning to true silence lowers noiseFloorDBFS back toward the quiet room floor.
    let quietData = Data(count: frameSamples * MemoryLayout<Int16>.size)
    for index in 250..<400 {
        _ = detector.process(
            PCM16Frame(
                sequence: index,
                data: quietData,
                sampleRate: sampleRate,
                startedAt: Double(index) * frameDuration
            )
        )
    }
    #expect(!detector.isActive)
    #expect(detector.noiseFloorDBFS < -60)
}

@Test func lowFrequencyRumbleIsRejectedWhileUnvoicedFricativeActivates() {
    let sampleRate = 16_000.0
    let frameSamples = 320
    let frameDuration = Double(frameSamples) / sampleRate

    // 80 Hz low-frequency AC/fan rumble at -38 dBFS must not trigger automatic speech detection.
    var rumbleDetector = LocalActivityDetector(initialNoiseFloorDBFS: -60)
    let rumbleAmp = Double(Int16.max) * pow(10.0, -38.0 / 20.0) * sqrt(2.0)
    var rumbleActivated = false
    for index in 0..<150 {
        let data = sineFrameData(
            frequencyHz: 80,
            amplitude: rumbleAmp,
            sampleRate: sampleRate,
            frameSamples: frameSamples,
            startSample: index * frameSamples
        )
        let measurement = rumbleDetector.process(
            PCM16Frame(sequence: index, data: data, sampleRate: sampleRate, startedAt: Double(index) * frameDuration)
        )
        if measurement.isActive { rumbleActivated = true }
    }
    #expect(!rumbleActivated)
    #expect(rumbleDetector.noiseFloorDBFS > -45)

    // 4500 Hz quiet unvoiced consonant-like tone (-44 dBFS, high ZCR >= 0.08) activates cleanly.
    var fricativeDetector = LocalActivityDetector(initialNoiseFloorDBFS: -60)
    let fricativeAmp = Double(Int16.max) * pow(10.0, -44.0 / 20.0) * sqrt(2.0)
    var fricativeActivated = false
    for index in 0..<25 {
        let data = sineFrameData(
            frequencyHz: 4_500,
            amplitude: fricativeAmp,
            sampleRate: sampleRate,
            frameSamples: frameSamples,
            startSample: index * frameSamples
        )
        let measurement = fricativeDetector.process(
            PCM16Frame(sequence: index, data: data, sampleRate: sampleRate, startedAt: Double(index) * frameDuration)
        )
        if measurement.isActive { fricativeActivated = true }
    }
    #expect(fricativeActivated)
}

@Test func manualThresholdBypassesSpeechBandAndMinimumStatisticsInAutomaticMode() {
    let sampleRate = 16_000.0
    let frameSamples = 320
    let frameDuration = Double(frameSamples) / sampleRate
    let config = LocalActivityConfiguration(activationHold: 0.04, releaseHold: 0.04)

    var detector = LocalActivityDetector(
        configuration: config,
        initialNoiseFloorDBFS: -60,
        manualThresholdDBFS: -48
    )

    // Steady 80 Hz tone at -42 dBFS (rejected in auto mode, but above -48 dBFS manual threshold)
    // must activate and remain active past the 1.4s minimum-statistics window.
    let activeAmp = Double(Int16.max) * pow(10.0, -42.0 / 20.0) * sqrt(2.0)
    for index in 0..<150 { // 3.0s
        let data = sineFrameData(
            frequencyHz: 80,
            amplitude: activeAmp,
            sampleRate: sampleRate,
            frameSamples: frameSamples,
            startSample: index * frameSamples
        )
        let measurement = detector.process(
            PCM16Frame(sequence: index, data: data, sampleRate: sampleRate, startedAt: Double(index) * frameDuration)
        )
        if index >= 1 {
            #expect(measurement.isActive)
        }
    }

    // Dropping to -50 dBFS stays active (above -48 - 3 = -51 dBFS release threshold).
    let holdAmp = Double(Int16.max) * pow(10.0, -50.0 / 20.0) * sqrt(2.0)
    for index in 150..<170 {
        let data = sineFrameData(
            frequencyHz: 80,
            amplitude: holdAmp,
            sampleRate: sampleRate,
            frameSamples: frameSamples,
            startSample: index * frameSamples
        )
        let measurement = detector.process(
            PCM16Frame(sequence: index, data: data, sampleRate: sampleRate, startedAt: Double(index) * frameDuration)
        )
        #expect(measurement.isActive)
    }

    // Dropping to -54 dBFS (< -51 dBFS) releases after releaseHold.
    let releaseAmp = Double(Int16.max) * pow(10.0, -54.0 / 20.0) * sqrt(2.0)
    var released = false
    for index in 170..<175 {
        let data = sineFrameData(
            frequencyHz: 80,
            amplitude: releaseAmp,
            sampleRate: sampleRate,
            frameSamples: frameSamples,
            startSample: index * frameSamples
        )
        let measurement = detector.process(
            PCM16Frame(sequence: index, data: data, sampleRate: sampleRate, startedAt: Double(index) * frameDuration)
        )
        if measurement.event == .stopped { released = true }
    }
    #expect(released)
    #expect(!detector.isActive)
}

@Test func realQuietHumanSpeechFixtureActivatesWithoutFloorLockWhenAvailable() throws {
    let fixtureURL: URL
    if let envPath = ProcessInfo.processInfo.environment["LECTURE_CAPTION_QUIET_SPEECH_FIXTURE"], !envPath.isEmpty {
        fixtureURL = URL(fileURLWithPath: envPath)
    } else {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        fixtureURL = repoRoot.appendingPathComponent(".build/test-audio/en_speech_quiet_40dbfs.wav")
    }
    guard FileManager.default.fileExists(atPath: fixtureURL.path) else {
        // Fixture is local-only (Git-ignored); synthetic 60s and E2E tests cover CI unconditionally.
        return
    }

    let file = try AVAudioFile(forReading: fixtureURL)
    let format = file.processingFormat
    let frameSamples = 320
    let frameDuration = Double(frameSamples) / format.sampleRate
    let converter = PCM16AudioConverter(sampleRate: 16_000)
    var detector = LocalActivityDetector()

    var totalFrames = 0
    var activeFrames = 0
    var maxNoiseFloor: Float = -96
    var sequence = 0

    while file.framePosition < file.length {
        let remaining = file.length - file.framePosition
        let framesToRead = AVAudioFrameCount(min(Int64(frameSamples), remaining))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesToRead) else { break }
        try file.read(into: buffer, frameCount: framesToRead)
        if buffer.frameLength == 0 { break }
        let frame = try converter.convert(buffer, sequence: sequence, startedAt: Double(sequence) * frameDuration)
        sequence += 1
        guard !frame.data.isEmpty else { continue }
        let measurement = detector.process(frame)
        totalFrames += 1
        if measurement.isActive { activeFrames += 1 }
        maxNoiseFloor = max(maxNoiseFloor, measurement.noiseFloorDBFS)
    }

    #expect(totalFrames > 1_000)
    let activeRatio = Double(activeFrames) / Double(totalFrames)
    #expect(activeRatio > 0.75)
    #expect(maxNoiseFloor < -50)
}

@Test @MainActor func quietFortyDBFSSpeechCompletesEndToEndRecognitionWithoutFalseAutoPause() async throws {
    let sandbox = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("lecturecaption-vad53-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }

    let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
    let defaultsSuite = "com.lecturecaption.vad53.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

    // Write a 4.0s modulated -40 dBFS speech-band WAV in sandbox so test is self-contained on CI too.
    let audioURL = sandbox.appendingPathComponent("quiet-speech-40dbfs.wav")
    try writeModulatedQuietSpeechWAV(to: audioURL, targetRMSDBFS: -40, durationSeconds: 4.0)

    let script = DebugFixtureScript(
        workspaceID: "vad53-ws",
        asr: .init(
            events: [
                .init(
                    afterAudioBytes: 6_400,
                    sentenceID: 1,
                    text: "Quiet lecture audio",
                    beginTimeMS: 0,
                    sentenceEnd: false
                ),
                .init(
                    afterAudioBytes: 32_000,
                    sentenceID: 1,
                    text: "Quiet lecture audio stays continuously recognized.",
                    beginTimeMS: 0,
                    endTimeMS: 2_500,
                    sentenceEnd: true
                )
            ]
        ),
        translation: .init(
            enabled: true,
            rules: [
                .init(
                    matchContains: "Quiet lecture audio",
                    translatedText: "低音量课堂语音保持连续识别。"
                )
            ]
        )
    )
    let scriptURL = sandbox.appendingPathComponent("script.json")
    try JSONEncoder().encode(script).write(to: scriptURL, options: .atomic)

    let env = [
        DebugFixtureHarness.storageDirKey: storageDir.path,
        DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
        DebugFixtureHarness.audioFileKey: audioURL.path,
        DebugFixtureHarness.audioSpeedKey: "4.0",
        DebugFixtureHarness.fixtureScriptKey: scriptURL.path
    ]

    try await DebugFixtureHarness.withEnvironment(env) {
        let appState = AppState()
        appState.usesManualListeningThreshold = false
        appState.autoPauseInterval = 2.0

        await appState.startSession()
        #expect(appState.captureError == nil)

        var sawAutoPaused = false
        let deadline = ContinuousClock.now + .seconds(6)
        while ContinuousClock.now < deadline {
            if appState.phase == .autoPaused { sawAutoPaused = true }
            if appState.captionSegments.count == 1 && appState.captionSegments[0].state == .completed {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!sawAutoPaused)
        #expect(appState.captionSegments.count == 1)
        #expect(appState.captionSegments[0].sourceText == "Quiet lecture audio stays continuously recognized.")
        #expect(appState.captionSegments[0].translatedText == "低音量课堂语音保持连续识别。")

        await appState.stopSession()
        #expect(appState.phase == .completed)
    }
}

private func generateModulatedSpeechFrames(
    targetRMSDBFS: Float,
    durationSeconds: Double,
    sampleRate: Double,
    frameSamples: Int
) -> [Data] {
    let oneSecondCount = Int(sampleRate)
    var protoSumSquares = 0.0
    for i in 0..<oneSecondCount {
        let t = Double(i) / sampleRate
        let s = modulatedSpeechSample(at: t)
        protoSumSquares += s * s
    }
    let protoRMS = sqrt(protoSumSquares / Double(oneSecondCount))
    let scale = pow(10.0, Double(targetRMSDBFS) / 20.0) / protoRMS * Double(Int16.max)

    let totalFrames = Int((durationSeconds * sampleRate / Double(frameSamples)).rounded())
    var frames: [Data] = []
    frames.reserveCapacity(totalFrames)

    for frameIndex in 0..<totalFrames {
        var samples = [Int16](repeating: 0, count: frameSamples)
        let baseSample = frameIndex * frameSamples
        for i in 0..<frameSamples {
            let t = Double(baseSample + i) / sampleRate
            let value = scale * modulatedSpeechSample(at: t)
            samples[i] = Int16(max(-32768, min(32767, Int(value.rounded()))))
        }
        frames.append(samples.withUnsafeBytes { Data($0) })
    }
    return frames
}

private func modulatedSpeechSample(at t: Double) -> Double {
    let envelope = 0.12 + 0.88 * (0.5 * (1.0 + sin(2.0 * Double.pi * 2.5 * t)))
    return envelope * (0.7 * sin(2.0 * Double.pi * 550.0 * t) + 0.3 * sin(2.0 * Double.pi * 1_450.0 * t))
}

private func sineFrameData(
    frequencyHz: Double,
    amplitude: Double,
    sampleRate: Double,
    frameSamples: Int,
    startSample: Int
) -> Data {
    var samples = [Int16](repeating: 0, count: frameSamples)
    let angularStep = 2.0 * Double.pi * frequencyHz / sampleRate
    for i in 0..<frameSamples {
        let value = amplitude * sin(angularStep * Double(startSample + i))
        samples[i] = Int16(max(-32768, min(32767, Int(value.rounded()))))
    }
    return samples.withUnsafeBytes { Data($0) }
}

private func writeModulatedQuietSpeechWAV(
    to url: URL,
    targetRMSDBFS: Float,
    durationSeconds: Double,
    sampleRate: Double = 16_000
) throws {
    let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!
    let file = try AVAudioFile(
        forWriting: url,
        settings: format.settings,
        commonFormat: .pcmFormatFloat32,
        interleaved: false
    )
    let totalSamples = Int((durationSeconds * sampleRate).rounded())
    var protoSumSquares = 0.0
    for i in 0..<Int(sampleRate) {
        let s = modulatedSpeechSample(at: Double(i) / sampleRate)
        protoSumSquares += s * s
    }
    let protoRMS = sqrt(protoSumSquares / sampleRate)
    let scale = pow(10.0, Double(targetRMSDBFS) / 20.0) / protoRMS

    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalSamples))!
    buffer.frameLength = AVAudioFrameCount(totalSamples)
    let channel = buffer.floatChannelData![0]
    for i in 0..<totalSamples {
        let t = Double(i) / sampleRate
        channel[i] = Float(scale * modulatedSpeechSample(at: t))
    }
    try file.write(from: buffer)
}
