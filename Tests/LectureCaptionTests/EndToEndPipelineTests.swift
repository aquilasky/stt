@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import LectureCaption

@Suite(.serialized)
struct EndToEndPipelineTests {
    @Test @MainActor func fullPipelineSilentlyCapturesRecognizesTranslatesAndPersistsUsage() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-full")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-48k.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 48_000,
            segments: [
                .silence(duration: 0.1),
                .tone(frequency: 440, amplitude: 0.25, duration: 1.4),
                .silence(duration: 0.1)
            ]
        )

        let rawPartialWithPlaceholder = #"{"header":{"task_id":"{{TASK_ID}}","event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":2,"text":"It converges","begin_time":1300,"sentence_end":false}}}}"#
        let script = DebugFixtureScript(
            workspaceID: "e2e-fixture-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Today we study",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    .init(
                        afterAudioBytes: 12_800,
                        sentenceID: 1,
                        text: "Today we study gradient descent.",
                        beginTimeMS: 0,
                        endTimeMS: 1_200,
                        sentenceEnd: true
                    ),
                    .init(
                        afterAudioBytes: 16_000,
                        rawJSON: rawPartialWithPlaceholder
                    ),
                    .init(
                        afterAudioBytes: 24_000,
                        sentenceID: 2,
                        text: "It converges to a local minimum.",
                        beginTimeMS: 1_300,
                        endTimeMS: 2_400,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "gradient descent",
                        translatedText: "今天我们学习梯度下降。",
                        usage: DeepSeekTokenUsage(
                            promptTokens: 80,
                            cacheHitTokens: 20,
                            cacheMissTokens: 60,
                            completionTokens: 15,
                            totalTokens: 95
                        )
                    ),
                    .init(
                        matchContains: "local minimum",
                        translatedText: "它会收敛到局部最小值。",
                        usage: DeepSeekTokenUsage(
                            promptTokens: 90,
                            cacheHitTokens: 40,
                            cacheMissTokens: 50,
                            completionTokens: 18,
                            totalTokens: 108
                        )
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("fixture-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            #expect(ApplicationStorage.applicationSupportDirectory().path == storageDir.path)

            let appState = AppState()
            #expect(appState.aliyunWorkspaceID == "e2e-fixture-ws")
            appState.courseName = "Machine Learning"
            appState.topic = "Optimization"

            await appState.startSession()
            #expect(appState.captureError == nil)

            var observedHighLevel = false
            var observedInputActive = false
            try await waitUntil(timeout: .seconds(6), description: "both caption segments translated") {
                if appState.inputLevelDBFS > -40 { observedHighLevel = true }
                if appState.isInputActive { observedInputActive = true }
                return appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(observedHighLevel)
            #expect(observedInputActive)
            #expect(appState.captionSegments[0].sourceText == "Today we study gradient descent.")
            #expect(appState.captionSegments[0].translatedText == "今天我们学习梯度下降。")
            #expect(appState.captionSegments[0].endedAt != nil)
            #expect(appState.captionSegments[1].sourceText == "It converges to a local minimum.")
            #expect(appState.captionSegments[1].translatedText == "它会收敛到局部最小值。")
            #expect(appState.captionSegments[1].startedAt >= appState.captionSegments[0].startedAt)

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.captureError == nil)

            // Verify persisted Sessions.sqlite in isolated storage directory.
            let sessionsURL = storageDir.appendingPathComponent("Sessions.sqlite")
            #expect(FileManager.default.fileExists(atPath: sessionsURL.path))
            let savedSessions = try LocalSessionHistoryStore(fileURL: sessionsURL).load()
            let saved = try #require(savedSessions.first)
            #expect(saved.segments.count == 2)
            #expect(saved.segments.map(\.sourceText) == [
                "Today we study gradient descent.",
                "It converges to a local minimum."
            ])
            #expect(saved.segments.map(\.translatedText) == [
                "今天我们学习梯度下降。",
                "它会收敛到局部最小值。"
            ])
            #expect(saved.segments.allSatisfy { $0.state == .completed })

            // Verify persisted APIUsage.json contains both ASR audio seconds and DeepSeek tokens.
            let usageURL = storageDir.appendingPathComponent("APIUsage.json")
            try await waitUntil(timeout: .seconds(4), description: "ASR and DeepSeek usage persisted") {
                await appState.apiUsageStore.flush()
                guard FileManager.default.fileExists(atPath: usageURL.path) else { return false }
                let records = (try? await APIUsageStore(fileURL: usageURL).snapshot()) ?? []
                let hasAudio = records.contains { record in
                    if case let .audio(bytes, _) = record.metrics { return bytes > 0 }
                    return false
                }
                let translationCount = records.filter { record in
                    if case .translation = record.metrics { return true }
                    return false
                }.count
                return hasAudio && translationCount == 2
            }

            let persistedUsage = try await APIUsageStore(fileURL: usageURL).snapshot()
            let summary = APIUsageSummary(records: persistedUsage, range: .all)
            #expect(summary.speechSeconds > 0)
            #expect(summary.translations.count == 2)
            #expect(summary.tokens(\.totalTokens) == 203)
            #expect(UserDefaults(suiteName: defaultsSuite)?.string(forKey: "aliyun-workspace-id") == "e2e-fixture-ws")
        }
    }

    @Test @MainActor func invalidAudioFileFailsFastAndResetsPhaseToIdle() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-invalid-audio")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        // Case 1: missing file
        let missingPath = sandbox.appendingPathComponent("does-not-exist.wav").path
        try await DebugFixtureHarness.withEnvironment([
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: missingPath
        ]) {
            let appState = AppState()
            await appState.startSession()
            #expect(appState.phase == .idle)
            #expect(appState.activeSession == nil)
            let errorText = try #require(appState.captureError)
            #expect(errorText.contains("does-not-exist.wav"))
        }

        // Case 2: corrupted non-audio file
        let corruptURL = sandbox.appendingPathComponent("corrupt.wav")
        try Data("not a valid wav file".utf8).write(to: corruptURL)
        await DebugFixtureHarness.withEnvironment([
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: corruptURL.path
        ]) {
            let appState = AppState()
            await appState.startSession()
            #expect(appState.phase == .idle)
            #expect(appState.activeSession == nil)
            #expect(appState.captureError != nil)
        }
    }

    @Test @MainActor func trailingSilenceTriggersAutoPauseFromRecognizingToAutoPaused() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-autopause")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("speech-16k.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 520, amplitude: 0.25, duration: 0.6)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "autopause-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Checking automatic pause.",
                        beginTimeMS: 0,
                        endTimeMS: 600,
                        sentenceEnd: true
                    )
                ],
                finishDelayMS: 300
            ),
            translation: .init(enabled: false)
        )
        let scriptURL = sandbox.appendingPathComponent("autopause-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.trailingSilenceKey: "3.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState()
            appState.autoPauseInterval = 1.0

            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntil(timeout: .seconds(4), description: "entering recognizing phase") {
                appState.phase == .recognizing
            }

            try await waitUntil(timeout: .seconds(4), description: "transitioning to autoPaused phase") {
                appState.phase == .autoPaused
            }

            #expect(appState.isInputActive == false)
            await appState.stopSession()
            #expect(appState.phase == .completed)
        }
    }

    @Test func fixtureTransportsValidateProtocolAndSupportScriptedResponses() async throws {
        // Invalid run-task must fail fast.
        let wsTransport = FixtureAliyunWebSocketTransport(scriptResult: .success(DebugFixtureScript(
            asr: .init(finishEvents: [
                .init(sentenceID: 9, text: "Tail utterance.", beginTimeMS: 0, endTimeMS: 400, sentenceEnd: true)
            ])
        )))
        var wsRequest = URLRequest(url: URL(string: "wss://fixture.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/inference")!)
        wsRequest.setValue("Bearer fixture-key", forHTTPHeaderField: "Authorization")
        try await wsTransport.connect(request: wsRequest)

        await #expect(throws: DebugFixtureError.self) {
            try await wsTransport.send(text: #"{"header":{"action":"run-task","task_id":"t1"},"payload":{"task":"invalid"}}"#)
        }

        // Valid run-task -> task-started -> finish-task -> finishEvents + task-finished.
        let validRunTask = try AliyunRealtimeProtocol.runTask(
            taskID: "task-123",
            settings: AliyunRealtimeSettings(workspaceID: "fixture"),
            speech: SpeechConfiguration(provider: .aliyunRealtime, sourceLanguage: .english, sampleRate: 16_000, glossary: [])
        )
        try await wsTransport.send(text: validRunTask)
        let started = try await wsTransport.receive()
        #expect(try AliyunRealtimeProtocol.parseServerEvent(started, expectedTaskID: "task-123") == .ready)

        try await wsTransport.send(text: try AliyunRealtimeProtocol.finishTask(taskID: "task-123"))
        let tail = try await wsTransport.receive()
        if case let .final(_, text, _, _) = try AliyunRealtimeProtocol.parseServerEvent(tail, expectedTaskID: "task-123") {
            #expect(text == "Tail utterance.")
        } else {
            Issue.record("Expected final tail utterance on finish-task")
        }
        let finished = try await wsTransport.receive()
        #expect(try AliyunRealtimeProtocol.parseServerEvent(finished, expectedTaskID: "task-123") == .finished)
        await wsTransport.close()

        // FixtureDeepSeekHTTPTransport scripted error & fallback template.
        let httpTransport = FixtureDeepSeekHTTPTransport(scriptResult: .success(DebugFixtureScript(
            translation: .init(
                rules: [.init(matchContains: "explode", statusCode: 503)],
                fallbackPrefix: "[FX]"
            )
        )))
        let provider = DeepSeekTranslationProvider(
            apiKeyLoader: { "fixture-deepseek-key" },
            transport: httpTransport
        )
        let fallbackResult = try await provider.translate(TranslationRequest(
            segmentID: UUID(),
            sourceText: "Normal sentence.",
            recentContext: [],
            courseName: "",
            topic: "",
            glossary: [],
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        ))
        #expect(fallbackResult.text == "[FX] Normal sentence.")
        #expect(fallbackResult.usage?.tokens.isValid == true)

        await #expect(throws: DeepSeekTranslationError.requestFailed(statusCode: 503)) {
            _ = try await provider.translate(TranslationRequest(
                segmentID: UUID(),
                sourceText: "Please explode now.",
                recentContext: [],
                courseName: "",
                topic: "",
                glossary: [],
                sourceLanguage: .english,
                targetLanguage: .simplifiedChinese
            ))
        }
    }
}

private enum SyntheticAudioSegment {
    case silence(duration: Double)
    case tone(frequency: Double, amplitude: Float, duration: Double)
}

private func makeSandboxDirectory(name: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("lecturecaption-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFixtureScript(_ script: DebugFixtureScript, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(script)
    try data.write(to: url, options: .atomic)
}

private func writeSyntheticWAV(
    to url: URL,
    sampleRate: Double,
    segments: [SyntheticAudioSegment]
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

    for segment in segments {
        switch segment {
        case let .silence(duration):
            let frameCount = AVAudioFrameCount(max(1, Int((duration * sampleRate).rounded())))
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
            buffer.frameLength = frameCount
            let channel = buffer.floatChannelData![0]
            for index in 0..<Int(frameCount) {
                channel[index] = 0
            }
            try file.write(from: buffer)

        case let .tone(frequency, amplitude, duration):
            let frameCount = AVAudioFrameCount(max(1, Int((duration * sampleRate).rounded())))
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
            buffer.frameLength = frameCount
            let channel = buffer.floatChannelData![0]
            let angularStep = 2.0 * Double.pi * frequency / sampleRate
            for index in 0..<Int(frameCount) {
                channel[index] = amplitude * Float(sin(angularStep * Double(index)))
            }
            try file.write(from: buffer)
        }
    }
}

@MainActor
private func waitUntil(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(20),
    description: String,
    condition: @MainActor () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() {
            return
        }
        try await Task.sleep(for: pollInterval)
    }
    if await condition() {
        return
    }
    Issue.record("Timed out waiting for: \(description)")
}
