import Foundation

struct SavedLectureSession: Identifiable, Codable, Sendable {
    let session: LectureSession
    let segments: [CaptionSegment]
    var mergedIntoStartedAt: Date?

    init(
        session: LectureSession,
        segments: [CaptionSegment],
        mergedIntoStartedAt: Date? = nil
    ) {
        self.session = session
        self.segments = segments
        self.mergedIntoStartedAt = mergedIntoStartedAt
    }

    var id: UUID { session.id }
    var startedAt: Date { session.startedAt }
    var endedAt: Date? { session.endedAt }
}

enum LocalSessionHistoryStoreError: LocalizedError {
    case invalidFile(path: String)

    var errorDescription: String? {
        switch self {
        case let .invalidFile(path):
            "本地课堂记录文件格式无效。请手动检查：\(path)"
        }
    }
}

struct LocalSessionHistoryStore: Sendable {
    #if DEBUG
    static var `default`: LocalSessionHistoryStore { LocalSessionHistoryStore() }
    #else
    static let `default` = LocalSessionHistoryStore()
    #endif

    let databaseURL: URL
    let legacyJSONURL: URL
    private let sqliteStore: SQLiteSessionStore

    init(fileURL: URL? = nil) {
        let resolvedDatabaseURL: URL
        let resolvedLegacyJSONURL: URL
        if let fileURL {
            if fileURL.pathExtension.lowercased() == "json" {
                resolvedLegacyJSONURL = fileURL
                resolvedDatabaseURL = fileURL
                    .deletingPathExtension()
                    .appendingPathExtension("sqlite")
            } else {
                resolvedDatabaseURL = fileURL
                resolvedLegacyJSONURL = fileURL
                    .deletingLastPathComponent()
                    .appendingPathComponent("Sessions.json", isDirectory: false)
            }
        } else {
            let directory = ApplicationStorage.applicationSupportDirectory()
            resolvedDatabaseURL = directory.appendingPathComponent("Sessions.sqlite", isDirectory: false)
            resolvedLegacyJSONURL = directory.appendingPathComponent("Sessions.json", isDirectory: false)
        }
        databaseURL = resolvedDatabaseURL
        legacyJSONURL = resolvedLegacyJSONURL
        sqliteStore = SQLiteSessionStore(databaseURL: resolvedDatabaseURL)
    }

    func load() throws -> [SavedLectureSession] {
        try ensureLegacyJSONImportedIfNeeded()
        return try sqliteStore.loadAllSessions()
    }

    func loadSession(id: UUID) throws -> SavedLectureSession? {
        try ensureLegacyJSONImportedIfNeeded()
        return try sqliteStore.loadSession(id: id)
    }

    func save(
        _ record: SavedLectureSession,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) throws -> [SavedLectureSession] {
        try ensureLegacyJSONImportedIfNeeded()
        try sqliteStore.saveSession(record, markingMergedSourceIDs: sourceIDs)
        return try sqliteStore.loadAllSessions()
    }

    func upsertSegment(
        _ segment: CaptionSegment,
        in session: LectureSession,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) throws {
        try ensureLegacyJSONImportedIfNeeded()
        try sqliteStore.upsertSegment(segment, in: session, markingMergedSourceIDs: sourceIDs)
    }

    func updateSegmentEdit(
        sessionID: UUID,
        segmentID: UUID,
        sourceText: String,
        translatedText: String?
    ) throws -> CaptionSegment? {
        try ensureLegacyJSONImportedIfNeeded()
        return try sqliteStore.updateSegmentEdit(
            sessionID: sessionID,
            segmentID: segmentID,
            sourceText: sourceText,
            translatedText: translatedText
        )
    }

    func remove(id: UUID) throws -> [SavedLectureSession] {
        try ensureLegacyJSONImportedIfNeeded()
        try sqliteStore.removeSession(id: id)
        return try sqliteStore.loadAllSessions()
    }

    func search(query: String, limit: Int = 100) throws -> [SessionSearchHit] {
        try ensureLegacyJSONImportedIfNeeded()
        return try sqliteStore.search(query: query, limit: limit)
    }

    func journalMode() throws -> String {
        try sqliteStore.journalMode()
    }

    private func ensureLegacyJSONImportedIfNeeded() throws {
        guard FileManager.default.fileExists(atPath: legacyJSONURL.path) else { return }
        if try sqliteStore.hasCompletedLegacyJSONImport() {
            return
        }
        let data = try Data(contentsOf: legacyJSONURL)
        let legacyRecords: [SavedLectureSession]
        do {
            legacyRecords = try decoder.decode([SavedLectureSession].self, from: data)
        } catch {
            throw LocalSessionHistoryStoreError.invalidFile(path: legacyJSONURL.path)
        }
        try sqliteStore.importLegacySessionsIfNeeded(legacyRecords)
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum LocalSessionHistoryWriteEvent: Sendable {
    case saved([SavedLectureSession])
    case failed(String)
}

actor LocalSessionHistoryWriter {
    private struct PendingSave: Sendable {
        let record: SavedLectureSession
        let revision: Int
        let mergedSourceIDs: Set<UUID>
        let order: Int
    }

    private struct PendingSegmentSave: Sendable {
        let session: LectureSession
        let segment: CaptionSegment
        let mergedSourceIDs: Set<UUID>
        let order: Int
    }

    private let store: LocalSessionHistoryStore
    private let eventChannel = LocalSessionHistoryWriteEventChannel()
    private var pendingSaves: [UUID: PendingSave] = [:]
    private var pendingSegments: [UUID: PendingSegmentSave] = [:]
    private var latestRevisionByID: [UUID: Int] = [:]
    private var submissionOrder = 0
    private var worker: Task<Void, Never>?

    init(store: LocalSessionHistoryStore) {
        self.store = store
    }

    nonisolated func events() -> AsyncStream<LocalSessionHistoryWriteEvent> {
        eventChannel.stream
    }

    func submit(
        _ record: SavedLectureSession,
        revision: Int,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) {
        guard revision >= latestRevisionByID[record.id, default: 0] else { return }
        latestRevisionByID[record.id] = revision
        submissionOrder += 1
        pendingSaves[record.id] = PendingSave(
            record: record,
            revision: revision,
            mergedSourceIDs: sourceIDs,
            order: submissionOrder
        )
        scheduleWorkerIfNeeded()
    }

    func submitSegment(
        _ segment: CaptionSegment,
        in session: LectureSession,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) {
        submissionOrder += 1
        pendingSegments[segment.id] = PendingSegmentSave(
            session: session,
            segment: segment,
            mergedSourceIDs: sourceIDs,
            order: submissionOrder
        )
        scheduleWorkerIfNeeded()
    }

    func remove(id: UUID) throws {
        pendingSaves[id] = nil
        latestRevisionByID[id] = nil
        pendingSegments = pendingSegments.filter { $0.value.session.id != id }
        _ = try store.remove(id: id)
    }

    func flush() throws {
        worker?.cancel()
        worker = nil
        try writePendingSaves()
    }

    private func scheduleWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.writePendingSavesAfterDelay()
        }
    }

    private func writePendingSaves() throws {
        let segmentSaves = pendingSegments.values.sorted { $0.order < $1.order }
        let saves = pendingSaves.values.sorted { $0.order < $1.order }
        pendingSegments.removeAll(keepingCapacity: true)
        pendingSaves.removeAll(keepingCapacity: true)
        worker = nil

        var latestFullSaveOrderBySession: [UUID: Int] = [:]
        var savedSnapshot: [SavedLectureSession]?
        for pendingSave in saves {
            guard pendingSave.revision == latestRevisionByID[pendingSave.record.id] else { continue }
            latestFullSaveOrderBySession[pendingSave.record.id] = pendingSave.order
            savedSnapshot = try store.save(
                pendingSave.record,
                markingMergedSourceIDs: pendingSave.mergedSourceIDs
            )
        }

        var appliedIncrementalAfterFullSave = false
        for pendingSegment in segmentSaves {
            if let fullOrder = latestFullSaveOrderBySession[pendingSegment.session.id],
               pendingSegment.order < fullOrder {
                continue
            }
            try store.upsertSegment(
                pendingSegment.segment,
                in: pendingSegment.session,
                markingMergedSourceIDs: pendingSegment.mergedSourceIDs
            )
            if savedSnapshot != nil {
                appliedIncrementalAfterFullSave = true
            }
        }

        if appliedIncrementalAfterFullSave {
            eventChannel.yield(.saved(try store.load()))
        } else if let savedSnapshot {
            eventChannel.yield(.saved(savedSnapshot))
        }
    }

    private func writePendingSavesAfterDelay() async {
        do {
            try await Task.sleep(for: .milliseconds(250))
            try writePendingSaves()
        } catch is CancellationError {
            return
        } catch {
            eventChannel.yield(.failed(error.localizedDescription))
        }
    }
}

private final class LocalSessionHistoryWriteEventChannel: @unchecked Sendable {
    let stream: AsyncStream<LocalSessionHistoryWriteEvent>
    private let continuation: AsyncStream<LocalSessionHistoryWriteEvent>.Continuation

    init() {
        var capturedContinuation: AsyncStream<LocalSessionHistoryWriteEvent>.Continuation?
        stream = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        continuation = capturedContinuation!
    }

    func yield(_ event: LocalSessionHistoryWriteEvent) {
        continuation.yield(event)
    }
}
