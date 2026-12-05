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
            .partial(providerSentenceID: "s1", text: "Today we", startedAt: 0.2, stablePrefixText: ""),
            .partial(providerSentenceID: "s1", text: "Today we study gradient descent, and more", startedAt: 0.2, stablePrefixText: "Today we study gradient descent,"),
            .final(providerSentenceID: "s1", text: "Today we study gradient descent, and more details.", startedAt: 0.2, endedAt: 1.8),
            .partial(providerSentenceID: "s2", text: "It converges", startedAt: 2.0, stablePrefixText: "It converges"),
            .final(providerSentenceID: "s2", text: "It converges quickly.", startedAt: 2.0, endedAt: 3.1)
        ]

        // Baseline: pure TranscriptStabilizer without any translation coordinator.
        var baselineStabilizer = TranscriptStabilizer()
        var baselineSnapshots: [[CaptionSegment]] = []
        for event in events {
            baselineSnapshots.append(baselineStabilizer.apply(event))
        }

        // Stabilized-prefix pre-translation path observing snapshots.
        var liveStabilizer = TranscriptStabilizer()
        let provider = ControlledStreamingProvider(defaultChunks: ["实时", "译文"], chunkDelay: .milliseconds(10))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(25),
            partialCooldownInterval: .milliseconds(100),
            onEvent: { event in
                await collector.append(event)
            }
        )

        var liveSnapshots: [[CaptionSegment]] = []
        for event in events {
            let snapshot = liveStabilizer.apply(event)
            liveSnapshots.append(snapshot)
            let immediate = await coordinator.observe(
                segments: snapshot,
                stabilizedProvisionalTexts: liveStabilizer.stabilizedTextBySegmentID,
                context: defaultContextSnapshot()
            )
            for evt in immediate {
                await collector.append(evt)
            }
            try await Task.sleep(for: .milliseconds(45))
        }
        #expect(await coordinator.drain(timeout: .seconds(2)))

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
        #expect(emittedEvents.allSatisfy { event in
            if case let .draftUpdated(_, draft) = event {
                return !draft.text.isEmpty && !draft.isAwaitingFirstToken
            }
            return true
        })
    }

    @Test func meaningfulChunkGateThresholdsForEnglishCJKAndMixed() {
        // Empty / identical rejected.
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "", lastDispatched: ""))
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "   ", lastDispatched: ""))
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study,", lastDispatched: "Today we study,"))

        // First partial — punctuated clause boundary (>= 3 Latin words or >= 5 CJK chars).
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Hello world,", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study,", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study,\"", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study:", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study;", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study—", lastDispatched: ""))
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天学习，", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习，", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习。”", lastDispatched: ""))

        // First partial — unpunctuated chunk (>= 6 Latin words or >= 10 CJK chars or proportional >= 1.0).
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "one two three four five", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "one two three four five six", lastDispatched: ""))
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习梯度下", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习梯度下降算", lastDispatched: ""))
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "today we study 梯度下降算", lastDispatched: "")) // 3/6 + 5/10 = 1.0

        // Subsequent partial — punctuated boundary requires delta >= 4 Latin words or >= 6 CJK chars.
        let prevEn = "Today we study,"
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study, gradient descent now,", lastDispatched: prevEn)) // +3w
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study, gradient descent optimization now,", lastDispatched: prevEn)) // +4w

        let prevZh = "今天我们学习，"
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习，梯度下降算，", lastDispatched: prevZh)) // +5c
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习，梯度下降算法，", lastDispatched: prevZh)) // +6c

        // Subsequent partial — unpunctuated requires delta >= 7 Latin words or >= 12 CJK chars.
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study, a b c d e f", lastDispatched: prevEn)) // +6w
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "Today we study, a b c d e f g", lastDispatched: prevEn)) // +7w
        #expect(!LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习，一二三四五六七八九十一", lastDispatched: prevZh)) // +11c
        #expect(LiveTranslationCoordinator.shouldSchedulePartial(stableText: "今天我们学习，一二三四五六七八九十一二", lastDispatched: prevZh)) // +12c
    }

    @Test func pureQwenStashUpdatesTriggerZeroDeepSeekCallsAndDoNotStarveStableDebounce() async throws {
        let provider = ControlledStreamingProvider(defaultChunks: ["今天", "我们", "学习。"], chunkDelay: .milliseconds(5))
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(70),
            partialCooldownInterval: .milliseconds(250),
            onEvent: { event in
                await collector.append(event)
            }
        )

        var stabilizer = TranscriptStabilizer()
        let context = defaultContextSnapshot()

        // Pure speculative stash (`stablePrefixText: ""`), even with long multi-clause text -> 0 DeepSeek calls!
        for stash in [
            "Today we study gradient descent,",
            "Today we study gradient descent, momentum, and adaptive schedules in deep neural networks.",
            "今天我们学习梯度下降算法，以及它在深度神经网络中的收敛性质。"
        ] {
            let snapshot = stabilizer.apply(.partial(
                providerSentenceID: "s1",
                text: stash,
                startedAt: 0,
                stablePrefixText: ""
            ))
            let immediate = await coordinator.observe(
                segments: snapshot,
                stabilizedProvisionalTexts: stabilizer.stabilizedTextBySegmentID,
                context: context
            )
            #expect(immediate.isEmpty)
            try await Task.sleep(for: .milliseconds(90))
        }

        #expect(await provider.receivedSourceTexts.isEmpty)
        #expect(await collector.events.isEmpty)

        // Once `sentence.text` stabilizes a comma clause, continuous `stash` updates MUST NOT starve the 70ms debounce!
        for stashTail in [" gradient", " gradient des", " gradient descent", " gradient descent in"] {
            let snapshot = stabilizer.apply(.partial(
                providerSentenceID: "s1",
                text: "Today we study," + stashTail,
                startedAt: 0,
                stablePrefixText: "Today we study,"
            ))
            _ = await coordinator.observe(
                segments: snapshot,
                stabilizedProvisionalTexts: stabilizer.stabilizedTextBySegmentID,
                context: context
            )
            try await Task.sleep(for: .milliseconds(30))
        }

        try await waitUntilAsync(timeout: .seconds(2), description: "stable clause pre-translated despite stash churn") {
            await provider.receivedSourceTexts == ["Today we study,"]
        }
    }

    @Test func stabilizedPrefixPreTranslationRespectsDebounceCooldownAndNeverCancelsInFlight() async throws {
        let provider = GateControlledStreamingProvider(outcomes: [
            .success(chunks: ["今天", "我们", "学习，"]),
            .success(chunks: ["今天", "我们", "学习，", "梯度", "下降", "以及", "收敛", "性质。"])
        ])
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(50),
            partialCooldownInterval: .milliseconds(300),
            onEvent: { event in
                await collector.append(event)
            }
        )

        let segID = UUID()
        let context = defaultContextSnapshot()

        // Step 1: Stabilized comma clause (>= 3w) triggers Round 1 after 50ms debounce.
        let round1Source = "Today we study,"
        let seg1 = CaptionSegment(id: segID, sequence: 0, sourceText: round1Source + " grad", startedAt: 0, state: .provisional)
        _ = await coordinator.observe(
            segments: [seg1],
            stabilizedProvisionalTexts: [segID: round1Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "round 1 partial started") {
            await provider.startedCount == 1
        }
        let round1StartedAt = try #require(await provider.startInstants.first)

        // Step 2: While Round 1 is STILL IN-FLIGHT, stabilized text grows by +8 words!
        // Coordinator MUST NOT cancel Round 1 or launch a 2nd concurrent stream.
        let round2Source = "Today we study, stochastic gradient descent and adaptive momentum schedules today"
        let seg1Grown = CaptionSegment(id: segID, sequence: 0, sourceText: round2Source, startedAt: 0, state: .provisional)
        _ = await coordinator.observe(
            segments: [seg1Grown],
            stabilizedProvisionalTexts: [segID: round2Source],
            context: context
        )
        try await Task.sleep(for: .milliseconds(80))
        #expect(await provider.startedCount == 1)
        #expect(await provider.cancelledCount == 0)

        // Step 3: Release Round 1 -> completes and then schedules Round 2 honoring the 300ms cooldown.
        await provider.releaseNext()
        try await waitUntilAsync(timeout: .seconds(2), description: "round 1 draft settled") {
            await collector.draftTexts(for: segID).contains("今天我们学习，")
        }

        // Wait for Round 2 to start after remaining cooldown elapses.
        try await waitUntilAsync(timeout: .seconds(2), description: "round 2 started after cooldown") {
            await provider.startedCount == 2
        }
        let starts = await provider.startInstants
        #expect(starts.count == 2)
        let elapsedBetweenStarts = starts[1] - round1StartedAt
        #expect(elapsedBetweenStarts >= .milliseconds(250))
        #expect(await provider.cancelledCount == 0)
        #expect(await provider.receivedSourceTexts == [round1Source, round2Source])

        await provider.releaseNext()
        try await waitUntilAsync(timeout: .seconds(2), description: "round 2 draft settled") {
            await collector.draftTexts(for: segID).last == "今天我们学习，梯度下降以及收敛性质。"
        }
    }

    @Test func exactMatchFinalPromotesCompletedAndInFlightPartialWithZeroDuplicatesAndChangedFinalReStreams() async throws {
        let context = defaultContextSnapshot()

        // --- Case 1: Completed partial matches final sourceText -> 0 extra API calls, 0ms synchronous promotion! ---
        let provider1 = ControlledStreamingProvider(
            responsesBySource: ["Today we study gradient descent.": ["今天我们学习梯度下降。"]],
            chunkDelay: .milliseconds(5)
        )
        let collector1 = LiveEventCollector()
        let coord1 = LiveTranslationCoordinator(
            provider: provider1,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(100),
            onEvent: { await collector1.append($0) }
        )
        let seg1ID = UUID()
        _ = await coord1.observe(
            segments: [CaptionSegment(id: seg1ID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [seg1ID: "Today we study gradient descent."],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "case 1 partial completed") {
            await collector1.draftTexts(for: seg1ID).last == "今天我们学习梯度下降。"
        }
        let immediate1 = await coord1.observe(
            segments: [CaptionSegment(id: seg1ID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, endedAt: 2.0, state: .committed)],
            context: context
        )
        #expect(immediate1 == [.finalTranslated(segmentID: seg1ID, text: "今天我们学习梯度下降。")])
        #expect(await coord1.drain(timeout: .seconds(1)))
        #expect(await provider1.receivedSourceTexts == ["Today we study gradient descent."])

        // --- Case 2a: In-flight partial matches final sourceText -> adopted with 0 duplicate calls! ---
        // Also verify subsequent `observe()` with `state: .translating` + `alreadyTranslatedSegmentIDs: [seg2ID]`
        // (matching real AppState flow when the next sentence arrives or stopSession syncs) keeps the adopted
        // stream alive AND `drain()` waits until `onEvent(.finalTranslated)` finishes!
        let provider2 = GateControlledStreamingProvider(outcomes: [
            .success(chunks: ["梯度", "下降", "平稳收敛。"])
        ])
        let collector2 = LiveEventCollector()
        let coord2 = LiveTranslationCoordinator(
            provider: provider2,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(100),
            onEvent: { event in
                if case .finalTranslated = event {
                    try? await Task.sleep(for: .milliseconds(35))
                }
                await collector2.append(event)
            }
        )
        let seg2ID = UUID()
        _ = await coord2.observe(
            segments: [CaptionSegment(id: seg2ID, sequence: 0, sourceText: "Gradient descent converges smoothly.", startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [seg2ID: "Gradient descent converges smoothly."],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "case 2 partial started") {
            await provider2.startedCount == 1
        }
        let immediate2 = await coord2.observe(
            segments: [CaptionSegment(id: seg2ID, sequence: 0, sourceText: "Gradient descent converges smoothly.", startedAt: 0, endedAt: 1.8, state: .committed)],
            context: context
        )
        #expect(immediate2 == [.finalStarted(segmentID: seg2ID)])

        // Regression check: subsequent observe() while adopted stream is in-flight with `state: .translating`
        // + `alreadyTranslatedSegmentIDs: [seg2ID]` + a new provisional sentence MUST NOT cancel or deadlock drain()!
        let nextProvisional = CaptionSegment(sequence: 1, sourceText: "Next", startedAt: 2.0, state: .provisional)
        let immediate2FollowUp = await coord2.observe(
            segments: [
                CaptionSegment(id: seg2ID, sequence: 0, sourceText: "Gradient descent converges smoothly.", startedAt: 0, endedAt: 1.8, state: .translating),
                nextProvisional
            ],
            stabilizedProvisionalTexts: [:],
            context: context,
            alreadyTranslatedSegmentIDs: [seg2ID]
        )
        #expect(immediate2FollowUp.isEmpty)
        #expect(await provider2.startedCount == 1)
        #expect(await provider2.cancelledCount == 0)

        await provider2.releaseNext()
        #expect(await coord2.drain(timeout: .seconds(2)))
        #expect(await provider2.startedCount == 1)
        #expect(await provider2.cancelledCount == 0)
        // Because `drain()` waits until `onEvent(.finalTranslated)` finishes (even with the 35ms sleep inside onEvent),
        // `.finalTranslated` MUST already be recorded in `collector2.events` the instant `drain()` returns!
        #expect(await collector2.events.contains(.finalTranslated(segmentID: seg2ID, text: "梯度下降平稳收敛。")))

        // --- Case 2b: Adopted in-flight partial fails -> 1x authoritative fallback on finalWorker succeeds! ---
        let provider2b = GateControlledStreamingProvider(outcomes: [
            .failure(DeepSeekTranslationError.requestFailed(statusCode: 503)),
            .success(chunks: ["兜底", "权威译文。"])
        ])
        let collector2b = LiveEventCollector()
        let coord2b = LiveTranslationCoordinator(
            provider: provider2b,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(100),
            onEvent: { await collector2b.append($0) }
        )
        let seg2bID = UUID()
        _ = await coord2b.observe(
            segments: [CaptionSegment(id: seg2bID, sequence: 0, sourceText: "Fallback recovers on error.", startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [seg2bID: "Fallback recovers on error."],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "case 2b partial started") {
            await provider2b.startedCount == 1
        }
        let immediate2b = await coord2b.observe(
            segments: [CaptionSegment(id: seg2bID, sequence: 0, sourceText: "Fallback recovers on error.", startedAt: 0, endedAt: 1.5, state: .committed)],
            context: context
        )
        #expect(immediate2b == [.finalStarted(segmentID: seg2bID)])
        await provider2b.releaseNext() // fails adopted partial
        try await waitUntilAsync(timeout: .seconds(2), description: "case 2b fallback started") {
            await provider2b.startedCount == 2
        }
        await provider2b.releaseNext() // succeeds fallback
        #expect(await coord2b.drain(timeout: .seconds(2)))
        #expect(await collector2b.events.contains(.finalTranslated(segmentID: seg2bID, text: "兜底权威译文。")))

        // --- Case 3: Final has new tail words -> authoritative final streams and completes ---
        let provider3 = ControlledStreamingProvider(
            responsesBySource: [
                "Today we study,": ["今天", "我们", "学习，"],
                "Today we study, gradient descent in detail.": ["今", "天", "我们", "学习，", "深入研究梯度下降。"]
            ],
            chunkDelay: .milliseconds(5)
        )
        let collector3 = LiveEventCollector()
        let coord3 = LiveTranslationCoordinator(
            provider: provider3,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(100),
            onEvent: { await collector3.append($0) }
        )
        let seg3ID = UUID()
        _ = await coord3.observe(
            segments: [CaptionSegment(id: seg3ID, sequence: 0, sourceText: "Today we study, grad", startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [seg3ID: "Today we study,"],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "case 3 partial completed") {
            await collector3.draftTexts(for: seg3ID).last == "今天我们学习，"
        }
        let immediate3 = await coord3.observe(
            segments: [CaptionSegment(id: seg3ID, sequence: 0, sourceText: "Today we study, gradient descent in detail.", startedAt: 0, endedAt: 2.5, state: .committed)],
            context: context
        )
        #expect(immediate3 == [.finalStarted(segmentID: seg3ID)])
        #expect(await coord3.drain(timeout: .seconds(2)))
        #expect(await provider3.receivedSourceTexts == [
            "Today we study,",
            "Today we study, gradient descent in detail."
        ])
        #expect(await collector3.events.contains(.finalTranslated(segmentID: seg3ID, text: "今天我们学习，深入研究梯度下降。")))
    }

    @Test @MainActor func zeroEllipsisAndNonShrinkingSmoothHandoffAcrossRoundsFinalFailureAndTransientRetry() async throws {
        let context = defaultContextSnapshot()

        // 1. Round 1 (7 chars) -> Round 2 (12 chars, streaming 1 char at a time) -> Final (15 chars, streaming 1 char at a time).
        //    Verify ZERO empty drafts and MONOTONICALLY NON-SHRINKING draft lengths mid-stream!
        let r1Source = "Today we study,"
        let r2Source = "Today we study, stochastic gradient descent and adaptive momentum methods"
        let finalSource = "Today we study, stochastic gradient descent and adaptive momentum methods in lectures."

        let provider = ControlledStreamingProvider(
            responsesBySource: [
                r1Source: ["今天", "我们学习，"],                                       // 2 -> 7 chars
                r2Source: ["今", "天", "我", "们", "学", "习", "，", "随", "机", "梯", "度", "下", "降"], // 1..13 chars (1..6 MUST be suppressed!)
                finalSource: ["今", "天", "我", "们", "学", "习", "，", "随", "机", "梯", "度", "下", "降", "算", "法", "。"] // 1..16 chars (1..12 MUST be suppressed!)
            ],
            chunkDelay: .milliseconds(5)
        )
        let collector = LiveEventCollector()
        let coordinator = LiveTranslationCoordinator(
            provider: provider,
            partialDebounceInterval: .milliseconds(25),
            partialCooldownInterval: .milliseconds(80),
            onEvent: { await collector.append($0) }
        )

        let segID = UUID()
        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: r1Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [segID: r1Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "round 1 finished") {
            await collector.draftTexts(for: segID).last == "今天我们学习，"
        }

        _ = await coordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: r2Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [segID: r2Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "round 2 finished") {
            await collector.draftTexts(for: segID).last == "今天我们学习，随机梯度下降"
        }

        let immediateFinal = await coordinator.observe(
            segments: [CaptionSegment(id: segID, sequence: 0, sourceText: finalSource, startedAt: 0, endedAt: 3.0, state: .committed)],
            context: context
        )
        for evt in immediateFinal {
            await collector.append(evt)
        }
        #expect(await coordinator.drain(timeout: .seconds(2)))

        let allEvents = await collector.events
        var previousCount = 0
        var emittedDrafts: [String] = []
        for event in allEvents {
            if case let .draftUpdated(id, draft) = event, id == segID {
                #expect(!draft.text.isEmpty, "Empty draft must NEVER be emitted")
                #expect(!draft.isAwaitingFirstToken, "Awaiting placeholder must NEVER be emitted")
                #expect(draft.text.count >= previousCount, "Draft shrunk mid-stream from \(previousCount) to \(draft.text.count): \(draft.text)")
                previousCount = draft.text.count
                emittedDrafts.append(draft.text)
            }
        }
        #expect(emittedDrafts.count >= 4)
        #expect(allEvents.contains(.finalTranslated(segmentID: segID, text: "今天我们学习，随机梯度下降算法。")))

        // 2. Concise Round 2 completion: Round 1 = 8 chars, Round 2 streams 1..6 chars (shorter total) ->
        //    mid-stream tokens 1..5 MUST be held back, settling cleanly in 1 step to 6 chars ONLY on completion!
        let conciseProvider = ControlledStreamingProvider(
            responsesBySource: [
                r1Source: ["今天我们学习梯度"],                     // 8 chars
                r2Source: ["我", "们", "学", "梯", "度", "。"]        // 1..6 chars total
            ],
            chunkDelay: .milliseconds(5)
        )
        let conciseCollector = LiveEventCollector()
        let conciseCoord = LiveTranslationCoordinator(
            provider: conciseProvider,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(60),
            onEvent: { await conciseCollector.append($0) }
        )
        let conciseSegID = UUID()
        _ = await conciseCoord.observe(
            segments: [CaptionSegment(id: conciseSegID, sequence: 0, sourceText: r1Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [conciseSegID: r1Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "concise round 1 done") {
            await conciseCollector.draftTexts(for: conciseSegID).last == "今天我们学习梯度"
        }
        _ = await conciseCoord.observe(
            segments: [CaptionSegment(id: conciseSegID, sequence: 0, sourceText: r2Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [conciseSegID: r2Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "concise round 2 settled cleanly") {
            await conciseCollector.draftTexts(for: conciseSegID).last == "我们学梯度。"
        }
        let conciseDrafts = await conciseCollector.draftTexts(for: conciseSegID)
        // Must jump directly from 8-char Round 1 to 6-char Round 2 completion, NEVER emitting "我" / "我们" / "我们学"!
        #expect(conciseDrafts == ["今天我们学习梯度", "我们学梯度。"])

        // 3. Partial failure keeps existing visible draft on screen (never clears or marks finalFailed).
        let failingR2Provider = GateControlledStreamingProvider(outcomes: [
            .success(chunks: ["已有可见译文"]),
            .failure(DeepSeekTranslationError.requestFailed(statusCode: 500))
        ])
        let failCollector = LiveEventCollector()
        let failCoord = LiveTranslationCoordinator(
            provider: failingR2Provider,
            partialDebounceInterval: .milliseconds(20),
            partialCooldownInterval: .milliseconds(50),
            onEvent: { await failCollector.append($0) }
        )
        let failSegID = UUID()
        _ = await failCoord.observe(
            segments: [CaptionSegment(id: failSegID, sequence: 0, sourceText: r1Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [failSegID: r1Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "r1 started") {
            await failingR2Provider.startedCount == 1
        }
        await failingR2Provider.releaseNext()
        try await waitUntilAsync(timeout: .seconds(2), description: "r1 visible") {
            await failCollector.draftTexts(for: failSegID).last == "已有可见译文"
        }
        _ = await failCoord.observe(
            segments: [CaptionSegment(id: failSegID, sequence: 0, sourceText: r2Source, startedAt: 0, state: .provisional)],
            stabilizedProvisionalTexts: [failSegID: r2Source],
            context: context
        )
        try await waitUntilAsync(timeout: .seconds(2), description: "r2 started") {
            await failingR2Provider.startedCount == 2
        }
        await failingR2Provider.releaseNext()
        try await Task.sleep(for: .milliseconds(60))
        let failEvents = await failCollector.events
        #expect(!failEvents.contains(.draftCleared(segmentID: failSegID)))
        #expect(!failEvents.contains(.finalFailed(segmentID: failSegID)))

        // 4. Mid-stream transient network retry in DeepSeekTranslationProvider NEVER emits empty draft or shrinks!
        let retryTransport = TransientMidStreamRetryTransport(
            firstAttemptChunks: ["今天", "我们"],
            secondAttemptChunks: ["今", "天", "我", "们", "学", "习", "梯度下降。"],
            usage: DeepSeekTokenUsage(
                promptTokens: 80,
                cacheHitTokens: 20,
                cacheMissTokens: 60,
                completionTokens: 16,
                totalTokens: 96
            )
        )
        let retryProvider = DeepSeekTranslationProvider(
            settings: DeepSeekTranslationSettings(
                endpoint: URL(string: "https://example.invalid/chat/completions")!,
                transientRetryDelay: .milliseconds(20),
                streamUIThrottleInterval: .zero
            ),
            apiKeyLoader: { "test-key" },
            transport: retryTransport
        )
        let retryCollector = LiveEventCollector()
        let retryCoord = LiveTranslationCoordinator(
            provider: retryProvider,
            onEvent: { await retryCollector.append($0) }
        )
        let retrySegID = UUID()
        let immediateRetry = await retryCoord.observe(
            segments: [CaptionSegment(id: retrySegID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, endedAt: 1.5, state: .committed)],
            context: context
        )
        for evt in immediateRetry {
            await retryCollector.append(evt)
        }
        #expect(await retryCoord.drain(timeout: .seconds(2)))
        var retryPrevCount = 0
        for event in await retryCollector.events {
            if case let .draftUpdated(id, draft) = event, id == retrySegID {
                #expect(!draft.text.isEmpty)
                #expect(!draft.isAwaitingFirstToken)
                #expect(draft.text.count >= retryPrevCount)
                retryPrevCount = draft.text.count
            }
        }
        #expect(await retryCollector.events.contains(.finalTranslated(segmentID: retrySegID, text: "今天我们学习梯度下降。")))

        // 5. AppState.applyLiveTranslationEvent strictly ignores empty drafts.
        let sandbox = try makeSandboxDirectory(name: "zero-ellipsis-appstate")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let defaultsSuite = "com.lecturecaption.zeroellipsis.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let state = AppState(
            sessionHistoryStore: LocalSessionHistoryStore(fileURL: sandbox.appendingPathComponent("Sessions.sqlite")),
            apiUsageStore: APIUsageStore(fileURL: sandbox.appendingPathComponent("APIUsage.json")),
            listeningPreferences: try #require(UserDefaults(suiteName: defaultsSuite)),
            credentialsStore: LocalCredentialsStore(fileURL: sandbox.appendingPathComponent("LocalCredentials.json"))
        )
        let segment = CaptionSegment(id: retrySegID, sequence: 0, sourceText: "Today we study gradient descent.", startedAt: 0, endedAt: 1.5, state: .translating)
        state.captionSegments = [segment]

        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: retrySegID,
            draft: LiveTranslationDraft(text: "", sourceText: segment.sourceText, isAwaitingFirstToken: true, revision: 1)
        ))
        #expect(state.liveTranslationDrafts[retrySegID] == nil)

        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: retrySegID,
            draft: LiveTranslationDraft(text: "今天我们", sourceText: segment.sourceText, isAwaitingFirstToken: false, revision: 1)
        ))
        #expect(state.liveTranslationDrafts[retrySegID]?.text == "今天我们")

        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: retrySegID,
            draft: LiveTranslationDraft(text: "", sourceText: segment.sourceText, isAwaitingFirstToken: true, revision: 2)
        ))
        #expect(state.liveTranslationDrafts[retrySegID]?.text == "今天我们")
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
        await coordinator.enqueueFinalRetry(TranslationRequest(
            segmentID: seg2.id,
            sourceText: seg2.sourceText,
            recentContext: [],
            courseName: "ML",
            topic: "Opt",
            glossary: [],
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        ))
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

    @Test @MainActor func zeroJumpHeightLockZeroEllipsisAndFloatingModesWorkCleanly() async throws {
        let segID = UUID()
        let provisionalNoDraft = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial", startedAt: 0, state: .provisional)
        let streamingDraft = LiveTranslationDraft(text: "正在流式生成的译文", sourceText: "Partial.", isAwaitingFirstToken: false, revision: 1)
        let translatingSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", startedAt: 0, endedAt: 1, state: .translating)
        let completedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: "最终译文。", startedAt: 0, endedAt: 1, state: .completed)
        let failedSegment = CaptionSegment(id: segID, sequence: 0, sourceText: "Partial.", translatedText: nil, startedAt: 0, endedAt: 1, state: .translationFailed)

        var lock = CaptionHeightLockState()
        #expect(!CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: nil))
        #expect(CaptionHeightLockState.isLocked(segment: provisionalNoDraft, liveDraft: streamingDraft))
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

        // Before first token arrives, CaptionPreviewSegmentView shows neither draft nor ellipsis placeholder.
        let beforeFirstTokenRow = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: nil,
            onRetryTranslation: nil
        )
        #expect(!beforeFirstTokenRow.showsLiveDraftText)
        #expect(!beforeFirstTokenRow.showsTranslationFailure)

        let streamingRow = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: streamingDraft,
            onRetryTranslation: nil
        )
        #expect(streamingRow.showsLiveDraftText)

        // FloatingCaptionDisplayMode.translationOnly hides segments with no non-empty translation/draft (zero `…`)
        // and includes segments once non-empty draft or final translation arrives.
        let hiddenBeforeFirstToken = FloatingCaptionDisplayMode.translationOnly.visibleSegments(
            from: [translatingSegment],
            liveDrafts: [:]
        )
        #expect(hiddenBeforeFirstToken.isEmpty)

        let drafts = [segID: streamingDraft]
        let visibleWithDraft = FloatingCaptionDisplayMode.translationOnly.visibleSegments(
            from: [provisionalNoDraft],
            liveDrafts: drafts
        )
        #expect(visibleWithDraft.map(\.id) == [segID])
        let scrollRequest = FloatingCaptionScrollRequest(
            segments: [provisionalNoDraft],
            liveDrafts: drafts,
            mode: .translationOnly,
            fontSize: 20,
            viewportSize: CGSize(width: 500, height: 180)
        )
        #expect(scrollRequest?.visibleText == ["正在流式生成的译文"])
    }

    @Test @MainActor func selectableCaptionRowAccessibilityTreeDoesNotRecurse() async {
        let segID = UUID()
        let translatingSegment = CaptionSegment(
            id: segID,
            sequence: 0,
            sourceText: "Today we study gradient descent.",
            startedAt: 0,
            endedAt: 1.5,
            state: .translating
        )
        let draft = LiveTranslationDraft(
            text: "今天我们学习梯度下降。",
            sourceText: translatingSegment.sourceText,
            isAwaitingFirstToken: false,
            revision: 1
        )
        let row = CaptionPreviewSegmentView(
            segment: translatingSegment,
            fontSize: 18,
            sessionStartedAt: .now,
            showsTimestamps: true,
            focusLevel: .focused,
            liveDraft: draft,
            onRetryTranslation: nil
        )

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
                if obj.responds(to: labelSel) { _ = obj.perform(labelSel) }
                if obj.responds(to: roleSel) { _ = obj.perform(roleSel) }
                if obj.responds(to: titleSel) { _ = obj.perform(titleSel) }
                if obj.responds(to: valueSel) { _ = obj.perform(valueSel) }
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

    @Test @MainActor func fullE2ESilentWAVCloudSegmentationStabilizedPreTranslationAndSmoothHandoff() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-cloud-seg-pretranslate")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.pretrans.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-pretrans.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 2.2)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "cloud-seg-ws",
            asr: .init(
                events: [
                    // 1. Pure speculative stash on sentence_id 1 -> 0 LLM calls.
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "",
                        stashText: "Today we study gradient,",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // 2. Stabilized comma clause (`sentence.text` >= 3w + `,`) + speculative stash -> pre-translates while `.provisional`!
                    .init(
                        afterAudioBytes: 6_400,
                        delayMS: 60,
                        sentenceID: 1,
                        text: "Today we study,",
                        stashText: " gradient descent.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // 3. Cloud `sentence_end == true` with full text (including two sentences in one `sentence_id`) -> stays 1 segment!
                    .init(
                        afterAudioBytes: 9_600,
                        delayMS: 220,
                        sentenceID: 1,
                        text: "Today we study, gradient descent. It converges fast.",
                        beginTimeMS: 0,
                        endTimeMS: 1_500,
                        sentenceEnd: true
                    ),
                    // 4. Sentence 2: stabilized partial matches cloud `sentence_end == true` -> promotes with 0 extra API calls!
                    .init(
                        afterAudioBytes: 12_800,
                        delayMS: 280,
                        sentenceID: 2,
                        text: "Zero ellipsis keeps captions steady.",
                        beginTimeMS: 1_600,
                        sentenceEnd: false
                    ),
                    .init(
                        afterAudioBytes: 16_000,
                        delayMS: 450,
                        sentenceID: 2,
                        text: "Zero ellipsis keeps captions steady.",
                        beginTimeMS: 1_600,
                        endTimeMS: 2_400,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                rules: [
                    .init(
                        matchContains: "Today we study, gradient descent. It converges fast.",
                        translatedText: "今天我们学习梯度下降，它收敛得很快。",
                        streamChunks: ["今", "天", "我们", "学习", "梯度下降，", "它收敛得很快。"],
                        chunkDelayMS: 15,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 60,
                            cacheHitTokens: 20,
                            cacheMissTokens: 40,
                            completionTokens: 16,
                            totalTokens: 76
                        )
                    ),
                    .init(
                        matchContains: "Today we study,",
                        translatedText: "今天我们学习，",
                        streamChunks: ["今天", "我们", "学习，"],
                        chunkDelayMS: 10,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 40,
                            cacheHitTokens: 10,
                            cacheMissTokens: 30,
                            completionTokens: 8,
                            totalTokens: 48
                        )
                    ),
                    .init(
                        matchContains: "Zero ellipsis keeps captions steady.",
                        translatedText: "无省略号让字幕保持稳定。",
                        streamChunks: ["无省略号", "让字幕", "保持稳定。"],
                        chunkDelayMS: 10,
                        usage: DeepSeekTokenUsage(
                            promptTokens: 50,
                            cacheHitTokens: 15,
                            cacheMissTokens: 35,
                            completionTokens: 12,
                            totalTokens: 62
                        )
                    )
                ]
            )
        )
        let scriptURL = sandbox.appendingPathComponent("cloud-seg-script.json")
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
                partialDebounceInterval: .milliseconds(35),
                partialCooldownInterval: .milliseconds(150),
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            var observedProvisionalPreTranslationDraft = false
            var observedNonEmptyDraftCountByID: [UUID: Int] = [:]

            try await waitUntilMainActor(timeout: .seconds(5), description: "both cloud sentences completed") {
                for seg in appState.captionSegments {
                    if let draft = appState.liveTranslationDrafts[seg.id] {
                        #expect(!draft.text.isEmpty, "Empty draft must never appear in AppState")
                        let prev = observedNonEmptyDraftCountByID[seg.id] ?? 0
                        #expect(draft.text.count >= prev, "Draft shrunk mid-stream in AppState")
                        observedNonEmptyDraftCountByID[seg.id] = draft.text.count
                        if seg.state == .provisional {
                            observedProvisionalPreTranslationDraft = true
                        }
                    }
                }
                return appState.captionSegments.count == 2
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(observedProvisionalPreTranslationDraft)
            // Strict 1:1 cloud segmentation: sentence 1 was NEVER split even though it had two periods!
            #expect(appState.captionSegments.map(\.sourceText) == [
                "Today we study, gradient descent. It converges fast.",
                "Zero ellipsis keeps captions steady."
            ])
            #expect(appState.captionSegments.map(\.translatedText) == [
                "今天我们学习梯度下降，它收敛得很快。",
                "无省略号让字幕保持稳定。"
            ])
            #expect(appState.liveTranslationDrafts.isEmpty)

            await appState.stopSession()
            #expect(appState.phase == .completed)
            #expect(appState.liveTranslationDrafts.isEmpty)

            // Verify Sessions.sqlite contains ONLY the 2 authoritative completed finals.
            let sessionsURL = storageDir.appendingPathComponent("Sessions.sqlite")
            #expect(FileManager.default.fileExists(atPath: sessionsURL.path))
            let store = LocalSessionHistoryStore(fileURL: sessionsURL)
            let saved = try #require(store.load().first)
            #expect(saved.segments.count == 2)
            #expect(saved.segments.map(\.translatedText) == [
                "今天我们学习梯度下降，它收敛得很快。",
                "无省略号让字幕保持稳定。"
            ])
            #expect(saved.segments.allSatisfy { $0.state == .completed })

            // Exact 3 translation usage records: seg1 partial + seg1 final + seg2 partial promoted (0 duplicate on seg2!).
            await appState.apiUsageStore.flush()
            let usageURL = storageDir.appendingPathComponent("APIUsage.json")
            let persistedUsage = try await APIUsageStore(fileURL: usageURL).snapshot()
            let translationRecords = persistedUsage.filter {
                if case .translation = $0.metrics { return true }
                return false
            }
            #expect(translationRecords.count == 3)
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
    private(set) var cancelledCount = 0
    private(set) var receivedSourceTexts: [String] = []
    private(set) var startInstants: [ContinuousClock.Instant] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiterOrder: [UUID] = []

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func releaseNext() {
        while !waiterOrder.isEmpty {
            let id = waiterOrder.removeFirst()
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
                return
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            cancelledCount += 1
            continuation.resume(throwing: CancellationError())
        }
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await streamTranslate(request) { _ in }
    }

    func streamTranslate(
        _ request: TranslationRequest,
        onPartialText: @escaping @Sendable (String) async -> Void
    ) async throws -> TranslationResult {
        startedCount += 1
        receivedSourceTexts.append(request.sourceText)
        startInstants.append(ContinuousClock.now)
        let outcome = outcomes.isEmpty ? Outcome.success(chunks: ["默认"]) : outcomes.removeFirst()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cancelledCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[waiterID] = continuation
                    waiterOrder.append(waiterID)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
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
