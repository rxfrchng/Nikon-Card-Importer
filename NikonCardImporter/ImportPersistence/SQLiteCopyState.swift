import Foundation
import SQLite3

extension SQLiteImportHistory: CopyStatePersisting {
    func createSession(for plan: ImportPlan, destination: URL) throws -> CopySessionRecord {
        guard !plan.copyItems.isEmpty, let database else {
            throw ImportHistoryError.statement("Cannot create an empty copy session")
        }
        let sessionID = UUID().uuidString
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let session = try prepare("INSERT INTO import_sessions (id, source_volume_id, source_volume_name, source_mount_path, destination_path, status, planned_bytes, skipped_files, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);")
            bind(sessionID, to: 1, in: session)
            bind(plan.scan.volume.id, to: 2, in: session)
            bind(plan.scan.volume.name, to: 3, in: session)
            bind(plan.scan.volume.mountURL.standardizedFileURL.path, to: 4, in: session)
            bind(destination.path, to: 5, in: session)
            bind(ImportSessionStatus.copying.rawValue, to: 6, in: session)
            sqlite3_bind_int64(session, 7, plan.copyItems.reduce(0) { $0 + $1.file.byteCount })
            sqlite3_bind_int(session, 8, Int32(plan.previouslyImportedCount + plan.needsAttentionCount))
            sqlite3_bind_double(session, 9, Date().timeIntervalSince1970)
            guard sqlite3_step(session) == SQLITE_DONE else { throw currentError() }
            sqlite3_finalize(session)

            for item in plan.copyItems {
                let destinationURL = destination.appendingPathComponent(item.file.dcimRelativePath)
                let partialURL = destinationURL.appendingPathExtension("partial")
                let statement = try prepare("""
                    INSERT INTO import_attempts (id, session_id, source_path, relative_path, destination_path,
                    partial_path, expected_bytes, file_type, camera_serial, shutter_count, capture_timestamp,
                    capture_subseconds, copy_again, status) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """)
                bind(UUID().uuidString, to: 1, in: statement)
                bind(sessionID, to: 2, in: statement)
                bind(item.file.sourceURL.path, to: 3, in: statement)
                bind(item.file.dcimRelativePath, to: 4, in: statement)
                bind(destinationURL.path, to: 5, in: statement)
                bind(partialURL.path, to: 6, in: statement)
                sqlite3_bind_int64(statement, 7, item.file.byteCount)
                bind(item.file.fileType.uppercased(), to: 8, in: statement)
                bindOptional(item.file.metadata?.cameraSerialNumber, to: 9, in: statement)
                if let shutter = item.file.metadata?.shutterCount { sqlite3_bind_int64(statement, 10, shutter) } else { sqlite3_bind_null(statement, 10) }
                bindOptional(item.file.metadata?.captureTimestamp, to: 11, in: statement)
                bind(item.file.metadata?.captureSubseconds ?? "", to: 12, in: statement)
                sqlite3_bind_int(statement, 13, item.disposition == .copyAgain ? 1 : 0)
                bind(ImportAttemptStatus.planned.rawValue, to: 14, in: statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
                sqlite3_finalize(statement)
            }
            try Self.execute(database, sql: "COMMIT;")
        } catch {
            try? Self.execute(database, sql: "ROLLBACK;")
            throw error
        }
        return try loadSession(id: sessionID)!
    }

    func loadSession(id: String) throws -> CopySessionRecord? {
        let sessionStatement = try prepare("SELECT source_volume_id, source_volume_name, source_mount_path, destination_path, status, skipped_files, finalized_at FROM import_sessions WHERE id = ?;")
        defer { sqlite3_finalize(sessionStatement) }
        bind(id, to: 1, in: sessionStatement)
        guard sqlite3_step(sessionStatement) == SQLITE_ROW,
              let volumeID = text(at: 0, in: sessionStatement),
              let volumeName = text(at: 1, in: sessionStatement),
              let mountPath = text(at: 2, in: sessionStatement),
              let destination = text(at: 3, in: sessionStatement),
              let statusText = text(at: 4, in: sessionStatement),
              let status = ImportSessionStatus(rawValue: statusText) else { return nil }

        let attemptsStatement = try prepare("SELECT id, source_path, relative_path, destination_path, partial_path, expected_bytes, file_type, camera_serial, shutter_count, capture_timestamp, capture_subseconds, copy_again, status, copied_bytes, final_sha256, last_error FROM import_attempts WHERE session_id = ? ORDER BY relative_path;")
        defer { sqlite3_finalize(attemptsStatement) }
        bind(id, to: 1, in: attemptsStatement)
        var attempts: [CopyAttemptRecord] = []
        while sqlite3_step(attemptsStatement) == SQLITE_ROW {
            guard let attemptID = text(at: 0, in: attemptsStatement), let source = text(at: 1, in: attemptsStatement),
                  let relative = text(at: 2, in: attemptsStatement), let destinationPath = text(at: 3, in: attemptsStatement),
                  let partial = text(at: 4, in: attemptsStatement), let fileType = text(at: 6, in: attemptsStatement),
                  let attemptStatusText = text(at: 12, in: attemptsStatement), let attemptStatus = ImportAttemptStatus(rawValue: attemptStatusText) else { continue }
            let serial = text(at: 7, in: attemptsStatement)
            let shutter = sqlite3_column_type(attemptsStatement, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(attemptsStatement, 8)
            let metadata = NikonMetadata(fileType: fileType, cameraModel: nil, cameraSerialNumber: serial, shutterCount: shutter, captureTimestamp: text(at: 9, in: attemptsStatement), captureSubseconds: text(at: 10, in: attemptsStatement), colorSpace: nil, pictureControlName: nil, flash: NikonFlashMetadata())
            let file = ScannedFile(sourceURL: URL(fileURLWithPath: source), dcimRelativePath: relative, byteCount: sqlite3_column_int64(attemptsStatement, 5), metadata: metadata)
            let item = PlannedImportItem(file: file, disposition: sqlite3_column_int(attemptsStatement, 11) != 0 ? .copyAgain : .new, attentionReason: nil)
            attempts.append(CopyAttemptRecord(id: attemptID, sessionID: id, item: item, destinationURL: URL(fileURLWithPath: destinationPath), partialURL: URL(fileURLWithPath: partial), status: attemptStatus, copiedBytes: sqlite3_column_int64(attemptsStatement, 13), finalSHA256: text(at: 14, in: attemptsStatement), lastError: text(at: 15, in: attemptsStatement).flatMap(CopyInterruptionReason.init(rawValue:))))
        }
        let finalizedAt = sqlite3_column_type(sessionStatement, 6) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(sessionStatement, 6))
        return CopySessionRecord(id: id, sourceVolumeID: volumeID, sourceVolumeName: volumeName, sourceMountURL: URL(fileURLWithPath: mountPath.isEmpty ? "/" : mountPath), sourceMountPathWasRecorded: !mountPath.isEmpty, destinationURL: URL(fileURLWithPath: destination), status: status, finalizedAt: finalizedAt, skippedFiles: Int(sqlite3_column_int(sessionStatement, 5)), attempts: attempts)
    }

    func loadRecoverableSessions() throws -> [CopySessionRecord] {
        let statement = try prepare("SELECT id FROM import_sessions WHERE status IN ('copying','paused','recoverable') ORDER BY created_at DESC;")
        defer { sqlite3_finalize(statement) }
        var sessions: [CopySessionRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let id = text(at: 0, in: statement), let session = try loadSession(id: id) {
                sessions.append(session)
            }
        }
        return sessions
    }

    func saveCheckpoint(_ checkpoint: CopyCheckpoint) throws {
        guard let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let statement = try prepare("INSERT INTO copy_checkpoints (attempt_id, copied_bytes, expected_bytes, source_fingerprint, partial_path, updated_at) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(attempt_id) DO UPDATE SET copied_bytes=excluded.copied_bytes, expected_bytes=excluded.expected_bytes, source_fingerprint=excluded.source_fingerprint, partial_path=excluded.partial_path, updated_at=excluded.updated_at;")
            defer { sqlite3_finalize(statement) }
            bind(checkpoint.attemptID, to: 1, in: statement); sqlite3_bind_int64(statement, 2, checkpoint.copiedBytes); sqlite3_bind_int64(statement, 3, checkpoint.expectedBytes); bind(checkpoint.sourceFingerprint, to: 4, in: statement); bind(checkpoint.partialURL.path, to: 5, in: statement); sqlite3_bind_double(statement, 6, Date().timeIntervalSince1970)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
            let update = try prepare("UPDATE import_attempts SET copied_bytes=?, status=? WHERE id=?;")
            defer { sqlite3_finalize(update) }
            sqlite3_bind_int64(update, 1, checkpoint.copiedBytes); bind(ImportAttemptStatus.copying.rawValue, to: 2, in: update); bind(checkpoint.attemptID, to: 3, in: update)
            guard sqlite3_step(update) == SQLITE_DONE else { throw currentError() }
            try Self.execute(database, sql: "COMMIT;")
        } catch {
            try? Self.execute(database, sql: "ROLLBACK;")
            throw error
        }
    }

    func loadCheckpoint(attemptID: String) throws -> CopyCheckpoint? {
        let statement = try prepare("SELECT copied_bytes, expected_bytes, source_fingerprint, partial_path FROM copy_checkpoints WHERE attempt_id=?;")
        defer { sqlite3_finalize(statement) }; bind(attemptID, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW, let fingerprint = text(at: 2, in: statement), let path = text(at: 3, in: statement) else { return nil }
        return CopyCheckpoint(attemptID: attemptID, copiedBytes: sqlite3_column_int64(statement, 0), expectedBytes: sqlite3_column_int64(statement, 1), sourceFingerprint: fingerprint, partialURL: URL(fileURLWithPath: path))
    }

    func transitionAttempt(id: String, status: ImportAttemptStatus, checksum: String?, error: CopyInterruptionReason?) throws {
        guard let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let update = try prepare("UPDATE import_attempts SET status=?, final_sha256=?, last_error=? WHERE id=?;")
            bind(status.rawValue, to: 1, in: update); bindOptional(checksum, to: 2, in: update); bindOptional(error?.rawValue, to: 3, in: update); bind(id, to: 4, in: update)
            guard sqlite3_step(update) == SQLITE_DONE else { throw currentError() }
            sqlite3_finalize(update)
            if status == .complete {
                try Self.execute(database, sql: "INSERT OR IGNORE INTO capture_assets (camera_serial, shutter_count, file_type, capture_timestamp, capture_subseconds, byte_count, sha256, completion_state, completed_at, identity_method) SELECT camera_serial, shutter_count, file_type, capture_timestamp, capture_subseconds, expected_bytes, final_sha256, 'complete', strftime('%s','now'), CASE WHEN camera_serial IS NOT NULL AND shutter_count IS NOT NULL THEN 'primary' ELSE 'checksumConfirmed' END FROM import_attempts WHERE id='\(id.replacingOccurrences(of: "'", with: "''"))';")
            }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }

    func transitionSession(id: String, status: ImportSessionStatus) throws {
        let statement = try prepare("UPDATE import_sessions SET status=? WHERE id=?;")
        defer { sqlite3_finalize(statement) }; bind(status.rawValue, to: 1, in: statement); bind(id, to: 2, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    func discardSession(id: String) throws {
        guard let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let attempts = try prepare("DELETE FROM import_attempts WHERE session_id=? AND status IN ('recoverable','failed','planned','copying');")
            defer { sqlite3_finalize(attempts) }
            bind(id, to: 1, in: attempts)
            guard sqlite3_step(attempts) == SQLITE_DONE else { throw currentError() }

            let session = try prepare("UPDATE import_sessions SET status=?, last_error=NULL WHERE id=?;")
            defer { sqlite3_finalize(session) }
            bind(ImportSessionStatus.discarded.rawValue, to: 1, in: session)
            bind(id, to: 2, in: session)
            guard sqlite3_step(session) == SQLITE_DONE else { throw currentError() }
            try Self.execute(database, sql: "COMMIT;")
        } catch {
            try? Self.execute(database, sql: "ROLLBACK;")
            throw error
        }
    }
}
