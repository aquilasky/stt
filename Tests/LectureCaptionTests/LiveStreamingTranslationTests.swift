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

        // Commit-driven SSE path observing snapshots.
        var liveStabilizer = TranscriptStabilizer()
        let provider = ControlledStreamingProvider(defaultChunks: ["实时", "译文"], chunkDelay: .milliseconds(10))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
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
            try await Task.sleep(for: .milliseconds(20))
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

        // Strictly 1 LLM call per committed sentence (0 calls for provisional updates).
        #expect(await provider.receivedSourceTexts == [
            "Today we study gradient descent.",
            "It converges quickly."
        ])
        let emittedEvents = await collector.events
        #expect(emittedEvents.contains {
            if case .draftUpdated = $0 { return true }
            return false
        })
    }

    @Test func provisionalUpdatesMakeZeroLLMApiCallsUntilCommitted() async throws {
        let provider = ControlledStreamingProvider(defaultChunks: ["梯度", "下降", "收敛。"], chunkDelay: .milliseconds(5))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segmentID = UUID()
        let context = defaultContextSnapshot()

        // Multiple provisional revisions over an extended duration must produce 0 translation API calls and 0 events.
        for text in ["Grad", "Gradient", "Gradient descent", "Gradient descent converges"] {
            let immediate = await coordinator.observe(
                segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: text, startedAt: 0, state: .provisional)],
                context: context
            )
            #expect(immediate.isEmpty)
            try await Task.sleep(for: .milliseconds(80))
        }

        #expect(await provider.receivedSourceTexts.isEmpty)
        #expect(await collector.events.isEmpty)

        // The moment the segment commits, exactly 1 authoritative SSE stream runs.
        let immediateOnCommit = await coordinator.observe(
            segments: [CaptionSegment(id: segmentID, sequence: 0, sourceText: "Gradient descent converges.", startedAt: 0, endedAt: 1.5, state: .committed)],
            context: context
        )
        #expect(immediateOnCommit.contains(.finalStarted(segmentID: segmentID)))
        #expect(immediateOnCommit.contains {
            if case let .draftUpdated(id, draft) = $0 {
                return id == segmentID && draft.isAwaitingFirstToken && draft.text.isEmpty
            }
            return false
        })

        #expect(await coordinator.drain(timeout: .seconds(2)))
        #expect(await provider.receivedSourceTexts == ["Gradient descent converges."])
        #expect(await collector.events.contains(.finalTranslated(segmentID: segmentID, text: "梯度下降收敛。")))
    }

    @Test @MainActor func zeroRevertToEllipsisInvariantAcrossStreamingAndTransientRetry() async throws {
        // Verify coordinator + AppState NEVER revert visible draft text back to "" / isAwaitingFirstToken: true.
        let transport = TransientMidStreamRetryTransport(
            firstAttemptChunks: ["今天", "我们"],
            secondAttemptChunks: ["今天", "我们", "学习", "梯度下降。"],
            usage: DeepSeekTokenUsage(
                promptTokens: 80,
                cacheHitTokens: 20,
                cacheMissTokens: 60,
                completionTokens: 16,
                totalTokens: 96
            )
        )
        let provider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(20),
                streamUIThrottleInterval: .zero
            ),
            apiKeyLoader: { "test-key" },
            transport: transport
        )

        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segID = UUID()
        let immediate = await coordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, endedAt: 1.5, state: .committed)],
            context: defaultContextSnapshot()
        )
        for event in immediate {
            await collector.append(event)
        }

        #expect(await coordinator.drain(timeout: .seconds(2)))

        let allEvents = await collector.events
        var sawNonEmptyToken = false
        var awaitingCount = 0
        for event in allEvents {
            if case let .draftUpdated(id, draft) = event, id == segID {
                if draft.isAwaitingFirstToken || draft.text.isEmpty {
                    awaitingCount += 1
                    // Once ANY visible token has arrived, we must NEVER flash back to `…` / empty text!
                    #expect(!sawNonEmptyToken, "Draft reverted back to empty/ellipsis after visible tokens arrived")
                } else {
                    sawNonEmptyToken = true
                }
            }
        }
        #expect(awaitingCount == 1)
        #expect(sawNonEmptyToken)
        #expect(allEvents.contains(.finalTranslated(segmentID: segID, text: "今天我们学习梯度下降。")))

        // Also verify AppState.applyLiveTranslationEvent directly refuses overwriting non-empty draft with empty draft.
        let sandbox = try makeSandboxDirectory(name: "zero-revert-appstate")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let defaultsSuite = "com.lecturecaption.zerorevert.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let state = AppState(
            sessionHistoryStore: LocalSessionHistoryStore(fileURL: sandbox.appendingPathComponent("Sessions.sqlite")),
            apiUsageStore: APIUsageStore(fileURL: sandbox.appendingPathComponent("APIUsage.json")),
            listeningPreferences: try #require(UserDefaults(suiteName: defaultsSuite)),
            credentialsStore: LocalCredentialsStore(fileURL: sandbox.appendingPathComponent("LocalCredentials.json"))
        )
        let segment = CaptionSegment(id: segID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, endedAt: 1.5, state: .translating)
        state.captionSegments = [segment]

        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: segID,
            draft: LiveTranslationDraft(text: "", sourceText: segment.sourceText, isAwaitingFirstToken: true, revision: 1)
        ))
        #expect(state.liveTranslationDrafts[segID]?.isAwaitingFirstToken == true)

        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: segID,
            draft: LiveTranslationDraft(text: "今天我们", sourceText: segment.sourceText, isAwaitingFirstToken: false, revision: 1)
        ))
        #expect(state.liveTranslationDrafts[segID]?.text == "今天我们")

        // Attempting to push an empty awaiting draft afterwards MUST be ignored.
        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: segID,
            draft: LiveTranslationDraft(text: "", sourceText: segment.sourceText, isAwaitingFirstToken: true, revision: 2)
        ))
        #expect(state.liveTranslationDrafts[segID]?.text == "今天我们")
        #expect(state.liveTranslationDrafts[segID]?.isAwaitingFirstToken == false)
    }

    @Test func dynamicRecentContextIncludesPreviousTranslationAndManualRetryRecovers() async throws {
        let contextStore = DynamicContextBox()
        let provider = ContextCapturingStreamingProvider(failingOnceFor: "Second sentence.")
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            contextResolver: { segmentID in
                await contextStore.context(for: segmentID)
            },
            onEvent: { event in
                await collector.append(event)
                if case let .finalTranslated(id, text) = event {
                    await contextStore.recordTranslation(segmentID: id, text: text)
                }
            }
        )

        let seg1 = CaptionSegment(sequence: 0, sourceText: "First sentence.", startedAt: 0, endedAt: 1, state: .committed)
        let seg2 = CaptionSegment(sequence: 1, sourceText: "Second sentence.", startedAt: 1, endedAt: 2, state: .committed)
        await contextStore.setSegments([seg1, seg2])

        _ = await coordinator.observe(segments: [seg1, seg2], context: defaultContextSnapshot())
        #expect(await coordinator.drain(timeout: .seconds(2)))

        // Seg 1 succeeded; Seg 2 dynamically received Seg 1's completed translation in recentContext, then failed once.
        let capturedRequests = await provider.capturedRequests
        #expect(capturedRequests.count == 2)
        #expect(capturedRequests[1].recentContext.map(\.translatedText) == ["译：First sentence."])
        #expect(await collector.events.contains(.finalFailed(segmentID: seg2.id)))

        // Manual retry succeeds on the second attempt.
        let retryEvent = await coordinator.enqueueFinalRetry(TranslationRequest(
            segmentID: seg2.id,
            sourceText: seg2.sourceText,
            recentContext: [],
            courseName: "ML",
            topic: "Opt",
            glossary: [],
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        ))
        #expect(retryEvent != nil)
        #expect(await coordinator.drain(timeout: .seconds(2)))
        #expect(await collector.events.contains(.finalTranslated(segmentID: seg2.id, text: "译：Second sentence.")))
    }

    @Test func nonCancelledCancellationErrorDuringFinalEmitsFinalFailedAndNeverSticksTranslating() async throws {
        let context = defaultContextSnapshot()
        let directProvider = GateControlledStreamingProvider(outcomes: [
            .failure(CancellationError())
        ])
        let directCollector = LiveEventCollector()
        let directCoordinator = LiveTranslationCoordinator(
            provider: directProvider,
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
    }

    @Test @MainActor func userEditedSegmentIsProtectedFromLateStreamingDraftAndFinalEvents() throws {
        let sandbox = try makeSandboxDirectory(name: "user-edited-guard")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let defaultsSuite = "com.lecturecaption.useredited.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let state = AppState(
            sessionHistoryStore: LocalSessionHistoryStore(fileURL: sandbox.appendingPathComponent("Sessions.sqlite")),
            apiUsageStore: APIUsageStore(fileURL: sandbox.appendingPathComponent("APIUsage.json")),
            listeningPreferences: try #require(UserDefaults(suiteName: defaultsSuite)),
            credentialsStore: LocalCredentialsStore(fileURL: sandbox.appendingPathComponent("LocalCredentials.json"))
        )
        let session = LectureSession(
            context: LectureContext(courseName: "ML", topic: "Opt", sourceLanguage: .english, targetLanguage: .simplifiedChinese, glossary: []),
            provider: .aliyunRealtime
        )
        let seg = CaptionSegment(sequence: 0, sourceText: "Gradient descent.", translatedText: "梯度下降。", startedAt: 0, endedAt: 1, state: .completed)
        state.activeSession = session
        state.captionSegments = [seg]

        let edited = state.editSegment(
            sessionID: session.id,
            segmentID: seg.id,
            sourceText: "Stochastic gradient descent.",
            translatedText: "随机梯度下降。"
        )
        #expect(edited)
        #expect(state.captionSegments[0].userEdited)

        // Late draft, finalTranslated, or finalFailed must NOT overwrite user-edited text!
        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: seg.id,
            draft: LiveTranslationDraft(text: "过期草稿", sourceText: seg.sourceText, isAwaitingFirstToken: false, revision: 9)
        ))
        state.applyLiveTranslationEvent(.finalTranslated(segmentID: seg.id, text: "过期译文"))
        state.applyLiveTranslationEvent(.finalFailed(segmentID: seg.id))

        #expect(state.liveTranslationDrafts[seg.id] == nil)
        #expect(state.captionSegments[0].sourceText == "Stochastic gradient descent.")
        #expect(state.captionSegments[0].translatedText == "随机梯度下降。")
        #expect(state.captionSegments[0].state == .completed)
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
            sessionID: UUID()
        )
        let segID = UUID()
        _ = await cancelCoordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: "Cancel mid stream.", startedAt: 0, endedAt: 1, state: .committed)],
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
        let awaitingDraft = LiveTranslationDraft(text: "", sourceText: "Partial.", isAwaitingFirstToken: true, revision: 1)
        let streamingDraft = LiveTranslationDraft(text: "正在流式生成的译文", sourceText: "Partial.", isAwaitingFirstToken: false, revision: 1)
        let translatingSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", startedAt: 0, endedAt: 1, state: .translating)
        let completedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: "最终译文。", startedAt: 0, endedAt: 1, state: .completed)
        let failedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: nil, startedAt: 0, endedAt: 1, state: .translationFailed)

        var lock = CaptionHeightLockState()
        #expect(!CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: nil))
        #expect(CaptionHeightLockState.isLocked(segment: translatingSegment, liveDraft: awaitingDraft))
        #expect(CaptionHeightLockState.isLocked(segment: translatingSegment, liveDraft: streamingDraft))
        #expect(CaptionHeightLockState.isLocked(segment: translatingSegment, liveDraft: nil))
        #expect(!CaptionHeightLockState.isLocked(segment: completedSegment, liveDraft: nil))
        #expect(!CaptionHeightLockState.isLocked(segment: failedSegment, liveDraft: nil))

        // Height grows to 92pt while streaming, then shrinks to 52pt -> lock holds 92pt.
        lock.update(measuredHeight: 52, isLocked: true)
        lock.update(measuredHeight: 92, isLocked: true)
        lock.update(measuredHeight: 52, isLocked: true)
        #expect(lock.maxReachedHeight == 92)

        // Settling to completed releases lock immediately.
        lock.resetIfUnlocked(isLocked: CaptionHeightLockState.isLocked(segment: completedSegment, liveDraft: nil))
        #expect(lock.maxReachedHeight == 0)

        // CaptionPreviewSegmentView placeholder vs live draft state flags on `.translating`.
        let awaitingRow = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: awaitingDraft,
            onRetryTranslation: nil
        )
        #expect(awaitingRow.showsAwaitingPlaceholder)
        #expect(!awaitingRow.showsLiveDraftText)

        let streamingRow = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: streamingDraft,
            onRetryTranslation: nil
        )
        #expect(!streamingRow.showsAwaitingPlaceholder)
        #expect(streamingRow.showsLiveDraftText)

        // FloatingCaptionDisplayMode.translationOnly includes active streaming translation & tracks scroll text.
        let drafts = [segID: streamingDraft]
        let visibleInTranslationOnly = FloatingCaptionDisplayMode.translationOnly.visibleSegments(
            from: [translatingSegment],
            liveDrafts: drafts
        )
        #expect(visibleInTranslationOnly.map(\.id) == [segID])
        let scrollRequest = FloatingCaptionScrollRequest(
            segments: [translatingSegment],
            liveDrafts: drafts,
            mode: .translationOnly,
            fontSize: 20,
            viewportSize: CGSize(width: 500, height: 180)
        )
        #expect(scrollRequest?.visibleText == ["正在流式生成的译文"])
    }

    @Test @MainActor func breathingPlaceholderAccessibilityTreeDoesNotRecurseInsideSelectableCaptionRow() async {
        let segID = UUID()
        let translatingSegment = CaptionSegment(
            id: segID,
            sequence: 0,
            sourceText: "Today we study gradient descent.",
            startedAt: 0,
            endedAt: 1.5,
            state: .translating
        )
        let awaitingDraft = LiveTranslationDraft(
            text: "",
            sourceText: translatingSegment.sourceText,
            isAwaitingFirstToken: true,
            revision: 1
        )
        let row = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: awaitingDraft,
            onRetryTranslation: nil
        )
        #expect(row.showsAwaitingPlaceholder)

        let host = NSHostingView(rootView: row)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 240)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        await Task.yield()

        // Recursively query AppKit accessibility attributes across the entire hosted row
        // (regression test for macOS 26/27 SwiftUI AX label recursion inside `.textSelection(.enabled)`).
        var visited = Set<ObjectIdentifier>()
        let labelSel = #selector(NSAccessibilityProtocol.accessibilityLabel)
        let roleSel = #selector(NSAccessibilityProtocol.accessibilityRole)
        let titleSel = #selector(NSAccessibilityProtocol.accessibilityTitle)
        let valueSel = #selector(NSAccessibilityProtocol.accessibilityValue)
        let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)

        func walkAX(_ element: AnyObject) {
            let oid = ObjectIdentifier(element)
            guard visited.insert(oid).inserted else { return }
            if let obj = element as? NSObject {
                if obj.responds(to: labelSel) {
                    _ = obj.perform(labelSel)
                }
                if obj.responds(to: roleSel) {
                    _ = obj.perform(roleSel)
                }
                if obj.responds(to: titleSel) {
                    _ = obj.perform(titleSel)
                }
                if obj.responds(to: valueSel) {
                    _ = obj.perform(valueSel)
                }
                if obj.responds(to: childrenSel),
                   let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [AnyObject] {
                    for child in children {
                        walkAX(child)
                    }
                }
            }
        }
        walkAX(host)
        #expect(!visited.isEmpty)
    }

    @Test @MainActor func fullE2ESilentWAVCommitDrivenSinglePassSSEAndStopDrain() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-commit-driven-sse")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.commit.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-commit-sse.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 2.0)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "commit-sse-ws",
            asr: .init(
                events: [
                    // Speculative partial with stash period -> 0 LLM calls, stays provisional.
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Streaming translation",
                        stashText: " reduces latency.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // Rule A1 mid-utterance stabilized sentence end + continuation -> commits Sentence 1 immediately!
                    .init(
                        afterAudioBytes: 6_400,
                        delayMS: 60,
                        sentenceID: 1,
                        text: "Streaming translation reduces latency. Zero jump rendering",
                        stashText: " keeps subtitles steady.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // Final of sentence_id 1 with slight casing tweak in committed prefix -> commits ONLY Sentence 2!
                    .init(
                        afterAudioBytes: 9_600,
                        delayMS: 120,
                        sentenceID: 1,
                        text: "Streaming Translation reduces latency. Zero jump rendering keeps subtitles steady.",
                        beginTimeMS: 0,
                        endTimeMS: 1_800,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "Streaming translation reduces latency.",
                        translatedText: "流式翻译降低了阅读延迟。",
                        streamChunks: ["流式翻译", "降低了", "阅读延迟。"],
                        chunkDelayMS: 20,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 50,
                            cacheHitTokens: 10,
                            cacheMissTokens: 40,
                            completionTokens: 12,
                            totalTokens: 62
                        )
                    ),
                    .init(
                        matchContains: "Zero jump rendering keeps subtitles steady.",
                        translatedText: "防跳动渲染让字幕保持稳定。",
                        streamChunks: ["防跳动渲染", "让字幕", "保持稳定。"],
                        chunkDelayMS: 20,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 60,
                            cacheHitTokens: 20,
                            cacheMissTokens: 40,
                            completionTokens: 14,
                            totalTokens: 74
                        )
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("commit-sse-script.json")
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
                punctuatedCommitInterval: .milliseconds(320),
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            var observedStreamingCommittedDraft = false
            try await waitUntilMainActor(timeout: .seconds(5), description: "both committed sentences streamed and completed") {
                for seg in appState.captionSegments {
                    // Provisional segments must NEVER have any live translation draft!
                    if seg.state == .provisional {
                        #expect(appState.liveTranslationDrafts[seg.id] == nil)
                    }
                    if seg.state == .translating,
                       let draft = appState.liveTranslationDrafts[seg.id],
                       !draft.text.isEmpty {
                        observedStreamingCommittedDraft = true
                    }
                }
                return appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(observedStreamingCommittedDraft)
            #expect(appState.captionSegments.map(\.sourceText) == [
                "Streaming translation reduces latency.",
                "Zero jump rendering keeps subtitles steady."
            ])
            #expect(appState.captionSegments.map(\.translatedText) == [
                "流式翻译降低了阅读延迟。",
                "防跳动渲染让字幕保持稳定。"
            ])
            #expect(appState.liveTranslationDrafts.isEmpty)

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.liveTranslationDrafts.isEmpty)

            // Verify Sessions.sqlite contains ONLY authoritative completed finals.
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

            // Strictly 2 translation usage records (1 per sentence, 0 provisional waste!).
            await appState.apiUsageStore.flush()
            let usageURL = storageDir.appendingPathComponent("APIUsage.json")
            let persistedUsage = try await APIUsageStore(fileURL: usageURL).snapshot()
            let translationRecords = persistedUsage.filter {
                if case .translation = $0.metrics { return true }
                return false
            }
            #expect(translationRecords.count == 2)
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

private actor DynamicContextBox {
    private var segments: [CaptionSegment] = []

    func setSegments(_ segments: [CaptionSegment]) {
        self.segments = segments
    }

    func recordTranslation(segmentID: UUID, text: String) {
        if let idx = segments.firstIndex(where: { $0.id == segmentID }) {
            segments[idx].translatedText = text
            segments[idx].state = .completed
        }
    }

    func context(for segmentID: UUID) -> [TranslationContextSegment] {
        guard let target = segments.first(where: { $0.id == segmentID }) else { return [] }
        return segments
            .filter { $0.state != .provisional && $0.sequence < target.sequence }
            .sorted { $0.sequence < $1.sequence }
            .suffix(6)
            .map { TranslationContextSegment(sourceText: $0.sourceText, translatedText: $0.translatedText) }
    }
}

private actor ContextCapturingStreamingProvider: TranslationProvider {
    private var failingOnceSources: Set<String>
    private(set) var capturedRequests: [TranslationRequest] = []

    init(failingOnceFor source: String) {
        self.failingOnceSources = [source]
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await streamTranslate(request) { _ in }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        capturedRequests.append(request)
        if failingOnceSources.remove(request.sourceText) != nil {
            throw DeepSeekTranslationError.requestFailed(statusCode: 500)
        }
        let text = "译：\(request.sourceText)"
        await onPartialText(text)
        return TranslationResult(text: text)
    }
}

private actor TransientMidStreamRetryTransport: DeepSeekHTTPTransport {
    private let firstAttemptChunks: [String]
    private let secondAttemptChunks: [String]
    private let usage: DeepSeekTokenUsage
    private var attempt = 0

    init(firstAttemptChunks: [String], secondAttemptChunks: [String], usage: DeepSeekTokenUsage) {
        self.firstAttemptChunks = firstAttemptChunks
        self.secondAttemptChunks = secondAttemptChunks
        self.usage = usage
    }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        throw DeepSeekTranslationError.invalidResponse
    }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        attempt += 1
        let currentAttempt = attempt
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        let first = firstAttemptChunks
        let second = secondAttemptChunks
        let usage = self.usage
        let lineStream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                if currentAttempt == 1 {
                    for chunk in first {
                        continuation.yield(#"data: {"choices":[{"delta":{"content":"\#(chunk)"}}]}"#)
                    }
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                    return
                }
                for chunk in second {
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
