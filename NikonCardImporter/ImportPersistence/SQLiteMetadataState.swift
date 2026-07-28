import Foundation
import SQLite3

extension SQLiteImportHistory: MetadataStatePersisting {
    func beginMetadata(attemptID: String) throws {
        let statement = try prepare("UPDATE import_attempts SET status='metadataProcessing', last_error=NULL WHERE id=? AND status IN ('copyVerified','metadataPending','metadataProcessing','metadataRecoverable');")
        defer { sqlite3_finalize(statement) }; bind(attemptID, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    func completeMetadata(_ outcome: MetadataOutcome, checksum: String) throws {
        guard !checksum.isEmpty, let database else { throw ImportHistoryError.statement("Verified original checksum is required") }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try upsertMetadata(outcome)
            let attempt = try prepare("UPDATE import_attempts SET status='complete', last_error=NULL WHERE id=? AND status='metadataProcessing';")
            defer { sqlite3_finalize(attempt) }; bind(outcome.attemptID, to: 1, in: attempt)
            guard sqlite3_step(attempt) == SQLITE_DONE, sqlite3_changes(database) == 1 else { throw currentError() }
            let asset = try prepare("INSERT OR IGNORE INTO capture_assets (camera_serial, shutter_count, file_type, capture_timestamp, capture_subseconds, byte_count, sha256, completion_state, completed_at, identity_method) SELECT camera_serial, shutter_count, file_type, capture_timestamp, capture_subseconds, expected_bytes, ?, 'complete', ?, CASE WHEN camera_serial IS NOT NULL AND shutter_count IS NOT NULL THEN 'primary' ELSE 'checksumConfirmed' END FROM import_attempts WHERE id=?;")
            defer { sqlite3_finalize(asset) }; bind(checksum, to: 1, in: asset); sqlite3_bind_double(asset, 2, Date().timeIntervalSince1970); bind(outcome.attemptID, to: 3, in: asset)
            guard sqlite3_step(asset) == SQLITE_DONE else { throw currentError() }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }

    func failMetadata(_ outcome: MetadataOutcome) throws {
        guard let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try upsertMetadata(outcome)
            let attempt = try prepare("UPDATE import_attempts SET status='metadataRecoverable', last_error=? WHERE id=?;")
            defer { sqlite3_finalize(attempt) }; bindOptional(outcome.lastError, to: 1, in: attempt); bind(outcome.attemptID, to: 2, in: attempt)
            guard sqlite3_step(attempt) == SQLITE_DONE else { throw currentError() }
            let session = try prepare("UPDATE import_sessions SET status='metadataRecoverable', last_error=? WHERE id=(SELECT session_id FROM import_attempts WHERE id=?);")
            defer { sqlite3_finalize(session) }; bindOptional(outcome.lastError, to: 1, in: session); bind(outcome.attemptID, to: 2, in: session)
            guard sqlite3_step(session) == SQLITE_DONE else { throw currentError() }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }

    func loadMetadataOutcome(attemptID: String) throws -> MetadataOutcome? {
        let statement = try prepare("SELECT id,status,sidecar_path,sidecar_for_extension,baseline,embedded_xmp_found,camera_defaults_preserved,existing_edits_preserved,hlg_detected,hlg_evidence,flash_metadata_written,validation_summary,exiftool_version,config_version,failure_stage,last_error FROM metadata_outcomes WHERE attempt_id=?;")
        defer { sqlite3_finalize(statement) }; bind(attemptID, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let statusText = text(at: 1, in: statement), let status = MetadataStatus(rawValue: statusText) else { return nil }
        return MetadataOutcome(id: id, attemptID: attemptID, status: status, sidecarURL: text(at: 2, in: statement).map(URL.init(fileURLWithPath:)), sidecarForExtension: text(at: 3, in: statement), baseline: text(at: 4, in: statement).flatMap(SidecarBaseline.init(rawValue:)), embeddedXMPFound: sqlite3_column_int(statement, 5) != 0, cameraDefaultsPreserved: sqlite3_column_int(statement, 6) != 0, existingEditsPreserved: sqlite3_column_int(statement, 7) != 0, hlgDetected: sqlite3_column_int(statement, 8) != 0, hlgEvidence: text(at: 9, in: statement), flashMetadataWritten: sqlite3_column_int(statement, 10) != 0, validationSummary: text(at: 11, in: statement), exifToolVersion: text(at: 12, in: statement), configVersion: text(at: 13, in: statement), failureStage: text(at: 14, in: statement).flatMap(MetadataFailureStage.init(rawValue:)), lastError: text(at: 15, in: statement))
    }

    func loadMetadataRecoverableSessions() throws -> [CopySessionRecord] {
        let statement = try prepare("SELECT id FROM import_sessions WHERE status IN ('awaitingMetadata','processingMetadata','metadataRecoverable') ORDER BY created_at DESC;")
        defer { sqlite3_finalize(statement) }
        var sessions: [CopySessionRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW { if let id = text(at: 0, in: statement), let session = try loadSession(id: id) { sessions.append(session) } }
        return sessions
    }

    private func upsertMetadata(_ outcome: MetadataOutcome) throws {
        let statement = try prepare("INSERT INTO metadata_outcomes (id,attempt_id,status,sidecar_path,sidecar_for_extension,baseline,embedded_xmp_found,camera_defaults_preserved,existing_edits_preserved,hlg_detected,hlg_evidence,flash_metadata_written,validation_summary,exiftool_version,config_version,failure_stage,last_error,completed_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(attempt_id) DO UPDATE SET status=excluded.status,sidecar_path=excluded.sidecar_path,sidecar_for_extension=excluded.sidecar_for_extension,baseline=excluded.baseline,embedded_xmp_found=excluded.embedded_xmp_found,camera_defaults_preserved=excluded.camera_defaults_preserved,existing_edits_preserved=excluded.existing_edits_preserved,hlg_detected=excluded.hlg_detected,hlg_evidence=excluded.hlg_evidence,flash_metadata_written=excluded.flash_metadata_written,validation_summary=excluded.validation_summary,exiftool_version=excluded.exiftool_version,config_version=excluded.config_version,failure_stage=excluded.failure_stage,last_error=excluded.last_error,completed_at=excluded.completed_at;")
        defer { sqlite3_finalize(statement) }
        bind(outcome.id, to: 1, in: statement); bind(outcome.attemptID, to: 2, in: statement); bind(outcome.status.rawValue, to: 3, in: statement); bindOptional(outcome.sidecarURL?.path, to: 4, in: statement); bindOptional(outcome.sidecarForExtension, to: 5, in: statement); bindOptional(outcome.baseline?.rawValue, to: 6, in: statement); sqlite3_bind_int(statement, 7, outcome.embeddedXMPFound ? 1 : 0); sqlite3_bind_int(statement, 8, outcome.cameraDefaultsPreserved ? 1 : 0); sqlite3_bind_int(statement, 9, outcome.existingEditsPreserved ? 1 : 0); sqlite3_bind_int(statement, 10, outcome.hlgDetected ? 1 : 0); bindOptional(outcome.hlgEvidence, to: 11, in: statement); sqlite3_bind_int(statement, 12, outcome.flashMetadataWritten ? 1 : 0); bindOptional(outcome.validationSummary, to: 13, in: statement); bindOptional(outcome.exifToolVersion, to: 14, in: statement); bindOptional(outcome.configVersion, to: 15, in: statement); bindOptional(outcome.failureStage?.rawValue, to: 16, in: statement); bindOptional(outcome.lastError, to: 17, in: statement); if outcome.status == .complete { sqlite3_bind_double(statement, 18, Date().timeIntervalSince1970) } else { sqlite3_bind_null(statement, 18) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }
}
