@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import LectureCaption

@Suite(.serialized)
struct SmartSegmenterTests {
    @Test func crossLanguageMetricsCountLatinCJKAndMixedProportionally() {
        let english28 = (1...28).map { "word\($0)" }.joined(separator: " ")
        let m28 = SmartSegmenter.analyzeText(english28)
        #expect(m28.latinWordCount == 28)
        #expect(m28.cjkCharCount == 0)
        #expect(!m28.exceedsSoftTextLimit)
        #expect(!m28.reachesHardTextLimit)

        let english29 = (1...29).map { "word\($0)" }.joined(separator: " ")
        let m29 = SmartSegmenter.analyzeText(english29)
        #expect(m29.latinWordCount == 29)
        #expect(m29.exceedsSoftTextLimit)
        #expect(!m29.reachesHardTextLimit)

        let english52 = (1...52).map { "word\($0)" }.joined(separator: " ")
        let m52 = SmartSegmenter.analyzeText(english52)
        #expect(m52.latinWordCount == 52)
        #expect(m52.reachesHardTextLimit)

        let cjk45 = String(repeating: "学", count: 45)
        let mc45 = SmartSegmenter.analyzeText(cjk45)
        #expect(mc45.cjkCharCount == 45)
        #expect(!mc45.exceedsSoftTextLimit)

        let cjk46 = String(repeating: "学", count: 46)
        #expect(SmartSegmenter.analyzeText(cjk46).exceedsSoftTextLimit)

        let cjk76 = String(repeating: "学", count: 76)
        #expect(SmartSegmenter.analyzeText(cjk76).reachesHardTextLimit)

        // Mixed proportional limits: 15/28 + 25/45 > 1.0 (soft); 26/52 + 38/76 >= 1.0 (hard).
        let mixedSoft = (1...15).map { "term\($0)" }.joined(separator: " ") + String(repeating: "字", count: 25)
        let mmSoft = SmartSegmenter.analyzeText(mixedSoft)
        #expect(mmSoft.latinWordCount == 15)
        #expect(mmSoft.cjkCharCount == 25)
        #expect(mmSoft.exceedsSoftTextLimit)
        #expect(!mmSoft.reachesHardTextLimit)

        let mixedHard = (1...26).map { "term\($0)" }.joined(separator: " ") + String(repeating: "字", count: 38)
        #expect(SmartSegmenter.analyzeText(mixedHard).reachesHardTextLimit)

        // Decimals count as a single token.
        let decimalMetrics = SmartSegmenter.analyzeText("pi equals 3.14")
        #expect(decimalMetrics.latinWordCount == 3)
    }

    @Test func trueSentenceEndExcludesAcademicAbbreviationsInitialsAndDecimals() {
        let nonSentenceEnds = [
            "Prof.",
            "Dr.",
            "Mr.",
            "Mrs.",
            "Ms.",
            "Fig.",
            "Eq.",
            "Vol.",
            "No.",
            "Ch.",
            "Sec.",
            "Smith et al.",
            "e.g.",
            "i.e.",
            "vs.",
            "etc.",
            "J."
        ]
        for sample in nonSentenceEnds {
            #expect(!SmartSegmenter.endsWithRealSentenceBoundary(sample), "Expected false for \(sample)")
        }

        // Decimals inside a sentence must never be treated as sentence ends.
        let decimalChars = Array("Value is 3.14 and threshold is 0.85 today")
        let dotIndices = decimalChars.indices.filter { decimalChars[$0] == "." }
        #expect(dotIndices.count == 2)
        for index in dotIndices {
            #expect(!SmartSegmenter.isTrueSentenceEnd(in: decimalChars, at: index))
        }

        // True sentence ends return true.
        for sample in ["Converges.", "Does it converge?", "Look!", "收敛了。", "真的吗？", "太好了！", "第一部分；", "Quoted.\" "] {
            #expect(SmartSegmenter.endsWithRealSentenceBoundary(sample), "Expected true for \(sample)")
        }

        // Soft split on a sentence packed with abbreviations/decimals must NOT split inside them.
        let academic = "As Prof. J. Smith et al. showed in Fig. 2 and Eq. 1 (e.g. 3.14 vs. 0.85), the optimization algorithm converges steadily under standard Lipschitz smoothness assumptions across deep networks"
        let split = SmartSegmenter.findSplit(in: academic, hard: false)
        #expect(split != nil)
        if let split {
            #expect(split.leadingText.hasSuffix(","))
            #expect(split.leadingText.contains("Prof. J. Smith et al."))
            #expect(split.leadingText.contains("3.14 vs. 0.85"))
        }
    }

    @Test func longAcademicEnglishUnsplitUtteranceSplitsNaturallyAndRemapsPrefixWithoutDuplication() {
        var stabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)

        // Start of a 25-second continuous academic sentence on sentence_id "1".
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "1",
                text: "Today we examine stochastic gradient descent in high-dimensional non-convex landscapes",
                startedAt: 0.0
            ),
            at: 4.0
        )
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .provisional)

        // At t=12s (exceeds 10s soft limit & >28 words) with a clause boundary -> commits first half!
        let part1Raw = "Today we examine stochastic gradient descent in high-dimensional non-convex landscapes, where saddle points outnumber local minima dramatically and standard second-order methods become prohibitively expensive to compute, so practitioners rely on adaptive momentum schedules"
        _ = stabilizer.apply(
            .partial(providerSentenceID: "1", text: part1Raw, startedAt: 0.0),
            at: 12.0
        )
        let committedAfterFirstSplit = stabilizer.segments.filter { $0.state == .committed }
        let provisionalAfterFirstSplit = stabilizer.segments.filter { $0.state == .provisional }
        #expect(committedAfterFirstSplit.count == 1)
        #expect(provisionalAfterFirstSplit.count == 1)
        #expect(committedAfterFirstSplit[0].endedAt != nil)
        #expect(committedAfterFirstSplit[0].endedAt! > 0.0 && committedAfterFirstSplit[0].endedAt! < 12.0)

        let firstCommittedText = committedAfterFirstSplit[0].sourceText
        #expect(firstCommittedText.contains("stochastic gradient descent"))
        #expect(!provisionalAfterFirstSplit[0].sourceText.contains("stochastic gradient descent"))

        // ASR revises capitalization & punctuation inside the ALREADY-committed prefix and keeps talking!
        let revisedContinuation = "Today, we examine Stochastic Gradient Descent in high-dimensional non-convex landscapes, where saddle points outnumber local minima dramatically and standard second-order methods become prohibitively expensive to compute, so practitioners rely on adaptive momentum schedules to escape flat regions quickly."
        _ = stabilizer.apply(
            .partial(providerSentenceID: "1", text: revisedContinuation, startedAt: 0.0),
            at: 17.0
        )
        // Must NOT re-emit the already-committed first half!
        let allProvisionalText = stabilizer.segments
            .filter { $0.state == .provisional }
            .map(\.sourceText)
            .joined(separator: " ")
        #expect(!allProvisionalText.lowercased().contains("stochastic gradient descent"))

        // Final arrives at t=25s with minor punctuation revision in committed prefix.
        let finalUtterance = "Today, we examine Stochastic Gradient Descent in high-dimensional non-convex landscapes; where saddle points outnumber local minima dramatically and standard second-order methods become prohibitively expensive to compute, so practitioners rely on adaptive momentum schedules to escape flat regions quickly and stabilize training."
        _ = stabilizer.apply(
            .final(providerSentenceID: "1", text: finalUtterance, startedAt: 0.0, endedAt: 25.0),
            at: 25.0
        )

        #expect(stabilizer.segments.allSatisfy { $0.state == .committed })
        #expect(stabilizer.segments.count >= 2)
        // Verify the phrase from the committed prefix appears ONLY ONCE across all committed segments.
        let occurrences = stabilizer.segments.filter {
            $0.sourceText.lowercased().contains("stochastic gradient descent")
        }.count
        #expect(occurrences == 1)
        #expect(stabilizer.segments.last?.sourceText.contains("stabilize training.") == true)
    }

    @Test func hardLimitSplitsUnpunctuatedEnglishAndMixedCJKWithoutSplittingLatinWords() {
        // 56 unpunctuated English words -> reaches hard limit (>= 52 words) and splits at whitespace.
        let unpunctuatedEnglish = (1...56).map { "token\($0)" }.joined(separator: " ")
        var englishStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = englishStabilizer.apply(
            .partial(providerSentenceID: "en", text: unpunctuatedEnglish, startedAt: 0.0),
            at: 19.0
        )
        let committedEn = englishStabilizer.segments.filter { $0.state == .committed }
        let provisionalEn = englishStabilizer.segments.filter { $0.state == .provisional }
        #expect(committedEn.count == 1)
        #expect(provisionalEn.count == 1)

        // Verify zero split words: rejoining committed + provisional matches the original word list 100%.
        let rejoinedWords = (committedEn[0].sourceText + " " + provisionalEn[0].sourceText)
            .split(separator: " ")
            .map(String.init)
        #expect(rejoinedWords == unpunctuatedEnglish.split(separator: " ").map(String.init))

        // Mixed CJK + English exceeding hard limit with no punctuation -> must not split inside "Transformer".
        let mixedCJK = String(repeating: "注意", count: 22) + "Transformer" + String(repeating: "模型", count: 22)
        var cjkStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = cjkStabilizer.apply(
            .partial(providerSentenceID: "zh", text: mixedCJK, startedAt: 0.0),
            at: 19.0
        )
        #expect(cjkStabilizer.segments.count == 2)
        let combinedParts = cjkStabilizer.segments.map(\.sourceText)
        #expect(combinedParts.contains { $0.contains("Transformer") })
        #expect(combinedParts.joined() == mixedCJK)
    }

    @Test func remapConsumedPrefixIndexHandlesPunctuationCaseEditsAndUnrelatedSentences() {
        let old = "hello world and then we continue"
        let oldConsumed = old.range(of: "world")!.upperBound

        // Case & punctuation revisions in prefix map cleanly past trailing punctuation/spaces.
        let revised = "Hello, World! And then we continue further."
        let mapped = SmartSegmenter.remapConsumedPrefixIndex(
            oldUtterance: old,
            oldConsumed: oldConsumed,
            newUtterance: revised
        )
        #expect(String(revised[mapped...]) == "And then we continue further.")

        // Minor 1-word ASR tweak inside prefix still aligns via fuzzy prefix similarity.
        let fuzzyOld = "today we study gradient descent optimization in detail"
        let fuzzyConsumed = fuzzyOld.range(of: "descent")!.upperBound
        let fuzzyNew = "Today we studied gradient descent, optimization in detail now."
        let fuzzyMapped = SmartSegmenter.remapConsumedPrefixIndex(
            oldUtterance: fuzzyOld,
            oldConsumed: fuzzyConsumed,
            newUtterance: fuzzyNew
        )
        #expect(String(fuzzyNew[fuzzyMapped...]).hasPrefix("optimization in detail"))

        // Completely unrelated new sentence resets to startIndex.
        let unrelated = "Completely different sentence about databases."
        let reset = SmartSegmenter.remapConsumedPrefixIndex(
            oldUtterance: old,
            oldConsumed: oldConsumed,
            newUtterance: unrelated
        )
        #expect(reset == unrelated.startIndex)

        // Long 600+ scalar prefix with a minor ASR revision remaps cleanly via single-pass DP.
        let longPrefix = (1...80).map { "academicword\($0)" }.joined(separator: " ")
        let longOld = longPrefix + " remaining clause here"
        let longOldConsumed = longOld.range(of: "academicword80")!.upperBound
        let longRevised = longPrefix.replacingOccurrences(of: "academicword12", with: "academicwords12")
            + ", remaining clause here and more."
        let longMapped = SmartSegmenter.remapConsumedPrefixIndex(
            oldUtterance: longOld,
            oldConsumed: longOldConsumed,
            newUtterance: longRevised
        )
        #expect(String(longRevised[longMapped...]) == "remaining clause here and more.")
    }

    @Test func microIntroMergesWithinWindowAutoCommitsAfterGapAndFlushesOnFinalize() {
        // Case A: English micro-intro merges with immediate follow-up (<= 1.5s gap) on the same segment ID.
        var enStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = enStabilizer.apply(.final(providerSentenceID: "1", text: "Well,", startedAt: 1.0, endedAt: 1.3))
        #expect(enStabilizer.hasPendingMicroIntro)
        #expect(enStabilizer.segments.count == 1)
        #expect(enStabilizer.segments[0].state == .provisional)
        let introSegmentID = enStabilizer.segments[0].id

        _ = enStabilizer.apply(.partial(providerSentenceID: "2", text: "today we study", startedAt: 2.0))
        #expect(!enStabilizer.hasPendingMicroIntro)
        #expect(enStabilizer.segments.count == 1)
        #expect(enStabilizer.segments[0].id == introSegmentID)
        #expect(enStabilizer.segments[0].sourceText == "Well, today we study")

        _ = enStabilizer.apply(.final(providerSentenceID: "2", text: "today we study optimization.", startedAt: 2.0, endedAt: 3.6))
        #expect(enStabilizer.segments.count == 1)
        #expect(enStabilizer.segments[0].id == introSegmentID)
        #expect(enStabilizer.segments[0].state == .committed)
        #expect(enStabilizer.segments[0].sourceText == "Well, today we study optimization.")
        #expect(enStabilizer.segments[0].startedAt == 1.0)
        #expect(enStabilizer.segments[0].endedAt == 3.6)

        // Case B: Chinese micro-intro joins smoothly without an artificial space.
        var zhStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = zhStabilizer.apply(.final(providerSentenceID: "1", text: "那么接下来", startedAt: 0.5, endedAt: 1.0))
        #expect(zhStabilizer.hasPendingMicroIntro)
        _ = zhStabilizer.apply(.final(providerSentenceID: "2", text: "我们讨论注意力机制。", startedAt: 1.8, endedAt: 3.2))
        #expect(zhStabilizer.segments.count == 1)
        #expect(zhStabilizer.segments[0].sourceText == "那么接下来我们讨论注意力机制。")
        #expect(zhStabilizer.segments[0].state == .committed)

        // Case C: Silence gap > 1.5s promotes micro-intro independently.
        var gapStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = gapStabilizer.apply(.final(providerSentenceID: "1", text: "So today", startedAt: 1.0, endedAt: 1.4))
        #expect(gapStabilizer.hasPendingMicroIntro)
        _ = gapStabilizer.apply(.final(providerSentenceID: "2", text: "We begin chapter three.", startedAt: 3.5, endedAt: 5.0))
        #expect(gapStabilizer.segments.count == 2)
        #expect(gapStabilizer.segments.map(\.sourceText) == ["So today", "We begin chapter three."])
        #expect(gapStabilizer.segments.allSatisfy { $0.state == .committed })

        // Case D: Terminal punctuation (? ! .) commits immediately (not parked as micro-intro).
        var punctuatedStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = punctuatedStabilizer.apply(.final(providerSentenceID: "1", text: "Why?", startedAt: 0.0, endedAt: 0.5))
        #expect(!punctuatedStabilizer.hasPendingMicroIntro)
        #expect(punctuatedStabilizer.segments[0].state == .committed)

        // Case E: finalizeProviderTask flushes parked micro-intro so tail words are never lost.
        var flushStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = flushStabilizer.apply(.final(providerSentenceID: "1", text: "Okay so", startedAt: 2.0, endedAt: 2.4))
        #expect(flushStabilizer.hasPendingMicroIntro)
        let flushed = flushStabilizer.finalizeProviderTask()
        #expect(!flushStabilizer.hasPendingMicroIntro)
        #expect(flushed.count == 1)
        #expect(flushed[0].state == .committed)
        #expect(flushed[0].sourceText == "Okay so")
    }

    @Test @MainActor func e2eSilentWAVExercisesMicroIntroMergeTimerPromotionAndLongSentenceSplit() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-smart-segmenter")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.seg.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-seg.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 2.0)
            ]
        )

        let longFiftyFourWordRunOn = (1...54).map { "clauseword\($0)" }.joined(separator: " ")
        let script = DebugFixtureScript(
            workspaceID: "smart-seg-ws",
            asr: .init(
                events: [
                    // 1. Micro-intro followed immediately (gap 0.3s <= 1.5s) -> merges into one segment.
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Well,",
                        beginTimeMS: 0,
                        endTimeMS: 300,
                        sentenceEnd: true
                    ),
                    .init(
                        afterAudioBytes: 6_400,
                        sentenceID: 2,
                        text: "we derive gradient descent.",
                        beginTimeMS: 600,
                        endTimeMS: 1_400,
                        sentenceEnd: true
                    ),
                    // 2. Long 54-word unsplit partial -> hard split commits first half before final.
                    .init(
                        afterAudioBytes: 9_600,
                        sentenceID: 3,
                        text: longFiftyFourWordRunOn,
                        beginTimeMS: 1_600,
                        sentenceEnd: false
                    ),
                    .init(
                        afterAudioBytes: 12_800,
                        sentenceID: 3,
                        text: longFiftyFourWordRunOn + " ending.",
                        beginTimeMS: 1_600,
                        endTimeMS: 2_800,
                        sentenceEnd: true
                    ),
                    // 3. Standalone trailing micro-intro -> promoted by wall-clock idle timer!
                    .init(
                        afterAudioBytes: 16_000,
                        sentenceID: 4,
                        text: "那么接下来",
                        beginTimeMS: 3_000,
                        endTimeMS: 3_400,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                fallbackPrefix: "[译]"
            )
        )
        let scriptURL = sandbox.appendingPathComponent("smart-seg-script.json")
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
            appState.microIntroPromotionDelay = .milliseconds(120)

            await appState.startSession()
            #expect(appState.captureError == nil)

            // Wait for merged intro (1) + split long sentence (2 segments) + timer-promoted trailing intro (1) = 4 completed segments.
            try await waitUntilMainActor(timeout: .seconds(5), description: "all 4 smart-segmented utterances completed") {
                appState.captionSegments.count == 4
                    && appState.captionSegments.allSatisfy { $0.state == .completed }
            }

            #expect(appState.captionSegments[0].sourceText == "Well, we derive gradient descent.")
            #expect(appState.captionSegments[1].sourceText.hasPrefix("clauseword1 "))
            #expect(appState.captionSegments[2].sourceText.hasSuffix("ending."))
            #expect(!appState.captionSegments[2].sourceText.contains("clauseword1 "))
            #expect(appState.captionSegments[3].sourceText == "那么接下来")

            await appState.stopSession()
            #expect(appState.phase == .completed)

            let sessionsURL = storageDir.appendingPathComponent("Sessions.json")
            let saved = try #require(LocalSessionHistoryStore(fileURL: sessionsURL).load().first)
            #expect(saved.segments.count == 4)
            #expect(saved.segments.allSatisfy { $0.state == .completed })
        }
    }

    @Test func ruleA1MultiSentenceSingleIDAutoSplitsWithUnlimitedSplitsAndRemapImmunity() {
        var stabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)

        // Sentence 1 completes in stablePrefixText while sentence 2 begins in same sentence_id "1".
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "1",
                text: "Today we study gradient descent. Next we check convergence",
                startedAt: 0.0,
                stablePrefixText: "Today we study gradient descent. Next"
            ),
            at: 2.2
        )
        #expect(stabilizer.segments.count == 2)
        #expect(stabilizer.segments[0].state == .committed)
        #expect(stabilizer.segments[0].sourceText == "Today we study gradient descent.")
        #expect(stabilizer.segments[1].state == .provisional)
        #expect(stabilizer.segments[1].sourceText == "Next we check convergence")

        // Regression test against historical GPT Option B `hasPrefix` bug:
        // ASR tweaks punctuation and capitalization in ALREADY-committed sentence 1 AND adds sentence 2 + 3!
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "1",
                text: "Today, we study Gradient Descent! Next we check convergence rates. Finally we tune learning rates",
                startedAt: 0.0,
                stablePrefixText: "Today, we study Gradient Descent! Next we check convergence rates. Finally"
            ),
            at: 4.8
        )
        #expect(stabilizer.segments.count == 3)
        #expect(stabilizer.segments[0].state == .committed)
        #expect(stabilizer.segments[0].sourceText == "Today we study gradient descent.")
        #expect(stabilizer.segments[1].state == .committed)
        #expect(stabilizer.segments[1].sourceText == "Next we check convergence rates.")
        #expect(stabilizer.segments[2].state == .provisional)
        #expect(stabilizer.segments[2].sourceText == "Finally we tune learning rates")

        // ASR revises sentence 2 punctuation in final -> commits ONLY sentence 3 with zero duplication!
        _ = stabilizer.apply(
            .final(
                providerSentenceID: "1",
                text: "Today, we study Gradient Descent! Next, we check convergence rates. Finally we tune learning rates carefully.",
                startedAt: 0.0,
                endedAt: 6.5
            ),
            at: 6.5
        )
        #expect(stabilizer.segments.count == 3)
        #expect(stabilizer.segments.allSatisfy { $0.state == .committed })
        #expect(stabilizer.segments.map(\.sourceText) == [
            "Today we study gradient descent.",
            "Next we check convergence rates.",
            "Finally we tune learning rates carefully."
        ])
    }

    @Test func ruleA1HandlesChineseQuestionsTinyFragmentsAndSpeculativeStashThresholds() {
        // Chinese multi-sentence split inside single sentence_id.
        var zhStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = zhStabilizer.apply(
            .partial(
                providerSentenceID: "zh1",
                text: "今天我们学习梯度下降算法。接下来看收敛性证明",
                startedAt: 0.0,
                stablePrefixText: "今天我们学习梯度下降算法。接"
            ),
            at: 2.0
        )
        #expect(zhStabilizer.segments.count == 2)
        #expect(zhStabilizer.segments[0].state == .committed)
        #expect(zhStabilizer.segments[0].sourceText == "今天我们学习梯度下降算法。")
        #expect(zhStabilizer.segments[1].state == .provisional)
        #expect(zhStabilizer.segments[1].sourceText == "接下来看收敛性证明")

        // Short question mark ("Why?") qualifies; tiny declarative fragment ("Yes.") does not split standalone.
        var fragStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = fragStabilizer.apply(
            .partial(
                providerSentenceID: "f1",
                text: "Yes. Today we study gradient descent. Next topic",
                startedAt: 0.0,
                stablePrefixText: nil
            ),
            at: 2.5
        )
        #expect(fragStabilizer.segments.count == 2)
        #expect(fragStabilizer.segments[0].sourceText == "Yes. Today we study gradient descent.")
        #expect(fragStabilizer.segments[0].state == .committed)
        #expect(fragStabilizer.segments[1].sourceText == "Next topic")
        #expect(fragStabilizer.segments[1].state == .provisional)

        var qStabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = qStabilizer.apply(
            .partial(
                providerSentenceID: "q1",
                text: "Why? Because step sizes decay.",
                startedAt: 0.0,
                stablePrefixText: nil
            ),
            at: 1.5
        )
        #expect(qStabilizer.segments.count == 2)
        #expect(qStabilizer.segments[0].sourceText == "Why?")
        #expect(qStabilizer.segments[0].state == .committed)
        #expect(qStabilizer.segments[1].sourceText == "Because step sizes decay.")
        #expect(qStabilizer.segments[1].state == .provisional)

        // Stable boundary + only 1 speculative stash word must NOT split yet; >= 2 speculative words DO split.
        var stashThresh = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = stashThresh.apply(
            .partial(
                providerSentenceID: "s1",
                text: "First sentence is complete. And",
                startedAt: 0.0,
                stablePrefixText: "First sentence is complete."
            ),
            at: 1.0
        )
        #expect(stashThresh.segments.count == 1)
        #expect(stashThresh.segments[0].state == .provisional)

        _ = stashThresh.apply(
            .partial(
                providerSentenceID: "s1",
                text: "First sentence is complete. And then",
                startedAt: 0.0,
                stablePrefixText: "First sentence is complete."
            ),
            at: 1.4
        )
        #expect(stashThresh.segments.count == 2)
        #expect(stashThresh.segments[0].state == .committed)
        #expect(stashThresh.segments[0].sourceText == "First sentence is complete.")
        #expect(stashThresh.segments[1].state == .provisional)
        #expect(stashThresh.segments[1].sourceText == "And then")
    }

    @Test func qwen31SpeculativeStashPeriodAbbreviationsAndSplitDecimalNeverTriggerPrematureSplit() {
        var stabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)

        // Period inside speculative `stash` must NOT trigger Rule A1 or Rule A2!
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "1",
                text: "Today we study gradient descent. Next we discuss momentum",
                startedAt: 0.0,
                stablePrefixText: "Today we study"
            ),
            at: 1.5
        )
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .provisional)
        #expect(!stabilizer.hasPendingPunctuatedCommit)

        // Purely speculative lookahead (`stablePrefixText == ""`) with period must NOT trigger Rule A1 or A2.
        var lookahead = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = lookahead.apply(
            .partial(
                providerSentenceID: "2",
                text: "Speculative sentence one. Speculative two.",
                startedAt: 1.0,
                stablePrefixText: ""
            ),
            at: 2.0
        )
        #expect(lookahead.segments.count == 1)
        #expect(lookahead.segments[0].state == .provisional)
        #expect(!lookahead.hasPendingPunctuatedCommit)

        // Academic abbreviations (`Prof. Smith`, `e.g.`, `3.14`) and decimal split across `sentence.text` + `stash` ("3." + "14").
        var academic = TranscriptStabilizer(enablesMicroIntroMerge: true)
        _ = academic.apply(
            .partial(
                providerSentenceID: "3",
                text: "Prof. Smith gave e.g. 3.14 and more values",
                startedAt: 0.0,
                stablePrefixText: "Prof. Smith gave e.g. 3."
            ),
            at: 2.0
        )
        #expect(academic.segments.count == 1)
        #expect(academic.segments[0].state == .provisional)
        #expect(!academic.hasPendingPunctuatedCommit)
    }

    @Test func ruleA2PunctuatedPauseAutoCommitPromotesWithoutDuplicatingFinalOrContinuation() {
        var stabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)

        // Synchronous partial with terminal period and NO continuation stays `.provisional` synchronously.
        _ = stabilizer.apply(
            .partial(providerSentenceID: "1", text: "Hello world.", startedAt: 0.0),
            at: 0.5
        )
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .provisional)
        // Tiny 2-word fragment does not qualify for 320ms auto-commit.
        #expect(!stabilizer.hasPendingPunctuatedCommit)

        // Substantial sentence with zero speculative stash qualifies for Rule A2, still `.provisional` synchronously.
        _ = stabilizer.apply(
            .partial(providerSentenceID: "1", text: "Today we study gradient descent.", startedAt: 0.0),
            at: 1.2
        )
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .provisional)
        #expect(stabilizer.hasPendingPunctuatedCommit)

        // 320ms pause elapses -> promotePunctuatedUtterances commits in-place cleanly.
        let promoted = stabilizer.promotePunctuatedUtterances(at: 1.52)
        #expect(promoted)
        #expect(!stabilizer.hasPendingPunctuatedCommit)
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .committed)
        #expect(stabilizer.segments[0].sourceText == "Today we study gradient descent.")
        #expect(stabilizer.segments[0].endedAt == 1.52)

        // Speaker resumes talking within the SAME sentence_id before ASR's 1300ms silence timeout!
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "1",
                text: "Today, we study Gradient Descent. Next we derive momentum.",
                startedAt: 0.0,
                stablePrefixText: nil
            ),
            at: 2.6
        )
        #expect(stabilizer.segments.count == 2)
        #expect(stabilizer.segments[0].state == .committed)
        #expect(stabilizer.segments[0].sourceText == "Today we study gradient descent.")
        #expect(stabilizer.segments[1].state == .provisional)
        #expect(stabilizer.segments[1].sourceText == "Next we derive momentum.")
        #expect(stabilizer.hasPendingPunctuatedCommit)

        // Promote second sentence after pause, then receive ASR `.final` matching both sentences -> ZERO duplicates!
        let promotedSecond = stabilizer.promotePunctuatedUtterances(at: 2.95)
        #expect(promotedSecond)
        #expect(stabilizer.segments.count == 2)
        #expect(stabilizer.segments.allSatisfy { $0.state == .committed })

        _ = stabilizer.apply(
            .final(
                providerSentenceID: "1",
                text: "Today, we study Gradient Descent. Next, we derive momentum.",
                startedAt: 0.0,
                endedAt: 4.2
            ),
            at: 4.2
        )
        #expect(stabilizer.segments.count == 2)
        #expect(stabilizer.segments.map(\.sourceText) == [
            "Today we study gradient descent.",
            "Next we derive momentum."
        ])
    }

    @Test func ruleBSoftSplitPrefersStabilizedPrefixAndSkipsSpeculativeStashComma() {
        var stabilizer = TranscriptStabilizer(enablesMicroIntroMerge: true)
        let stablePart = (1...20).map { "stable\($0)" }.joined(separator: " ")
        let stashPart = ", " + (21...32).map { "speculative\($0)" }.joined(separator: " ")

        // Total > 28 words (exceeds soft limit), but the ONLY comma is inside speculative `stash`!
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "b1",
                text: stablePart + stashPart,
                startedAt: 0.0,
                stablePrefixText: stablePart
            ),
            at: 11.0
        )
        #expect(stabilizer.segments.count == 1)
        #expect(stabilizer.segments[0].state == .provisional)

        // Once the comma moves into `stablePrefixText`, soft split commits only the stabilized clause.
        let stabilizedWithComma = (1...18).map { "stable\($0)" }.joined(separator: " ") + ", stable19 stable20"
        _ = stabilizer.apply(
            .partial(
                providerSentenceID: "b1",
                text: stabilizedWithComma + " " + (21...32).map { "speculative\($0)" }.joined(separator: " "),
                startedAt: 0.0,
                stablePrefixText: stabilizedWithComma
            ),
            at: 11.5
        )
        #expect(stabilizer.segments.count == 2)
        #expect(stabilizer.segments[0].state == .committed)
        #expect(!stabilizer.segments[0].sourceText.contains("speculative"))
        #expect(stabilizer.segments[1].state == .provisional)
    }

    @Test func speechSessionCoordinatorClampsStablePrefixAfterDeduplicationTrim() {
        // Trimmed overlap removes part of stablePrefixText -> remaining stable prefix aligns with cleanedText.
        let clampedPartial = SpeechSessionCoordinator.clampStablePrefix(
            "old overlap. Hello world",
            rawText: "old overlap. Hello world tail",
            cleanedText: "Hello world tail",
            wasTrimmed: true
        )
        #expect(clampedPartial == "Hello world")

        // Trimmed overlap consumes all of stablePrefixText -> remaining text is purely speculative ("").
        let clampedEmpty = SpeechSessionCoordinator.clampStablePrefix(
            "old overlap.",
            rawText: "old overlap. speculative tail",
            cleanedText: "speculative tail",
            wasTrimmed: true
        )
        #expect(clampedEmpty == "")

        // Untrimmed nil stays nil.
        let untouchedNil = SpeechSessionCoordinator.clampStablePrefix(
            nil,
            rawText: "Fresh sentence.",
            cleanedText: "Fresh sentence.",
            wasTrimmed: false
        )
        #expect(untouchedNil == nil)
    }

    @Test @MainActor func e2eSilentWAVAutoCommitsStabilizedPunctuatedSentenceAfter320msPause() async throws {
        let sandbox = try makeSandboxDirectory(name: "e2e-rule-a2-320ms")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let storageDir = sandbox.appendingPathComponent("Storage", isDirectory: true)
        let defaultsSuite = "com.lecturecaption.e2e.a2.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite) }

        let audioURL = sandbox.appendingPathComponent("lecture-a2.wav")
        try writeSyntheticWAV(
            to: audioURL,
            sampleRate: 16_000,
            segments: [
                .silence(duration: 0.06),
                .tone(frequency: 440, amplitude: 0.25, duration: 2.2)
            ]
        )

        let script = DebugFixtureScript(
            workspaceID: "rule-a2-ws",
            asr: .init(
                events: [
                    // 1. Speculative stash period must NOT commit early.
                    .init(
                        afterAudioBytes: 3_200,
                        sentenceID: 1,
                        text: "Today we study",
                        stashText: " gradient descent.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // 2. Stabilized punctuated partial (zero stash) followed by 600ms silence before ASR final ->
                    //    AppState's 320ms timer promotes and translates BEFORE ASR final arrives!
                    .init(
                        afterAudioBytes: 3_200,
                        delayMS: 60,
                        sentenceID: 1,
                        text: "Today we study gradient descent.",
                        beginTimeMS: 0,
                        sentenceEnd: false
                    ),
                    // 3. Delayed ASR final matching already-promoted sentence -> zero duplication!
                    .init(
                        afterAudioBytes: 3_200,
                        delayMS: 450,
                        sentenceID: 1,
                        text: "Today we study gradient descent.",
                        beginTimeMS: 0,
                        endTimeMS: 1_500,
                        sentenceEnd: true
                    )
                ]
            ),
            translation: .init(
                enabled: true,
                fallbackPrefix: "[译]"
            )
        )
        let scriptURL = sandbox.appendingPathComponent("rule-a2-script.json")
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
                punctuatedCommitInterval: .milliseconds(120),
                stopASRDrainTimeout: .seconds(2),
                stopTranslationDrainTimeout: .seconds(2)
            )
            await appState.startSession()
            #expect(appState.captureError == nil)

            try await waitUntilMainActor(timeout: .seconds(5), description: "320ms pause auto-commit translated") {
                appState.captionSegments.count == 1
                    && appState.captionSegments[0].state == .completed
                    && appState.captionSegments[0].sourceText == "Today we study gradient descent."
            }

            // Wait past the delayed ASR final to confirm zero duplication.
            try await Task.sleep(for: .milliseconds(550))
            #expect(appState.captionSegments.count == 1)
            #expect(appState.captionSegments[0].sourceText == "Today we study gradient descent.")

            await appState.stopSession()
            #expect(appState.phase == .completed)
            let saved = try #require(
                LocalSessionHistoryStore(fileURL: storageDir.appendingPathComponent("Sessions.sqlite")).load().first
            )
            #expect(saved.segments.count == 1)
            #expect(saved.segments[0].state == .completed)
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
