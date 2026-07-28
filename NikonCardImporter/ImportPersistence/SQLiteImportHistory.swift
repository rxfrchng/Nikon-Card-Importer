import Foundation
import SQLite3

// Access to `pointer` is confined to SQLiteImportHistory; Sendable allows only
// the owner's deinit to provide a defensive close outside actor isolation.
private final class SQLiteHandleOwner: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer?) {
        self.pointer = pointer
    }

    deinit {
        if let pointer {
            sqlite3_close_v2(pointer)
        }
    }
}

enum ImportHistoryError: LocalizedError {
    case open(String)
    case statement(String)

    var errorDescription: String? {
        switch self {
        case let .open(message): "Could not open import history: \(message)"
        case let .statement(message): "Import history operation failed: \(message)"
        }
    }
}

actor SQLiteImportHistory: ImportHistoryQuerying, ImportHistorySeeding {
    private let handleOwner: SQLiteHandleOwner
    var database: OpaquePointer? {
        get { handleOwner.pointer }
        set { handleOwner.pointer = newValue }
    }

    init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var handle: OpaquePointer?
        let status = sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            sqlite3_close(handle)
            throw ImportHistoryError.open(message)
        }
        handleOwner = SQLiteHandleOwner(handle)

        try Self.execute(handle, sql: "PRAGMA journal_mode=WAL;")
        try Self.execute(handle, sql: "PRAGMA foreign_keys=ON;")
        try Self.execute(handle, sql: """
            CREATE TABLE IF NOT EXISTS capture_assets (
                id INTEGER PRIMARY KEY,
                camera_serial TEXT,
                shutter_count INTEGER,
                file_type TEXT NOT NULL,
                capture_timestamp TEXT,
                capture_subseconds TEXT NOT NULL DEFAULT '',
                byte_count INTEGER NOT NULL,
                sha256 TEXT,
                completion_state TEXT NOT NULL,
                completed_at REAL NOT NULL
            );
            """)
        try Self.ensureColumn(handle, table: "capture_assets", column: "identity_method", definition: "TEXT NOT NULL DEFAULT 'primary'")
        try Self.ensureColumn(handle, table: "capture_assets", column: "seeded", definition: "INTEGER NOT NULL DEFAULT 0")
        try Self.ensureColumn(handle, table: "capture_assets", column: "history_visible", definition: "INTEGER NOT NULL DEFAULT 1")
        try Self.execute(handle, sql: """
            CREATE UNIQUE INDEX IF NOT EXISTS capture_assets_primary_identity
            ON capture_assets(camera_serial, shutter_count, file_type)
            WHERE camera_serial IS NOT NULL AND shutter_count IS NOT NULL AND completion_state = 'complete';
            """)
        try Self.execute(handle, sql: """
            CREATE INDEX IF NOT EXISTS capture_assets_fallback_candidates
            ON capture_assets(capture_timestamp, capture_subseconds, file_type, byte_count)
            WHERE completion_state = 'complete';
            """)
        try Self.execute(handle, sql: """
            DELETE FROM capture_assets
            WHERE id NOT IN (
                SELECT MIN(id) FROM capture_assets
                WHERE camera_serial IS NULL AND shutter_count IS NULL
                  AND capture_timestamp IS NOT NULL AND sha256 IS NOT NULL
                GROUP BY capture_timestamp, capture_subseconds, file_type, byte_count, sha256, completion_state
            )
              AND camera_serial IS NULL AND shutter_count IS NULL
              AND capture_timestamp IS NOT NULL AND sha256 IS NOT NULL;
            CREATE UNIQUE INDEX IF NOT EXISTS capture_assets_fallback_identity
            ON capture_assets(capture_timestamp, capture_subseconds, file_type, byte_count, sha256)
            WHERE camera_serial IS NULL AND shutter_count IS NULL
              AND capture_timestamp IS NOT NULL AND sha256 IS NOT NULL
              AND completion_state = 'complete';
            """)
        try Self.execute(handle, sql: """
            CREATE TABLE IF NOT EXISTS import_sessions (
                id TEXT PRIMARY KEY, source_volume_id TEXT NOT NULL,
                source_volume_name TEXT NOT NULL, destination_path TEXT NOT NULL,
                status TEXT NOT NULL, planned_bytes INTEGER NOT NULL, skipped_files INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL, last_error TEXT
            );
            CREATE TABLE IF NOT EXISTS import_attempts (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES import_sessions(id) ON DELETE CASCADE,
                source_path TEXT NOT NULL, relative_path TEXT NOT NULL,
                destination_path TEXT NOT NULL, partial_path TEXT NOT NULL,
                expected_bytes INTEGER NOT NULL, file_type TEXT NOT NULL,
                camera_serial TEXT, shutter_count INTEGER, capture_timestamp TEXT,
                capture_subseconds TEXT NOT NULL DEFAULT '', copy_again INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL, copied_bytes INTEGER NOT NULL DEFAULT 0,
                final_sha256 TEXT, last_error TEXT,
                UNIQUE(session_id, relative_path)
            );
            CREATE TABLE IF NOT EXISTS copy_checkpoints (
                attempt_id TEXT PRIMARY KEY REFERENCES import_attempts(id) ON DELETE CASCADE,
                copied_bytes INTEGER NOT NULL, expected_bytes INTEGER NOT NULL,
                source_fingerprint TEXT NOT NULL, partial_path TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS metadata_outcomes (
                id TEXT PRIMARY KEY, attempt_id TEXT NOT NULL UNIQUE REFERENCES import_attempts(id) ON DELETE CASCADE,
                status TEXT NOT NULL, sidecar_path TEXT, sidecar_for_extension TEXT, baseline TEXT,
                embedded_xmp_found INTEGER NOT NULL DEFAULT 0, camera_defaults_preserved INTEGER NOT NULL DEFAULT 0,
                existing_edits_preserved INTEGER NOT NULL DEFAULT 0, hlg_detected INTEGER NOT NULL DEFAULT 0,
                hlg_evidence TEXT, flash_metadata_written INTEGER NOT NULL DEFAULT 0,
                validation_summary TEXT, exiftool_version TEXT, config_version TEXT,
                failure_stage TEXT, last_error TEXT, completed_at REAL
            );
            """)
        try Self.ensureColumn(handle, table: "import_sessions", column: "skipped_files", definition: "INTEGER NOT NULL DEFAULT 0")
        try Self.ensureColumn(handle, table: "import_sessions", column: "source_mount_path", definition: "TEXT NOT NULL DEFAULT ''")
        try Self.ensureColumn(handle, table: "import_sessions", column: "finalized_at", definition: "REAL")
        try Self.ensureColumn(handle, table: "import_attempts", column: "history_visible", definition: "INTEGER NOT NULL DEFAULT 1")
        try Self.ensureColumn(handle, table: "metadata_outcomes", column: "exiftool_version", definition: "TEXT")
        try Self.ensureColumn(handle, table: "metadata_outcomes", column: "config_version", definition: "TEXT")
        try Self.execute(handle, sql: """
            CREATE TABLE IF NOT EXISTS eject_attempts (
                id TEXT PRIMARY KEY, session_id TEXT REFERENCES import_sessions(id) ON DELETE SET NULL,
                source_volume_id TEXT NOT NULL, source_volume_name TEXT NOT NULL, mount_path TEXT NOT NULL,
                device_evidence TEXT, requested_mode TEXT NOT NULL, attempted_at REAL NOT NULL,
                unmount_result TEXT NOT NULL, eject_result TEXT NOT NULL, error_code TEXT, error_message TEXT
            );
            CREATE INDEX IF NOT EXISTS eject_attempts_session_time ON eject_attempts(session_id, attempted_at DESC);
            CREATE TABLE IF NOT EXISTS reconciliation_issues (
                id TEXT PRIMARY KEY, file_path TEXT NOT NULL UNIQUE, message TEXT NOT NULL,
                resolved INTEGER NOT NULL DEFAULT 0, discovered_at REAL NOT NULL
            );
            """)
    }

    func isEmpty() throws -> Bool {
        let statement = try prepare("SELECT NOT EXISTS(SELECT 1 FROM capture_assets LIMIT 1);")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw currentError() }
        return sqlite3_column_int(statement, 0) != 0
    }

    func close() throws {
        guard let database else { return }
        let status = sqlite3_close(database)
        guard status == SQLITE_OK else {
            throw ImportHistoryError.statement("Could not close import history: \(String(cString: sqlite3_errmsg(database)))")
        }
        self.database = nil
    }

    func containsCompleted(_ identity: PrimaryCaptureIdentity) throws -> Bool {
        let statement = try prepare("""
            SELECT 1 FROM capture_assets
            WHERE camera_serial = ? AND shutter_count = ? AND file_type = ?
              AND completion_state = 'complete'
            LIMIT 1;
            """)
        defer { sqlite3_finalize(statement) }
        bind(identity.cameraSerialNumber, to: 1, in: statement)
        sqlite3_bind_int64(statement, 2, identity.shutterCount)
        bind(identity.fileType.uppercased(), to: 3, in: statement)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    func completedCandidates(for key: FallbackCaptureKey) throws -> [HistoricalAsset] {
        let statement = try prepare("""
            SELECT camera_serial, shutter_count, file_type, capture_timestamp,
                   capture_subseconds, byte_count, sha256
            FROM capture_assets
            WHERE capture_timestamp = ? AND capture_subseconds = ?
              AND file_type = ? AND byte_count = ? AND completion_state = 'complete';
            """)
        defer { sqlite3_finalize(statement) }
        bind(key.captureTimestamp, to: 1, in: statement)
        bind(key.captureSubseconds, to: 2, in: statement)
        bind(key.fileType.uppercased(), to: 3, in: statement)
        sqlite3_bind_int64(statement, 4, key.byteCount)

        var assets: [HistoricalAsset] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let serial = text(at: 0, in: statement)
            let shutter = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 1)
            let fileType = text(at: 2, in: statement) ?? key.fileType
            let timestamp = text(at: 3, in: statement)
            let subseconds = text(at: 4, in: statement) ?? ""
            let byteCount = sqlite3_column_int64(statement, 5)
            let checksum = text(at: 6, in: statement)
            let primary = serial.flatMap { serial in shutter.map { PrimaryCaptureIdentity(cameraSerialNumber: serial, shutterCount: $0, fileType: fileType) } }
            let fallback = timestamp.map { FallbackCaptureKey(captureTimestamp: $0, captureSubseconds: subseconds, fileType: fileType, byteCount: byteCount) }
            assets.append(HistoricalAsset(primaryIdentity: primary, fallbackKey: fallback, sha256: checksum))
        }
        return assets
    }

    func recordCompleted(_ assets: [HistoricalAsset]) throws {
        guard !assets.isEmpty, let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for asset in assets {
                try insert(asset)
            }
            try Self.execute(database, sql: "COMMIT;")
        } catch {
            try? Self.execute(database, sql: "ROLLBACK;")
            throw error
        }
    }

    private func insert(_ asset: HistoricalAsset) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO capture_assets (
                camera_serial, shutter_count, file_type, capture_timestamp,
                capture_subseconds, byte_count, sha256, completion_state, completed_at, identity_method
            ) VALUES (?, ?, ?, ?, ?, ?, ?, 'complete', ?, ?);
            """)
        defer { sqlite3_finalize(statement) }

        bindOptional(asset.primaryIdentity?.cameraSerialNumber, to: 1, in: statement)
        if let shutter = asset.primaryIdentity?.shutterCount {
            sqlite3_bind_int64(statement, 2, shutter)
        } else {
            sqlite3_bind_null(statement, 2)
        }
        bind(asset.primaryIdentity?.fileType ?? asset.fallbackKey?.fileType ?? "UNKNOWN", to: 3, in: statement)
        bindOptional(asset.fallbackKey?.captureTimestamp, to: 4, in: statement)
        bind(asset.fallbackKey?.captureSubseconds ?? "", to: 5, in: statement)
        sqlite3_bind_int64(statement, 6, asset.fallbackKey?.byteCount ?? 0)
        bindOptional(asset.sha256, to: 7, in: statement)
        sqlite3_bind_double(statement, 8, Date().timeIntervalSince1970)
        bind(asset.primaryIdentity == nil ? "checksumConfirmed" : "primary", to: 9, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else { throw ImportHistoryError.open("Database is closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw currentError()
        }
        return statement
    }

    func bind(_ value: String, to index: Int32, in statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    func bindOptional(_ value: String?, to index: Int32, in statement: OpaquePointer) {
        if let value { bind(value, to: index, in: statement) } else { sqlite3_bind_null(statement, index) }
    }

    func text(at index: Int32, in statement: OpaquePointer) -> String? {
        guard let value = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: value)
    }

    func currentError() -> ImportHistoryError {
        ImportHistoryError.statement(database.map { String(cString: sqlite3_errmsg($0)) } ?? "Database is closed")
    }

    static func execute(_ database: OpaquePointer, sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ImportHistoryError.statement(String(cString: sqlite3_errmsg(database)))
        }
    }

    private static func ensureColumn(_ database: OpaquePointer, table: String, column: String, definition: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ImportHistoryError.statement(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == column { return }
        }
        try execute(database, sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
    }
}
