import Foundation
import SQLite3

/// Lightweight, zero-dependency SQLite3 + FTS5 persistent store for `CaptureLibraryService`.
/// Stores capture metadata, favorites, tags, editable sidecar flags, and full-text OCR content
/// with WAL journaling and busy-timeout protection for concurrent background indexing.
public actor LibrarySQLiteStore {
    public struct StoredRecord: Sendable, Equatable {
        public let id: UUID
        public let filePath: String
        public let capturedAt: Date
        public let pixelWidth: Int
        public let pixelHeight: Int
        public let scaleFactor: Double
        public let modeRaw: String
        public let sourceAppName: String?
        public let sourceBundleID: String?
        public let isFavorite: Bool
        public let tags: [String]
        public let hasEditableSidecar: Bool
        public let ocrText: String?
    }

    private final class SQLiteHandleBox: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { sqlite3_close(pointer) }
    }

    private let databaseURL: URL
    private var handleBox: SQLiteHandleBox?

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL? = nil) {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = appSupport.appendingPathComponent("Jiest", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.databaseURL = dir.appendingPathComponent("library_index.sqlite3")
        }
    }

    private func openIfNeeded() -> OpaquePointer? {
        if let handleBox { return handleBox.pointer }
        let dir = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }

        sqlite3_busy_timeout(handle, 3000)
        execute(sql: "PRAGMA journal_mode = WAL;", on: handle)
        execute(sql: "PRAGMA synchronous = NORMAL;", on: handle)

        let schema = """
        CREATE TABLE IF NOT EXISTS captures (
            id TEXT PRIMARY KEY,
            file_path TEXT UNIQUE NOT NULL,
            filename TEXT NOT NULL,
            captured_at REAL NOT NULL,
            pixel_w INTEGER NOT NULL DEFAULT 0,
            pixel_h INTEGER NOT NULL DEFAULT 0,
            scale_factor REAL NOT NULL DEFAULT 2.0,
            mode_raw TEXT NOT NULL DEFAULT 'area',
            source_app TEXT,
            bundle_id TEXT,
            is_favorite INTEGER NOT NULL DEFAULT 0,
            tags_json TEXT NOT NULL DEFAULT '[]',
            has_sidecar INTEGER NOT NULL DEFAULT 0,
            ocr_text TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_captures_path ON captures(file_path);
        CREATE VIRTUAL TABLE IF NOT EXISTS captures_fts USING fts5(
            file_path UNINDEXED,
            filename,
            source_app,
            ocr_text,
            tags,
            tokenize='unicode61'
        );
        """
        execute(sql: schema, on: handle)
        self.handleBox = SQLiteHandleBox(handle)
        return handle
    }

    public func upsert(_ record: StoredRecord) {
        guard let db = openIfNeeded() else { return }
        let filename = URL(fileURLWithPath: record.filePath).lastPathComponent
        let tagsJSON = (try? String(data: JSONEncoder().encode(record.tags), encoding: .utf8)) ?? "[]"
        let tagsPlain = record.tags.joined(separator: " ")

        let sql = """
        INSERT INTO captures (
            id, file_path, filename, captured_at, pixel_w, pixel_h, scale_factor,
            mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_path) DO UPDATE SET
            captured_at = excluded.captured_at,
            pixel_w = CASE WHEN excluded.pixel_w > 0 THEN excluded.pixel_w ELSE captures.pixel_w END,
            pixel_h = CASE WHEN excluded.pixel_h > 0 THEN excluded.pixel_h ELSE captures.pixel_h END,
            scale_factor = excluded.scale_factor,
            mode_raw = excluded.mode_raw,
            source_app = COALESCE(excluded.source_app, captures.source_app),
            bundle_id = COALESCE(excluded.bundle_id, captures.bundle_id),
            is_favorite = excluded.is_favorite,
            tags_json = excluded.tags_json,
            has_sidecar = MAX(captures.has_sidecar, excluded.has_sidecar),
            ocr_text = COALESCE(excluded.ocr_text, captures.ocr_text);
        """

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, 1, record.id.uuidString)
            bindText(stmt, 2, record.filePath)
            bindText(stmt, 3, filename)
            sqlite3_bind_double(stmt, 4, record.capturedAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 5, Int32(record.pixelWidth))
            sqlite3_bind_int(stmt, 6, Int32(record.pixelHeight))
            sqlite3_bind_double(stmt, 7, record.scaleFactor)
            bindText(stmt, 8, record.modeRaw)
            bindOptionalText(stmt, 9, record.sourceAppName)
            bindOptionalText(stmt, 10, record.sourceBundleID)
            sqlite3_bind_int(stmt, 11, record.isFavorite ? 1 : 0)
            bindText(stmt, 12, tagsJSON)
            sqlite3_bind_int(stmt, 13, record.hasEditableSidecar ? 1 : 0)
            bindOptionalText(stmt, 14, record.ocrText)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }

        refreshFTSRow(
            filePath: record.filePath,
            filename: filename,
            sourceApp: record.sourceAppName,
            ocrText: record.ocrText,
            tagsPlain: tagsPlain,
            on: db
        )
    }

    public func updateOCR(
        for filePath: String,
        ocrText: String,
        sourceApp: String?,
        bundleID: String?
    ) {
        guard openIfNeeded() != nil else { return }
        if var existing = fetchRecord(forPath: filePath) {
            existing = StoredRecord(
                id: existing.id,
                filePath: existing.filePath,
                capturedAt: existing.capturedAt,
                pixelWidth: existing.pixelWidth,
                pixelHeight: existing.pixelHeight,
                scaleFactor: existing.scaleFactor,
                modeRaw: existing.modeRaw,
                sourceAppName: sourceApp ?? existing.sourceAppName,
                sourceBundleID: bundleID ?? existing.sourceBundleID,
                isFavorite: existing.isFavorite,
                tags: existing.tags,
                hasEditableSidecar: existing.hasEditableSidecar,
                ocrText: ocrText
            )
            upsert(existing)
        } else {
            let record = StoredRecord(
                id: UUID(),
                filePath: filePath,
                capturedAt: Date(),
                pixelWidth: 0,
                pixelHeight: 0,
                scaleFactor: 2.0,
                modeRaw: "file",
                sourceAppName: sourceApp,
                sourceBundleID: bundleID,
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: ocrText
            )
            upsert(record)
        }
    }

    public func markHasSidecar(for filePath: String, hasSidecar: Bool) {
        guard let db = openIfNeeded() else { return }
        var stmt: OpaquePointer?
        let sql = "UPDATE captures SET has_sidecar = ? WHERE file_path = ?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int(stmt, 1, hasSidecar ? 1 : 0)
            bindText(stmt, 2, filePath)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    public func toggleFavorite(for id: UUID) -> Bool {
        guard let db = openIfNeeded() else { return false }
        var current = false
        var queryStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT is_favorite FROM captures WHERE id = ?;", -1, &queryStmt, nil) == SQLITE_OK, let queryStmt {
            bindText(queryStmt, 1, id.uuidString)
            if sqlite3_step(queryStmt) == SQLITE_ROW {
                current = sqlite3_column_int(queryStmt, 0) != 0
            }
            sqlite3_finalize(queryStmt)
        }
        let next = !current
        var updateStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE captures SET is_favorite = ? WHERE id = ?;", -1, &updateStmt, nil) == SQLITE_OK, let updateStmt {
            sqlite3_bind_int(updateStmt, 1, next ? 1 : 0)
            bindText(updateStmt, 2, id.uuidString)
            sqlite3_step(updateStmt)
            sqlite3_finalize(updateStmt)
        }
        return next
    }

    public func delete(filePath: String) {
        guard let db = openIfNeeded() else { return }
        for sql in [
            "DELETE FROM captures WHERE file_path = ?;",
            "DELETE FROM captures_fts WHERE file_path = ?;"
        ] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, 1, filePath)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    public func fetchRecord(forPath filePath: String) -> StoredRecord? {
        guard let db = openIfNeeded() else { return nil }
        let sql = """
        SELECT id, file_path, captured_at, pixel_w, pixel_h, scale_factor,
               mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text
        FROM captures WHERE file_path = ? LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, filePath)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeRow(stmt)
    }

    public func fetchAllRecordsByPath() -> [String: StoredRecord] {
        guard let db = openIfNeeded() else { return [:] }
        let sql = """
        SELECT id, file_path, captured_at, pixel_w, pixel_h, scale_factor,
               mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text
        FROM captures;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var map: [String: StoredRecord] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rec = decodeRow(stmt)
            map[rec.filePath] = rec
        }
        return map
    }

    /// Full-text FTS5 search returning matching standardized file paths.
    public func searchFilePaths(query: String) -> Set<String> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let db = openIfNeeded() else { return [] }

        // Build safe FTS5 prefix query: quote each whitespace-separated token and append `*`
        let tokens = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map { tok -> String in
                let escaped = tok.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
        let ftsQuery = tokens.joined(separator: " ")

        var matches: Set<String> = []
        var stmt: OpaquePointer?
        let sql = "SELECT file_path FROM captures_fts WHERE captures_fts MATCH ?;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, 1, ftsQuery)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    matches.insert(String(cString: cStr))
                }
            }
            sqlite3_finalize(stmt)
        }
        return matches
    }

    // MARK: - Private SQLite Helpers

    private func refreshFTSRow(
        filePath: String,
        filename: String,
        sourceApp: String?,
        ocrText: String?,
        tagsPlain: String,
        on db: OpaquePointer
    ) {
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM captures_fts WHERE file_path = ?;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
            bindText(delStmt, 1, filePath)
            sqlite3_step(delStmt)
            sqlite3_finalize(delStmt)
        }

        var insStmt: OpaquePointer?
        let insSQL = "INSERT INTO captures_fts (file_path, filename, source_app, ocr_text, tags) VALUES (?, ?, ?, ?, ?);"
        if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt {
            bindText(insStmt, 1, filePath)
            bindText(insStmt, 2, filename)
            bindOptionalText(insStmt, 3, sourceApp)
            bindOptionalText(insStmt, 4, ocrText)
            bindText(insStmt, 5, tagsPlain)
            sqlite3_step(insStmt)
            sqlite3_finalize(insStmt)
        }
    }

    private func decodeRow(_ stmt: OpaquePointer) -> StoredRecord {
        let idStr = columnText(stmt, 0) ?? ""
        let filePath = columnText(stmt, 1) ?? ""
        let capturedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        let pixelW = Int(sqlite3_column_int(stmt, 3))
        let pixelH = Int(sqlite3_column_int(stmt, 4))
        let scale = sqlite3_column_double(stmt, 5)
        let modeRaw = columnText(stmt, 6) ?? "area"
        let sourceApp = columnText(stmt, 7)
        let bundleID = columnText(stmt, 8)
        let isFav = sqlite3_column_int(stmt, 9) != 0
        let tagsJSON = columnText(stmt, 10) ?? "[]"
        let tags = (try? JSONDecoder().decode([String].self, from: Data(tagsJSON.utf8))) ?? []
        let hasSidecar = sqlite3_column_int(stmt, 11) != 0
        let ocrText = columnText(stmt, 12)

        return StoredRecord(
            id: UUID(uuidString: idStr) ?? UUID(),
            filePath: filePath,
            capturedAt: capturedAt,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            scaleFactor: scale > 0 ? scale : 2.0,
            modeRaw: modeRaw,
            sourceAppName: sourceApp,
            sourceBundleID: bundleID,
            isFavorite: isFav,
            tags: tags,
            hasEditableSidecar: hasSidecar,
            ocrText: ocrText
        )
    }

    private func execute(sql: String, on db: OpaquePointer) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, Self.transientDestructor)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }
}
