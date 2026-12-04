import Foundation
import SQLite3

struct SessionSearchHit: Identifiable, Sendable, Equatable {
    let sessionID: UUID
    let segmentID: UUID?
    let sessionTitle: String
    let courseName: String
    let topic: String
    let startedAt: Date
    let segmentSequence: Int?
    let snippet: String

    var id: String {
        if let segmentID {
            return "\(sessionID.uuidString):\(segmentID.uuidString)"
        }
        return sessionID.uuidString
    }
}

enum SQLiteSessionStoreError: LocalizedError {
    case openFailed(path: String, message: String)
    case statementFailed(path: String, message: String)
    case corruptRow(path: String, detail: String)

    var errorDescription: String? {
        switch self {
        case let .openFailed(path, message):
            "无法打开本地课堂数据库（\(path)）：\(message)"
        case let .statementFailed(path, message):
            "本地课堂数据库操作失败（\(path)）：\(message)"
        case let .corruptRow(path, detail):
            "本地课堂数据库记录无效（\(path)）：\(detail)"
        }
    }
}

enum SessionSearchQuerySanitizer {
    static func buildFTSMatchExpression(for rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var tokens: [String] = []
        var seen: Set<String> = []
        var current = ""

        for scalar in trimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                let lowered = current.lowercased()
                if seen.insert(lowered).inserted {
                    tokens.append(lowered)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            let lowered = current.lowercased()
            if seen.insert(lowered).inserted {
                tokens.append(lowered)
            }
        }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    static func requiresSubstringLikeQuery(for rawQuery: String) -> Bool {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count <= 1 { return true }
        for scalar in trimmed.unicodeScalars {
            if isCJKScalar(scalar.value) {
                return true
            }
            if !CharacterSet.alphanumerics.contains(scalar) && !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return true
            }
        }
        return false
    }

    static func buildEscapedLikePattern(for term: String) -> String {
        var result = "%"
        result.reserveCapacity(term.count + 4)
        for character in term {
            if character == "\\" || character == "%" || character == "_" {
                result.append("\\")
            }
            result.append(character)
        }
        result.append("%")
        return result
    }

    static func extractSnippet(
        courseName: String,
        topic: String,
        sourceText: String?,
        translatedText: String?,
        rawQuery: String,
        maxLength: Int = 120
    ) -> String {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = [translatedText, sourceText, courseName, topic]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return "" }

        let chosen: String
        if !query.isEmpty,
           let direct = candidates.first(where: { $0.localizedCaseInsensitiveContains(query) }) {
            chosen = direct
        } else if let firstToken = query.split(whereSeparator: \.isWhitespace).first.map(String.init),
                  let tokenMatch = candidates.first(where: { $0.localizedCaseInsensitiveContains(firstToken) }) {
            chosen = tokenMatch
        } else {
            chosen = candidates[0]
        }

        guard chosen.count > maxLength else { return chosen }
        let searchTerm = (!query.isEmpty && chosen.localizedCaseInsensitiveContains(query))
            ? query
            : (query.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "")
        let matchIndex = searchTerm.isEmpty
            ? chosen.startIndex
            : (chosen.range(of: searchTerm, options: .caseInsensitive)?.lowerBound ?? chosen.startIndex)
        let matchOffset = chosen.distance(from: chosen.startIndex, to: matchIndex)
        let halfWindow = max(20, (maxLength - searchTerm.count) / 2)
        let startOffset = max(0, matchOffset - halfWindow)
        let endOffset = min(chosen.count, startOffset + maxLength)
        let startIdx = chosen.index(chosen.startIndex, offsetBy: startOffset)
        let endIdx = chosen.index(chosen.startIndex, offsetBy: endOffset)
        let prefix = startOffset > 0 ? "…" : ""
        let suffix = endOffset < chosen.count ? "…" : ""
        return "\(prefix)\(chosen[startIdx..<endIdx])\(suffix)"
    }

    private static func isCJKScalar(_ value: UInt32) -> Bool {
        (0x4E00...0x9FFF).contains(value)
            || (0x3400...0x4DBF).contains(value)
            || (0x3040...0x30FF).contains(value)
            || (0xAC00...0xD7AF).contains(value)
            || (0x3000...0x303F).contains(value)
            || (0xFF00...0xFFEF).contains(value)
    }
}

final class SQLiteSessionStore: @unchecked Sendable {
    private static let legacyImportMetaKey = "legacy_json_imported"
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let databaseURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    var databaseExistsOnDisk: Bool {
        FileManager.default.fileExists(atPath: databaseURL.path)
    }

    func hasCompletedLegacyJSONImport() throws -> Bool {
        try withLock {
            guard databaseExistsOnDisk || db != nil else { return false }
            let handle = try openLocked()
            return try metaValueLocked(forKey: Self.legacyImportMetaKey, in: handle) == "1"
        }
    }

    func importLegacySessionsIfNeeded(_ records: [SavedLectureSession]) throws {
        try withLock {
            let handle = try openLocked()
            if try metaValueLocked(forKey: Self.legacyImportMetaKey, in: handle) == "1" {
                return
            }
            try inTransactionLocked(handle) {
                for record in records {
                    try upsertSessionRowLocked(record.session, mergedIntoStartedAt: record.mergedIntoStartedAt, in: handle)
                    for segment in record.segments.sorted(by: { $0.sequence < $1.sequence }) {
                        try upsertSegmentRowLocked(segment, sessionID: record.id, in: handle)
                    }
                }
                try setMetaValueLocked("1", forKey: Self.legacyImportMetaKey, in: handle)
            }
        }
    }

    func loadAllSessions() throws -> [SavedLectureSession] {
        try withLock {
            guard databaseExistsOnDisk || db != nil else { return [] }
            let handle = try openLocked()
            let sessions = try loadSessionRowsLocked(in: handle)
            let segmentsBySession = try loadAllSegmentsGroupedLocked(in: handle)
            return sessions.map { row in
                SavedLectureSession(
                    session: row.session,
                    segments: segmentsBySession[row.session.id] ?? [],
                    mergedIntoStartedAt: row.mergedIntoStartedAt
                )
            }
        }
    }

    func loadSession(id: UUID) throws -> SavedLectureSession? {
        try withLock {
            guard databaseExistsOnDisk || db != nil else { return nil }
            let handle = try openLocked()
            guard let row = try loadSessionRowLocked(id: id, in: handle) else { return nil }
            let segments = try loadSegmentsLocked(sessionID: id, in: handle)
            return SavedLectureSession(
                session: row.session,
                segments: segments,
                mergedIntoStartedAt: row.mergedIntoStartedAt
            )
        }
    }

    func saveSession(
        _ record: SavedLectureSession,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) throws {
        try withLock {
            let handle = try openLocked()
            try inTransactionLocked(handle) {
                if !sourceIDs.isEmpty {
                    try markMergedSourcesLocked(sourceIDs, mergedIntoStartedAt: record.startedAt, in: handle)
                }
                let existingMerged = try loadMergedIntoStartedAtLocked(sessionID: record.id, in: handle)
                try upsertSessionRowLocked(
                    record.session,
                    mergedIntoStartedAt: record.mergedIntoStartedAt ?? existingMerged,
                    in: handle
                )
                let retainedIDs = Set(record.segments.map(\.id))
                try deleteRemovedSegmentsLocked(sessionID: record.id, keeping: retainedIDs, in: handle)
                for segment in record.segments.sorted(by: { $0.sequence < $1.sequence }) {
                    try upsertSegmentRowLocked(segment, sessionID: record.id, in: handle)
                }
            }
        }
    }

    func upsertSegment(
        _ segment: CaptionSegment,
        in session: LectureSession,
        markingMergedSourceIDs sourceIDs: Set<UUID> = []
    ) throws {
        try withLock {
            let handle = try openLocked()
            try inTransactionLocked(handle) {
                if !sourceIDs.isEmpty {
                    try markMergedSourcesLocked(sourceIDs, mergedIntoStartedAt: session.startedAt, in: handle)
                }
                let existingMerged = try loadMergedIntoStartedAtLocked(sessionID: session.id, in: handle)
                try upsertSessionRowLocked(session, mergedIntoStartedAt: existingMerged, in: handle)
                try upsertSegmentRowLocked(segment, sessionID: session.id, in: handle)
            }
        }
    }

    func updateSegmentEdit(
        sessionID: UUID,
        segmentID: UUID,
        sourceText: String,
        translatedText: String?
    ) throws -> CaptionSegment? {
        let cleanSource = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSource.isEmpty else { return nil }
        let cleanTranslation = translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTranslation = (cleanTranslation?.isEmpty == false) ? cleanTranslation : nil

        return try withLock {
            guard databaseExistsOnDisk || db != nil else { return nil }
            let handle = try openLocked()
            return try inTransactionLocked(handle) {
                guard var existing = try loadSegmentLocked(sessionID: sessionID, segmentID: segmentID, in: handle),
                      existing.isEditableByUser else {
                    return nil
                }
                existing.sourceText = cleanSource
                existing.translatedText = normalizedTranslation
                existing.userEdited = true
                existing.revision += 1
                if normalizedTranslation != nil {
                    existing.state = .completed
                } else if existing.state == .completed {
                    existing.state = .committed
                }
                try upsertSegmentRowLocked(existing, sessionID: sessionID, in: handle)
                return existing
            }
        }
    }

    func removeSession(id: UUID) throws {
        try withLock {
            guard databaseExistsOnDisk || db != nil else { return }
            let handle = try openLocked()
            try inTransactionLocked(handle) {
                try executeDeleteLocked(
                    sql: "DELETE FROM segments WHERE session_id = ?;",
                    boundID: id.uuidString,
                    in: handle
                )
                try executeDeleteLocked(
                    sql: "DELETE FROM sessions WHERE id = ?;",
                    boundID: id.uuidString,
                    in: handle
                )
            }
        }
    }

    func search(query: String, limit: Int = 100) throws -> [SessionSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        return try withLock {
            guard databaseExistsOnDisk || db != nil else { return [] }
            let handle = try openLocked()

            var hits: [SessionSearchHit] = []
            var seenHitIDs: Set<String> = []
            var sessionsWithSegmentHits: Set<UUID> = []

            let useLike = SessionSearchQuerySanitizer.requiresSubstringLikeQuery(for: trimmed)
            if useLike {
                let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
                let segmentHits = try searchSegmentsByLikeLocked(terms: terms, rawQuery: trimmed, limit: limit, in: handle)
                for hit in segmentHits where seenHitIDs.insert(hit.id).inserted {
                    hits.append(hit)
                    sessionsWithSegmentHits.insert(hit.sessionID)
                }
                let sessionHits = try searchSessionsByLikeLocked(terms: terms, rawQuery: trimmed, limit: limit, in: handle)
                for hit in sessionHits where !sessionsWithSegmentHits.contains(hit.sessionID) && seenHitIDs.insert(hit.id).inserted {
                    hits.append(hit)
                }
            } else if let ftsExpression = SessionSearchQuerySanitizer.buildFTSMatchExpression(for: trimmed) {
                let segmentHits = try searchSegmentsByFTSLocked(ftsExpression: ftsExpression, rawQuery: trimmed, limit: limit, in: handle)
                for hit in segmentHits where seenHitIDs.insert(hit.id).inserted {
                    hits.append(hit)
                    sessionsWithSegmentHits.insert(hit.sessionID)
                }
                let sessionHits = try searchSessionsByFTSLocked(ftsExpression: ftsExpression, rawQuery: trimmed, limit: limit, in: handle)
                for hit in sessionHits where !sessionsWithSegmentHits.contains(hit.sessionID) && seenHitIDs.insert(hit.id).inserted {
                    hits.append(hit)
                }
            }

            if hits.count > limit {
                return Array(hits.prefix(limit))
            }
            return hits
        }
    }

    func journalMode() throws -> String {
        try withLock {
            let handle = try openLocked()
            let stmt = try prepareLocked("PRAGMA journal_mode;", in: handle)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let cString = sqlite3_column_text(stmt, 0) else {
                throw statementError(in: handle)
            }
            return String(cString: cString)
        }
    }

    // MARK: - Private SQLite Implementation

    private struct SessionRow {
        let session: LectureSession
        let mergedIntoStartedAt: Date?
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func openLocked() throws -> OpaquePointer {
        if let db { return db }

        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard result == SQLITE_OK, let opened = handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 code \(result)"
            if let handle { sqlite3_close_v2(handle) }
            throw SQLiteSessionStoreError.openFailed(path: databaseURL.path, message: message)
        }

        do {
            try execLocked("PRAGMA journal_mode = WAL;", in: opened)
            try execLocked("PRAGMA synchronous = NORMAL;", in: opened)
            try execLocked("PRAGMA foreign_keys = ON;", in: opened)
            try execLocked("PRAGMA busy_timeout = 5000;", in: opened)
            try createSchemaLocked(in: opened)
        } catch {
            sqlite3_close_v2(opened)
            throw error
        }

        db = opened
        return opened
    }

    private func createSchemaLocked(in handle: OpaquePointer) throws {
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            started_at REAL NOT NULL,
            ended_at REAL,
            course_name TEXT NOT NULL,
            topic TEXT NOT NULL,
            source_language TEXT NOT NULL,
            target_language TEXT NOT NULL,
            glossary_json TEXT NOT NULL,
            provider TEXT NOT NULL,
            merged_into_started_at REAL
        );
        CREATE INDEX IF NOT EXISTS idx_sessions_started_at ON sessions(started_at DESC);

        CREATE TABLE IF NOT EXISTS segments (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            sequence INTEGER NOT NULL,
            source_text TEXT NOT NULL,
            translated_text TEXT,
            started_at REAL NOT NULL,
            ended_at REAL,
            state TEXT NOT NULL,
            user_edited INTEGER NOT NULL DEFAULT 0,
            revision INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_segments_session_seq ON segments(session_id, sequence ASC);

        CREATE VIRTUAL TABLE IF NOT EXISTS sessions_fts USING fts5(
            course_name,
            topic,
            content='sessions',
            content_rowid='rowid',
            tokenize='unicode61'
        );

        CREATE TRIGGER IF NOT EXISTS sessions_ai AFTER INSERT ON sessions BEGIN
            INSERT INTO sessions_fts(rowid, course_name, topic)
            VALUES (new.rowid, new.course_name, new.topic);
        END;
        CREATE TRIGGER IF NOT EXISTS sessions_ad AFTER DELETE ON sessions BEGIN
            INSERT INTO sessions_fts(sessions_fts, rowid, course_name, topic)
            VALUES ('delete', old.rowid, old.course_name, old.topic);
        END;
        CREATE TRIGGER IF NOT EXISTS sessions_au AFTER UPDATE ON sessions BEGIN
            INSERT INTO sessions_fts(sessions_fts, rowid, course_name, topic)
            VALUES ('delete', old.rowid, old.course_name, old.topic);
            INSERT INTO sessions_fts(rowid, course_name, topic)
            VALUES (new.rowid, new.course_name, new.topic);
        END;

        CREATE VIRTUAL TABLE IF NOT EXISTS segments_fts USING fts5(
            source_text,
            translated_text,
            content='segments',
            content_rowid='rowid',
            tokenize='unicode61'
        );

        CREATE TRIGGER IF NOT EXISTS segments_ai AFTER INSERT ON segments BEGIN
            INSERT INTO segments_fts(rowid, source_text, translated_text)
            VALUES (new.rowid, new.source_text, new.translated_text);
        END;
        CREATE TRIGGER IF NOT EXISTS segments_ad AFTER DELETE ON segments BEGIN
            INSERT INTO segments_fts(segments_fts, rowid, source_text, translated_text)
            VALUES ('delete', old.rowid, old.source_text, old.translated_text);
        END;
        CREATE TRIGGER IF NOT EXISTS segments_au AFTER UPDATE ON segments BEGIN
            INSERT INTO segments_fts(segments_fts, rowid, source_text, translated_text)
            VALUES ('delete', old.rowid, old.source_text, old.translated_text);
            INSERT INTO segments_fts(rowid, source_text, translated_text)
            VALUES (new.rowid, new.source_text, new.translated_text);
        END;
        """
        try execLocked(schemaSQL, in: handle)
    }

    private func inTransactionLocked<T>(_ handle: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execLocked("BEGIN IMMEDIATE TRANSACTION;", in: handle)
        do {
            let value = try body()
            try execLocked("COMMIT;", in: handle)
            return value
        } catch {
            _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private func execLocked(_ sql: String, in handle: OpaquePointer) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorMessage)
            throw SQLiteSessionStoreError.statementFailed(path: databaseURL.path, message: message)
        }
    }

    private func prepareLocked(_ sql: String, in handle: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard result == SQLITE_OK, let prepared = stmt else {
            throw statementError(in: handle)
        }
        return prepared
    }

    private func statementError(in handle: OpaquePointer) -> SQLiteSessionStoreError {
        let message = String(cString: sqlite3_errmsg(handle))
        return .statementFailed(path: databaseURL.path, message: message)
    }

    private func metaValueLocked(forKey key: String, in handle: OpaquePointer) throws -> String? {
        let stmt = try prepareLocked("SELECT value FROM meta WHERE key = ? LIMIT 1;", in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(key, at: 1, in: stmt)
        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw statementError(in: handle) }
        return columnString(stmt, index: 0)
    }

    private func setMetaValueLocked(_ value: String, forKey key: String, in handle: OpaquePointer) throws {
        let stmt = try prepareLocked(
            "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            in: handle
        )
        defer { sqlite3_finalize(stmt) }
        bindText(key, at: 1, in: stmt)
        bindText(value, at: 2, in: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
    }

    private func loadMergedIntoStartedAtLocked(sessionID: UUID, in handle: OpaquePointer) throws -> Date? {
        let stmt = try prepareLocked("SELECT merged_into_started_at FROM sessions WHERE id = ? LIMIT 1;", in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(sessionID.uuidString, at: 1, in: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnOptionalDate(stmt, index: 0)
    }

    private func markMergedSourcesLocked(
        _ sourceIDs: Set<UUID>,
        mergedIntoStartedAt: Date,
        in handle: OpaquePointer
    ) throws {
        let stmt = try prepareLocked("UPDATE sessions SET merged_into_started_at = ? WHERE id = ?;", in: handle)
        defer { sqlite3_finalize(stmt) }
        for sourceID in sourceIDs {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_double(stmt, 1, mergedIntoStartedAt.timeIntervalSinceReferenceDate)
            bindText(sourceID.uuidString, at: 2, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
        }
    }

    private func upsertSessionRowLocked(
        _ session: LectureSession,
        mergedIntoStartedAt: Date?,
        in handle: OpaquePointer
    ) throws {
        let glossaryData = try JSONEncoder().encode(session.context.glossary)
        guard let glossaryJSON = String(data: glossaryData, encoding: .utf8) else {
            throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Unable to encode glossary UTF-8")
        }

        let sql = """
        INSERT INTO sessions (
            id, started_at, ended_at, course_name, topic,
            source_language, target_language, glossary_json, provider, merged_into_started_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            started_at = excluded.started_at,
            ended_at = excluded.ended_at,
            course_name = excluded.course_name,
            topic = excluded.topic,
            source_language = excluded.source_language,
            target_language = excluded.target_language,
            glossary_json = excluded.glossary_json,
            provider = excluded.provider,
            merged_into_started_at = COALESCE(excluded.merged_into_started_at, sessions.merged_into_started_at);
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }

        bindText(session.id.uuidString, at: 1, in: stmt)
        sqlite3_bind_double(stmt, 2, session.startedAt.timeIntervalSinceReferenceDate)
        bindOptionalDouble(session.endedAt?.timeIntervalSinceReferenceDate, at: 3, in: stmt)
        bindText(session.context.courseName, at: 4, in: stmt)
        bindText(session.context.topic, at: 5, in: stmt)
        bindText(session.context.sourceLanguage.rawValue, at: 6, in: stmt)
        bindText(session.context.targetLanguage.rawValue, at: 7, in: stmt)
        bindText(glossaryJSON, at: 8, in: stmt)
        bindText(session.provider.rawValue, at: 9, in: stmt)
        bindOptionalDouble(mergedIntoStartedAt?.timeIntervalSinceReferenceDate, at: 10, in: stmt)

        guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
    }

    private func upsertSegmentRowLocked(
        _ segment: CaptionSegment,
        sessionID: UUID,
        in handle: OpaquePointer
    ) throws {
        let sql = """
        INSERT INTO segments (
            id, session_id, sequence, source_text, translated_text,
            started_at, ended_at, state, user_edited, revision
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            session_id = excluded.session_id,
            sequence = excluded.sequence,
            source_text = excluded.source_text,
            translated_text = excluded.translated_text,
            started_at = excluded.started_at,
            ended_at = excluded.ended_at,
            state = excluded.state,
            user_edited = excluded.user_edited,
            revision = excluded.revision
        WHERE NOT (segments.user_edited = 1 AND excluded.user_edited = 0)
          AND excluded.revision >= segments.revision;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }

        bindText(segment.id.uuidString, at: 1, in: stmt)
        bindText(sessionID.uuidString, at: 2, in: stmt)
        sqlite3_bind_int64(stmt, 3, Int64(segment.sequence))
        bindText(segment.sourceText, at: 4, in: stmt)
        bindOptionalText(segment.translatedText, at: 5, in: stmt)
        sqlite3_bind_double(stmt, 6, segment.startedAt)
        bindOptionalDouble(segment.endedAt, at: 7, in: stmt)
        bindText(segment.state.rawValue, at: 8, in: stmt)
        sqlite3_bind_int(stmt, 9, segment.userEdited ? 1 : 0)
        sqlite3_bind_int64(stmt, 10, Int64(segment.revision))

        guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
    }

    private func deleteRemovedSegmentsLocked(
        sessionID: UUID,
        keeping retainedIDs: Set<UUID>,
        in handle: OpaquePointer
    ) throws {
        let existing = try loadSegmentsLocked(sessionID: sessionID, in: handle)
        let toDelete = existing.map(\.id).filter { !retainedIDs.contains($0) }
        guard !toDelete.isEmpty else { return }
        let stmt = try prepareLocked("DELETE FROM segments WHERE id = ?;", in: handle)
        defer { sqlite3_finalize(stmt) }
        for id in toDelete {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(id.uuidString, at: 1, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
        }
    }

    private func executeDeleteLocked(sql: String, boundID: String, in handle: OpaquePointer) throws {
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(boundID, at: 1, in: stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw statementError(in: handle) }
    }

    private func loadSessionRowsLocked(in handle: OpaquePointer) throws -> [SessionRow] {
        let sql = """
        SELECT id, started_at, ended_at, course_name, topic,
               source_language, target_language, glossary_json, provider, merged_into_started_at
        FROM sessions
        ORDER BY started_at DESC;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }

        var rows: [SessionRow] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw statementError(in: handle) }
            rows.append(try decodeSessionRow(stmt))
        }
        return rows
    }

    private func loadSessionRowLocked(id: UUID, in handle: OpaquePointer) throws -> SessionRow? {
        let sql = """
        SELECT id, started_at, ended_at, course_name, topic,
               source_language, target_language, glossary_json, provider, merged_into_started_at
        FROM sessions
        WHERE id = ?
        LIMIT 1;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(id.uuidString, at: 1, in: stmt)
        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw statementError(in: handle) }
        return try decodeSessionRow(stmt)
    }

    private func loadAllSegmentsGroupedLocked(in handle: OpaquePointer) throws -> [UUID: [CaptionSegment]] {
        let sql = """
        SELECT id, session_id, sequence, source_text, translated_text,
               started_at, ended_at, state, user_edited, revision
        FROM segments
        ORDER BY session_id ASC, sequence ASC;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }

        var grouped: [UUID: [CaptionSegment]] = [:]
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw statementError(in: handle) }
            let (sessionID, segment) = try decodeSegmentRow(stmt)
            grouped[sessionID, default: []].append(segment)
        }
        return grouped
    }

    private func loadSegmentsLocked(sessionID: UUID, in handle: OpaquePointer) throws -> [CaptionSegment] {
        let sql = """
        SELECT id, session_id, sequence, source_text, translated_text,
               started_at, ended_at, state, user_edited, revision
        FROM segments
        WHERE session_id = ?
        ORDER BY sequence ASC;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(sessionID.uuidString, at: 1, in: stmt)

        var segments: [CaptionSegment] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw statementError(in: handle) }
            let (_, segment) = try decodeSegmentRow(stmt)
            segments.append(segment)
        }
        return segments
    }

    private func loadSegmentLocked(
        sessionID: UUID,
        segmentID: UUID,
        in handle: OpaquePointer
    ) throws -> CaptionSegment? {
        let sql = """
        SELECT id, session_id, sequence, source_text, translated_text,
               started_at, ended_at, state, user_edited, revision
        FROM segments
        WHERE id = ? AND session_id = ?
        LIMIT 1;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(segmentID.uuidString, at: 1, in: stmt)
        bindText(sessionID.uuidString, at: 2, in: stmt)
        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw statementError(in: handle) }
        return try decodeSegmentRow(stmt).1
    }

    private func searchSegmentsByFTSLocked(
        ftsExpression: String,
        rawQuery: String,
        limit: Int,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        let sql = """
        SELECT seg.id, seg.session_id, seg.sequence, seg.source_text, seg.translated_text,
               s.started_at, s.course_name, s.topic, s.merged_into_started_at
        FROM segments_fts
        JOIN segments seg ON seg.rowid = segments_fts.rowid
        JOIN sessions s ON s.id = seg.session_id
        WHERE segments_fts MATCH ?
        ORDER BY s.started_at DESC, seg.sequence ASC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(ftsExpression, at: 1, in: stmt)
        sqlite3_bind_int64(stmt, 2, Int64(limit))
        return try readSegmentSearchHits(stmt: stmt, rawQuery: rawQuery, in: handle)
    }

    private func searchSegmentsByLikeLocked(
        terms: [String],
        rawQuery: String,
        limit: Int,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        guard !terms.isEmpty else { return [] }
        let predicates = terms.map { _ in
            "(seg.source_text LIKE ? ESCAPE '\\' OR COALESCE(seg.translated_text, '') LIKE ? ESCAPE '\\')"
        }.joined(separator: " AND ")
        let sql = """
        SELECT seg.id, seg.session_id, seg.sequence, seg.source_text, seg.translated_text,
               s.started_at, s.course_name, s.topic, s.merged_into_started_at
        FROM segments seg
        JOIN sessions s ON s.id = seg.session_id
        WHERE \(predicates)
        ORDER BY s.started_at DESC, seg.sequence ASC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for term in terms {
            let pattern = SessionSearchQuerySanitizer.buildEscapedLikePattern(for: term)
            bindText(pattern, at: bindIndex, in: stmt)
            bindText(pattern, at: bindIndex + 1, in: stmt)
            bindIndex += 2
        }
        sqlite3_bind_int64(stmt, bindIndex, Int64(limit))
        return try readSegmentSearchHits(stmt: stmt, rawQuery: rawQuery, in: handle)
    }

    private func searchSessionsByFTSLocked(
        ftsExpression: String,
        rawQuery: String,
        limit: Int,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        let sql = """
        SELECT s.id, s.started_at, s.course_name, s.topic, s.merged_into_started_at,
               (SELECT id FROM segments WHERE session_id = s.id ORDER BY sequence ASC LIMIT 1),
               (SELECT sequence FROM segments WHERE session_id = s.id ORDER BY sequence ASC LIMIT 1)
        FROM sessions_fts
        JOIN sessions s ON s.rowid = sessions_fts.rowid
        WHERE sessions_fts MATCH ?
        ORDER BY s.started_at DESC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        bindText(ftsExpression, at: 1, in: stmt)
        sqlite3_bind_int64(stmt, 2, Int64(limit))
        return try readSessionSearchHits(stmt: stmt, rawQuery: rawQuery, in: handle)
    }

    private func searchSessionsByLikeLocked(
        terms: [String],
        rawQuery: String,
        limit: Int,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        guard !terms.isEmpty else { return [] }
        let predicates = terms.map { _ in
            "(s.course_name LIKE ? ESCAPE '\\' OR s.topic LIKE ? ESCAPE '\\')"
        }.joined(separator: " AND ")
        let sql = """
        SELECT s.id, s.started_at, s.course_name, s.topic, s.merged_into_started_at,
               (SELECT id FROM segments WHERE session_id = s.id ORDER BY sequence ASC LIMIT 1),
               (SELECT sequence FROM segments WHERE session_id = s.id ORDER BY sequence ASC LIMIT 1)
        FROM sessions s
        WHERE \(predicates)
        ORDER BY s.started_at DESC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql, in: handle)
        defer { sqlite3_finalize(stmt) }
        var bindIndex: Int32 = 1
        for term in terms {
            let pattern = SessionSearchQuerySanitizer.buildEscapedLikePattern(for: term)
            bindText(pattern, at: bindIndex, in: stmt)
            bindText(pattern, at: bindIndex + 1, in: stmt)
            bindIndex += 2
        }
        sqlite3_bind_int64(stmt, bindIndex, Int64(limit))
        return try readSessionSearchHits(stmt: stmt, rawQuery: rawQuery, in: handle)
    }

    private func readSegmentSearchHits(
        stmt: OpaquePointer,
        rawQuery: String,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        var hits: [SessionSearchHit] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw statementError(in: handle) }
            guard let segmentID = UUID(uuidString: columnString(stmt, index: 0)),
                  let sessionID = UUID(uuidString: columnString(stmt, index: 1)) else {
                throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid UUID in search result")
            }
            let sequence = Int(sqlite3_column_int64(stmt, 2))
            let sourceText = columnString(stmt, index: 3)
            let translatedText = columnOptionalString(stmt, index: 4)
            let startedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 5))
            let courseName = columnString(stmt, index: 6)
            let topic = columnString(stmt, index: 7)
            let mergedInto = columnOptionalDate(stmt, index: 8)
            let title = formatSessionTitle(startedAt: startedAt, mergedIntoStartedAt: mergedInto)
            let snippet = SessionSearchQuerySanitizer.extractSnippet(
                courseName: courseName,
                topic: topic,
                sourceText: sourceText,
                translatedText: translatedText,
                rawQuery: rawQuery
            )
            hits.append(SessionSearchHit(
                sessionID: sessionID,
                segmentID: segmentID,
                sessionTitle: title,
                courseName: courseName,
                topic: topic,
                startedAt: startedAt,
                segmentSequence: sequence,
                snippet: snippet
            ))
        }
        return hits
    }

    private func readSessionSearchHits(
        stmt: OpaquePointer,
        rawQuery: String,
        in handle: OpaquePointer
    ) throws -> [SessionSearchHit] {
        var hits: [SessionSearchHit] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw statementError(in: handle) }
            guard let sessionID = UUID(uuidString: columnString(stmt, index: 0)) else {
                throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid session UUID in search result")
            }
            let startedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 1))
            let courseName = columnString(stmt, index: 2)
            let topic = columnString(stmt, index: 3)
            let mergedInto = columnOptionalDate(stmt, index: 4)
            let firstSegmentID = columnOptionalString(stmt, index: 5).flatMap(UUID.init(uuidString:))
            let firstSegmentSequence = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 6))
            let title = formatSessionTitle(startedAt: startedAt, mergedIntoStartedAt: mergedInto)
            let snippet = SessionSearchQuerySanitizer.extractSnippet(
                courseName: courseName,
                topic: topic,
                sourceText: nil,
                translatedText: nil,
                rawQuery: rawQuery
            )
            hits.append(SessionSearchHit(
                sessionID: sessionID,
                segmentID: firstSegmentID,
                sessionTitle: title,
                courseName: courseName,
                topic: topic,
                startedAt: startedAt,
                segmentSequence: firstSegmentSequence,
                snippet: snippet
            ))
        }
        return hits
    }

    private func formatSessionTitle(startedAt: Date, mergedIntoStartedAt: Date?) -> String {
        let base = LocalSessionRecordName.string(startedAt: startedAt)
        guard let mergedIntoStartedAt else { return base }
        return "\(base) · 已合并到 \(LocalSessionRecordName.string(startedAt: mergedIntoStartedAt))"
    }

    private func decodeSessionRow(_ stmt: OpaquePointer) throws -> SessionRow {
        let idString = columnString(stmt, index: 0)
        guard let id = UUID(uuidString: idString) else {
            throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid session UUID: \(idString)")
        }
        let startedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 1))
        let endedAt = columnOptionalDate(stmt, index: 2)
        let courseName = columnString(stmt, index: 3)
        let topic = columnString(stmt, index: 4)
        let sourceLanguageRaw = columnString(stmt, index: 5)
        let targetLanguageRaw = columnString(stmt, index: 6)
        let glossaryJSON = columnString(stmt, index: 7)
        let providerRaw = columnString(stmt, index: 8)
        let mergedIntoStartedAt = columnOptionalDate(stmt, index: 9)

        guard let sourceLanguage = RecognitionLanguage(rawValue: sourceLanguageRaw),
              let targetLanguage = TargetLanguage(rawValue: targetLanguageRaw),
              let provider = SpeechProviderKind(rawValue: providerRaw) else {
            throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid enum in session \(idString)")
        }
        let glossary = try JSONDecoder().decode([GlossaryEntry].self, from: Data(glossaryJSON.utf8))
        let session = LectureSession(
            id: id,
            startedAt: startedAt,
            endedAt: endedAt,
            context: LectureContext(
                courseName: courseName,
                topic: topic,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                glossary: glossary
            ),
            provider: provider
        )
        return SessionRow(session: session, mergedIntoStartedAt: mergedIntoStartedAt)
    }

    private func decodeSegmentRow(_ stmt: OpaquePointer) throws -> (UUID, CaptionSegment) {
        let idString = columnString(stmt, index: 0)
        let sessionIDString = columnString(stmt, index: 1)
        guard let id = UUID(uuidString: idString),
              let sessionID = UUID(uuidString: sessionIDString) else {
            throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid segment UUID")
        }
        let sequence = Int(sqlite3_column_int64(stmt, 2))
        let sourceText = columnString(stmt, index: 3)
        let translatedText = columnOptionalString(stmt, index: 4)
        let startedAt = sqlite3_column_double(stmt, 5)
        let endedAt = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
        let stateRaw = columnString(stmt, index: 7)
        guard let state = CaptionState(rawValue: stateRaw) else {
            throw SQLiteSessionStoreError.corruptRow(path: databaseURL.path, detail: "Invalid segment state: \(stateRaw)")
        }
        let userEdited = sqlite3_column_int(stmt, 8) != 0
        let revision = Int(sqlite3_column_int64(stmt, 9))

        let segment = CaptionSegment(
            id: id,
            sequence: sequence,
            sourceText: sourceText,
            translatedText: translatedText,
            startedAt: startedAt,
            endedAt: endedAt,
            state: state,
            userEdited: userEdited,
            revision: revision
        )
        return (sessionID, segment)
    }

    private func bindText(_ value: String, at index: Int32, in stmt: OpaquePointer) {
        sqlite3_bind_text(stmt, index, value, -1, Self.sqliteTransient)
    }

    private func bindOptionalText(_ value: String?, at index: Int32, in stmt: OpaquePointer) {
        if let value {
            bindText(value, at: index, in: stmt)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ value: Double?, at index: Int32, in stmt: OpaquePointer) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private func columnOptionalString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cString = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cString)
    }

    private func columnOptionalDate(_ stmt: OpaquePointer, index: Int32) -> Date? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, index))
    }
}
