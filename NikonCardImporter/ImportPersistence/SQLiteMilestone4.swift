import Foundation
import SQLite3

extension SQLiteImportHistory: SessionFinalizing, EjectStatePersisting, HistoryManaging, HistoryReconciliationPersisting {
    func recordReconciled(_ assets: [HistoricalAsset]) throws {
        guard !assets.isEmpty, let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for asset in assets {
                let statement = try prepare("INSERT OR IGNORE INTO capture_assets(camera_serial,shutter_count,file_type,capture_timestamp,capture_subseconds,byte_count,sha256,completion_state,completed_at,identity_method,seeded,history_visible) VALUES(?,?,?,?,?,?,?,'complete',?,?,1,1);")
                bindOptional(asset.primaryIdentity?.cameraSerialNumber, to: 1, in: statement)
                if let shutter = asset.primaryIdentity?.shutterCount { sqlite3_bind_int64(statement, 2, shutter) } else { sqlite3_bind_null(statement, 2) }
                bind(asset.primaryIdentity?.fileType ?? asset.fallbackKey?.fileType ?? "UNKNOWN", to: 3, in: statement)
                bindOptional(asset.fallbackKey?.captureTimestamp, to: 4, in: statement); bind(asset.fallbackKey?.captureSubseconds ?? "", to: 5, in: statement)
                sqlite3_bind_int64(statement, 6, asset.fallbackKey?.byteCount ?? 0); bindOptional(asset.sha256, to: 7, in: statement)
                sqlite3_bind_double(statement, 8, Date().timeIntervalSince1970); bind(asset.primaryIdentity == nil ? "checksumConfirmed" : "primary", to: 9, in: statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }; sqlite3_finalize(statement)
            }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }

    func finalizeSession(id: String) throws -> CopySessionRecord {
        guard let database else { throw ImportHistoryError.open("Database is closed") }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let incomplete = try prepare("""
                SELECT COUNT(*) FROM import_attempts a
                WHERE a.session_id=? AND (
                    a.status!='complete' OR (
                        (LOWER(SUBSTR(a.relative_path, -4))='.nef'
                         OR LOWER(SUBSTR(a.destination_path, -4))='.nef')
                        AND NOT EXISTS(
                            SELECT 1 FROM metadata_outcomes m
                            WHERE m.attempt_id=a.id AND m.status='complete'
                        )
                    )
                );
                """)
            bind(id, to: 1, in: incomplete); guard sqlite3_step(incomplete) == SQLITE_ROW else { throw currentError() }
            let count = sqlite3_column_int(incomplete, 0); sqlite3_finalize(incomplete)
            guard count == 0 else { throw ImportHistoryError.statement("Session cannot finalize while attempts or NEF metadata remain incomplete") }
            let update = try prepare("UPDATE import_sessions SET status='completed', finalized_at=?, last_error=NULL WHERE id=?;")
            sqlite3_bind_double(update, 1, Date().timeIntervalSince1970)
            bind(id, to: 2, in: update); guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(database) == 1 else { throw currentError() }; sqlite3_finalize(update)
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
        guard let session = try loadSession(id: id) else { throw ImportHistoryError.statement("Finalized session disappeared") }
        return session
    }

    func sessionsAwaitingFinalization() throws -> [CopySessionRecord] {
        let statement = try prepare("SELECT id FROM import_sessions WHERE status='completed' AND finalized_at IS NULL ORDER BY created_at DESC;")
        defer { sqlite3_finalize(statement) }; var sessions: [CopySessionRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let session = try loadSession(id: id) { sessions.append(session) }
        return sessions
    }

    func recordEjectAttempt(_ attempt: EjectAttemptRecord) throws {
        let statement = try prepare("INSERT INTO eject_attempts (id,session_id,source_volume_id,source_volume_name,mount_path,device_evidence,requested_mode,attempted_at,unmount_result,eject_result,error_code,error_message) VALUES (?,?,?,?,?,?,?,?,?,?,?,?);")
        defer { sqlite3_finalize(statement) }
        bind(attempt.id, to: 1, in: statement); bindOptional(attempt.sessionID, to: 2, in: statement)
        bind(attempt.sourceVolumeID, to: 3, in: statement); bind(attempt.sourceVolumeName, to: 4, in: statement)
        bind(attempt.mountURL.path, to: 5, in: statement); bindOptional(attempt.deviceEvidence, to: 6, in: statement)
        bind(attempt.mode.rawValue, to: 7, in: statement); sqlite3_bind_double(statement, 8, attempt.attemptedAt.timeIntervalSince1970)
        bind(attempt.unmountResult.rawValue, to: 9, in: statement); bind(attempt.ejectResult.rawValue, to: 10, in: statement)
        bindOptional(attempt.errorCode, to: 11, in: statement); bindOptional(attempt.errorMessage, to: 12, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    func latestEjectAttempt(sessionID: String) throws -> EjectAttemptRecord? {
        try ejectAttempt(whereClause: "session_id=?", bindValue: sessionID)
    }

    func completedSessionsNeedingEjectResolution() throws -> [(CopySessionRecord, EjectAttemptRecord?)] {
        let statement = try prepare("SELECT id FROM import_sessions WHERE status='completed' AND finalized_at IS NOT NULL AND source_mount_path<>'' ORDER BY created_at DESC;")
        defer { sqlite3_finalize(statement) }; var values: [(CopySessionRecord, EjectAttemptRecord?)] = []
        while sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let session = try loadSession(id: id) {
            let eject = try latestEjectAttempt(sessionID: id)
            if eject == nil || eject?.ejectResult == .failed || eject?.ejectResult == .notAttempted { values.append((session, eject)) }
        }
        return values
    }

    func legacyCompletedSessionsNeedingManualResolution() throws -> [CopySessionRecord] {
        let statement = try prepare("SELECT id FROM import_sessions WHERE status='completed' AND finalized_at IS NOT NULL AND source_mount_path='' ORDER BY created_at DESC;")
        defer { sqlite3_finalize(statement) }; var sessions: [CopySessionRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let session = try loadSession(id: id) { sessions.append(session) }
        return sessions
    }

    func latestResolvedCompletedSession() throws -> (CopySessionRecord, EjectAttemptRecord)? {
        let statement = try prepare("SELECT s.id FROM import_sessions s JOIN eject_attempts e ON e.session_id=s.id WHERE s.status='completed' AND s.finalized_at IS NOT NULL AND e.eject_result IN ('succeeded','alreadyRemoved','finishedWithoutEjecting','suppressedAcceptance') ORDER BY e.attempted_at DESC LIMIT 1;")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let session = try loadSession(id: id), let eject = try latestEjectAttempt(sessionID: id) else { return nil }
        return (session, eject)
    }

    private func ejectAttempt(whereClause: String, bindValue: String) throws -> EjectAttemptRecord? {
        let statement = try prepare("SELECT id,session_id,source_volume_id,source_volume_name,mount_path,device_evidence,requested_mode,attempted_at,unmount_result,eject_result,error_code,error_message FROM eject_attempts WHERE \(whereClause) ORDER BY attempted_at DESC LIMIT 1;")
        defer { sqlite3_finalize(statement) }; bind(bindValue, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let volumeID = text(at: 2, in: statement), let name = text(at: 3, in: statement), let mount = text(at: 4, in: statement), let modeText = text(at: 6, in: statement), let mode = EjectRequestMode(rawValue: modeText), let unmountText = text(at: 8, in: statement), let unmount = EjectStepResult(rawValue: unmountText), let ejectText = text(at: 9, in: statement), let eject = EjectStepResult(rawValue: ejectText) else { return nil }
        return EjectAttemptRecord(id: id, sessionID: text(at: 1, in: statement), sourceVolumeID: volumeID, sourceVolumeName: name, mountURL: URL(fileURLWithPath: mount), deviceEvidence: text(at: 5, in: statement), mode: mode, attemptedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)), unmountResult: unmount, ejectResult: eject, errorCode: text(at: 10, in: statement), errorMessage: text(at: 11, in: statement))
    }

    func historyRecords(search: String, filter: HistoryFilter) throws -> [HistoryRecord] {
        var records: [HistoryRecord] = []
        let attempts = try prepare("SELECT a.id,a.session_id,a.camera_serial,a.shutter_count,a.file_type,a.capture_timestamp,a.capture_subseconds,a.expected_bytes,a.final_sha256,a.copy_again,a.status,a.source_path,a.destination_path,ca.id,ca.identity_method,ca.completion_state,ca.seeded FROM import_attempts a LEFT JOIN capture_assets ca ON ca.history_visible=1 AND ca.camera_serial=a.camera_serial AND ca.shutter_count=a.shutter_count AND ca.file_type=a.file_type WHERE a.history_visible=1 ORDER BY a.rowid DESC;")
        defer { sqlite3_finalize(attempts) }
        while sqlite3_step(attempts) == SQLITE_ROW, let attemptID = text(at: 0, in: attempts), let sessionID = text(at: 1, in: attempts), let type = text(at: 4, in: attempts), let statusText = text(at: 10, in: attempts) {
            let status = ImportAttemptStatus(rawValue: statusText); let metadata = try loadMetadataOutcome(attemptID: attemptID); let eject = try latestEjectAttempt(sessionID: sessionID)
            records.append(HistoryRecord(id: "attempt:\(attemptID)", captureAssetID: sqlite3_column_type(attempts, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(attempts, 13), attemptID: attemptID, sessionID: sessionID, cameraSerial: text(at: 2, in: attempts), shutterCount: sqlite3_column_type(attempts, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(attempts, 3), fileType: type, captureTimestamp: text(at: 5, in: attempts), captureSubseconds: text(at: 6, in: attempts) ?? "", byteCount: sqlite3_column_int64(attempts, 7), checksum: text(at: 8, in: attempts), identityMethod: text(at: 14, in: attempts) ?? "primary", completionState: text(at: 15, in: attempts) ?? (status == .complete ? "complete" : "incomplete"), copyAgain: sqlite3_column_int(attempts, 9) != 0, seeded: sqlite3_column_int(attempts, 16) != 0, attemptStatus: status, sourcePath: text(at: 11, in: attempts), destinationPath: text(at: 12, in: attempts), metadataOutcome: metadata, ejectAttempt: eject))
        }
        let seeded = try prepare("SELECT id,camera_serial,shutter_count,file_type,capture_timestamp,capture_subseconds,byte_count,sha256,identity_method,completion_state FROM capture_assets WHERE history_visible=1 AND seeded=1 AND NOT EXISTS(SELECT 1 FROM import_attempts a WHERE a.history_visible=1 AND a.camera_serial=capture_assets.camera_serial AND a.shutter_count=capture_assets.shutter_count AND a.file_type=capture_assets.file_type) ORDER BY id DESC;")
        defer { sqlite3_finalize(seeded) }
        while sqlite3_step(seeded) == SQLITE_ROW, let type = text(at: 3, in: seeded) {
            let id = sqlite3_column_int64(seeded, 0)
            records.append(HistoryRecord(id: "asset:\(id)", captureAssetID: id, attemptID: nil, sessionID: nil, cameraSerial: text(at: 1, in: seeded), shutterCount: sqlite3_column_type(seeded, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(seeded, 2), fileType: type, captureTimestamp: text(at: 4, in: seeded), captureSubseconds: text(at: 5, in: seeded) ?? "", byteCount: sqlite3_column_int64(seeded, 6), checksum: text(at: 7, in: seeded), identityMethod: text(at: 8, in: seeded) ?? "primary", completionState: text(at: 9, in: seeded) ?? "complete", copyAgain: false, seeded: true, attemptStatus: nil, sourcePath: nil, destinationPath: nil, metadataOutcome: nil, ejectAttempt: nil))
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return records.filter { record in
            let filterMatch: Bool = switch filter { case .all: true; case .complete: !record.isIncomplete; case .incomplete: record.isIncomplete; case .copyAgain: record.copyAgain; case .seeded: record.seeded }
            let haystack = [record.cameraSerial, record.fileType, record.captureTimestamp, record.sourcePath, record.destinationPath].compactMap { $0 }.joined(separator: " ").lowercased()
            return filterMatch && (query.isEmpty || haystack.contains(query))
        }
    }

    func forgetHistory(recordIDs: Set<String>) throws {
        guard let database else { return }
        try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for recordID in recordIDs {
                if recordID.hasPrefix("attempt:") {
                    let id = String(recordID.dropFirst(8)); let state = try prepare("SELECT s.status,s.finalized_at FROM import_attempts a JOIN import_sessions s ON s.id=a.session_id WHERE a.id=?;")
                    bind(id, to: 1, in: state); guard sqlite3_step(state) == SQLITE_ROW, let status = text(at: 0, in: state) else { sqlite3_finalize(state); throw HistoryForgetError.missingRecord }
                    let finalized = sqlite3_column_type(state, 1) != SQLITE_NULL; sqlite3_finalize(state)
                    guard ["discarded", "failed"].contains(status) || (status == "completed" && finalized) else { throw HistoryForgetError.activeWork }
                    let asset = try prepare("UPDATE capture_assets SET completion_state='forgotten',history_visible=0 WHERE (camera_serial,shutter_count,file_type)=(SELECT camera_serial,shutter_count,file_type FROM import_attempts WHERE id=?);"); bind(id, to: 1, in: asset); guard sqlite3_step(asset) == SQLITE_DONE else { throw currentError() }; sqlite3_finalize(asset)
                    let attempt = try prepare("UPDATE import_attempts SET history_visible=0 WHERE id=?;"); bind(id, to: 1, in: attempt); guard sqlite3_step(attempt) == SQLITE_DONE else { throw currentError() }; sqlite3_finalize(attempt)
                } else if recordID.hasPrefix("asset:"), let id = Int64(recordID.dropFirst(6)) {
                    let asset = try prepare("UPDATE capture_assets SET completion_state='forgotten',history_visible=0 WHERE id=?;"); sqlite3_bind_int64(asset, 1, id); guard sqlite3_step(asset) == SQLITE_DONE, sqlite3_changes(database) == 1 else { sqlite3_finalize(asset); throw HistoryForgetError.missingRecord }; sqlite3_finalize(asset)
                } else { throw HistoryForgetError.missingRecord }
            }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }

    func reconciliationIssues() throws -> [ReconciliationIssue] {
        let statement = try prepare("SELECT id,file_path,message FROM reconciliation_issues WHERE resolved=0 ORDER BY discovered_at DESC;")
        defer { sqlite3_finalize(statement) }; var issues: [ReconciliationIssue] = []
        while sqlite3_step(statement) == SQLITE_ROW, let id = text(at: 0, in: statement), let path = text(at: 1, in: statement), let message = text(at: 2, in: statement) { issues.append(ReconciliationIssue(id: id, fileURL: URL(fileURLWithPath: path), message: message)) }
        return issues
    }

    func replaceReconciliationIssues(_ issues: [ReconciliationIssue]) throws {
        guard let database else { return }; try Self.execute(database, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try Self.execute(database, sql: "UPDATE reconciliation_issues SET resolved=1;")
            for issue in issues { let statement = try prepare("INSERT INTO reconciliation_issues(id,file_path,message,resolved,discovered_at) VALUES(?,?,?,0,?) ON CONFLICT(file_path) DO UPDATE SET message=excluded.message,resolved=0,discovered_at=excluded.discovered_at;"); bind(issue.id, to: 1, in: statement); bind(issue.fileURL.path, to: 2, in: statement); bind(issue.message, to: 3, in: statement); sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970); guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }; sqlite3_finalize(statement) }
            try Self.execute(database, sql: "COMMIT;")
        } catch { try? Self.execute(database, sql: "ROLLBACK;"); throw error }
    }
}
