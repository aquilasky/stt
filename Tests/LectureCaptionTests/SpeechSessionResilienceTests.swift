@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import LectureCaption

@Suite(.serialized)
struct SpeechSessionResilienceTests {
    @Test func urlSessionTransportUsesDedicatedEphemeralSessionByDefault() async {
        let transport = URLSessionAliyunWebSocketTransport()
        #expect(transport.usesDedicatedEphemeralSession)
        await transport.close()
    }

    @Test func providerWatchdogsEnforceHandshakeSendAndPingTimeouts() async throws {
        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )

        // 1. Handshake timeout (run-task sent, task-started never arrives)
        let handshakeTransport = ControllableWebSocketTransport(sendTaskStartedOnRunTask: false)
        let handshakeProvider = AliyunRealtimeSTTProvider(
            settings: settings,
            apiKeyLoader: { "test-key" },
            transport: handshakeTransport,
            timeouts: AliyunRealtimeTimeouts(
                handshake: .milliseconds(70),
                send: .seconds(2),
                pingInterval: .seconds(10),
                pingTimeout: .seconds(2)
            )
        )
        let handshakeEvents = handshakeProvider.events()
        let handshakeStart = ContinuousClock.now
        try await handshakeProvider.start(configuration: config)
        var caughtHandshakeError: Error?
        do {
            for try await _ in handshakeEvents {}
        } catch {
            caughtHandshakeError = error
        }
        let handshakeElapsed = ContinuousClock.now - handshakeStart
        #expect(caughtHandshakeError as? AliyunRealtimeProviderError == .handshakeTimeout)
        #expect(handshakeElapsed < .seconds(1))
        #expect(await handshakeTransport.wasClosed)

        // 2. Single send write timeout (send(data:) hangs indefinitely until close)
        let sendHangTransport = ControllableWebSocketTransport(hangBinarySend: true)
        let sendProvider = AliyunRealtimeSTTProvider(
            settings: settings,
            apiKeyLoader: { "test-key" },
            transport: sendHangTransport,
            timeouts: AliyunRealtimeTimeouts(
                handshake: .seconds(2),
                send: .milliseconds(70),
                pingInterval: .seconds(10),
                pingTimeout: .seconds(2)
            )
        )
        let sendEvents = sendProvider.events()
        try await sendProvider.start(configuration: config)
        for try await event in sendEvents {
            if case .ready = event { break }
        }
        let sendStart = ContinuousClock.now
        await #expect(throws: AliyunRealtimeProviderError.sendTimeout) {
            try await sendProvider.send(audio: Data(repeating: 0x11, count: 1_280))
        }
        #expect(ContinuousClock.now - sendStart < .seconds(1))
        #expect(await sendHangTransport.wasClosed)

        // 3. Ping watchdog timeout (half-open blackhole where sendPing never returns)
        let pingHangTransport = ControllableWebSocketTransport(hangPing: true)
        let pingProvider = AliyunRealtimeSTTProvider(
            settings: settings,
            apiKeyLoader: { "test-key" },
            transport: pingHangTransport,
            timeouts: AliyunRealtimeTimeouts(
                handshake: .seconds(2),
                send: .seconds(2),
                pingInterval: .milliseconds(40),
                pingTimeout: .milliseconds(60)
            )
        )
        let pingEvents = pingProvider.events()
        let pingStart = ContinuousClock.now
        try await pingProvider.start(configuration: config)
        var caughtPingError: Error?
        do {
            for try await _ in pingEvents {}
        } catch {
            caughtPingError = error
        }
        #expect(caughtPingError as? AliyunRealtimeProviderError == .pingTimeout)
        #expect(ContinuousClock.now - pingStart < .seconds(1))
        #expect(await pingHangTransport.pingCount >= 1)
        #expect(await pingHangTransport.wasClosed)
    }

    @Test func coordinatorAdaptiveCoalescingPreservesByteOrderUnderBacklog() async throws {
        let transport = ControllableWebSocketTransport(binarySendDelay: .milliseconds(35))
        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )
        let monitor = MockNetworkPathMonitor()
        let eventCollector = CoordinatorEventCollector()
        let policy = SpeechSessionPolicy(
            coalesceQueueThreshold: 3,
            coalesceBatchFrames: 5
        )
        let coordinator = SpeechSessionCoordinator(
            timeline: SessionTimeline(audioSessionStartedAt: 0),
            policy: policy,
            networkMonitor: monitor,
            providerFactory: { settings, usageStore, sessionID in
                AliyunRealtimeSTTProvider(
                    settings: settings,
                    apiKeyLoader: { "test-key" },
                    transport: transport,
                    usageStore: usageStore,
                    sessionID: sessionID
                )
            },
            onEvent: { event in
                await eventCollector.record(event)
            }
        )
        await coordinator.startCommandProcessing()
        await coordinator.activate(settings: settings, configuration: config, preRollData: nil, preRollEndedAt: nil)
        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.state == .streaming
        }

        // Send 10 consecutive 40ms (1,280-byte) frames while the first send is delayed,
        // forcing queue depth > 3 so frames coalesce into 160–200ms (5,120–6,400 byte) batches.
        var expectedBytes = Data()
        var frames: [PCM16Frame] = []
        for idx in 0..<10 {
            let payload = Data(repeating: UInt8(idx + 1), count: 1_280)
            expectedBytes.append(payload)
            frames.append(PCM16Frame(sequence: idx, data: payload, sampleRate: 16_000, startedAt: Double(idx) * 0.04))
        }
        await coordinator.ingestAudio(chunks: frames, isInputActive: true)

        let expectedByteCount = expectedBytes.count
        try await waitUntil(timeout: .seconds(3)) {
            let received = await transport.sentBinaryPayloads.reduce(0) { $0 + $1.count }
            return received == expectedByteCount
        }

        let payloads = await transport.sentBinaryPayloads
        let concatenated = payloads.reduce(into: Data()) { $0.append($1) }
        #expect(concatenated == expectedBytes)
        // Must have coalesced into at least one multi-frame 160–200ms batch (5,120–6,400 bytes)
        #expect(payloads.contains { (5_120...6_400).contains($0.count) })
        #expect(payloads.count < frames.count)

        await coordinator.stopImmediately()
    }

    @Test func sampleRingBufferTracksWrapAroundSilenceFloorAndReplayStart() {
        // Default capacity is strictly 45s @ 16kHz PCM16 = 720,000 samples / 1,440,000 bytes.
        let defaultBuffer = SampleRingBuffer()
        #expect(defaultBuffer.capacitySamples == 720_000)
        #expect(defaultBuffer.capacityByteCount == 1_440_000)

        // Wrap-around byte integrity test on a smaller 4-second buffer (64,000 samples).
        var ring = SampleRingBuffer(capacitySamples: 64_000, sampleRate: 16_000)
        var fullHistory = Data()
        for second in 0..<6 { // 6 seconds > 4s capacity -> wraps cleanly
            let chunk = Data(repeating: UInt8(second + 10), count: 32_000) // 1s = 16,000 samples
            fullHistory.append(chunk)
            ring.append(pcm16Data: chunk, endedAt: Double(second + 1))
        }
        #expect(ring.latestSeenSample == 96_000)
        #expect(ring.earliestAvailableSample == 32_000)
        #expect(ring.availableSampleCount == 64_000)

        let (actualStart, readAll) = ring.readPCM16(fromSample: 0)
        #expect(actualStart == 32_000)
        #expect(readAll == Data(fullHistory.suffix(128_000)))

        // Committed watermark with 300ms (4,800 sample) backtrack
        ring.markCommitted(upToSample: 80_000)
        #expect(ring.replayStartSample() == 75_200)

        // Continuous silence >= 2s WITH uncommitted provisional does NOT discard audio
        ring.updateSilenceProgress(sampleCount: 32_000, isInputActive: false, hasUncommittedProvisional: true)
        #expect(ring.silenceFloorSample == 0)

        // Continuous silence >= 2s WITHOUT uncommitted provisional advances floor keeping <= 1s lead-in
        ring.updateSilenceProgress(sampleCount: 32_000, isInputActive: false, hasUncommittedProvisional: false)
        #expect(ring.silenceFloorSample == 80_000) // 96,000 - 16,000 (1s)
        #expect(ring.replayStartSample() == 80_000)
        #expect(ring.latestSeenSample - ring.replayStartSample() <= 16_000)
    }

    @Test func coordinatorMidSpeechDropWakesInZeroMSOnNetworkRecoveryAndReplaysAt4xWithDeduplication() async throws {
        let attempt1Transport = ControllableWebSocketTransport()
        let attempt2Transport = ControllableWebSocketTransport()
        let attemptCounter = AtomicCounter()
        let monitor = MockNetworkPathMonitor()
        let eventCollector = CoordinatorEventCollector()

        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("lc-resilience-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let usageStore = APIUsageStore(fileURL: tempDir.appendingPathComponent("APIUsage.json"))

        // Deliberately use a 10s backoff so ONLY NWPathMonitor 0ms wakeup can finish this test quickly!
        let policy = SpeechSessionPolicy(
            backoffDelays: [.seconds(10)],
            stabilityResetDuration: .seconds(15),
            replayBacktrackSeconds: 0.3,
            replayChunkDurationSeconds: 0.1,
            replayChunkInterval: .milliseconds(20),
            replayCatchUpLagSeconds: 0.4,
            replayDedupeSentenceBudget: 2
        )
        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )

        let coordinator = SpeechSessionCoordinator(
            timeline: SessionTimeline(audioSessionStartedAt: 0),
            policy: policy,
            usageStore: usageStore,
            sessionID: UUID(),
            networkMonitor: monitor,
            providerFactory: { settings, store, sessionID in
                let attempt = attemptCounter.incrementAndGet()
                let transport = attempt == 1 ? attempt1Transport : attempt2Transport
                return AliyunRealtimeSTTProvider(
                    settings: settings,
                    apiKeyLoader: { "test-key" },
                    transport: transport,
                    usageStore: store,
                    sessionID: sessionID
                )
            },
            onEvent: { event in
                await eventCollector.record(event)
            }
        )
        await coordinator.startCommandProcessing()
        monitor.emit(.satisfied(interfaceSignature: "en0:wifi"))

        await coordinator.activate(settings: settings, configuration: config, preRollData: nil, preRollEndedAt: nil)
        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.state == .streaming
        }

        // Stream 1.0s (25 * 40ms frames) on attempt 1
        var framesBatch1: [PCM16Frame] = []
        for idx in 0..<25 {
            framesBatch1.append(PCM16Frame(
                sequence: idx,
                data: Data(repeating: UInt8((idx % 200) + 1), count: 1_280),
                sampleRate: 16_000,
                startedAt: Double(idx) * 0.04
            ))
        }
        await coordinator.ingestAudio(chunks: framesBatch1, isInputActive: true)
        try await waitUntil(timeout: .seconds(2)) {
            await attempt1Transport.totalBinaryBytes == 25 * 1_280
        }

        // Emit sentence 1 final (committed up to 0.8s = 12,800 samples)
        let taskID1 = try #require(await attempt1Transport.lastTaskID)
        await attempt1Transport.enqueueRawMessage(resultJSON(
            taskID: taskID1,
            sentenceID: 1,
            text: "We analyze gradient descent in convex optimization.",
            beginTimeMS: 0,
            endTimeMS: 800,
            sentenceEnd: true
        ))
        try await waitUntil(timeout: .seconds(2)) {
            await eventCollector.finalTexts.count == 1
        }

        // Simulate unexpected mid-speech WebSocket drop!
        await attempt1Transport.failConnection(with: URLError(.networkConnectionLost))
        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.state == .reconnecting(attempt: 1)
        }

        // Keep capturing 1.0s more live speech (frames 25..<50) while disconnected!
        var framesDuringOutage: [PCM16Frame] = []
        for idx in 25..<50 {
            framesDuringOutage.append(PCM16Frame(
                sequence: idx,
                data: Data(repeating: UInt8((idx % 200) + 1), count: 1_280),
                sampleRate: 16_000,
                startedAt: Double(idx) * 0.04
            ))
        }
        await coordinator.ingestAudio(chunks: framesDuringOutage, isInputActive: true)

        // Trigger NWPathMonitor hotspot/Wi-Fi recovery -> must wake up in 0ms (breaking the 10s backoff)!
        let wakeupStart = ContinuousClock.now
        monitor.emit(.unsatisfied)
        monitor.emit(.satisfied(interfaceSignature: "en1:cellular"))

        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.state == .streaming && attemptCounter.value == 2
        }
        #expect(ContinuousClock.now - wakeupStart < .seconds(1))

        // Expected replay range: from committed(12,800) - backtrack(4,800) = 8,000 up to latest(32,000) = 24,000 samples (48,000 bytes)
        try await waitUntil(timeout: .seconds(3)) {
            await attempt2Transport.totalBinaryBytes == 48_000
        }
        let replayPayloads = await attempt2Transport.sentBinaryPayloads
        // ~100ms replay chunks (3,200 bytes) must be used before catch-up
        #expect(replayPayloads.contains { $0.count == 3_200 })

        // Attempt 2 emits overlapping prefix from the 300ms backtrack + new sentence content
        let taskID2 = try #require(await attempt2Transport.lastTaskID)
        await attempt2Transport.enqueueRawMessage(resultJSON(
            taskID: taskID2,
            sentenceID: 1,
            text: "in convex optimization. Next we derive the convergence rate.",
            beginTimeMS: 0,
            endTimeMS: 1_400,
            sentenceEnd: true
        ))
        try await waitUntil(timeout: .seconds(2)) {
            await eventCollector.finalTexts.count == 2
        }

        let finals = await eventCollector.finalTexts
        #expect(finals[0] == "We analyze gradient descent in convex optimization.")
        #expect(finals[1] == "Next we derive the convergence rate.")

        // Usage store must record actual sent bytes from both tasks
        await coordinator.stopImmediately()
        try await waitUntil(timeout: .seconds(2)) {
            await usageStore.flush()
            let records = (try? await usageStore.snapshot()) ?? []
            let total = records.reduce(Int64(0)) { partial, record in
                if case let .audio(bytes, _) = record.metrics { return partial + bytes }
                return partial
            }
            return total == Int64(32_000 + 48_000)
        }
    }

    @Test func coordinatorLadderBackoffResetsAfterStabilityWindow() async throws {
        let transports = [
            ControllableWebSocketTransport(),
            ControllableWebSocketTransport(),
            ControllableWebSocketTransport()
        ]
        let counter = AtomicCounter()
        let monitor = MockNetworkPathMonitor()
        let policy = SpeechSessionPolicy(
            backoffDelays: [.milliseconds(20), .milliseconds(40), .milliseconds(80)],
            stabilityResetDuration: .milliseconds(80)
        )
        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )

        let coordinator = SpeechSessionCoordinator(
            timeline: SessionTimeline(audioSessionStartedAt: 0),
            policy: policy,
            networkMonitor: monitor,
            providerFactory: { settings, usageStore, sessionID in
                let idx = min(counter.incrementAndGet() - 1, transports.count - 1)
                return AliyunRealtimeSTTProvider(
                    settings: settings,
                    apiKeyLoader: { "test-key" },
                    transport: transports[idx],
                    usageStore: usageStore,
                    sessionID: sessionID
                )
            },
            onEvent: { _ in }
        )
        await coordinator.startCommandProcessing()
        await coordinator.activate(settings: settings, configuration: config, preRollData: nil, preRollEndedAt: nil)
        try await waitUntil(timeout: .seconds(2)) { await coordinator.state == .streaming }

        // First quick drop (before stability window) -> attempt 1
        await transports[0].failConnection(with: URLError(.networkConnectionLost))
        try await waitUntil(timeout: .seconds(2)) {
            let currentState = await coordinator.state
            return counter.value == 2 && currentState == .streaming
        }
        #expect(await coordinator.currentReconnectAttempt() == 1)

        // Second quick drop (unexpected server normal closure task-finished mid-stream) -> attempt 2
        let taskID2 = try #require(await transports[1].lastTaskID)
        await transports[1].enqueueRawMessage("{\"header\":{\"task_id\":\"\(taskID2)\",\"event\":\"task-finished\"},\"payload\":{}}")
        try await waitUntil(timeout: .seconds(2)) {
            let currentState = await coordinator.state
            return counter.value == 3 && currentState == .streaming
        }
        #expect(await coordinator.currentReconnectAttempt() == 2)

        // Stay stable past stabilityResetDuration (80ms) -> attempt counter resets to 0
        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.currentReconnectAttempt() == 0
        }
        await coordinator.stopImmediately()
    }

    @Test func coordinatorStopsImmediatelyOnFatalErrorsWithZeroRetries() async throws {
        let fatalScenarios: [(name: String, transport: ControllableWebSocketTransport, apiKey: String?, serverFailCode: String?)] = [
            ("missingAPIKey", ControllableWebSocketTransport(), nil, nil),
            ("http401", ControllableWebSocketTransport(connectError: AliyunRealtimeProviderError.authenticationFailed(statusCode: 401)), "test-key", nil),
            ("invalidApiKeyCode", ControllableWebSocketTransport(), "test-key", "InvalidApiKey"),
            ("arrearageCode", ControllableWebSocketTransport(), "test-key", "Arrearage"),
            ("invalidParameterCode", ControllableWebSocketTransport(), "test-key", "InvalidParameter")
        ]

        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )

        for scenario in fatalScenarios {
            let factoryCalls = AtomicCounter()
            let collector = CoordinatorEventCollector()
            let coordinator = SpeechSessionCoordinator(
                timeline: SessionTimeline(audioSessionStartedAt: 0),
                policy: SpeechSessionPolicy(backoffDelays: [.milliseconds(10)]),
                networkMonitor: MockNetworkPathMonitor(),
                providerFactory: { settings, usageStore, sessionID in
                    _ = factoryCalls.incrementAndGet()
                    return AliyunRealtimeSTTProvider(
                        settings: settings,
                        apiKeyLoader: { scenario.apiKey },
                        transport: scenario.transport,
                        usageStore: usageStore,
                        sessionID: sessionID
                    )
                },
                onEvent: { event in
                    await collector.record(event)
                }
            )
            await coordinator.startCommandProcessing()
            await coordinator.activate(settings: settings, configuration: config, preRollData: nil, preRollEndedAt: nil)

            if let code = scenario.serverFailCode {
                try await waitUntil(timeout: .seconds(2)) { await coordinator.state == .streaming }
                let taskID = try #require(await scenario.transport.lastTaskID)
                await scenario.transport.enqueueRawMessage(
                    "{\"header\":{\"task_id\":\"\(taskID)\",\"event\":\"task-failed\",\"error_code\":\"\(code)\",\"error_message\":\"fatal\"},\"payload\":{}}"
                )
            }

            try await waitUntil(timeout: .seconds(2)) {
                let hasFatal = await !collector.fatalErrors.isEmpty
                let currentState = await coordinator.state
                return hasFatal && currentState == .idle
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(factoryCalls.value == 1, "Scenario \(scenario.name) must not retry")
            #expect(await coordinator.state == .idle)
            await coordinator.stopImmediately()
        }
    }

    @Test func transcriptDeduplicatorTrimsEnglishAndCJKOverlapsWithoutHarmingNewWords() {
        var dedup = TranscriptDeduplicator()
        dedup.recordCommitted("Today we analyze stochastic gradient descent.")

        // Exact & minor punctuation overlap trimmed cleanly
        let partialOverlap = dedup.deduplicate("gradient descent, and prove its convergence.")
        #expect(partialOverlap.wasTrimmed)
        #expect(!partialOverlap.isFullyDuplicate)
        #expect(partialOverlap.matchedSimilarity >= 0.85)
        #expect(partialOverlap.cleanedText == "and prove its convergence.")

        // 100% duplicate sentence skipped cleanly
        let fullDup = dedup.deduplicate("stochastic gradient descent")
        #expect(fullDup.wasTrimmed)
        #expect(fullDup.isFullyDuplicate)
        #expect(fullDup.cleanedText.isEmpty)

        // Unrelated new sentence untouched
        let unrelated = dedup.deduplicate("Next let us examine Newton's method.")
        #expect(!unrelated.wasTrimmed)
        #expect(unrelated.cleanedText == "Next let us examine Newton's method.")

        // CJK suffix-prefix overlap
        var cjkDedup = TranscriptDeduplicator()
        cjkDedup.recordCommitted("今天我们深入讲解反向传播与梯度下降算法。")
        let cjkOverlap = cjkDedup.deduplicate("梯度下降算法在深度学习训练中非常关键。")
        #expect(cjkOverlap.wasTrimmed)
        #expect(!cjkOverlap.isFullyDuplicate)
        #expect(cjkOverlap.cleanedText == "在深度学习训练中非常关键。")

        // Single short article ("a" / "的") must NOT be falsely stripped
        var shortGuard = TranscriptDeduplicator()
        shortGuard.recordCommitted("This is a")
        let notStripped = shortGuard.deduplicate("a brand new sentence begins")
        #expect(!notStripped.wasTrimmed)
        #expect(notStripped.cleanedText == "a brand new sentence begins")
    }

    @Test @MainActor func appStateEndToEndMidStreamDropReconnectReplayAndDeduplication() async throws {
        let sandbox = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("lc-e2e-reconnect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.reconnect.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("speech-drop.wav")
        try writeSpeechToneWAV(to: audioURL, durationSeconds: 2.5)

        let script = DebugFixtureScript(
            workspaceID: "e2e-reconnect-ws",
            asr: .init(
                events: [
                    .init(
                        afterAudioBytes: 6_400,
                        sentenceID: 1,
                        text: "First sentence before network drop.",
                        beginTimeMS: 0,
                        endTimeMS: 500,
                        sentenceEnd: true
                    )
                ],
                reconnectEvents: [
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "before network drop. Second sentence after recovery.",
                        beginTimeMS: 0,
                        endTimeMS: 900,
                        sentenceEnd: true
                    )
                ],
                dropAfterAudioBytes: 16_000
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(matchContains: "First sentence", translatedText: "断网前的第一句话。"),
                    .init(matchContains: "Second sentence", translatedText: "恢复后的第二句话。")
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("reconnect-script.json")
        try JSONEncoder().encode(script).write(to: scriptURL, options: .atomic)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "4.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                sessionHistoryStore: .default,
                apiUsageStore: APIUsageStore(),
                listeningPreferences: DebugFixtureHarness.defaultUserDefaults,
                credentialsStore: .default,
                speechSessionPolicy: SpeechSessionPolicy(
                    backoffDelays: [.milliseconds(30)],
                    replayChunkInterval: .milliseconds(10)
                ),
                networkMonitorFactory: { MockNetworkPathMonitor() }
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntil(timeout: .seconds(6)) { @MainActor in
                appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(appState.captureError == nil)
            #expect(appState.captionSegments[0].sourceText == "First sentence before network drop.")
            #expect(appState.captionSegments[0].translatedText == "断网前的第一句话。")
            // Overlapping prefix "before network drop." must be stripped cleanly by TranscriptDeduplicator!
            #expect(appState.captionSegments[1].sourceText == "Second sentence after recovery.")
            #expect(appState.captionSegments[1].translatedText == "恢复后的第二句话。")

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.inputLevelDBFS == -96)
        }
    }

    @Test @MainActor func appStateFatalAuthErrorLatchesAndDoesNotRedialDuringContinuousSpeech() async throws {
        let sandbox = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("lc-e2e-fatal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.fatal.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("continuous-speech.wav")
        try writeSpeechToneWAV(to: audioURL, durationSeconds: 2.0)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "2.0"
        ]

        let dialCount = AtomicCounter()
        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                sessionHistoryStore: .default,
                apiUsageStore: APIUsageStore(),
                listeningPreferences: DebugFixtureHarness.defaultUserDefaults,
                credentialsStore: .default,
                speechSessionPolicy: SpeechSessionPolicy(backoffDelays: [.milliseconds(10)]),
                speechProviderFactory: { settings, usageStore, sessionID in
                    _ = dialCount.incrementAndGet()
                    let transport = ControllableWebSocketTransport(
                        connectError: AliyunRealtimeProviderError.authenticationFailed(statusCode: 401)
                    )
                    return AliyunRealtimeSTTProvider(
                        settings: settings,
                        apiKeyLoader: { "test-key" },
                        transport: transport,
                        usageStore: usageStore,
                        sessionID: sessionID
                    )
                },
                networkMonitorFactory: { MockNetworkPathMonitor() }
            )
            appState.aliyunWorkspaceID = "fatal-auth-ws"
            await appState.startSession()

            try await waitUntil(timeout: .seconds(3)) { @MainActor in
                appState.captureError != nil && appState.phase == .manuallyPaused
            }

            // Continue receiving active speech frames for 250ms; AppState must NOT re-dial Aliyun.
            try await Task.sleep(for: .milliseconds(250))
            #expect(dialCount.value == 1)
            #expect(appState.phase == .manuallyPaused)
            #expect(appState.speechSessionState == .idle)
            #expect(appState.captureError?.contains("401") == true)

            // Explicit user resume clears the fatal latch and allows reconnecting.
            appState.resumeSession()
            #expect(appState.phase == .monitoringLocal || appState.phase == .activatingProvider)
            #expect(appState.captureError == nil)
            try await waitUntil(timeout: .seconds(2)) {
                dialCount.value == 2
            }

            await appState.stopSession()
            #expect(appState.phase == .completed)
        }
    }

    @Test func coordinatorFinishDuringReconnectBeginConnectionPreventsZombieWebSocket() async throws {
        let attempt1Transport = ControllableWebSocketTransport()
        let attempt2Transport = ControllableWebSocketTransport()
        let counter = AtomicCounter()
        let beginTaskCount = AtomicCounter()
        let monitor = MockNetworkPathMonitor()

        let settings = AliyunRealtimeSettings(workspaceID: "workspace", region: .singapore)
        let config = SpeechConfiguration(
            provider: .aliyunRealtime,
            sourceLanguage: .english,
            sampleRate: 16_000,
            glossary: []
        )

        final class CoordinatorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: SpeechSessionCoordinator?
            func set(_ c: SpeechSessionCoordinator) { lock.withLock { value = c } }
            func get() -> SpeechSessionCoordinator? { lock.withLock { value } }
        }
        let box = CoordinatorBox()

        let coordinator = SpeechSessionCoordinator(
            timeline: SessionTimeline(audioSessionStartedAt: 0),
            policy: SpeechSessionPolicy(backoffDelays: [.milliseconds(20)]),
            networkMonitor: monitor,
            providerFactory: { settings, usageStore, sessionID in
                let attempt = counter.incrementAndGet()
                let transport = attempt == 1 ? attempt1Transport : attempt2Transport
                return AliyunRealtimeSTTProvider(
                    settings: settings,
                    apiKeyLoader: { "test-key" },
                    transport: transport,
                    usageStore: usageStore,
                    sessionID: sessionID
                )
            },
            onEvent: { event in
                if case .beginProviderTask = event {
                    let count = beginTaskCount.incrementAndGet()
                    if count == 2, let coord = box.get() {
                        // Re-enter requestFinish while beginConnection is suspended at onEvent(.beginProviderTask)!
                        await coord.requestFinish(tailFrame: nil)
                    }
                }
            }
        )
        box.set(coordinator)
        await coordinator.startCommandProcessing()
        await coordinator.activate(settings: settings, configuration: config, preRollData: nil, preRollEndedAt: nil)
        try await waitUntil(timeout: .seconds(2)) { await coordinator.state == .streaming }

        // Trigger disconnect -> reconnect -> beginProviderTask #2 triggers requestFinish mid-suspension.
        await attempt1Transport.failConnection(with: URLError(.networkConnectionLost))
        try await waitUntil(timeout: .seconds(2)) {
            let st = await coordinator.state
            return beginTaskCount.value == 2 && st == .idle
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await coordinator.state == .idle)
        #expect(await attempt2Transport.lastTaskID == nil)
        #expect(await attempt2Transport.wasClosed)
        await coordinator.stopImmediately()
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.withLock { storage }
    }

    @discardableResult
    func incrementAndGet() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}

private final class MockNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (NetworkPathChange) -> Void)?

    func start(onChange: @escaping @Sendable (NetworkPathChange) -> Void) {
        lock.withLock { handler = onChange }
    }

    func stop() {
        lock.withLock { handler = nil }
    }

    func emit(_ change: NetworkPathChange) {
        let current = lock.withLock { handler }
        current?(change)
    }
}

private actor CoordinatorEventCollector {
    private(set) var finalTexts: [String] = []
    private(set) var fatalErrors: [String] = []

    func record(_ event: SpeechSessionCoordinatorEvent) {
        switch event {
        case let .transcript(.final(_, text, _, _)) where !text.isEmpty:
            finalTexts.append(text)
        case let .fatalError(message):
            fatalErrors.append(message)
        default:
            break
        }
    }
}

private actor ControllableWebSocketTransport: AliyunWebSocketTransport {
    private let sendTaskStartedOnRunTask: Bool
    private let hangBinarySend: Bool
    private let hangPing: Bool
    private let binarySendDelay: Duration
    private let connectError: Error?

    private(set) var wasClosed = false
    private(set) var pingCount = 0
    private(set) var lastTaskID: String?
    private(set) var sentBinaryPayloads: [Data] = []
    private var queuedMessages: [String] = []
    private var receiveWaiter: CheckedContinuation<String, Error>?
    private var hangWaiters: [CheckedContinuation<Void, Error>] = []

    var totalBinaryBytes: Int {
        sentBinaryPayloads.reduce(0) { $0 + $1.count }
    }

    init(
        sendTaskStartedOnRunTask: Bool = true,
        hangBinarySend: Bool = false,
        hangPing: Bool = false,
        binarySendDelay: Duration = .zero,
        connectError: Error? = nil
    ) {
        self.sendTaskStartedOnRunTask = sendTaskStartedOnRunTask
        self.hangBinarySend = hangBinarySend
        self.hangPing = hangPing
        self.binarySendDelay = binarySendDelay
        self.connectError = connectError
    }

    func connect(request: URLRequest) async throws {
        if let connectError { throw connectError }
    }

    func send(text: String) async throws {
        guard !wasClosed else { throw URLError(.networkConnectionLost) }
        if let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           let header = root["header"] as? [String: Any],
           let action = header["action"] as? String,
           let taskID = header["task_id"] as? String {
            if action == "run-task" {
                lastTaskID = taskID
                if sendTaskStartedOnRunTask {
                    enqueueRawMessage("{\"header\":{\"task_id\":\"\(taskID)\",\"event\":\"task-started\"},\"payload\":{}}")
                }
            } else if action == "finish-task" {
                enqueueRawMessage("{\"header\":{\"task_id\":\"\(taskID)\",\"event\":\"task-finished\"},\"payload\":{}}")
            }
        }
    }

    func send(data: Data) async throws {
        guard !wasClosed else { throw URLError(.networkConnectionLost) }
        if hangBinarySend {
            try await suspendUntilClosed()
            return
        }
        if binarySendDelay > .zero {
            try await Task.sleep(for: binarySendDelay)
        }
        guard !wasClosed else { throw URLError(.networkConnectionLost) }
        sentBinaryPayloads.append(data)
    }

    func ping() async throws {
        pingCount += 1
        guard !wasClosed else { throw URLError(.networkConnectionLost) }
        if hangPing {
            try await suspendUntilClosed()
        }
    }

    func receive() async throws -> String {
        if !queuedMessages.isEmpty {
            return queuedMessages.removeFirst()
        }
        if wasClosed {
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if !queuedMessages.isEmpty {
                    continuation.resume(returning: queuedMessages.removeFirst())
                } else if wasClosed || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    receiveWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReceiveWaiter() }
        }
    }

    func close() async {
        wasClosed = true
        cancelReceiveWaiter()
        let waiters = hangWaiters
        hangWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }
    }

    func enqueueRawMessage(_ message: String) {
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(returning: message)
        } else {
            queuedMessages.append(message)
        }
    }

    func failConnection(with error: Error) {
        wasClosed = true
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: error)
        }
        let waiters = hangWaiters
        hangWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    private func suspendUntilClosed() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if wasClosed || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    hangWaiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.close() }
        }
    }

    private func cancelReceiveWaiter() {
        if let waiter = receiveWaiter {
            receiveWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }
}

private func resultJSON(
    taskID: String,
    sentenceID: Int,
    text: String,
    beginTimeMS: Int,
    endTimeMS: Int,
    sentenceEnd: Bool
) -> String {
    """
    {"header":{"task_id":"\(taskID)","event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":\(sentenceID),"text":"\(text)","begin_time":\(beginTimeMS),"end_time":\(endTimeMS),"sentence_end":\(sentenceEnd)}}}}
    """
}

private func writeSpeechToneWAV(to url: URL, durationSeconds: Double, sampleRate: Double = 16_000) throws {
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
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalSamples))!
    buffer.frameLength = AVAudioFrameCount(totalSamples)
    let channel = buffer.floatChannelData![0]
    for i in 0..<totalSamples {
        let t = Double(i) / sampleRate
        channel[i] = 0.25 * Float(sin(2.0 * Double.pi * 520.0 * t))
    }
    try file.write(from: buffer)
}

private func waitUntil(
    timeout: Duration,
    predicate: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() {
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await predicate(), "Timed out after \(timeout)")
}
