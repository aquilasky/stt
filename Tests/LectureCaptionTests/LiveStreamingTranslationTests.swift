@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import LectureCaption

@Suite(.serialized)
struct LiveStreamingTranslationTests {
    @Test @MainActor func sourcePipelineZeroDifferenceWithOrWithoutLiveTranslation() async throws {
        let events: [TranscriptEvent] = [
            .partial(providerSentenceID: "s1", text: "Today we", startedAt: 0.2),
            .partial(providerSentenceID: "s1", text: "Today we study gradient", startedAt: 0.2),
            .final(providerSentenceID: "s1", text: "Today we study gradient descent.", startedAt: 0.2, endedAt: 1.8),
            .partial(providerSentenceID: "s2", text: "It converges", startedAt: 2.0),
            .final(providerSentenceID: "s2", text: "It converges quickly.", startedAt: 2.0, endedAt: 3.1)
        ]

        // Baseline: pure TranscriptStabilizer without any translation coordinator.
        var baselineStabilizer = TranscriptStabilizer()
        var baselineSnapshots: [[CaptionSegment]] = []
        for event in events {
            baselineSnapshots.append(baselineStabilizer.apply(event))
        }

        // Live translation path observing snapshots while streaming drafts + finals.
        var liveStabilizer = TranscriptStabilizer()
        let provider = ControlledStreamingProvider(defaultChunks: ["实时", "译文"], chunkDelay: .milliseconds(10))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(15),
            onEvent: { event in
                await collector.append(event)
            }
        )

        var liveSnapshots: [[CaptionSegment]] = []
        for event in events {
            let snapshot = liveStabilizer.apply(event)
            liveSnapshots.append(snapshot)
            _ = await coordinator.observe(
                segments: snapshot,
                context: defaultContextSnapshot()
            )
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = await coordinator.drain(timeout: .seconds(2))

        // Every intermediate and final snapshot must match 100% in source fields & commit timing.
        #expect(liveSnapshots.count == baselineSnapshots.count)
        for (baseline, live) in zip(baselineSnapshots, liveSnapshots) {
            #expect(live.count == baseline.count)
            for (b, l) in zip(baseline, live) {
                #expect(l.sequence == b.sequence)
                #expect(l.sourceText == b.sourceText)
                #expect(l.startedAt == b.startedAt)
                #expect(l.endedAt == b.endedAt)
                #expect(l.state == b.state)
            }
        }

        let emittedEvents = await collector.events
        #expect(emittedEvents.contains {
            if case .draftUpdated = $0 { return true }
            return false
        })
    }

    @Test func partialDebounceSkipsRapidRevisionsAndTranslatesAfterStabilityWindow() async throws {
        let provider = ControlledStreamingProvider(defaultChunks: ["梯度", "下降"], chunkDelay: .milliseconds(5))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(80),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()

        // Rapid partial updates faster than 80ms debounce must not trigger requests.
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Grad", startedAt: 0, state: .provisional)],
            context: context
        )
        try await Task.sleep(for: .milliseconds(25))
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Gradient", startedAt: 0, state: .provisional)],
            context: context
        )
        try await Task.sleep(for: .milliseconds(25))
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Gradient descent", startedAt: 0, state: .provisional)],
            context: context
        )

        #expect(await provider.receivedSourceTexts.isEmpty)

        // Wait past debounce window + streaming completion.
        try await waitUntilAsync(timeout: .seconds(2), description: "stabilized partial translated") {
            let events = await collector.events
            return events.contains {
                if case let .draftUpdated(id, draft) = $0 {
                    return id == segmentID && draft.text == "梯度下降" && !draft.isAwaitingFirstToken
                }
                return false
            }
        }

        // Only the stabilized 3rd revision should have invoked the provider.
        #expect(await provider.receivedSourceTexts == ["Gradient descent"])
    }

    @Test func monotonicRevisionCancelsStaleStreamAndDiscardsLateTokens() async throws {
        let provider = StaleTokenStreamingProvider()
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()

        // Revision 1 starts and blocks mid-stream.
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Old partial", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "revision 1 stream started") {
            await provider.startedCount == 1
        }

        // Revision 2 supersedes revision 1 immediately.
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "New partial", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "revision 2 stream completed") {
            let events = await collector.events
            return events.contains {
                if case let .draftUpdated(id, draft) = $0 {
                    return id == segmentID && draft.text == "新草稿"
                }
                return false
            }
        }

        // Even if revision 1's callback emits a rogue late token, it must be strictly discarded.
        await provider.emitRogueTokenFromFirstStream("过期旧译文")
        try await Task.sleep(for: .milliseconds(30))

        #expect(await provider.firstStreamWasCancelled)
        let drafts = await collector.draftTexts(for: segmentID)
        #expect(!drafts.contains("过期旧译文"))
        #expect(drafts.last == "新草稿")
    }

    @Test func exactMatchCompletedPartialDraftPromotesWithZeroExtraAPICall() async throws {
        let provider = ControlledStreamingProvider(defaultChunks: ["完全匹配", "的译文。"], chunkDelay: .milliseconds(5))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()
        let text = "Exact match sentence."

        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: text, startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "partial stream completes before final") {
            let events = await collector.events
            return events.contains {
                if case let .draftUpdated(id, draft) = $0 {
                    return id == segmentID && draft.text == "完全匹配的译文。"
                }
                return false
            }
        }

        let immediate = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: text, startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        #expect(immediate == [.finalTranslated(segmentID: segmentID, text: "完全匹配的译文。")])
        #expect(await provider.receivedSourceTexts.count == 1)
    }

    @Test func exactMatchInFlightPartialIsAdoptedAndFallsBackOnceOnFailure() async throws {
        let context = defaultContextSnapshot()

        // Case A: Adopted in-flight stream succeeds -> 0 extra API calls.
        let adoptSuccessProvider = GateControlledStreamingProvider(outcomes: [
            .success(chunks: ["采纳", "成功。"])
        ])
        let successCollector = LiveEventCollector()
        let successCoordinator = LiveTranslationCoordinator(
            provider: adoptSuccessProvider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await successCollector.append(event)
            }
        )
        let segA = UUID()
        _ = await successCoordinator.observe(
            segments: [CaptionSegment(id: segA, sequence: 0, sourceText: "Same text in flight.", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "partial stream entered in-flight state") {
            await adoptSuccessProvider.startedCount == 1
        }

        let immediateAdopt = await successCoordinator.observe(
            segments: [CaptionSegment(id: segA, sequence: 0, sourceText: "Same text in flight.", startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        #expect(immediateAdopt == [.finalStarted(segmentID: segA)])

        await adoptSuccessProvider.releaseNext()
        let drainedA = await successCoordinator.drain(timeout: .seconds(2))
        #expect(drainedA)
        #expect(await adoptSuccessProvider.startedCount == 1)
        #expect(await successCollector.events.contains(.finalTranslated(segmentID: segA, text: "采纳成功。")))

        // Case B: Adopted in-flight stream fails -> falls back once to authoritative final stream.
        let adoptFallbackProvider = GateControlledStreamingProvider(outcomes: [
            .failure(DeepSeekTranslationError.requestFailed(statusCode: 502)),
            .success(chunks: ["兜底终译成功。"])
        ])
        let fallbackCollector = LiveEventCollector()
        let fallbackCoordinator = LiveTranslationCoordinator(
            provider: adoptFallbackProvider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await fallbackCollector.append(event)
            }
        )
        let segB = UUID()
        _ = await fallbackCoordinator.observe(
            segments: [CaptionSegment(id: segB, sequence: 0, sourceText: "Same text fails first.", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "fallback test partial stream started") {
            await adoptFallbackProvider.startedCount == 1
        }

        _ = await fallbackCoordinator.observe(
            segments: [CaptionSegment(id: segB, sequence: 0, sourceText: "Same text fails first.", startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        await adoptFallbackProvider.releaseNext()
        try await waitUntilAsync(timeout: .seconds(2), description: "authoritative final fallback started") {
            await adoptFallbackProvider.startedCount == 2
        }
        await adoptFallbackProvider.releaseNext()

        let drainedB = await fallbackCoordinator.drain(timeout: .seconds(2))
        #expect(drainedB)
        #expect(await adoptFallbackProvider.startedCount == 2)
        #expect(await fallbackCollector.events.contains(.finalTranslated(segmentID: segB, text: "兜底终译成功。")))
    }

    @Test func changedFinalTextDiscardsPartialDraftAndStreamsAuthoritativeTranslation() async throws {
        let provider = ControlledStreamingProvider(
            responsesBySource: [
                "We study gradient": ["我们学习", "梯度"],
                "We study gradient descent.": ["我们学习", "梯度下降。"]
            ],
            chunkDelay: .milliseconds(5)
        )
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()

        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "We study gradient", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "partial completed") {
            await collector.draftTexts(for: segmentID).contains("我们学习梯度")
        }

        let immediate = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "We study gradient descent.", startedAt: 0, endedAt: 1.5, state: .committed)],
            context: context
        )
        #expect(immediate.contains(.finalStarted(segmentID: segmentID)))
        #expect(immediate.contains {
            if case let .draftUpdated(id, draft) = $0 {
                return id == segmentID && draft.isAwaitingFirstToken && draft.text.isEmpty
            }
            return false
        })

        let drained = await coordinator.drain(timeout: .seconds(2))
        #expect(drained)
        #expect(await provider.receivedSourceTexts == ["We study gradient", "We study gradient descent."])
        #expect(await collector.events.contains(.finalTranslated(segmentID: segmentID, text: "我们学习梯度下降。")))
    }

    @Test func partialFailureIsIsolatedAndDoesNotBlockFinalTranslation() async throws {
        let provider = SelectiveFailStreamingProvider(failingSources: ["Unstable partial"])
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()

        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Unstable partial", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "partial failure cleared draft") {
            await collector.events.contains(.draftCleared(segmentID: segmentID))
        }
        #expect(!(await collector.events.contains(.finalFailed(segmentID: segmentID))))

        // Final translation for the same segment must still succeed cleanly.
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Confirmed final text.", startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        let drained = await coordinator.drain(timeout: .seconds(2))
        #expect(drained)
        #expect(await collector.events.contains(.finalTranslated(segmentID: segmentID, text: "正式译文：Confirmed final text.")))
    }

    @Test func nonCancelledCancellationErrorDuringFinalEmitsFinalFailedAndNeverSticksTranslating() async throws {
        let context = defaultContextSnapshot()

        // Case 1: Direct final stream receives a transport-thrown CancellationError while task is NOT cancelled.
        let directProvider = GateControlledStreamingProvider(outcomes: [
            .failure(CancellationError())
        ])
        let directCollector = LiveEventCollector()
        let directCoordinator = LiveTranslationCoordinator(
            provider: directProvider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await directCollector.append(event)
            }
        )
        let segDirect = UUID()
        _ = await directCoordinator.observe(
            segments: [CaptionSegment(id: segDirect, sequence: 0, sourceText: "Direct transport cancel.", startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "direct final started") {
            await directProvider.startedCount == 1
        }
        await directProvider.releaseNext()
        #expect(await directCoordinator.drain(timeout: .seconds(2)))
        #expect(await directCollector.events.contains(.finalFailed(segmentID: segDirect)))

        // Case 2: Adopted in-flight stream receives a transport-thrown CancellationError while not cancelled ->
        // falls back once to authoritative final, and if that also throws CancellationError, emits `.finalFailed`.
        let adoptedProvider = GateControlledStreamingProvider(outcomes: [
            .failure(CancellationError()),
            .failure(CancellationError())
        ])
        let adoptedCollector = LiveEventCollector()
        let adoptedCoordinator = LiveTranslationCoordinator(
            provider: adoptedProvider,
            partialDebounceInterval: .milliseconds(10),
            onEvent: { event in
                await adoptedCollector.append(event)
            }
        )
        let segAdopted = UUID()
        _ = await adoptedCoordinator.observe(
            segments: [CaptionSegment(id: segAdopted, sequence: 0, sourceText: "Adopted transport cancel.", startedAt: 0, state: .provisional)],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "adopted partial started") {
            await adoptedProvider.startedCount == 1
        }
        _ = await adoptedCoordinator.observe(
            segments: [CaptionSegment(id: segAdopted, sequence: 0, sourceText: "Adopted transport cancel.", startedAt: 0, endedAt: 1, state: .committed)],
            context: context
        )
        await adoptedProvider.releaseNext()
        try await waitUntilAsync(timeout: .seconds(2), description: "adopted fallback started") {
            await adoptedProvider.startedCount == 2
        }
        await adoptedProvider.releaseNext()
        #expect(await adoptedCoordinator.drain(timeout: .seconds(2)))
        #expect(await adoptedCollector.events.contains(.finalFailed(segmentID: segAdopted)))
    }

    @Test func deepSeekSSEStreamingParsesChunksThrottlesUIAndSkipsUsageOnCancel() async throws {
        let chunks = ["今", "天", "我", "们", "学", "习", "梯", "度", "下", "降", "。"]
        let usage = DeepSeekTokenUsage(
            promptTokens: 120,
            cacheHitTokens: 40,
            cacheMissTokens: 80,
            completionTokens: 22,
            totalTokens: 142
        )
        let sseTransport = ScriptedSSEDeepSeekTransport(
            chunks: chunks,
            chunkDelay: .milliseconds(15),
            usage: usage
        )
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5),
                streamUIThrottleInterval: .milliseconds(85)
            ),
            apiKeyLoader: { "test-key" },
            transport: sseTransport
        )

        let emitted = PartialTextRecorder()
        let result = try await provider.streamTranslate(makeTranslationRequest(source: "Today we study gradient descent.")) { text in
            await emitted.record(text)
        }

        // Verify SSE request body contract.
        let capturedRequest = try #require(await sseTransport.requests.first)
        let body = try #require(capturedRequest.httpBody)
        let root = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(root["stream"] as? Bool == true)
        #expect((root["thinking"] as? [String: String])?["type"] == "disabled")
        #expect((root["stream_options"] as? [String: Bool])?["include_usage"] == true)

        // Verify UI throttling coalesced 11 raw chunks into strictly fewer updates, ending with full text.
        let updates = await emitted.texts
        #expect(updates.count >= 2)
        #expect(updates.count < chunks.count)
        #expect(updates.first == "今")
        #expect(updates.last == "今天我们学习梯度下降。")
        #expect(result.text == "今天我们学习梯度下降。")
        #expect(result.usage?.tokens == usage)
        #expect(result.usageError == nil)

        // Verify cancelled stream before usage chunk never fabricates usage or reports usageError.
        let sandbox = try makeSandboxDirectory(name: "sse-cancel-usage")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let usageStore = APIUsageStore(fileURL: sandbox.appendingPathComponent("APIUsage.json"))
        let slowCancelTransport = ScriptedSSEDeepSeekTransport(
            chunks: ["半", "截", "流"],
            chunkDelay: .milliseconds(120),
            usage: usage
        )
        let cancelProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(5),
                streamUIThrottleInterval: .zero
            ),
            apiKeyLoader: { "test-key" },
            transport: slowCancelTransport
        )
        let cancelCoordinator = LiveTranslationCoordinator(
            provider: cancelProvider,
            usageStore: usageStore,
            sessionID: UUID(),
            partialDebounceInterval: .milliseconds(5)
        )
        let segID = UUID()
        _ = await cancelCoordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: "Cancel mid stream", startedAt: 0, state: .provisional)],
            context: defaultContextSnapshot()
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "sse stream started before cancel") {
            await slowCancelTransport.requests.count == 1
        }
        await cancelCoordinator.cancelAll()
        await usageStore.flush()
        let records = try await usageStore.snapshot()
        #expect(records.isEmpty)
    }

    @Test @MainActor func zeroJumpHeightLockPlaceholderAndFloatingModesWorkCleanly() async throws {
        let segID = UUID()
        let provisionalNoDraft = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial", startedAt: 0, state: .provisional)
        let awaitingDraft = LiveTranslationDraft(text: "", sourceText: "Partial", isAwaitingFirstToken: true, revision: 1)
        let streamingDraft = LiveTranslationDraft(text: "正在流式生成的译文", sourceText: "Partial", isAwaitingFirstToken: false, revision: 1)
        let translatingSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", startedAt: 0, endedAt: 1, state: .translating)
        let completedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: "最终译文。", startedAt: 0, endedAt: 1, state: .completed)
        let failedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: nil, startedAt: 0, endedAt: 1, state: .translationFailed)

        var lock = CaptionHeightLockState()
        #expect(!CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: nil))
        #expect(CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: awaitingDraft))
        #expect(CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: streamingDraft))
        #expect(CaptionHeightLockState.isLocked(segment: translatingSegment, liveDraft: nil))
        #expect(!CaptionHeightLockState.isLocked(segment: completedSegment, liveDraft: nil))
        #expect(!CaptionHeightLockState.isLocked(segment: failedSegment, liveDraft: nil))

        // Height grows to 92pt while streaming, then revision shrinks natural height to 52pt -> lock holds 92pt.
        lock.update(measuredHeight: 52, isLocked: true)
        lock.update(measuredHeight: 92, isLocked: true)
        lock.update(measuredHeight: 52, isLocked: true)
        #expect(lock.maxReachedHeight == 92)

        // Settling to completed releases lock immediately.
        lock.resetIfUnlocked(isLocked: CaptionHeightLockState.isLocked(segment: completedSegment, liveDraft: nil))
        #expect(lock.maxReachedHeight == 0)

        // CaptionPreviewSegmentView placeholder vs live draft state flags.
        let awaitingRow = CaptionPreviewSegmentView(
            segment: provisionalNoDraft,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .provisional,
            liveDraft: awaitingDraft,
            onRetryTranslation: nil
        )
        #expect(awaitingRow.showsAwaitingPlaceholder)
        #expect(!awaitingRow.showsLiveDraftText)

        let streamingRow = CaptionPreviewSegmentView(
            segment: provisionalNoDraft,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .provisional,
            liveDraft: streamingDraft,
            onRetryTranslation: nil
        )
        #expect(!streamingRow.showsAwaitingPlaceholder)
        #expect(streamingRow.showsLiveDraftText)

        // FloatingCaptionDisplayMode.translationOnly includes active live draft & tracks scroll text.
        let drafts = [segID: streamingDraft]
        let visibleInTranslationOnly = FloatingCaptionDisplayMode.translationOnly.visibleSegments(
            from: [provisionalNoDraft],
            liveDrafts: drafts
        )
        #expect(visibleInTranslationOnly.map(\.id) == [segID])
        let scrollRequest = FloatingCaptionScrollRequest(
            segments: [provisionalNoDraft],
            liveDrafts: drafts,
            mode: .translationOnly,
            fontSize: 20,
            viewportSize: CGSize(width: 500, height: 180)
        )
        #expect(scrollRequest?.visibleText == ["正在流式生成的译文"])
    }

    @Test @MainActor func fullE2ESilentWAVWithSSEStreamsPartialDraftAndPersistsOnlyAuthoritativeFinals() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-live-sse")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.live.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-sse.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 1.6)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "live-sse-ws",
            asr: .init(
                events: [
                    // Partial arrives early and stays unchanged for ~250ms before exact-match final arrives.
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Streaming translation reduces latency.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    .init(
                        afterAudioBytes: 3_200,
                        delayMS: 240,
                        sentenceID: 1,
                        text: "Streaming translation reduces latency.",
                        beginTimeMS: 0,
                        endTimeMS: 1_000,
                        sentenceEnd: true
                    ),
                    // Second sentence changes between partial and final.
                    .init(
                        afterAudioBytes: 6_400,
                        sentenceID: 2,
                        text: "Zero jump rendering",
                        beginTimeMS: 1_050,
                        sentenceEnd: false
                    ),
                    .init(
                        afterAudioBytes: 6_400,
                        delayMS: 220,
                        sentenceID: 2,
                        text: "Zero jump rendering keeps subtitles steady.",
                        beginTimeMS: 1_050,
                        endTimeMS: 1_600,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "Streaming translation",
                        translatedText: "流式翻译降低了阅读延迟。",
                        streamChunks: ["流式翻译", "降低了", "阅读延迟。"],
                        chunkDelayMS: 15,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 50,
                            cacheHitTokens: 10,
                            cacheMissTokens: 40,
                            completionTokens: 12,
                            totalTokens: 62
                        )
                    ),
                    .init(
                        matchContains: "Zero jump rendering keeps",
                        translatedText: "防跳动渲染让字幕保持稳定。",
                        streamChunks: ["防跳动渲染", "让字幕", "保持稳定。"],
                        chunkDelayMS: 15,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 60,
                            cacheHitTokens: 20,
                            cacheMissTokens: 40,
                            completionTokens: 14,
                            totalTokens: 74
                        )
                    ),
                    .init(
                        matchContains: "Zero jump rendering",
                        translatedText: "防跳动渲染草稿",
                        streamChunks: ["防跳动", "渲染草稿"],
                        chunkDelayMS: 10,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 40,
                            cacheHitTokens: 10,
                            cacheMissTokens: 30,
                            completionTokens: 8,
                            totalTokens: 48
                        )
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("live-sse-script.json")
        try writeFixtureScript(script, to: scriptURL)

        let env = [
            DebugFixtureHarness.storageDirKey: storageDir.path,
            DebugFixtureHarness.defaultsSuiteKey: defaultsSuite,
            DebugFixtureHarness.audioFileKey: audioURL.path,
            DebugFixtureHarness.audioSpeedKey: "2.0",
            DebugFixtureHarness.fixtureScriptKey: scriptURL.path
        ]

        try await DebugFixtureHarness.withEnvironment(env) {
            let appState = AppState(
                partialTranslationDebounce: .milliseconds(35),
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            var observedProvisionalDraft = false
            try await waitUntilMainActor(timeout: .seconds(5), description: "observed live draft before completion") {
                if let first = appState.captionSegments.first,
                   first.state == .provisional,
                   let draft = appState.liveTranslationDrafts[first.id],
                   !draft.text.isEmpty {
                    observedProvisionalDraft = true
                    // Partial draft must never mutate CaptionSegment.translatedText or state!
                    #expect(first.translatedText == nil)
                }
                return appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(observedProvisionalDraft)
            #expect(appState.captionSegments[0].translatedText == "流式翻译降低了阅读延迟。")
            #expect(appState.captionSegments[1].translatedText == "防跳动渲染让字幕保持稳定。")
            #expect(appState.liveTranslationDrafts.isEmpty)

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.liveTranslationDrafts.isEmpty)

            // Verify Sessions.sqlite contains ONLY authoritative completed finals (never partial drafts).
            let sessionsURL = storageDir.appendingPathComponent("Sessions.sqlite")
            #expect(FileManager.default.fileExists(atPath: sessionsURL.path))
            let store = LocalSessionHistoryStore(fileURL: sessionsURL)
            let saved = try #require(store.load().first)
            #expect(saved.segments.count == 2)
            #expect(saved.segments.map(\.translatedText) == [
                "流式翻译降低了阅读延迟。",
                "防跳动渲染让字幕保持稳定。"
            ])
            #expect(saved.segments.allSatisfy { $0.state == .completed })
            #expect(try store.search(query: "防跳动渲染草稿").isEmpty)

            // Verify usage persisted for actual completed requests.
            await appState.apiUsageStore.flush()
            let usageURL = storageDir.appendingPathComponent("APIUsage.json")
            let persistedUsage = try await APIUsageStore(fileURL: usageURL).snapshot()
            let translationRecords = persistedUsage.filter {
                if case .translation = $0.metrics { return true }
                return false
            }
            #expect(translationRecords.count >= 2)
        }
    }
}

private actor LiveEventCollector {
    private(set) var events: [LiveTranslationEvent] = []

    func append(_ event: LiveTranslationEvent) {
        events.append(event)
    }

    func draftTexts(for segmentID: UUID) -> [String] {
        events.compactMap { event in
            if case let .draftUpdated(id, draft) = event, id == segmentID, !draft.text.isEmpty {
                return draft.text
            }
            return nil
        }
    }
}

private actor PartialTextRecorder {
    private(set) var texts: [String] = []

    func record(_ text: String) {
        texts.append(text)
    }
}

private actor ControlledStreamingProvider: TranslationProvider {
    private let defaultChunks: [String]
    private let responsesBySource: [String: [String]]
    private let chunkDelay: Duration
    private(set) var receivedSourceTexts: [String] = []

    init(
        defaultChunks: [String] = ["译文"],
        responsesBySource: [String: [String]] = [:],
        chunkDelay: Duration = .zero
    ) {
        self.defaultChunks = defaultChunks
        self.responsesBySource = responsesBySource
        self.chunkDelay = chunkDelay
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await streamTranslate(request) { _ in }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        receivedSourceTexts.append(request.sourceText)
        let chunks = responsesBySource[request.sourceText] ?? defaultChunks
        var accumulated = ""
        for chunk in chunks {
            if chunkDelay > .zero {
                try await Task.sleep(for: chunkDelay)
            }
            try Task.checkCancellation()
            accumulated.append(chunk)
            await onPartialText(accumulated)
        }
        return TranslationResult(text: accumulated)
    }
}

private actor StaleTokenStreamingProvider: TranslationProvider {
    private(set) var startedCount = 0
    private(set) var firstStreamWasCancelled = false
    private var firstCallback: (@Sendable (String) async -> Void)?

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        TranslationResult(text: "unused")
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        startedCount += 1
        let attempt = startedCount
        if attempt == 1 {
            firstCallback = onPartialText
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                firstStreamWasCancelled = true
                throw error
            }
            return TranslationResult(text: "过期旧译文")
        }
        await onPartialText("新草稿")
        return TranslationResult(text: "新草稿")
    }

    func emitRogueTokenFromFirstStream(_ text: String) async {
        await firstCallback?(text)
    }
}

private actor GateControlledStreamingProvider: TranslationProvider {
    enum Outcome: Sendable {
        case success(chunks: [String])
        case failure(any Error & Sendable)
    }

    private var outcomes: [Outcome]
    private(set) var startedCount = 0
    private var waiters: [CheckedContinuation<Void, Error>] = []

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func releaseNext() {
        guard !waiters.isEmpty else { return }
        let continuation = waiters.removeFirst()
        continuation.resume()
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await streamTranslate(request) { _ in }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        startedCount += 1
        let outcome = outcomes.isEmpty ? Outcome.success(chunks: ["默认"]) : outcomes.removeFirst()
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
        try Task.checkCancellation()
        switch outcome {
        case let .success(chunks):
            var accumulated = ""
            for chunk in chunks {
                accumulated.append(chunk)
                await onPartialText(accumulated)
            }
            return TranslationResult(text: accumulated)
        case let .failure(error):
            throw error
        }
    }
}

private actor SelectiveFailStreamingProvider: TranslationProvider {
    private let failingSources: Set<String>

    init(failingSources: Set<String>) {
        self.failingSources = failingSources
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await streamTranslate(request) { _ in }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        if failingSources.contains(request.sourceText) {
            throw DeepSeekTranslationError.requestFailed(statusCode: 500)
        }
        let text = "正式译文：\(request.sourceText)"
        await onPartialText(text)
        return TranslationResult(text: text)
    }
}

private actor ScriptedSSEDeepSeekTransport: DeepSeekHTTPTransport {
    private let chunks: [String]
    private let chunkDelay: Duration
    private let usage: DeepSeekTokenUsage
    private(set) var requests: [URLRequest] = []

    init(chunks: [String], chunkDelay: Duration, usage: DeepSeekTokenUsage) {
        self.chunks = chunks
        self.chunkDelay = chunkDelay
        self.usage = usage
    }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        throw DeepSeekTranslationError.invalidResponse
    }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        requests.append(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let chunks = self.chunks
        let delay = self.chunkDelay
        let usage = self.usage
        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                for (index, chunk) in chunks.enumerated() {
                    if delay > .zero && index > 0 {
                        do {
                            try await Task.sleep(for: delay)
                        } catch {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                    }
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(#"data: {"choices":[{"delta":{"content":"\#(chunk)"}}]}"#)
                }
                let usageJSON = #"data: {"choices":[],"usage":{"prompt_tokens":\#(usage.promptTokens),"prompt_cache_hit_tokens":\#(usage.cacheHitTokens),"prompt_cache_miss_tokens":\#(usage.cacheMissTokens),"completion_tokens":\#(usage.completionTokens),"total_tokens":\#(usage.totalTokens)}}"#
                continuation.yield(usageJSON)
                continuation.yield("data: [DONE]")
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (lineStream, response)
    }
}

private func defaultContextSnapshot() -> LiveTranslationContextSnapshot {
    LiveTranslationContextSnapshot(
        courseName: "Machine Learning",
        topic: "Streaming Translation",
        glossary: [GlossaryEntry(source: "gradient descent", target: "梯度下降")],
        sourceLanguage: .english,
        targetLanguage: .simplifiedChinese
    )
}

private func makeTranslationRequest(source: String) -> TranslationRequest {
    TranslationRequest(
        segmentID: UUID(),
        sourceText: source,
        recentContext: [],
        courseName: "Machine Learning",
        topic: "Optimization",
        glossary: [],
        sourceLanguage: .english,
        targetLanguage: .simplifiedChinese
    )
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

private func waitUntilAsync(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    description: String,
    condition: @Sendable () async -> Bool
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

@MainActor
private func waitUntilMainActor(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(15),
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
