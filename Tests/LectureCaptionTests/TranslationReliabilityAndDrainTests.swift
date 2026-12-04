@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import LectureCaption

@Suite(.serialized)
struct TranslationReliabilityAndDrainTests {
    @Test func deepSeekDefaultTimeoutIsTwentySeconds() {
        let settings = DeepSeekTranslationSettings()
        #expect(settings.timeout == 20)
        #expect(settings.transientRetryDelay == .milliseconds(300))
    }

    @Test func deepSeekRetriesOnceOnTransientTimeoutAndServerErrors() async throws {
        // Case 1: URLError.timedOut -> 1 retry succeeds
        let timeoutTransport = ScriptedDeepSeekHTTPTransport(steps: [
            .throwError(URLError(.timedOut)),
            .json(statusCode: 200, body: successResponseJSON("超时重试成功。"))
        ])
        let timeoutProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: timeoutTransport
        )
        let timeoutResult = try await timeoutProvider.translate(makeRequest(source: "Long lecture sentence."))
        #expect(timeoutResult.text == "超时重试成功。")
        #expect(await timeoutTransport.requests.count == 2)
        #expect(await timeoutTransport.requests.first?.timeoutInterval == 20)

        // Case 2: URLError.networkConnectionLost -> 1 retry succeeds
        let connectionLostTransport = ScriptedDeepSeekHTTPTransport(steps: [
            .throwError(URLError(.networkConnectionLost)),
            .json(statusCode: 200, body: successResponseJSON("断连重试成功。"))
        ])
        let connectionLostProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: connectionLostTransport
        )
        let connectionLostResult = try await connectionLostProvider.translate(makeRequest(source: "Another sentence."))
        #expect(connectionLostResult.text == "断连重试成功。")
        #expect(await connectionLostTransport.requests.count == 2)

        // Case 3: HTTP 503 -> 1 retry succeeds; HTTP 429 -> 1 retry succeeds
        let retry503Transport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 503, body: #"{"error":"unavailable"}"#),
            .json(statusCode: 200, body: successResponseJSON("503重试成功。"))
        ])
        let retry503Provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: retry503Transport
        )
        #expect(try await retry503Provider.translate(makeRequest(source: "Retry 503.")).text == "503重试成功。")
        #expect(await retry503Transport.requests.count == 2)

        let retry429Transport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 429, body: #"{"error":"rate_limited"}"#),
            .json(statusCode: 200, body: successResponseJSON("429重试成功。"))
        ])
        let retry429Provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: retry429Transport
        )
        #expect(try await retry429Provider.translate(makeRequest(source: "Retry 429.")).text == "429重试成功。")
        #expect(await retry429Transport.requests.count == 2)

        // Case 4: Persistent HTTP 503 stops after at most 1 retry (2 attempts total)
        let persistent503Transport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 503, body: #"{"error":"unavailable"}"#),
            .json(statusCode: 503, body: #"{"error":"still unavailable"}"#),
            .json(statusCode: 200, body: successResponseJSON("不应到达第三次。"))
        ])
        let persistent503Provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: persistent503Transport
        )
        await #expect(throws: DeepSeekTranslationError.requestFailed(statusCode: 503)) {
            _ = try await persistent503Provider.translate(makeRequest(source: "Persistent 503."))
        }
        #expect(await persistent503Transport.requests.count == 2)
    }

    @Test func deepSeekDoesNotRetryAuthMissingKeyOrCancellationErrors() async throws {
        // HTTP 401 fails immediately without retry
        let unauthorizedTransport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 401, body: #"{"error":"unauthorized"}"#),
            .json(statusCode: 200, body: successResponseJSON("不应重试401。"))
        ])
        let unauthorizedProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "bad-key" },
            transport: unauthorizedTransport
        )
        await #expect(throws: DeepSeekTranslationError.requestFailed(statusCode: 401)) {
            _ = try await unauthorizedProvider.translate(makeRequest(source: "Auth fail."))
        }
        #expect(await unauthorizedTransport.requests.count == 1)

        // HTTP 403 fails immediately without retry
        let forbiddenTransport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 403, body: #"{"error":"forbidden"}"#),
            .json(statusCode: 200, body: successResponseJSON("不应重试403。"))
        ])
        let forbiddenProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "bad-key" },
            transport: forbiddenTransport
        )
        await #expect(throws: DeepSeekTranslationError.requestFailed(statusCode: 403)) {
            _ = try await forbiddenProvider.translate(makeRequest(source: "Forbidden fail."))
        }
        #expect(await forbiddenTransport.requests.count == 1)

        // Missing API key does not call transport
        let missingKeyTransport = ScriptedDeepSeekHTTPTransport(steps: [])
        let missingKeyProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { nil },
            transport: missingKeyTransport
        )
        await #expect(throws: DeepSeekTranslationError.missingAPIKey) {
            _ = try await missingKeyProvider.translate(makeRequest(source: "Missing key."))
        }
        #expect(await missingKeyTransport.requests.count == 0)

        // CancellationError fails immediately without retry
        let cancelTransport = ScriptedDeepSeekHTTPTransport(steps: [
            .throwError(CancellationError()),
            .json(statusCode: 200, body: successResponseJSON("不应重试取消。"))
        ])
        let cancelProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: cancelTransport
        )
        await #expect(throws: CancellationError.self) {
            _ = try await cancelProvider.translate(makeRequest(source: "Cancel me."))
        }
        #expect(await cancelTransport.requests.count == 1)
    }

    @Test func dynamicContextResolutionSuppliesSegmentOneTranslationToSegmentTwoHTTPRequest() async throws {
        let transport = ScriptedDeepSeekHTTPTransport(steps: [
            .delayed(delay: .milliseconds(80), statusCode: 200, body: successResponseJSON("第一句的实时译文。")),
            .json(statusCode: 200, body: successResponseJSON("第二句承接上文的译文。"))
        ])
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: transport
        )

        let state = SegmentContextStore(segments: [
            CaptionSegment(sequence: 0, sourceText: "First sentence in lecture.", startedAt: 0, endedAt: 1, state: .translating),
            CaptionSegment(sequence: 1, sourceText: "Second sentence follows immediately.", startedAt: 1, endedAt: 2, state: .translating)
        ])
        let seg1 = await state.segment(at: 0)
        let seg2 = await state.segment(at: 1)

        let queue = TranslationQueue(
            provider: provider,
            contextResolver: { segmentID in
                await state.recentContext(for: segmentID)
            },
            onEvent: { event in
                await state.apply(event)
            }
        )

        // Both segments are enqueued at t=0 while segment 1 has translatedText == nil.
        await queue.enqueue([
            makeRequest(id: seg1.id, source: seg1.sourceText, recentContext: []),
            makeRequest(id: seg2.id, source: seg2.sourceText, recentContext: [])
        ])

        let drained = await queue.drain(timeout: .seconds(2))
        #expect(drained)

        let requests = await transport.requests
        #expect(requests.count == 2)
        let secondMessages = try #require(decodeMessages(from: requests[1]))
        #expect(secondMessages.contains { $0["role"] == "user" && $0["content"] == "上文原文：First sentence in lecture." })
        #expect(secondMessages.contains { $0["role"] == "assistant" && $0["content"] == "第一句的实时译文。" })
        #expect(secondMessages.last?["content"] == "当前原文：Second sentence follows immediately.")
    }

    @Test @MainActor func retryTranslationRecoversFailedAndOrphanedSegmentsAndPersists() async throws {
        let sandbox = try makeSandboxDirectory(name: "retry-failed")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let sessionsURL = sandbox.appendingPathComponent("Sessions.json")
        let historyStore = LocalSessionHistoryStore(fileURL: sessionsURL)

        let transport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 200, body: successResponseJSON("补译后的第二句。")),
            .json(statusCode: 200, body: successResponseJSON("恢复的遗留第三句。"))
        ])
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: transport
        )

        let savedRecord = SavedLectureSession(
            session: LectureSession(
                startedAt: Date(timeIntervalSinceReferenceDate: 100),
                endedAt: Date(timeIntervalSinceReferenceDate: 200),
                context: LectureContext(
                    courseName: "Distributed Systems",
                    topic: "Consensus",
                    sourceLanguage: .english,
                    targetLanguage: .simplifiedChinese,
                    glossary: []
                ),
                provider: .aliyunRealtime
            ),
            segments: [
                CaptionSegment(
                    sequence: 0,
                    sourceText: "Raft elects a single leader.",
                    translatedText: "Raft 选举单个领导者。",
                    startedAt: 0,
                    endedAt: 2,
                    state: .completed
                ),
                CaptionSegment(
                    sequence: 1,
                    sourceText: "The leader replicates log entries.",
                    translatedText: nil,
                    startedAt: 2,
                    endedAt: 5,
                    state: .translationFailed
                ),
                // Legacy dangling .translating record saved by an earlier version.
                CaptionSegment(
                    sequence: 2,
                    sourceText: "Followers append entries in order.",
                    translatedText: nil,
                    startedAt: 5,
                    endedAt: 8,
                    state: .translating
                )
            ]
        )
        _ = try historyStore.save(savedRecord)

        let appState = AppState(
            sessionHistoryStore: historyStore,
            apiUsageStore: APIUsageStore(fileURL: sandbox.appendingPathComponent("APIUsage.json")),
            translationProvider: provider
        )

        appState.prepareContinuation(from: [savedRecord.id])
        #expect(appState.captionSegments.count == 3)
        #expect(appState.captionSegments[0].state == .completed)
        #expect(appState.captionSegments[1].state == .translationFailed)
        // Legacy saved `.translating` without translatedText must be normalized to `.translationFailed`.
        #expect(appState.captionSegments[2].state == .translationFailed)

        let failedSegmentID = appState.captionSegments[1].id
        appState.retryTranslation(for: failedSegmentID)
        #expect(appState.captionSegments[1].state == .translating)

        try await waitUntil(timeout: .seconds(2), description: "failed segment retried and completed") {
            appState.captionSegments[1].state == .completed
        }
        #expect(appState.captionSegments[1].translatedText == "补译后的第二句。")

        // Verify the retried HTTP request included segment 0's completed translation as dynamic context.
        let firstRetryRequest = try #require(await transport.requests.first)
        let firstRetryMessages = try #require(decodeMessages(from: firstRetryRequest))
        #expect(firstRetryMessages.contains { $0["role"] == "assistant" && $0["content"] == "Raft 选举单个领导者。" })

        // Also verify orphaned `.translating` (not in-flight) can be retried directly.
        appState.captionSegments[2].state = .translating
        let orphanedID = appState.captionSegments[2].id
        appState.retryTranslation(for: orphanedID)

        try await waitUntil(timeout: .seconds(2), description: "orphaned segment retried and completed") {
            appState.captionSegments[2].state == .completed
        }
        #expect(appState.captionSegments[2].translatedText == "恢复的遗留第三句。")

        // Verify the second retry request dynamically picked up segment 1's newly completed translation.
        let secondRetryRequest = try #require(await transport.requests.dropFirst().first)
        let secondRetryMessages = try #require(decodeMessages(from: secondRetryRequest))
        #expect(secondRetryMessages.contains { $0["role"] == "assistant" && $0["content"] == "补译后的第二句。" })

        // Verify updated translation is persisted to Sessions.json.
        let continuationSessionID = try #require(appState.activeSession?.id)
        try await waitUntil(timeout: .seconds(2), description: "retried translations persisted to Sessions.json") {
            guard let records = try? historyStore.load(),
                  let persisted = records.first(where: { $0.id == continuationSessionID }) else {
                return false
            }
            return persisted.segments.count == 3 && persisted.segments.allSatisfy { $0.state == .completed }
        }
    }

    @Test @MainActor func stopSessionDrainsTailASRAndTranslationsInFullE2EPipeline() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-stop-drain-ok")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.drain.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 1.0)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "drain-ok-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "First lecture sentence.",
                        beginTimeMS: 0,
                        endTimeMS: 500,
                        sentenceEnd: true
                    )
                ],
                finishEvents: [
                    .init(
                        delayMS: 60,
                        sentenceID: 2,
                        text: "Tail sentence emitted on finish.",
                        beginTimeMS: 600,
                        endTimeMS: 1_100,
                        sentenceEnd: true
                    )
                ],
                finishDelayMS: 40
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "First lecture",
                        translatedText: "第一句课堂译文。",
                        delayMS: 80
                    ),
                    .init(
                        matchContains: "Tail sentence",
                        translatedText: "收尾补发句译文。",
                        delayMS: 100
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("drain-ok-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntil(timeout: .seconds(4), description: "first sentence committed while provider active") {
                appState.captionSegments.count == 1 && appState.phase == .recognizing
            }

            // Stop while segment 1 may still be translating and tail segment 2 only arrives on finish-task.
            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.captureError == nil)
            #expect(appState.captionSegments.count == 2)
            #expect(appState.captionSegments.map(\.translatedText) == [
                "第一句课堂译文。",
                "收尾补发句译文。"
            ])
            #expect(appState.captionSegments.allSatisfy { $0.state == .completed })

            let sessionsURL = storageDir.appendingPathComponent("Sessions.json")
            let savedSessions = try LocalSessionHistoryStore(fileURL: sessionsURL).load()
            let saved = try #require(savedSessions.first)
            #expect(saved.segments.count == 2)
            #expect(saved.segments.allSatisfy { $0.state == .completed })
            #expect(saved.segments.map(\.translatedText) == [
                "第一句课堂译文。",
                "收尾补发句译文。"
            ])
        }
    }

    @Test @MainActor func stopSessionConvertsSlowTimedOutTranslationsToFailedAndNeverPersistsTranslating() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-stop-drain-timeout")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.timeout.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-slow.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 1.0)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "drain-timeout-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Fast first sentence.",
                        beginTimeMS: 0,
                        endTimeMS: 400,
                        sentenceEnd: true
                    ),
                    .init(
                        afterAudioBytes: 6_400,
                        sentenceID: 2,
                        text: "Very slow second sentence.",
                        beginTimeMS: 500,
                        endTimeMS: 1_000,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "Fast first",
                        translatedText: "快速第一句。",
                        delayMS: 10
                    ),
                    .init(
                        matchContains: "Very slow",
                        translatedText: "超时前不会完成。",
                        delayMS: 2_500
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("drain-timeout-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                stopASRDrainTimeout: .seconds(1),
                stopTranslationDrainTimeout: .milliseconds(150)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntil(timeout: .seconds(4), description: "first completed and second translating") {
                appState.captionSegments.count == 2
                    && appState.captionSegments[0].state == .completed
                    && appState.captionSegments[1].state == .translating
            }

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.captionSegments.count == 2)
            #expect(appState.captionSegments[0].state == .completed)
            #expect(appState.captionSegments[1].state == .translationFailed)
            #expect(appState.captionSegments[1].translatedText == nil)
            #expect(appState.captionSegments.allSatisfy { $0.state != .translating })

            let sessionsURL = storageDir.appendingPathComponent("Sessions.json")
            let savedSessions = try LocalSessionHistoryStore(fileURL: sessionsURL).load()
            let saved = try #require(savedSessions.first)
            #expect(saved.segments.count == 2)
            #expect(saved.segments[0].state == .completed)
            #expect(saved.segments[1].state == .translationFailed)
            #expect(saved.segments.allSatisfy { $0.state != .translating })
        }
    }

    @Test @MainActor func e2ePipelineDynamicContextPassesPriorCompletedTranslationToNextHTTPRequest() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-dynamic-context")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.ctx.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-ctx.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 1.0)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "dynamic-ctx-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Neural networks learn representations.",
                        beginTimeMS: 0,
                        endTimeMS: 400,
                        sentenceEnd: true
                    ),
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 2,
                        text: "They generalize across tasks.",
                        beginTimeMS: 450,
                        endTimeMS: 900,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(enabled: true)
        )
        let scriptURL = sandbox.appendingPathComponent("dynamic-ctx-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let transport = ScriptedDeepSeekHTTPTransport(steps: [
            .delayed(delay: .milliseconds(80), statusCode: 200, body: successResponseJSON("神经网络学习表征。")),
            .json(statusCode: 200, body: successResponseJSON("它们可以泛化到不同任务。"))
        ])
        let recordingProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "fixture-deepseek-key" },
            transport: transport
        )

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                translationProvider: recordingProvider,
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntil(timeout: .seconds(4), description: "both segments translated in E2E dynamic context test") {
                appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            await appState.stopSession()

            let requests = await transport.requests
            #expect(requests.count == 2)
            let secondMessages = try #require(decodeMessages(from: requests[1]))
            #expect(secondMessages.contains { $0["role"] == "user" && $0["content"] == "上文原文：Neural networks learn representations." })
            #expect(secondMessages.contains { $0["role"] == "assistant" && $0["content"] == "神经网络学习表征。" })
            #expect(secondMessages.last?["content"] == "当前原文：They generalize across tasks.")
        }
    }

    @Test @MainActor func retryTranslationRespectsSixSegmentWindowAndDisabledGuard() async throws {
        let sandbox = try makeSandboxDirectory(name: "retry-window-disabled")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let sessionsURL = storageDir.appendingPathComponent("Sessions.json")

        let transport = ScriptedDeepSeekHTTPTransport(steps: [
            .json(statusCode: 200, body: successResponseJSON("第七句补译。"))
        ])
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "test-key" },
            transport: transport
        )

        var segments: [CaptionSegment] = (0..<7).map { index in
            CaptionSegment(
                sequence: index,
                sourceText: "Prior sentence \(index).",
                translatedText: "上文译文 \(index)。",
                startedAt: TimeInterval(index),
                endedAt: TimeInterval(index + 1),
                state: .completed
            )
        }
        let targetSegment = CaptionSegment(
            sequence: 7,
            sourceText: "Target sentence 7.",
            translatedText: nil,
            startedAt: 7,
            endedAt: 8,
            state: .translationFailed
        )
        let laterSegment = CaptionSegment(
            sequence: 8,
            sourceText: "Later sentence 8.",
            translatedText: "后续译文 8。",
            startedAt: 8,
            endedAt: 9,
            state: .completed
        )
        segments.append(contentsOf: [targetSegment, laterSegment])

        let appState = AppState(
            sessionHistoryStore: LocalSessionHistoryStore(fileURL: sessionsURL),
            apiUsageStore: APIUsageStore(fileURL: storageDir.appendingPathComponent("APIUsage.json")),
            translationProvider: provider
        )
        appState.activeSession = LectureSession(
            context: LectureContext(
                courseName: "ML",
                topic: "Context",
                sourceLanguage: .english,
                targetLanguage: .simplifiedChinese,
                glossary: []
            ),
            provider: .aliyunRealtime
        )
        appState.captionSegments = segments

        appState.retryTranslation(for: targetSegment.id)
        try await waitUntil(timeout: .seconds(2), description: "segment 7 retried with bounded context") {
            appState.captionSegments[7].state == .completed
        }

        let request = try #require(await transport.requests.first)
        let messages = try #require(decodeMessages(from: request))
        // Should include sequences 1...6 only (excluding sequence 0 and sequence 8).
        #expect(!messages.contains { $0["content"]?.contains("Prior sentence 0.") == true })
        for index in 1...6 {
            #expect(messages.contains { $0["role"] == "user" && $0["content"] == "上文原文：Prior sentence \(index)." })
            #expect(messages.contains { $0["role"] == "assistant" && $0["content"] == "上文译文 \(index)。" })
        }
        #expect(!messages.contains { $0["content"]?.contains("Later sentence 8.") == true })

        // Verify disabled guard when no DeepSeek key and no override are configured.
        DebugFixtureHarness.withEnvironment([
            DebugFixtureHarness.storageDirKey: storageDir.path
        ]) {
            let disabledState = AppState(
                sessionHistoryStore: LocalSessionHistoryStore(fileURL: sessionsURL),
                apiUsageStore: APIUsageStore(fileURL: storageDir.appendingPathComponent("APIUsage.json"))
            )
            disabledState.captionSegments = [targetSegment]
            disabledState.retryTranslation(for: targetSegment.id)
            #expect(disabledState.captionSegments[0].state == .translationFailed)
        }
    }

    @Test @MainActor func captionPreviewRendersRetryButtonOnlyInLiveMode() async throws {
        let failedSegment = CaptionSegment(
            sequence: 0,
            sourceText: "A sentence whose translation timed out.",
            translatedText: nil,
            startedAt: 1,
            endedAt: 4,
            state: .translationFailed
        )
        let completedSegment = CaptionSegment(
            sequence: 1,
            sourceText: "A completed sentence.",
            translatedText: "已完成的句子。",
            startedAt: 4,
            endedAt: 6,
            state: .completed
        )

        var retriedIDs: [UUID] = []
        let livePreview = CaptionPreviewView(
            segments: [failedSegment, completedSegment],
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            followsLiveCaptions: true,
            onRetryTranslation: { retriedIDs.append($0) }
        )
        #expect(livePreview.effectiveRetryTranslation != nil)

        let historyPreview = CaptionPreviewView(
            segments: [failedSegment, completedSegment],
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            followsLiveCaptions: false,
            onRetryTranslation: { retriedIDs.append($0) }
        )
        #expect(historyPreview.effectiveRetryTranslation == nil)

        let liveRow = CaptionPreviewSegmentView(
            segment: failedSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            onRetryTranslation: livePreview.effectiveRetryTranslation
        )
        #expect(liveRow.showsTranslationFailure)
        #expect(liveRow.showsRetryButton)
        livePreview.effectiveRetryTranslation?(failedSegment.id)
        #expect(retriedIDs == [failedSegment.id])

        let completedRow = CaptionPreviewSegmentView(
            segment: completedSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            onRetryTranslation: livePreview.effectiveRetryTranslation
        )
        #expect(!completedRow.showsTranslationFailure)
        #expect(!completedRow.showsRetryButton)

        // Static history detail (followsLiveCaptions == false) stays read-only without retry button.
        let historyRow = CaptionPreviewSegmentView(
            segment: failedSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            onRetryTranslation: historyPreview.effectiveRetryTranslation
        )
        #expect(historyRow.showsTranslationFailure)
        #expect(!historyRow.showsRetryButton)

        // Hosting layout smoke check for both live and read-only views.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for view in [AnyView(liveRow), AnyView(historyRow)] {
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: 700, height: 240)
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
    }

    @Test @MainActor func postStopRetryRecoversTimedOutSegmentAndPersists() async throws {
        let sandbox = try makeSandboxDirectory(name: "post-stop-retry")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.poststop.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-poststop.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 0.8)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "poststop-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Long sentence that times out on stop.",
                        beginTimeMS: 0,
                        endTimeMS: 700,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(enabled: true)
        )
        let scriptURL = sandbox.appendingPathComponent("poststop-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let transport = ScriptedDeepSeekHTTPTransport(steps: [
            // First attempt during live session is slow and exceeds stop drain timeout.
            .delayed(delay: .seconds(3), statusCode: 200, body: successResponseJSON("不应在停机前完成。")),
            // Manual retry after stopSession completes quickly.
            .json(statusCode: 200, body: successResponseJSON("停机后手动重试成功。"))
        ])
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5)
            ),
            apiKeyLoader: { "fixture-deepseek-key" },
            transport: transport
        )

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                translationProvider: provider,
                stopASRDrainTimeout: .seconds(1),
                stopTranslationDrainTimeout: .milliseconds(120)
            )
            await appState.startSession()
            try await waitUntil(timeout: .seconds(4), description: "segment enters translating") {
                appState.captionSegments.count == 1 && appState.captionSegments[0].state == .translating
            }

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.captionSegments[0].state == .translationFailed)

            let segmentID = appState.captionSegments[0].id
            appState.retryTranslation(for: segmentID)

            try await waitUntil(timeout: .seconds(2), description: "post-stop retry completes") {
                appState.captionSegments[0].state == .completed
            }
            #expect(appState.captionSegments[0].translatedText == "停机后手动重试成功。")

            let sessionsURL = storageDir.appendingPathComponent("Sessions.json")
            try await waitUntil(timeout: .seconds(2), description: "post-stop retry persisted to Sessions.json") {
                guard let saved = try? LocalSessionHistoryStore(fileURL: sessionsURL).load().first else {
                    return false
                }
                return saved.segments.first?.state == .completed
                    && saved.segments.first?.translatedText == "停机后手动重试成功。"
            }
        }
    }
}

private actor SegmentContextStore {
    private var segments: [CaptionSegment]

    init(segments: [CaptionSegment]) {
        self.segments = segments
    }

    func segment(at index: Int) -> CaptionSegment {
        segments[index]
    }

    func recentContext(for segmentID: UUID) -> [TranslationContextSegment] {
        guard let target = segments.first(where: { $0.id == segmentID }) else { return [] }
        return segments
            .filter { $0.state != .provisional && $0.sequence < target.sequence }
            .sorted { $0.sequence < $1.sequence }
            .suffix(6)
            .map { TranslationContextSegment(sourceText: $0.sourceText, translatedText: $0.translatedText) }
    }

    func apply(_ event: TranslationQueueEvent) {
        switch event {
        case let .translated(segmentID, text):
            guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return }
            segments[index].translatedText = text
            segments[index].state = .completed
        case let .failed(segmentID):
            guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return }
            segments[index].state = .translationFailed
        }
    }
}

private actor ScriptedDeepSeekHTTPTransport: DeepSeekHTTPTransport {
    enum Step: Sendable {
        case json(statusCode: Int, body: String)
        case delayed(delay: Duration, statusCode: Int, body: String)
        case throwError(any Error & Sendable)
    }

    private var steps: [Step]
    private(set) var requests: [URLRequest] = []

    init(steps: [Step]) {
        self.steps = steps
    }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard !steps.isEmpty else {
            throw DeepSeekTranslationError.invalidResponse
        }
        let step = steps.removeFirst()
        switch step {
        case let .json(statusCode, body):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(body.utf8), response)
        case let .delayed(delay, statusCode, body):
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(body.utf8), response)
        case let .throwError(error):
            throw error
        }
    }
}

private func successResponseJSON(_ translation: String) -> String {
    #"{"choices":[{"message":{"content":"\#(translation)"}}],"usage":{"prompt_tokens":40,"prompt_cache_hit_tokens":10,"prompt_cache_miss_tokens":30,"completion_tokens":12,"total_tokens":52}}"#
}

private func makeRequest(
    id: UUID = UUID(),
    source: String,
    recentContext: [TranslationContextSegment] = []
) -> TranslationRequest {
    TranslationRequest(
        segmentID: id,
        sourceText: source,
        recentContext: recentContext,
        courseName: "Machine Learning",
        topic: "Reliability",
        glossary: [],
        sourceLanguage: .english,
        targetLanguage: .simplifiedChinese
    )
}

private func decodeMessages(from request: URLRequest) -> [[String: String]]? {
    guard let body = request.httpBody,
          let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
        return nil
    }
    return root["messages"] as? [[String: String]]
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
