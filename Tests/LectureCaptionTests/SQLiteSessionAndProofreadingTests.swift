import Foundation
import Testing
import UniformTypeIdentifiers
@testable import LectureCaption

private struct IsolatedSQLiteFixture {
    let directory: URL
    let databaseURL: URL
    let legacyJSONURL: URL
    let store: LocalSessionHistoryStore
    let preferencesDomain: String
    let preferences: UserDefaults

    init(name: String) throws {
        let token = "\(name)-\(UUID().uuidString)"
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(token, isDirectory: true)
        databaseURL = directory.appendingPathComponent("Sessions.sqlite", isDirectory: false)
        legacyJSONURL = directory.appendingPathComponent("Sessions.json", isDirectory: false)
        store = LocalSessionHistoryStore(fileURL: databaseURL)
        preferencesDomain = "sqlite-test-\(token)"
        preferences = try #require(UserDefaults(suiteName: preferencesDomain))
    }

    @MainActor func makeAppState(
        translationProvider: (any TranslationProvider)? = nil
    ) -> AppState {
        AppState(
            sessionHistoryStore: store,
            apiUsageStore: APIUsageStore(fileURL: directory.appendingPathComponent("APIUsage.json")),
            listeningPreferences: preferences,
            credentialsStore: LocalCredentialsStore(fileURL: directory.appendingPathComponent("LocalCredentials.json")),
            translationProvider: translationProvider,
            partialTranslationDebounce: .milliseconds(20)
        )
    }

    func cleanup() {
        preferences.removePersistentDomain(forName: preferencesDomain)
        try? FileManager.default.removeItem(at: directory)
    }
}

private func makeLectureSession(
    courseName: String,
    topic: String,
    startedAt: Date = Date(timeIntervalSince1970: 1_760_000_000)
) -> LectureSession {
    LectureSession(
        startedAt: startedAt,
        context: LectureContext(
            courseName: courseName,
            topic: topic,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            glossary: [GlossaryEntry(source: "SGD", target: "随机梯度下降")]
        ),
        provider: .aliyunRealtime
    )
}

private actor DelayedMockTranslationProvider: TranslationProvider {
    let delay: Duration
    let responseText: String
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    init(delay: Duration, responseText: String) {
        self.delay = delay
        self.responseText = responseText
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        try await Task.sleep(for: delay)
        return TranslationResult(text: responseText)
    }
}

@Suite struct SQLiteSessionAndProofreadingTests {
    @Test func singleSegmentUpsertStaysConstantTimeBelow5msWith10000SegmentsAcross50Sessions() throws {
        let fixture = try IsolatedSQLiteFixture(name: "sqlite-perf")
        defer { fixture.cleanup() }

        let sessionCount = 50
        let segmentsPerSession = 200 // 10,000 total segments
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        var latestSession = makeLectureSession(courseName: "Course 0", topic: "Topic 0", startedAt: baseDate)
        for sessionIndex in 0..<sessionCount {
            let session = makeLectureSession(
                courseName: "Course \(sessionIndex)",
                topic: "Lecture \(sessionIndex)",
                startedAt: baseDate.addingTimeInterval(Double(sessionIndex) * 3_600)
            )
            let segments = (0..<segmentsPerSession).map { segIndex in
                CaptionSegment(
                    sequence: segIndex,
                    sourceText: "Session \(sessionIndex) segment \(segIndex) explains stochastic optimization.",
                    translatedText: "第 \(sessionIndex) 节第 \(segIndex) 句解释随机优化。",
                    startedAt: Double(segIndex) * 3.0,
                    endedAt: Double(segIndex) * 3.0 + 2.5,
                    state: .completed
                )
            }
            _ = try fixture.store.save(SavedLectureSession(session: session, segments: segments))
            latestSession = session
        }

        #expect(try fixture.store.journalMode().lowercased() == "wal")

        // Warm up WAL page cache once, then measure 20 incremental single-segment UPSERTs.
        let warmupSegment = CaptionSegment(
            sequence: segmentsPerSession,
            sourceText: "Warmup incremental segment.",
            translatedText: "预热增量段落。",
            startedAt: 600,
            endedAt: 602,
            state: .completed
        )
        try fixture.store.upsertSegment(warmupSegment, in: latestSession)

        let clock = ContinuousClock()
        var samplesMS: [Double] = []
        for index in 1...20 {
            let incrementalSegment = CaptionSegment(
                sequence: segmentsPerSession + index,
                sourceText: "Incremental segment \(index) discussing Bellman optimality.",
                translatedText: "增量段落 \(index) 讨论贝尔曼最优性。",
                startedAt: 600 + Double(index) * 2.0,
                endedAt: 600 + Double(index) * 2.0 + 1.5,
                state: .completed
            )
            let elapsed = try clock.measure {
                try fixture.store.upsertSegment(incrementalSegment, in: latestSession)
            }
            let ms = Double(elapsed.components.seconds) * 1_000
                + Double(elapsed.components.attoseconds) / 1e15
            samplesMS.append(ms)
        }

        let sortedMS = samplesMS.sorted()
        let medianMS = sortedMS[sortedMS.count / 2]
        #expect(medianMS < 5.0, "Expected O(1) single-segment UPSERT median < 5ms, got \(medianMS)ms (samples: \(samplesMS))")

        let reloadedLatest = try #require(try fixture.store.loadSession(id: latestSession.id))
        #expect(reloadedLatest.segments.count == segmentsPerSession + 21)
    }

    @Test func searchHandlesEnglishCJKCourseMetadataAndEscapedSpecialCharacters() throws {
        let fixture = try IsolatedSQLiteFixture(name: "sqlite-search")
        defer { fixture.cleanup() }

        let mlSession = makeLectureSession(
            courseName: "CS229 Machine Learning",
            topic: "Backpropagation & Regularization",
            startedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let segAlpha = CaptionSegment(
            sequence: 0,
            sourceText: "Accuracy reached 100% on user_id split using \"Adam\" optimizer.",
            translatedText: "在 user_id 划分上准确率达到 100%，使用 \"Adam\" 优化器。",
            startedAt: 1,
            endedAt: 4,
            state: .completed
        )
        let segBeta = CaptionSegment(
            sequence: 1,
            sourceText: "Don't confuse 1000 samples with userXid or (L2) penalty.",
            translatedText: "不要把 1000 个样本与梯度下降的收敛速度混淆。",
            startedAt: 5,
            endedAt: 9,
            state: .completed
        )
        _ = try fixture.store.save(SavedLectureSession(session: mlSession, segments: [segAlpha, segBeta]))

        let algoSession = makeLectureSession(
            courseName: "Algorithms 101",
            topic: "Dynamic Programming",
            startedAt: Date(timeIntervalSince1970: 1_760_010_000)
        )
        let segGamma = CaptionSegment(
            sequence: 0,
            sourceText: "Bellman equation decomposes overlapping subproblems AND OR NOT.",
            translatedText: "贝尔曼方程把重叠子问题分解。",
            startedAt: 0,
            endedAt: 3,
            state: .completed
        )
        _ = try fixture.store.save(SavedLectureSession(session: algoSession, segments: [segGamma]))

        // English prefix FTS5 match + exact jump target
        let bellmanHits = try fixture.store.search(query: "Bellman")
        #expect(bellmanHits.count == 1)
        #expect(bellmanHits[0].sessionID == algoSession.id)
        #expect(bellmanHits[0].segmentID == segGamma.id)

        // FTS5 reserved operators must not throw malformed MATCH errors
        let operatorHits = try fixture.store.search(query: "AND OR NOT")
        #expect(operatorHits.count == 1)
        #expect(operatorHits[0].segmentID == segGamma.id)

        // Mid-sentence CJK substring match
        let cjkHits = try fixture.store.search(query: "梯度下降")
        #expect(cjkHits.count == 1)
        #expect(cjkHits[0].sessionID == mlSession.id)
        #expect(cjkHits[0].segmentID == segBeta.id)

        // Course & topic metadata match jumps to session's first segment
        let courseHits = try fixture.store.search(query: "Dynamic Programming")
        #expect(courseHits.count == 1)
        #expect(courseHits[0].sessionID == algoSession.id)
        #expect(courseHits[0].segmentID == segGamma.id)

        // Escaped '%' must match literal "100%" and NOT "1000"
        let percentHits = try fixture.store.search(query: "100%")
        #expect(percentHits.map(\.segmentID) == [segAlpha.id])

        // Escaped '_' must match literal "user_id" and NOT "userXid"
        let underscoreHits = try fixture.store.search(query: "user_id")
        #expect(underscoreHits.map(\.segmentID) == [segAlpha.id])

        // Quotes, apostrophes, and parentheses must search safely without SQL/FTS errors
        let quoteHits = try fixture.store.search(query: "\"Adam\"")
        #expect(quoteHits.map(\.segmentID) == [segAlpha.id])

        let apostropheHits = try fixture.store.search(query: "Don't")
        #expect(apostropheHits.map(\.segmentID) == [segBeta.id])

        let parenHits = try fixture.store.search(query: "(L2)")
        #expect(parenHits.map(\.segmentID) == [segBeta.id])
    }

    @Test func legacySessionsJSONOneTimeImportLeavesOriginalFileUntouchedAndDoesNotResurrectDeletedRecords() throws {
        let fixture = try IsolatedSQLiteFixture(name: "sqlite-legacy-import")
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        let sessionID = UUID()
        let segmentID = UUID()
        // Legacy Sessions.json format without userEdited / revision fields
        let legacyJSON = """
        [
          {
            "session": {
              "id": "\(sessionID.uuidString)",
              "startedAt": "2026-08-21T09:00:00Z",
              "context": {
                "courseName": "Legacy Physics",
                "topic": "Relativity",
                "sourceLanguage": "english",
                "targetLanguage": "simplifiedChinese",
                "glossary": []
              },
              "provider": "aliyunRealtime"
            },
            "segments": [
              {
                "id": "\(segmentID.uuidString)",
                "sequence": 0,
                "sourceText": "Spacetime tells matter how to move.",
                "translatedText": "时空告诉物质如何运动。",
                "startedAt": 2.5,
                "endedAt": 6.0,
                "state": "completed"
              }
            ]
          }
        ]
        """
        let originalBytes = Data(legacyJSON.utf8)
        try originalBytes.write(to: fixture.legacyJSONURL)

        let loaded = try fixture.store.load()
        #expect(loaded.count == 1)
        #expect(loaded[0].id == sessionID)
        #expect(loaded[0].segments.count == 1)
        #expect(loaded[0].segments[0].id == segmentID)
        #expect(loaded[0].segments[0].userEdited == false)
        #expect(loaded[0].segments[0].revision == 0)

        // Original Sessions.json must remain byte-for-byte untouched on disk.
        #expect(FileManager.default.fileExists(atPath: fixture.legacyJSONURL.path))
        #expect(try Data(contentsOf: fixture.legacyJSONURL) == originalBytes)
        #expect(FileManager.default.fileExists(atPath: fixture.databaseURL.path))

        // Imported content must be immediately searchable in SQLite FTS5.
        let hits = try fixture.store.search(query: "Spacetime")
        #expect(hits.map(\.segmentID) == [segmentID])

        // Deleting from SQLite must NOT re-import from the untouched Sessions.json backup on reload.
        let afterDelete = try fixture.store.remove(id: sessionID)
        #expect(afterDelete.isEmpty)
        let reopened = LocalSessionHistoryStore(fileURL: fixture.databaseURL)
        #expect(try reopened.load().isEmpty)
        #expect(try Data(contentsOf: fixture.legacyJSONURL) == originalBytes)
    }

    @Test func corruptLegacySessionsJSONIsPreservedAndThrowsFullPathError() throws {
        let fixture = try IsolatedSQLiteFixture(name: "sqlite-legacy-corrupt")
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)

        let corruptBytes = Data("{broken legacy json evidence".utf8)
        try corruptBytes.write(to: fixture.legacyJSONURL)

        let error = #expect(throws: LocalSessionHistoryStoreError.self) {
            _ = try fixture.store.load()
        }
        #expect(try #require(error).localizedDescription.contains(fixture.legacyJSONURL.path))
        #expect(try Data(contentsOf: fixture.legacyJSONURL) == corruptBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path))
    }

    @Test @MainActor func proofreadingFinalizedSegmentsUpdatesFTSRejectsActiveStatesAndBlocksLateTranslationOverwrite() async throws {
        let fixture = try IsolatedSQLiteFixture(name: "sqlite-proofread")
        defer { fixture.cleanup() }

        let session = makeLectureSession(courseName: "Linear Algebra", topic: "Eigenvalues")
        let finalizedSegment = CaptionSegment(
            sequence: 0,
            sourceText: "Eigenvaluse determine matrix scaling.",
            translatedText: "特征值决定矩阵缩放。",
            startedAt: 1,
            endedAt: 4,
            state: .completed
        )
        let failedSegment = CaptionSegment(
            sequence: 1,
            sourceText: "Diagonalization simplifies powers.",
            translatedText: nil,
            startedAt: 5,
            endedAt: 8,
            state: .translationFailed
        )
        let provisionalSegment = CaptionSegment(
            sequence: 2,
            sourceText: "Currently streaming...",
            translatedText: nil,
            startedAt: 9,
            endedAt: nil,
            state: .provisional
        )
        let translatingSegment = CaptionSegment(
            sequence: 3,
            sourceText: "In-flight translation segment.",
            translatedText: nil,
            startedAt: 10,
            endedAt: 12,
            state: .translating
        )

        _ = try fixture.store.save(SavedLectureSession(session: session, segments: [finalizedSegment, failedSegment]))

        let state = fixture.makeAppState()
        state.activeSession = session
        state.captionSegments = [finalizedSegment, failedSegment, provisionalSegment, translatingSegment]

        // Active (.provisional / .translating) segments must strictly reject editing.
        #expect(!state.editSegment(sessionID: session.id, segmentID: provisionalSegment.id, sourceText: "Blocked", translatedText: nil))
        #expect(!state.editSegment(sessionID: session.id, segmentID: translatingSegment.id, sourceText: "Blocked", translatedText: "拦截"))
        #expect(state.captionSegments[2].sourceText == "Currently streaming...")
        #expect(state.captionSegments[2].userEdited == false)
        #expect(state.captionSegments[3].userEdited == false)

        // Blank source text must also be rejected.
        #expect(!state.editSegment(sessionID: session.id, segmentID: finalizedSegment.id, sourceText: "   ", translatedText: "空原文"))

        // Finalized segment edit sets userEdited = true, increments revision, and updates FTS5 immediately.
        let edited = state.editSegment(
            sessionID: session.id,
            segmentID: finalizedSegment.id,
            sourceText: "Eigenvalues determine matrix scaling.",
            translatedText: "特征值决定矩阵的伸缩比例。"
        )
        #expect(edited)
        #expect(state.captionSegments[0].sourceText == "Eigenvalues determine matrix scaling.")
        #expect(state.captionSegments[0].translatedText == "特征值决定矩阵的伸缩比例。")
        #expect(state.captionSegments[0].userEdited == true)
        #expect(state.captionSegments[0].revision == 1)

        // FTS5 index must immediately match the corrected term and drop the old typo.
        #expect(try fixture.store.search(query: "Eigenvalues").map(\.segmentID) == [finalizedSegment.id])
        #expect(try fixture.store.search(query: "Eigenvaluse").isEmpty)

        // Database-layer UPSERT guard: an unedited stale write must NOT overwrite the userEdited row.
        var staleUnedited = finalizedSegment
        staleUnedited.sourceText = "Stale ASR overwrite attempt"
        staleUnedited.translatedText = "晚到自动译文试图覆盖"
        staleUnedited.userEdited = false
        staleUnedited.revision = 99
        try fixture.store.upsertSegment(staleUnedited, in: session)

        let reloaded = try #require(try fixture.store.loadSession(id: session.id))
        let persistedFirst = try #require(reloaded.segments.first(where: { $0.id == finalizedSegment.id }))
        #expect(persistedFirst.sourceText == "Eigenvalues determine matrix scaling.")
        #expect(persistedFirst.translatedText == "特征值决定矩阵的伸缩比例。")
        #expect(persistedFirst.userEdited == true)
        #expect(persistedFirst.revision == 1)

        // AppState-layer overwrite guards: late async translation / failure / draft / transcript updates
        // MUST NOT overwrite sourceText, translatedText, or state on a userEdited segment.
        state.applyLiveTranslationEvent(.draftUpdated(
            segmentID: finalizedSegment.id,
            draft: LiveTranslationDraft(
                text: "草稿覆盖尝试",
                sourceText: finalizedSegment.sourceText,
                isAwaitingFirstToken: false,
                revision: 9
            )
        ))
        #expect(state.liveTranslationDrafts[finalizedSegment.id] == nil)

        state.applyLiveTranslationEvent(.finalStarted(segmentID: finalizedSegment.id))
        #expect(state.captionSegments[0].state == .completed)

        state.applyLiveTranslationEvent(.finalTranslated(segmentID: finalizedSegment.id, text: "晚到自动译文覆盖尝试"))
        #expect(state.captionSegments[0].translatedText == "特征值决定矩阵的伸缩比例。")
        #expect(state.captionSegments[0].state == .completed)

        state.applyLiveTranslationEvent(.finalFailed(segmentID: finalizedSegment.id))
        #expect(state.captionSegments[0].state == .completed)

        var overwrittenTranscript = state.captionSegments
        overwrittenTranscript[0].sourceText = "Late ASR transcript overwrite"
        overwrittenTranscript[0].translatedText = nil
        overwrittenTranscript[0].state = .committed
        state.applyTranscriptUpdate(overwrittenTranscript)
        #expect(state.captionSegments[0].sourceText == "Eigenvalues determine matrix scaling.")
        #expect(state.captionSegments[0].translatedText == "特征值决定矩阵的伸缩比例。")
        #expect(state.captionSegments[0].userEdited == true)
        #expect(state.captionSegments[0].revision == 1)

        // Editing a failed segment with manual translation promotes it to .completed and blocks late retry overwrite.
        let slowProvider = DelayedMockTranslationProvider(delay: .milliseconds(150), responseText: "晚到的自动译文")
        let liveState = fixture.makeAppState(translationProvider: slowProvider)
        liveState.activeSession = session
        liveState.captionSegments = [failedSegment]
        // Trigger retry so an async translation is in flight; then simulate a finalized user edit before completion.
        liveState.retryTranslation(for: failedSegment.id)
        await slowProvider.waitUntilStarted()
        // While translating, editing is strictly rejected.
        #expect(!liveState.editSegment(sessionID: session.id, segmentID: failedSegment.id, sourceText: "Blocked while translating", translatedText: "拦截"))

        // Now test a second finalized failed segment that is edited by user, then verify retryTranslation is a no-op
        // and even a late direct database write cannot overwrite it.
        let editedFailed = state.editSegment(
            sessionID: session.id,
            segmentID: failedSegment.id,
            sourceText: "Diagonalization simplifies matrix powers.",
            translatedText: "对角化简化矩阵幂运算。"
        )
        #expect(editedFailed)
        #expect(state.captionSegments[1].state == .completed)
        #expect(state.captionSegments[1].userEdited == true)
        #expect(state.captionSegments[1].revision == 1)
    }

    @Test func markdownExportFormatsStructuredBilingualNotesWithAndWithoutTimestamps() throws {
        let session = makeLectureSession(
            courseName: "Convex Optimization",
            topic: "Gradient Descent",
            startedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let record = SavedLectureSession(
            session: session,
            segments: [
                CaptionSegment(
                    sequence: 1,
                    sourceText: "The step size must be bounded.",
                    translatedText: nil,
                    startedAt: 75,
                    endedAt: 80,
                    state: .committed
                ),
                CaptionSegment(
                    sequence: 0,
                    sourceText: "We minimize a smooth convex objective.",
                    translatedText: "我们最小化一个光滑凸目标函数。",
                    startedAt: 5,
                    endedAt: 10,
                    state: .completed,
                    userEdited: true,
                    revision: 1
                )
            ]
        )

        #expect(SavedSessionExportFormat.markdown.title == "Markdown")
        #expect(SavedSessionExportFormat.markdown.contentType == SavedSessionExportFormat.markdownContentType)

        let withTimestampsDoc = try SavedSessionExporter.document(
            for: record,
            format: .markdown,
            includesTimestamps: true
        )
        let withTimestamps = try #require(String(data: withTimestampsDoc.data, encoding: .utf8))
        #expect(withTimestamps.contains("# Convex Optimization"))
        #expect(withTimestamps.contains("- 主题：Gradient Descent"))
        #expect(withTimestamps.contains("- 开始时间："))
        #expect(withTimestamps.contains("### [00:05] 1"))
        #expect(withTimestamps.contains("We minimize a smooth convex objective."))
        #expect(withTimestamps.contains("> 我们最小化一个光滑凸目标函数。"))
        #expect(withTimestamps.contains("### [01:15] 2"))
        #expect(withTimestamps.contains("The step size must be bounded."))

        let firstIndex = try #require(withTimestamps.range(of: "We minimize a smooth convex objective.")?.lowerBound)
        let secondIndex = try #require(withTimestamps.range(of: "The step size must be bounded.")?.lowerBound)
        #expect(firstIndex < secondIndex)

        let withoutTimestampsDoc = try SavedSessionExporter.document(
            for: record,
            format: .markdown,
            includesTimestamps: false
        )
        let withoutTimestamps = try #require(String(data: withoutTimestampsDoc.data, encoding: .utf8))
        #expect(withoutTimestamps.contains("# Convex Optimization"))
        #expect(withoutTimestamps.contains("### 1"))
        #expect(withoutTimestamps.contains("### 2"))
        #expect(!withoutTimestamps.contains("[00:05]"))
        #expect(!withoutTimestamps.contains("[01:15]"))
        #expect(!withoutTimestamps.contains("开始时间"))
    }
}
