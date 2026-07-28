import Foundation

enum EjectRequestMode: String, Hashable, Sendable { case automatic, explicit }
enum EjectStepResult: String, Hashable, Sendable {
    case notAttempted
    case succeeded
    case failed
    case alreadyRemoved
    case finishedWithoutEjecting
    case suppressedAcceptance
}

struct EjectAttemptRecord: Identifiable, Hashable, Sendable {
    let id: String
    let sessionID: String?
    let sourceVolumeID: String
    let sourceVolumeName: String
    let mountURL: URL
    let deviceEvidence: String?
    let mode: EjectRequestMode
    let attemptedAt: Date
    let unmountResult: EjectStepResult
    let ejectResult: EjectStepResult
    let errorCode: String?
    let errorMessage: String?

    var succeeded: Bool { ejectResult == .succeeded || ejectResult == .alreadyRemoved }
}

struct EjectExecution: Hashable, Sendable {
    let unmountResult: EjectStepResult
    let ejectResult: EjectStepResult
    let deviceEvidence: String?
}

enum SafeEjectError: LocalizedError, Equatable, Sendable {
    case volumeMismatch(String)
    case unmountFailed(String)
    case ejectFailed(String)
    case timedOut
    case cancelled

    var code: String {
        switch self {
        case .volumeMismatch: "volumeMismatch"
        case .unmountFailed: "unmountFailed"
        case .ejectFailed: "ejectFailed"
        case .timedOut: "timeout"
        case .cancelled: "cancelled"
        }
    }

    var errorDescription: String? {
        switch self {
        case let .volumeMismatch(message): message
        case let .unmountFailed(message): "The card could not be unmounted: \(message)"
        case let .ejectFailed(message): "The card was unmounted but could not be ejected: \(message)"
        case .timedOut: "Disk Arbitration did not respond before the safe-eject timeout."
        case .cancelled: "Safe ejection was cancelled."
        }
    }
}

protocol SafeEjecting: Sendable {
    func eject(_ expected: MountedVolume) async throws -> EjectExecution
}

protocol CardIOLeaseChecking: Sendable {
    func activeLeaseCount() async -> Int
}

actor NoCardIOLeases: CardIOLeaseChecking {
    func activeLeaseCount() -> Int { 0 }
}

struct AutomaticEjectionPolicy: Sendable {
    func allows(session: CopySessionRecord, activeLeases: Int) -> Bool {
        activeLeases == 0 &&
            session.status == .completed &&
            session.finalizedAt != nil &&
            session.sourceMountPathWasRecorded &&
            session.attempts.allSatisfy { $0.status == .complete }
    }
}

protocol SessionFinalizing: Sendable {
    func finalizeSession(id: String) async throws -> CopySessionRecord
    func sessionsAwaitingFinalization() async throws -> [CopySessionRecord]
}

protocol EjectStatePersisting: Sendable {
    func recordEjectAttempt(_ attempt: EjectAttemptRecord) async throws
    func latestEjectAttempt(sessionID: String) async throws -> EjectAttemptRecord?
    func completedSessionsNeedingEjectResolution() async throws -> [(CopySessionRecord, EjectAttemptRecord?)]
    func legacyCompletedSessionsNeedingManualResolution() async throws -> [CopySessionRecord]
    func latestResolvedCompletedSession() async throws -> (CopySessionRecord, EjectAttemptRecord)?
}

struct ImportCompletionSummary: Hashable, Sendable {
    let session: CopySessionRecord?
    let sourceVolume: MountedVolume
    let destinationURL: URL?
    let copiedCount: Int
    let skippedCount: Int
    let failedCount: Int
    let metadataComplete: Bool
    let ejectAttempt: EjectAttemptRecord
}

enum HistoryFilter: String, CaseIterable, Hashable, Sendable {
    case all, complete, incomplete, copyAgain, seeded
}

struct HistoryRecord: Identifiable, Hashable, Sendable {
    let id: String
    let captureAssetID: Int64?
    let attemptID: String?
    let sessionID: String?
    let cameraSerial: String?
    let shutterCount: Int64?
    let fileType: String
    let captureTimestamp: String?
    let captureSubseconds: String
    let byteCount: Int64
    let checksum: String?
    let identityMethod: String
    let completionState: String
    let copyAgain: Bool
    let seeded: Bool
    let attemptStatus: ImportAttemptStatus?
    let sourcePath: String?
    let destinationPath: String?
    let metadataOutcome: MetadataOutcome?
    let ejectAttempt: EjectAttemptRecord?

    var isIncomplete: Bool { completionState != "complete" || (attemptStatus != nil && attemptStatus != .complete) }
}

enum HistoryForgetError: LocalizedError, Equatable, Sendable {
    case activeWork
    case missingRecord
    var errorDescription: String? {
        switch self {
        case .activeWork: "History tied to active or recoverable work cannot be forgotten. Finish or discard that work first."
        case .missingRecord: "The selected history record no longer exists."
        }
    }
}

struct ReconciliationIssue: Identifiable, Hashable, Sendable {
    let id: String
    let fileURL: URL
    let message: String
}

struct ReconciliationReport: Hashable, Sendable {
    let foldersScanned: Int
    let assetsAccepted: Int
    let issues: [ReconciliationIssue]
}

protocol HistoryManaging: Sendable {
    func historyRecords(search: String, filter: HistoryFilter) async throws -> [HistoryRecord]
    func forgetHistory(recordIDs: Set<String>) async throws
    func reconciliationIssues() async throws -> [ReconciliationIssue]
}

protocol HistoryReconciliationPersisting: ImportHistorySeeding {
    func recordReconciled(_ assets: [HistoricalAsset]) async throws
    func replaceReconciliationIssues(_ issues: [ReconciliationIssue]) async throws
}
