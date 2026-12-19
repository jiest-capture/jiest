import Foundation
import SQLite3

/// Zero-dependency SQLite3 + Dual-Track External Content FTS5 + SQ8 Vector persistent store for `CaptureLibraryService`.
/// Supports CJK substring search (`trigram`), Western/code token search (`unicode61`), normalized RRF ranking,
/// sentinel highlighted snippets, CAS generation guards against stale OCR writes, and hardened local permissions.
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
        public let fileMtime: Double
        public let fileSize: Int64
        public let autoTags: [String]
        public let visualLabels: String?
        public let ocrLayoutBlob: Data?
        public let ocrStatus: OCRIndexStatus
        public let ocrGeneration: Int
        public let ocrDisplayText: String?

        public init(
            id: UUID,
            filePath: String,
            capturedAt: Date,
            pixelWidth: Int,
            pixelHeight: Int,
            scaleFactor: Double,
            modeRaw: String,
            sourceAppName: String?,
            sourceBundleID: String?,
            isFavorite: Bool,
            tags: [String],
            hasEditableSidecar: Bool,
            ocrText: String?,
            fileMtime: Double = 0,
            fileSize: Int64 = 0,
            autoTags: [String] = [],
            visualLabels: String? = nil,
            ocrLayoutBlob: Data? = nil,
            ocrStatus: OCRIndexStatus = .pending,
            ocrGeneration: Int = 1,
            ocrDisplayText: String? = nil
        ) {
            self.id = id
            self.filePath = filePath
            self.capturedAt = capturedAt
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.scaleFactor = scaleFactor
            self.modeRaw = modeRaw
            self.sourceAppName = sourceAppName
            self.sourceBundleID = sourceBundleID
            self.isFavorite = isFavorite
            self.tags = tags
            self.hasEditableSidecar = hasEditableSidecar
            self.ocrText = ocrText
            self.fileMtime = fileMtime
            self.fileSize = fileSize
            self.autoTags = autoTags
            self.visualLabels = visualLabels
            self.ocrLayoutBlob = ocrLayoutBlob
            self.ocrStatus = ocrStatus
            self.ocrGeneration = ocrGeneration
            self.ocrDisplayText = ocrDisplayText
        }
    }

    public struct RankedMatch: Sendable, Equatable {
        public let filePath: String
        public let bm25Score: Double
        public let snippet: String?

        public init(filePath: String, bm25Score: Double, snippet: String?) {
            self.filePath = filePath
            self.bm25Score = bm25Score
            self.snippet = snippet
        }
    }

    private final class SQLiteHandleBox: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { sqlite3_close(pointer) }
    }

    private let databaseURL: URL
    private var handleBox: SQLiteHandleBox?
    private var hasHardenedWALFiles = false

    private static let currentSchemaVersion: Int32 = 3
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let snippetStart = "\u{001E}"
    private static let snippetEnd = "\u{001F}"
    private static let maxOCRCharsForTokenization = 24_000
    private static let maxUniqueSearchTokens = 1_500

    private static let acronymBoundaryRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"([A-Z]+)([A-Z][a-z])"#, options: [])
    }()

    private static let camelCaseBoundaryRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"([a-z0-9])([A-Z])"#, options: [])
    }()

    private static let punctuationSeparatorRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"[_\-./:\\()\[\]{}<>]"#, options: [])
    }()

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

    // MARK: - Open & Schema Migration

    private func openIfNeeded() -> OpaquePointer? {
        if let handleBox { return handleBox.pointer }
        let dir = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }

        sqlite3_busy_timeout(handle, 5000)
        execute(sql: "PRAGMA journal_mode = WAL;", on: handle)
        execute(sql: "PRAGMA synchronous = NORMAL;", on: handle)
        execute(sql: "PRAGMA foreign_keys = ON;", on: handle)
        execute(sql: "PRAGMA secure_delete = ON;", on: handle)
        execute(sql: "PRAGMA temp_store = MEMORY;", on: handle)

        migrateSchemaIfNeeded(on: handle)
        // File ownership and exclusions survive OCR index rebuilds.
        execute(sql: """
            CREATE TABLE IF NOT EXISTS library_files (
                file_path TEXT PRIMARY KEY,
                identity TEXT NOT NULL,
                managed INTEGER NOT NULL,
                hidden INTEGER NOT NULL
            );
            """, on: handle)
        hardenDatabaseFiles()

        self.handleBox = SQLiteHandleBox(handle)
        return handle
    }

    private func hardenDatabaseFiles() {
        let dir = databaseURL.deletingLastPathComponent()
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: databaseURL.path + "-shm")
        OCRRedactionGateway.hardenStorageLocation(
            directoryURL: dir,
            fileURLs: [databaseURL, walURL, shmURL]
        )
    }

    private func hardenWALFilesIfNeeded() {
        guard !hasHardenedWALFiles else { return }
        let fm = FileManager.default
        let walExists = fm.fileExists(atPath: databaseURL.path + "-wal")
        let shmExists = fm.fileExists(atPath: databaseURL.path + "-shm")
        if walExists || shmExists {
            hardenDatabaseFiles()
            hasHardenedWALFiles = true
        }
    }

    private func readUserVersion(on db: OpaquePointer) -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK, let stmt,
              sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return sqlite3_column_int(stmt, 0)
    }

    private func fetchTableColumns(table: String, on db: OpaquePointer) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return cols
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, 1) {
                cols.insert(name)
            }
        }
        return cols
    }

    private func migrateSchemaIfNeeded(on db: OpaquePointer) {
        let existingVersion = readUserVersion(on: db)
        if existingVersion >= Self.currentSchemaVersion {
            return
        }

        execute(sql: "BEGIN IMMEDIATE;", on: db)

        let baseTableSQL = """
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
        """
        execute(sql: baseTableSQL, on: db)

        // Idempotently add v2 + v3 columns using PRAGMA table_info
        let existingCols = fetchTableColumns(table: "captures", on: db)
        let requiredColumns: [(String, String)] = [
            ("file_mtime", "REAL NOT NULL DEFAULT 0"),
            ("file_size", "INTEGER NOT NULL DEFAULT 0"),
            ("auto_tags_json", "TEXT NOT NULL DEFAULT '[]'"),
            ("tags_plain", "TEXT NOT NULL DEFAULT ''"),
            ("visual_labels", "TEXT"),
            ("ocr_layout_blob", "BLOB"),
            ("ocr_status", "TEXT NOT NULL DEFAULT 'pending'"),
            ("ocr_generation", "INTEGER NOT NULL DEFAULT 1"),
            ("search_tokens", "TEXT NOT NULL DEFAULT ''"),
            ("ocr_display_text", "TEXT")
        ]
        for (colName, colDef) in requiredColumns where !existingCols.contains(colName) {
            execute(sql: "ALTER TABLE captures ADD COLUMN \(colName) \(colDef);", on: db)
        }

        execute(
            sql: "UPDATE captures SET ocr_status = 'indexed' WHERE ocr_text IS NOT NULL AND length(trim(ocr_text)) > 0 AND ocr_status = 'pending';",
            on: db
        )

        // Drop redundant idx_captures_path (file_path already has UNIQUE B-Tree index)
        execute(sql: "DROP INDEX IF EXISTS idx_captures_path;", on: db)
        execute(sql: "CREATE INDEX IF NOT EXISTS idx_captures_captured_at ON captures(captured_at DESC);", on: db)
        execute(sql: "CREATE INDEX IF NOT EXISTS idx_captures_status ON captures(ocr_status);", on: db)
        execute(sql: "CREATE INDEX IF NOT EXISTS idx_captures_favorite ON captures(is_favorite) WHERE is_favorite = 1;", on: db)

        // Drop legacy v1 standalone FTS table if present
        execute(sql: "DROP TABLE IF EXISTS captures_fts;", on: db)

        let ftsSchema = """
        CREATE VIRTUAL TABLE IF NOT EXISTS captures_fts_tri USING fts5(
            filename,
            source_app,
            ocr_text,
            tags_plain,
            visual_labels,
            content='captures',
            content_rowid='rowid',
            tokenize='trigram case_sensitive 0'
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS captures_fts_tok USING fts5(
            filename,
            source_app,
            ocr_text,
            tags_plain,
            visual_labels,
            search_tokens,
            content='captures',
            content_rowid='rowid',
            tokenize='unicode61 remove_diacritics 2'
        );

        DROP TRIGGER IF EXISTS captures_ai;
        DROP TRIGGER IF EXISTS captures_ad;
        DROP TRIGGER IF EXISTS captures_au;
        DROP TRIGGER IF EXISTS captures_au_tri;
        DROP TRIGGER IF EXISTS captures_au_tok;

        CREATE TRIGGER captures_ai AFTER INSERT ON captures BEGIN
            INSERT INTO captures_fts_tri(rowid, filename, source_app, ocr_text, tags_plain, visual_labels)
            VALUES (new.rowid, new.filename, new.source_app, new.ocr_text, new.tags_plain, new.visual_labels);
            INSERT INTO captures_fts_tok(rowid, filename, source_app, ocr_text, tags_plain, visual_labels, search_tokens)
            VALUES (new.rowid, new.filename, new.source_app, new.ocr_text, new.tags_plain, new.visual_labels, new.search_tokens);
        END;

        CREATE TRIGGER captures_ad AFTER DELETE ON captures BEGIN
            INSERT INTO captures_fts_tri(captures_fts_tri, rowid, filename, source_app, ocr_text, tags_plain, visual_labels)
            VALUES ('delete', old.rowid, old.filename, old.source_app, old.ocr_text, old.tags_plain, old.visual_labels);
            INSERT INTO captures_fts_tok(captures_fts_tok, rowid, filename, source_app, ocr_text, tags_plain, visual_labels, search_tokens)
            VALUES ('delete', old.rowid, old.filename, old.source_app, old.ocr_text, old.tags_plain, old.visual_labels, old.search_tokens);
        END;

        CREATE TRIGGER captures_au_tri
        AFTER UPDATE OF filename, source_app, ocr_text, tags_plain, visual_labels ON captures
        WHEN OLD.filename IS NOT NEW.filename
          OR OLD.source_app IS NOT NEW.source_app
          OR OLD.ocr_text IS NOT NEW.ocr_text
          OR OLD.tags_plain IS NOT NEW.tags_plain
          OR OLD.visual_labels IS NOT NEW.visual_labels
        BEGIN
            INSERT INTO captures_fts_tri(captures_fts_tri, rowid, filename, source_app, ocr_text, tags_plain, visual_labels)
            VALUES ('delete', old.rowid, old.filename, old.source_app, old.ocr_text, old.tags_plain, old.visual_labels);
            INSERT INTO captures_fts_tri(rowid, filename, source_app, ocr_text, tags_plain, visual_labels)
            VALUES (new.rowid, new.filename, new.source_app, new.ocr_text, new.tags_plain, new.visual_labels);
        END;

        CREATE TRIGGER captures_au_tok
        AFTER UPDATE OF filename, source_app, ocr_text, tags_plain, visual_labels, search_tokens ON captures
        WHEN OLD.filename IS NOT NEW.filename
          OR OLD.source_app IS NOT NEW.source_app
          OR OLD.ocr_text IS NOT NEW.ocr_text
          OR OLD.tags_plain IS NOT NEW.tags_plain
          OR OLD.visual_labels IS NOT NEW.visual_labels
          OR OLD.search_tokens IS NOT NEW.search_tokens
        BEGIN
            INSERT INTO captures_fts_tok(captures_fts_tok, rowid, filename, source_app, ocr_text, tags_plain, visual_labels, search_tokens)
            VALUES ('delete', old.rowid, old.filename, old.source_app, old.ocr_text, old.tags_plain, old.visual_labels, old.search_tokens);
            INSERT INTO captures_fts_tok(rowid, filename, source_app, ocr_text, tags_plain, visual_labels, search_tokens)
            VALUES (new.rowid, new.filename, new.source_app, new.ocr_text, new.tags_plain, new.visual_labels, new.search_tokens);
        END;
        """
        execute(sql: ftsSchema, on: db)

        execute(sql: "INSERT INTO captures_fts_tri(captures_fts_tri) VALUES('rebuild');", on: db)
        execute(sql: "INSERT INTO captures_fts_tok(captures_fts_tok) VALUES('rebuild');", on: db)

        let vectorSchema = """
        CREATE TABLE IF NOT EXISTS capture_vectors (
            file_path TEXT NOT NULL,
            kind TEXT NOT NULL,
            model_name TEXT NOT NULL,
            vector_blob BLOB NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (file_path, kind),
            FOREIGN KEY (file_path) REFERENCES captures(file_path) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_capture_vectors_kind_model
            ON capture_vectors(kind, model_name, file_path);
        """
        execute(sql: vectorSchema, on: db)

        execute(sql: "PRAGMA user_version = \(Self.currentSchemaVersion);", on: db)
        execute(sql: "COMMIT;", on: db)
        hardenWALFilesIfNeeded()
    }

    // MARK: - CRUD Operations

    func fileStates(path: String? = nil) -> [String: LibraryFileState] {
        guard let db = openIfNeeded() else { return [:] }
        let sql = "SELECT file_path, identity, managed, hidden FROM library_files"
            + (path == nil ? ";" : " WHERE file_path = ?;")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [:] }
        defer { sqlite3_finalize(statement) }
        if let path { bindText(statement, 1, path) }
        var states: [String: LibraryFileState] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = columnText(statement, 0), let identity = columnText(statement, 1) else { continue }
            states[key] = LibraryFileState(
                identity: identity,
                managed: sqlite3_column_int(statement, 2) != 0,
                hidden: sqlite3_column_int(statement, 3) != 0
            )
        }
        return states
    }

    func setFileState(_ state: LibraryFileState, for path: String) throws {
        guard let db = openIfNeeded() else { throw LibraryRemovalError.storage }
        let sql = "INSERT OR REPLACE INTO library_files (file_path, identity, managed, hidden) VALUES (?, ?, ?, ?);"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw LibraryRemovalError.storage
        }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, path)
        bindText(statement, 2, state.identity)
        sqlite3_bind_int(statement, 3, state.managed ? 1 : 0)
        sqlite3_bind_int(statement, 4, state.hidden ? 1 : 0)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw LibraryRemovalError.storage }
    }

    public func upsert(_ record: StoredRecord) {
        try? upsert(record, fileState: nil)
    }

    func upsert(_ record: StoredRecord, fileState: LibraryFileState?, replacing expectedID: UUID? = nil) throws {
        guard let db = openIfNeeded(), execute(sql: "BEGIN IMMEDIATE;", on: db) else {
            throw LibraryRemovalError.storage
        }
        var committed = false
        defer {
            if !committed { execute(sql: "ROLLBACK;", on: db) }
            hardenWALFilesIfNeeded()
        }

        // A path can be reused. Only merge OCR, tags, vectors and sidecar flags for the same file.
        var existing = fetchRecordInternal(forPath: record.filePath, includeLayoutBlob: false, on: db)
        if let expectedID, existing?.id != expectedID { throw LibraryRemovalError.changed }
        if let previous = existing, previous.id != record.id {
            try deleteCapture(filePath: record.filePath, on: db)
            existing = nil
        }
        if let fileState { try setFileState(fileState, for: record.filePath) }
        let filename = URL(fileURLWithPath: record.filePath).lastPathComponent
        let mergedSourceApp = record.sourceAppName ?? existing?.sourceAppName
        let mergedBundleID = record.sourceBundleID ?? existing?.sourceBundleID
        let mergedOCRText = record.ocrText ?? existing?.ocrText
        let mergedOCRDisplayText = record.ocrDisplayText ?? existing?.ocrDisplayText
        let mergedAutoTags = !record.autoTags.isEmpty ? record.autoTags : (existing?.autoTags ?? [])
        let mergedVisualLabels = record.visualLabels ?? existing?.visualLabels

        let tagsJSON = (try? String(data: JSONEncoder().encode(record.tags), encoding: .utf8)) ?? "[]"
        let autoTagsJSON = (try? String(data: JSONEncoder().encode(mergedAutoTags), encoding: .utf8)) ?? "[]"
        let tagsPlain = (record.tags + mergedAutoTags).joined(separator: " ")
        let searchTokens = Self.buildSearchTokens(
            filename: filename,
            sourceApp: mergedSourceApp,
            ocrText: mergedOCRText,
            tagsPlain: tagsPlain,
            visualLabels: mergedVisualLabels
        )

        let sql = """
        INSERT INTO captures (
            id, file_path, filename, captured_at, pixel_w, pixel_h, scale_factor,
            mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text,
            file_mtime, file_size, auto_tags_json, tags_plain, visual_labels, ocr_layout_blob,
            ocr_status, ocr_generation, search_tokens, ocr_display_text
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
            ocr_text = COALESCE(excluded.ocr_text, captures.ocr_text),
            file_mtime = CASE WHEN excluded.file_mtime > 0 THEN excluded.file_mtime ELSE captures.file_mtime END,
            file_size = CASE WHEN excluded.file_size > 0 THEN excluded.file_size ELSE captures.file_size END,
            auto_tags_json = excluded.auto_tags_json,
            tags_plain = excluded.tags_plain,
            visual_labels = COALESCE(excluded.visual_labels, captures.visual_labels),
            ocr_layout_blob = COALESCE(excluded.ocr_layout_blob, captures.ocr_layout_blob),
            ocr_status = CASE WHEN excluded.ocr_text IS NOT NULL THEN excluded.ocr_status ELSE captures.ocr_status END,
            ocr_generation = MAX(captures.ocr_generation, excluded.ocr_generation),
            search_tokens = excluded.search_tokens,
            ocr_display_text = COALESCE(excluded.ocr_display_text, captures.ocr_display_text);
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
            bindOptionalText(stmt, 9, mergedSourceApp)
            bindOptionalText(stmt, 10, mergedBundleID)
            sqlite3_bind_int(stmt, 11, record.isFavorite ? 1 : 0)
            bindText(stmt, 12, tagsJSON)
            sqlite3_bind_int(stmt, 13, record.hasEditableSidecar ? 1 : 0)
            bindOptionalText(stmt, 14, mergedOCRText)
            sqlite3_bind_double(stmt, 15, record.fileMtime)
            sqlite3_bind_int64(stmt, 16, record.fileSize)
            bindText(stmt, 17, autoTagsJSON)
            bindText(stmt, 18, tagsPlain)
            bindOptionalText(stmt, 19, mergedVisualLabels)
            bindOptionalBlob(stmt, 20, record.ocrLayoutBlob)
            bindText(stmt, 21, record.ocrStatus.rawValue)
            sqlite3_bind_int(stmt, 22, Int32(record.ocrGeneration))
            bindText(stmt, 23, searchTokens)
            bindOptionalText(stmt, 24, mergedOCRDisplayText)
            let result = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard result == SQLITE_DONE, execute(sql: "COMMIT;", on: db) else {
                throw LibraryRemovalError.storage
            }
            committed = true
        } else {
            throw LibraryRemovalError.storage
        }
    }

    public func updateOCR(
        for filePath: String,
        ocrText: String,
        sourceApp: String?,
        bundleID: String?,
        ocrDisplayText: String? = nil
    ) {
        let status: OCRIndexStatus = ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .indexed
        if let existing = fetchRecord(forPath: filePath) {
            let updated = StoredRecord(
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
                ocrText: ocrText,
                fileMtime: existing.fileMtime,
                fileSize: existing.fileSize,
                autoTags: existing.autoTags,
                visualLabels: existing.visualLabels,
                ocrLayoutBlob: existing.ocrLayoutBlob,
                ocrStatus: status,
                ocrGeneration: existing.ocrGeneration,
                ocrDisplayText: ocrDisplayText ?? existing.ocrDisplayText
            )
            upsert(updated)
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
                ocrText: ocrText,
                ocrStatus: status,
                ocrGeneration: 1,
                ocrDisplayText: ocrDisplayText
            )
            upsert(record)
        }
    }

    /// Compare-and-swap atomic OCR update guarded by `expectedGeneration` so stale background jobs never overwrite newer edits.
    @discardableResult
    public func updateOCRAtomic(
        for filePath: String,
        expectedGeneration: Int,
        ocrText: String?,
        status: OCRIndexStatus,
        autoTags: [String],
        visualLabels: String?,
        layoutBlob: Data?,
        sourceApp: String? = nil,
        bundleID: String? = nil,
        ocrDisplayText: String? = nil
    ) -> Bool {
        guard let db = openIfNeeded() else { return false }

        execute(sql: "BEGIN IMMEDIATE;", on: db)

        guard let existing = fetchRecordInternal(forPath: filePath, includeLayoutBlob: false, on: db) else {
            execute(sql: "COMMIT;", on: db)
            let created = StoredRecord(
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
                ocrText: ocrText,
                autoTags: autoTags,
                visualLabels: visualLabels,
                ocrLayoutBlob: layoutBlob,
                ocrStatus: status,
                ocrGeneration: max(1, expectedGeneration),
                ocrDisplayText: ocrDisplayText
            )
            upsert(created)
            return true
        }

        let filename = URL(fileURLWithPath: filePath).lastPathComponent
        let mergedSourceApp = sourceApp ?? existing.sourceAppName
        let mergedBundleID = bundleID ?? existing.sourceBundleID
        let autoTagsJSON = (try? String(data: JSONEncoder().encode(autoTags), encoding: .utf8)) ?? "[]"
        let tagsPlain = (existing.tags + autoTags).joined(separator: " ")
        let searchTokens = Self.buildSearchTokens(
            filename: filename,
            sourceApp: mergedSourceApp,
            ocrText: ocrText,
            tagsPlain: tagsPlain,
            visualLabels: visualLabels ?? existing.visualLabels
        )

        let sql = """
        UPDATE captures SET
            ocr_text = ?,
            ocr_display_text = ?,
            ocr_status = ?,
            auto_tags_json = ?,
            tags_plain = ?,
            visual_labels = COALESCE(?, visual_labels),
            ocr_layout_blob = ?,
            source_app = COALESCE(?, source_app),
            bundle_id = COALESCE(?, bundle_id),
            search_tokens = ?
        WHERE file_path = ? AND ocr_generation = ?;
        """

        var stmt: OpaquePointer?
        var changed = false
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindOptionalText(stmt, 1, ocrText)
            bindOptionalText(stmt, 2, ocrDisplayText)
            bindText(stmt, 3, status.rawValue)
            bindText(stmt, 4, autoTagsJSON)
            bindText(stmt, 5, tagsPlain)
            bindOptionalText(stmt, 6, visualLabels)
            bindOptionalBlob(stmt, 7, layoutBlob)
            bindOptionalText(stmt, 8, mergedSourceApp)
            bindOptionalText(stmt, 9, mergedBundleID)
            bindText(stmt, 10, searchTokens)
            bindText(stmt, 11, filePath)
            sqlite3_bind_int(stmt, 12, Int32(expectedGeneration))
            if sqlite3_step(stmt) == SQLITE_DONE {
                changed = sqlite3_changes(db) > 0
            }
            sqlite3_finalize(stmt)
        }
        execute(sql: "COMMIT;", on: db)
        hardenWALFilesIfNeeded()
        return changed
    }

    /// Increments `ocr_generation` and marks the record `.pending`, invalidating any in-flight OCR job.
    @discardableResult
    public func bumpGenerationAndMarkPending(
        for filePath: String,
        fileMtime: Double? = nil,
        fileSize: Int64? = nil
    ) -> Int {
        guard let db = openIfNeeded() else { return 1 }
        execute(sql: "BEGIN IMMEDIATE;", on: db)
        defer {
            execute(sql: "COMMIT;", on: db)
            hardenWALFilesIfNeeded()
        }

        let sql = """
        UPDATE captures
        SET ocr_generation = ocr_generation + 1,
            ocr_status = 'pending',
            file_mtime = COALESCE(?, file_mtime),
            file_size = COALESCE(?, file_size)
        WHERE file_path = ?;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            if let fileMtime { sqlite3_bind_double(stmt, 1, fileMtime) } else { sqlite3_bind_null(stmt, 1) }
            if let fileSize { sqlite3_bind_int64(stmt, 2, fileSize) } else { sqlite3_bind_null(stmt, 2) }
            bindText(stmt, 3, filePath)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        return fetchRecordInternal(forPath: filePath, includeLayoutBlob: false, on: db)?.ocrGeneration ?? 1
    }

    public func fetchPendingOCRPaths(limit: Int = 500) -> [(filePath: String, generation: Int)] {
        guard let db = openIfNeeded() else { return [] }
        let sql = """
        SELECT file_path, ocr_generation FROM captures
        WHERE ocr_status IN ('pending', 'failed')
        ORDER BY captured_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var results: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = columnText(stmt, 0) {
                let gen = Int(sqlite3_column_int(stmt, 1))
                results.append((path, gen))
            }
        }
        return results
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
        hardenWALFilesIfNeeded()
    }

    public func toggleFavorite(for id: UUID) -> Bool {
        guard let db = openIfNeeded() else { return false }
        execute(sql: "BEGIN IMMEDIATE;", on: db)
        defer {
            execute(sql: "COMMIT;", on: db)
            hardenWALFilesIfNeeded()
        }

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

    public func setFavorite(_ isFavorite: Bool, for filePath: String) {
        guard let db = openIfNeeded() else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE captures SET is_favorite = ? WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int(stmt, 1, isFavorite ? 1 : 0)
            bindText(stmt, 2, filePath)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        hardenWALFilesIfNeeded()
    }

    public func delete(filePath: String) {
        guard let db = openIfNeeded() else { return }
        execute(sql: "BEGIN IMMEDIATE;", on: db)
        defer {
            execute(sql: "COMMIT;", on: db)
            hardenWALFilesIfNeeded()
        }
        try? deleteCapture(filePath: filePath, on: db)
    }

    private func deleteCapture(filePath: String, on db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM captures WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LibraryRemovalError.storage }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, filePath)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRemovalError.storage }
    }

    public func deleteVectors(forFilePath filePath: String) {
        guard let db = openIfNeeded() else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM capture_vectors WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, 1, filePath)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    /// Exact B-Tree range scan + single reused prepared statement returning deleted file paths.
    @discardableResult
    public func deleteMissingPathsReturningDeleted(
        inDirectory directoryPrefix: String,
        existingPaths: Set<String>
    ) -> [String] {
        guard let db = openIfNeeded() else { return [] }
        let normalizedPrefix = directoryPrefix.hasSuffix("/") ? directoryPrefix : directoryPrefix + "/"
        // ASCII '/' is 47, '0' is 48 -> exact case-sensitive B-Tree prefix range scan!
        let upperBound = String(normalizedPrefix.dropLast()) + "0"

        var toDelete: [String] = []
        var stmt: OpaquePointer?
        let selectSQL = "SELECT file_path FROM captures WHERE file_path >= ? AND file_path < ?;"
        if sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, 1, normalizedPrefix)
            bindText(stmt, 2, upperBound)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let path = columnText(stmt, 0), !existingPaths.contains(path) {
                    toDelete.append(path)
                }
            }
            sqlite3_finalize(stmt)
        }

        guard !toDelete.isEmpty else { return [] }
        execute(sql: "BEGIN IMMEDIATE;", on: db)
        defer {
            execute(sql: "COMMIT;", on: db)
            hardenWALFilesIfNeeded()
        }

        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM captures WHERE file_path = ?;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
            defer { sqlite3_finalize(delStmt) }
            for path in toDelete {
                sqlite3_reset(delStmt)
                sqlite3_clear_bindings(delStmt)
                bindText(delStmt, 1, path)
                sqlite3_step(delStmt)
            }
        }
        return toDelete
    }

    @discardableResult
    public func deleteMissingPaths(inDirectory directoryPrefix: String, existingPaths: Set<String>) -> Int {
        deleteMissingPathsReturningDeleted(inDirectory: directoryPrefix, existingPaths: existingPaths).count
    }

    public func clearAllIndexData() {
        guard let db = openIfNeeded() else { return }
        execute(sql: "BEGIN IMMEDIATE;", on: db)
        execute(sql: "DELETE FROM capture_vectors;", on: db)
        execute(sql: "DELETE FROM captures;", on: db)
        execute(sql: "COMMIT;", on: db)
        execute(sql: "VACUUM;", on: db)
        execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);", on: db)
    }

    // MARK: - Vector Storage (SQ8)

    public func upsertVector(filePath: String, kind: String, modelName: String, vectorData: Data) {
        guard let db = openIfNeeded() else { return }
        let sql = """
        INSERT INTO capture_vectors (file_path, kind, model_name, vector_blob, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(file_path, kind) DO UPDATE SET
            model_name = excluded.model_name,
            vector_blob = excluded.vector_blob,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, 1, filePath)
            bindText(stmt, 2, kind)
            bindText(stmt, 3, modelName)
            bindOptionalBlob(stmt, 4, vectorData)
            sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        hardenWALFilesIfNeeded()
    }

    public func fetchVector(filePath: String, kind: String) -> Data? {
        fetchVectorWithModel(filePath: filePath, kind: kind)?.blob
    }

    public func fetchVectorWithModel(filePath: String, kind: String) -> (modelName: String, blob: Data)? {
        guard let db = openIfNeeded() else { return nil }
        let sql = "SELECT model_name, vector_blob FROM capture_vectors WHERE file_path = ? AND kind = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, filePath)
        bindText(stmt, 2, kind)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let modelName = columnText(stmt, 0),
              let blob = columnBlob(stmt, 1) else {
            return nil
        }
        return (modelName: modelName, blob: blob)
    }

    public func fetchAllVectors(kind: String) -> [String: Data] {
        var map: [String: Data] = [:]
        for item in fetchVectorsWithModel(kind: kind) {
            map[item.filePath] = item.blob
        }
        return map
    }

    public func fetchVectorsWithModel(kind: String) -> [(filePath: String, modelName: String, blob: Data)] {
        guard let db = openIfNeeded() else { return [] }
        let sql = "SELECT file_path, model_name, vector_blob FROM capture_vectors WHERE kind = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        var results: [(String, String, Data)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = columnText(stmt, 0),
               let model = columnText(stmt, 1),
               let blob = columnBlob(stmt, 2) {
                results.append((path, model, blob))
            }
        }
        return results
    }

    // MARK: - Queries & Ranked Dual-Track FTS5 Search

    public func fetchRecord(forPath filePath: String) -> StoredRecord? {
        guard let db = openIfNeeded() else { return nil }
        return fetchRecordInternal(forPath: filePath, includeLayoutBlob: true, on: db)
    }

    private func fetchRecordInternal(
        forPath filePath: String,
        includeLayoutBlob: Bool,
        on db: OpaquePointer
    ) -> StoredRecord? {
        let layoutExpr = includeLayoutBlob ? "ocr_layout_blob" : "NULL"
        let sql = """
        SELECT id, file_path, captured_at, pixel_w, pixel_h, scale_factor,
               mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text,
               file_mtime, file_size, auto_tags_json, visual_labels, \(layoutExpr), ocr_status, ocr_generation,
               ocr_display_text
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
               mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text,
               file_mtime, file_size, auto_tags_json, visual_labels, ocr_layout_blob, ocr_status, ocr_generation,
               ocr_display_text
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

    /// Lightweight projection skipping `ocr_layout_blob` for fast listing & search.
    public func fetchLightRecordsByPath() -> [String: StoredRecord] {
        guard let db = openIfNeeded() else { return [:] }
        let sql = """
        SELECT id, file_path, captured_at, pixel_w, pixel_h, scale_factor,
               mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text,
               file_mtime, file_size, auto_tags_json, visual_labels, NULL, ocr_status, ocr_generation,
               ocr_display_text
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

    /// Direct SQLite lookup by paths in chunks of 200 (skips layout blob).
    public func fetchRecords(forPaths paths: [String]) -> [String: StoredRecord] {
        guard !paths.isEmpty, let db = openIfNeeded() else { return [:] }
        var map: [String: StoredRecord] = [:]
        let chunkSize = 200
        for start in stride(from: 0, to: paths.count, by: chunkSize) {
            let chunk = Array(paths[start..<min(start + chunkSize, paths.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let sql = """
            SELECT id, file_path, captured_at, pixel_w, pixel_h, scale_factor,
                   mode_raw, source_app, bundle_id, is_favorite, tags_json, has_sidecar, ocr_text,
                   file_mtime, file_size, auto_tags_json, visual_labels, NULL, ocr_status, ocr_generation,
                   ocr_display_text
            FROM captures WHERE file_path IN (\(placeholders));
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                for (idx, path) in chunk.enumerated() {
                    bindText(stmt, Int32(idx + 1), path)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let rec = decodeRow(stmt)
                    map[rec.filePath] = rec
                }
                sqlite3_finalize(stmt)
            }
        }
        return map
    }

    public func fetchStats() -> LibraryIndexStats {
        guard let db = openIfNeeded() else { return LibraryIndexStats() }
        var total = 0
        var indexed = 0
        var pending = 0
        var empty = 0
        var failed = 0
        var skipped = 0
        var vectors = 0

        var stmt: OpaquePointer?
        let statusSQL = "SELECT ocr_status, COUNT(*) FROM captures GROUP BY ocr_status;"
        if sqlite3_prepare_v2(db, statusSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let raw = columnText(stmt, 0) ?? "pending"
                let count = Int(sqlite3_column_int(stmt, 1))
                total += count
                switch OCRIndexStatus(rawValue: raw) ?? .pending {
                case .indexed: indexed += count
                case .pending, .processing: pending += count
                case .empty: empty += count
                case .failed: failed += count
                case .skippedPrivacy: skipped += count
                }
            }
            sqlite3_finalize(stmt)
        }

        var vecStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM capture_vectors;", -1, &vecStmt, nil) == SQLITE_OK, let vecStmt {
            if sqlite3_step(vecStmt) == SQLITE_ROW {
                vectors = Int(sqlite3_column_int(vecStmt, 0))
            }
            sqlite3_finalize(vecStmt)
        }

        let fm = FileManager.default
        let dbPaths = [databaseURL.path, databaseURL.path + "-wal", databaseURL.path + "-shm"]
        let totalSize: Int64 = dbPaths.reduce(0) { acc, path in
            let bytes = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return acc + bytes
        }

        return LibraryIndexStats(
            totalRecords: total,
            indexedCount: indexed,
            pendingCount: pending,
            emptyCount: empty,
            failedCount: failed,
            skippedPrivacyCount: skipped,
            vectorCount: vectors,
            databaseSizeBytes: totalSize
        )
    }

    /// Dual-track FTS5 search combining `unicode61` (AND + relaxed OR fallback), `trigram` (with short-CJK AND filter),
    /// and short-CJK `instr()` fallback, merged via normalized Reciprocal Rank Fusion (RRF) with sentinel snippets.
    public func searchRanked(query: String, limit: Int = 200) -> [RankedMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let db = openIfNeeded() else { return [] }

        let rawTerms = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !rawTerms.isEmpty else { return [] }

        var tokMatches: [RankedMatch] = []
        var triMatches: [RankedMatch] = []
        var subMatches: [RankedMatch] = []

        // Track 1: unicode61 token + prefix search (strict AND first, relaxed OR if < 5 hits)
        let tokAndQuery = rawTerms.map { term -> String in
            let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\"*"
        }.joined(separator: " ")

        let tokSQL = """
        SELECT c.file_path,
               -bm25(captures_fts_tok, 4.0, 2.5, 1.0, 2.0, 1.5, 1.2) AS score,
               snippet(captures_fts_tok, -1, '\(Self.snippetStart)', '\(Self.snippetEnd)', '…', 18) AS snip
        FROM captures_fts_tok
        JOIN captures c ON c.rowid = captures_fts_tok.rowid
        WHERE captures_fts_tok MATCH ?
        ORDER BY score DESC
        LIMIT ?;
        """
        tokMatches = runFTSQuery(sql: tokSQL, matchQuery: tokAndQuery, limit: limit, on: db)

        if rawTerms.count >= 2 && tokMatches.count < 5 {
            let tokOrQuery = rawTerms.map { term -> String in
                let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }.joined(separator: " OR ")
            let relaxed = runFTSQuery(sql: tokSQL, matchQuery: tokOrQuery, limit: limit, on: db)
            let existingPaths = Set(tokMatches.map(\.filePath))
            for hit in relaxed where !existingPaths.contains(hit.filePath) {
                tokMatches.append(RankedMatch(filePath: hit.filePath, bm25Score: hit.bm25Score * 0.6, snippet: hit.snippet))
            }
        }

        // Partition terms into trigram-eligible (>= 3 chars) and short-CJK (< 3 chars containing CJK)
        let trigramEligible = rawTerms.filter { $0.count >= 3 }
        let shortCJKTerms = rawTerms.filter { term in
            term.count < 3 && term.unicodeScalars.contains(where: { $0.value >= 0x2E80 })
        }

        // Track 2: trigram substring search (preserving AND semantics for any co-occurring short CJK terms)
        if !trigramEligible.isEmpty {
            let triQuery = trigramEligible.map { term -> String in
                let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\""
            }.joined(separator: " ")

            let haystackExpr = "lower(coalesce(c.filename,'') || ' ' || coalesce(c.source_app,'') || ' ' || coalesce(c.ocr_text,'') || ' ' || coalesce(c.tags_plain,'') || ' ' || coalesce(c.visual_labels,''))"
            let extraShortPredicates = shortCJKTerms.map { _ in "AND instr(\(haystackExpr), lower(?)) > 0" }.joined(separator: " ")

            let triSQL = """
            SELECT c.file_path,
                   -bm25(captures_fts_tri, 4.0, 2.5, 1.0, 2.0, 1.5) AS score,
                   snippet(captures_fts_tri, -1, '\(Self.snippetStart)', '\(Self.snippetEnd)', '…', 18) AS snip
            FROM captures_fts_tri
            JOIN captures c ON c.rowid = captures_fts_tri.rowid
            WHERE captures_fts_tri MATCH ?
            \(extraShortPredicates)
            ORDER BY score DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, triSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                var bindIdx: Int32 = 1
                bindText(stmt, bindIdx, triQuery)
                bindIdx += 1
                for shortTerm in shortCJKTerms {
                    bindText(stmt, bindIdx, shortTerm)
                    bindIdx += 1
                }
                sqlite3_bind_int(stmt, bindIdx, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let path = columnText(stmt, 0) {
                        let score = sqlite3_column_double(stmt, 1)
                        let snip = columnText(stmt, 2)
                        triMatches.append(RankedMatch(filePath: path, bm25Score: score, snippet: snip))
                    }
                }
            }
        }

        // Track 3: Short-CJK fallback ONLY when no trigram-eligible terms exist (AND across all short terms)
        if trigramEligible.isEmpty && !shortCJKTerms.isEmpty {
            let haystackExpr = "lower(coalesce(filename,'') || ' ' || coalesce(source_app,'') || ' ' || coalesce(ocr_text,'') || ' ' || coalesce(tags_plain,'') || ' ' || coalesce(visual_labels,''))"
            let predicates = shortCJKTerms.map { _ in "instr(\(haystackExpr), lower(?)) > 0" }.joined(separator: " AND ")
            let subSQL = """
            SELECT file_path, ocr_text FROM captures
            WHERE \(predicates)
            ORDER BY captured_at DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, subSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for (idx, term) in shortCJKTerms.enumerated() {
                    bindText(stmt, Int32(idx + 1), term)
                }
                sqlite3_bind_int(stmt, Int32(shortCJKTerms.count + 1), Int32(limit))
                let primaryTerm = shortCJKTerms[0]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let path = columnText(stmt, 0) {
                        let ocr = columnText(stmt, 1)
                        let snippet = Self.makeHighlightSnippet(in: ocr, term: primaryTerm)
                        subMatches.append(RankedMatch(filePath: path, bm25Score: 1.0, snippet: snippet))
                    }
                }
            }
        }

        // Merge Track 1, Track 2, Track 3 via normalized RRF (scale-invariant across FTS5 tokenizers)
        let rrfK = 60.0
        var rrfScores: [String: Double] = [:]
        var snippetsByPath: [String: String] = [:]

        for (idx, hit) in tokMatches.enumerated() {
            rrfScores[hit.filePath, default: 0] += 1.2 / (rrfK + Double(idx + 1))
            if let snip = hit.snippet, !snip.isEmpty, snippetsByPath[hit.filePath] == nil {
                snippetsByPath[hit.filePath] = snip
            }
        }
        for (idx, hit) in triMatches.enumerated() {
            rrfScores[hit.filePath, default: 0] += 1.0 / (rrfK + Double(idx + 1))
            if let snip = hit.snippet, !snip.isEmpty, snippetsByPath[hit.filePath] == nil {
                snippetsByPath[hit.filePath] = snip
            }
        }
        for (idx, hit) in subMatches.enumerated() {
            rrfScores[hit.filePath, default: 0] += 0.8 / (rrfK + Double(idx + 1))
            if let snip = hit.snippet, !snip.isEmpty, snippetsByPath[hit.filePath] == nil {
                snippetsByPath[hit.filePath] = snip
            }
        }

        let merged = rrfScores.map { path, score in
            RankedMatch(filePath: path, bm25Score: score, snippet: snippetsByPath[path])
        }
        return merged.sorted {
            if $0.bm25Score != $1.bm25Score { return $0.bm25Score > $1.bm25Score }
            return $0.filePath < $1.filePath
        }
    }

    /// Backward-compatible FTS5 search returning matching standardized file paths.
    public func searchFilePaths(query: String) -> Set<String> {
        Set(searchRanked(query: query).map(\.filePath))
    }

    // MARK: - Tokenization & Snippet Helpers

    /// Generates acronym + camelCase + snake_case split unique tokens (up to 24k chars / 1,500 unique tokens).
    public static func buildSearchTokens(
        filename: String,
        sourceApp: String?,
        ocrText: String?,
        tagsPlain: String,
        visualLabels: String?
    ) -> String {
        let ocrSlice = String((ocrText ?? "").prefix(maxOCRCharsForTokenization))
        let combined = [filename, sourceApp ?? "", tagsPlain, visualLabels ?? "", ocrSlice]
            .joined(separator: " ")
        guard !combined.isEmpty else { return "" }

        let range1 = NSRange(combined.startIndex..<combined.endIndex, in: combined)
        let acronymSplit = acronymBoundaryRegex.stringByReplacingMatches(
            in: combined,
            options: [],
            range: range1,
            withTemplate: "$1 $2"
        )
        let range2 = NSRange(acronymSplit.startIndex..<acronymSplit.endIndex, in: acronymSplit)
        let camelSplit = camelCaseBoundaryRegex.stringByReplacingMatches(
            in: acronymSplit,
            options: [],
            range: range2,
            withTemplate: "$1 $2"
        )
        let range3 = NSRange(camelSplit.startIndex..<camelSplit.endIndex, in: camelSplit)
        let cleaned = punctuationSeparatorRegex.stringByReplacingMatches(
            in: camelSplit,
            options: [],
            range: range3,
            withTemplate: " "
        )

        var seen: Set<String> = []
        var uniqueTokens: [String] = []
        uniqueTokens.reserveCapacity(min(256, maxUniqueSearchTokens))

        for sub in cleaned.split(whereSeparator: { $0.isWhitespace }) {
            let token = String(sub)
            let key = token.lowercased()
            if seen.insert(key).inserted {
                uniqueTokens.append(token)
                if uniqueTokens.count >= maxUniqueSearchTokens { break }
            }
        }
        return uniqueTokens.joined(separator: " ")
    }

    private static func makeHighlightSnippet(in text: String?, term: String) -> String? {
        guard let text, !text.isEmpty,
              let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return nil
        }
        let start = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        let before = text[start..<range.lowerBound]
        let matched = text[range]
        let after = text[range.upperBound..<end]
        return "\(prefix)\(before)\(snippetStart)\(matched)\(snippetEnd)\(after)\(suffix)"
    }

    private func runFTSQuery(
        sql: String,
        matchQuery: String,
        limit: Int,
        on db: OpaquePointer
    ) -> [RankedMatch] {
        var results: [RankedMatch] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, matchQuery)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let path = columnText(stmt, 0) {
                    let score = sqlite3_column_double(stmt, 1)
                    let snip = columnText(stmt, 2)
                    results.append(RankedMatch(filePath: path, bm25Score: score, snippet: snip))
                }
            }
        }
        return results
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
        let fileMtime = sqlite3_column_double(stmt, 13)
        let fileSize = sqlite3_column_int64(stmt, 14)
        let autoTagsJSON = columnText(stmt, 15) ?? "[]"
        let autoTags = (try? JSONDecoder().decode([String].self, from: Data(autoTagsJSON.utf8))) ?? []
        let visualLabels = columnText(stmt, 16)
        let ocrLayoutBlob = columnBlob(stmt, 17)
        let statusRaw = columnText(stmt, 18) ?? "pending"
        let ocrStatus = OCRIndexStatus(rawValue: statusRaw) ?? .pending
        let ocrGeneration = max(1, Int(sqlite3_column_int(stmt, 19)))
        let ocrDisplayText = columnText(stmt, 20)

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
            ocrText: ocrText,
            fileMtime: fileMtime,
            fileSize: fileSize,
            autoTags: autoTags,
            visualLabels: visualLabels,
            ocrLayoutBlob: ocrLayoutBlob,
            ocrStatus: ocrStatus,
            ocrGeneration: ocrGeneration,
            ocrDisplayText: ocrDisplayText
        )
    }

    @discardableResult
    private func execute(sql: String, on db: OpaquePointer) -> Bool {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            BSLog.system.error("SQLite exec failed (rc=\(rc, privacy: .public)): \(message, privacy: .public)")
            return false
        }
        if let errMsg { sqlite3_free(errMsg) }
        return true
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

    private func bindOptionalBlob(_ stmt: OpaquePointer, _ index: Int32, _ value: Data?) {
        if let value, !value.isEmpty {
            _ = value.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), Self.transientDestructor)
            }
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private func columnBlob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: ptr, count: count)
    }
}
