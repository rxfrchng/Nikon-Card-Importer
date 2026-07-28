import Foundation

struct MountedVolume: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let mountURL: URL
}

struct NikonFlashMetadata: Hashable, Sendable {
    var values: [String: String] = [:]
}

struct NikonMetadata: Hashable, Sendable {
    let fileType: String
    let cameraModel: String?
    let cameraSerialNumber: String?
    let shutterCount: Int64?
    let captureTimestamp: String?
    let captureSubseconds: String?
    let colorSpace: String?
    let pictureControlName: String?
    let flash: NikonFlashMetadata
}

struct ScannedFile: Identifiable, Hashable, Sendable {
    var id: String { dcimRelativePath }

    let sourceURL: URL
    let dcimRelativePath: String
    let byteCount: Int64
    let metadata: NikonMetadata?

    var fileType: String {
        metadata?.fileType ?? sourceURL.pathExtension.uppercased()
    }
}

struct CardScan: Hashable, Sendable {
    let volume: MountedVolume
    let dcimURL: URL
    let files: [ScannedFile]

    var cameraModel: String? {
        files.lazy.compactMap(\.metadata?.cameraModel).first
    }

    var cameraSerialNumber: String? {
        files.lazy.compactMap(\.metadata?.cameraSerialNumber).first
    }

    var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.byteCount }
    }
}

struct PrimaryCaptureIdentity: Hashable, Sendable {
    let cameraSerialNumber: String
    let shutterCount: Int64
    let fileType: String
}

struct FallbackCaptureKey: Hashable, Sendable {
    let captureTimestamp: String
    let captureSubseconds: String
    let fileType: String
    let byteCount: Int64
}

struct HistoricalAsset: Hashable, Sendable {
    let primaryIdentity: PrimaryCaptureIdentity?
    let fallbackKey: FallbackCaptureKey?
    let sha256: String?
}

enum ImportDisposition: String, Hashable, Sendable {
    case new
    case previouslyImported
    case copyAgain
    case needsAttention
}

struct PlannedImportItem: Identifiable, Hashable, Sendable {
    var id: String { file.id }

    let file: ScannedFile
    let disposition: ImportDisposition
    let attentionReason: String?
}

struct ImportPlan: Hashable, Sendable {
    let scan: CardScan
    let items: [PlannedImportItem]
    let requiredBytes: Int64
    let destinationPreview: URL?

    var totalCount: Int { items.count }
    var newCount: Int { items.count(where: { $0.disposition == .new }) }
    var copyAgainCount: Int { items.count(where: { $0.disposition == .copyAgain }) }
    var previouslyImportedCount: Int { items.count(where: { $0.disposition == .previouslyImported }) }
    var needsAttentionCount: Int { items.count(where: { $0.disposition == .needsAttention }) }

    var copyItems: [PlannedImportItem] {
        items.filter { $0.disposition == .new || $0.disposition == .copyAgain }
    }

    func selectingCopyAgain(_ ids: Set<String>, destination: URL?) -> ImportPlan {
        let revised = items.map { item in
            guard item.disposition == .previouslyImported || item.disposition == .copyAgain else { return item }
            return PlannedImportItem(
                file: item.file,
                disposition: ids.contains(item.id) ? .copyAgain : .previouslyImported,
                attentionReason: nil
            )
        }
        let selectedFiles = revised.filter { $0.disposition == .new || $0.disposition == .copyAgain }.map(\.file)
        return ImportPlan(
            scan: scan,
            items: revised,
            requiredBytes: Self.estimatedRequiredBytes(for: selectedFiles),
            destinationPreview: selectedFiles.isEmpty ? nil : (destinationPreview ?? destination)
        )
    }

    static func estimatedRequiredBytes(for files: [ScannedFile]) -> Int64 {
        guard !files.isEmpty else { return 0 }
        let originals = files.reduce(Int64(0)) { $0 + $1.byteCount }
        let workingOverhead = files.map(\.byteCount).max() ?? 0
        let futureSidecars = Int64(files.count(where: { $0.fileType.caseInsensitiveCompare("NEF") == .orderedSame })) * 262_144
        let safetyReserve = max(Int64(67_108_864), (originals + workingOverhead + futureSidecars) / 20)
        return originals + workingOverhead + futureSidecars + safetyReserve
    }
}

enum ImportSessionStatus: String, Hashable, Sendable {
    case copying, paused, recoverable, awaitingMetadata, completed, failed, discarded
}

enum ImportAttemptStatus: String, Hashable, Sendable {
    case planned, copying, copyVerified, metadataPending, complete, recoverable, failed
}

enum CopyInterruptionReason: String, Hashable, Sendable, LocalizedError {
    case paused, cancelled, sourceReadFailure, destinationWriteFailure
    case insufficientSpace, checksumMismatch, destinationCollision, sourceMismatch, processInterrupted

    var errorDescription: String? {
        switch self {
        case .paused: "Copy paused at a durable checkpoint."
        case .cancelled: "Copy cancelled; partial progress was preserved."
        case .sourceReadFailure: "The source could not be read. Reinsert the matching card and resume."
        case .destinationWriteFailure: "The destination could not be written."
        case .insufficientSpace: "The destination does not have enough available space."
        case .checksumMismatch: "The copied data did not match the source checksum."
        case .destinationCollision: "An unrelated destination file already exists."
        case .sourceMismatch: "The available source does not match the saved checkpoint."
        case .processInterrupted: "The previous process stopped during copying. Durable progress can be resumed."
        }
    }
}

struct CopyCheckpoint: Hashable, Sendable {
    let attemptID: String
    let copiedBytes: Int64
    let expectedBytes: Int64
    let sourceFingerprint: String
    let partialURL: URL
}

struct CopyAttemptRecord: Identifiable, Hashable, Sendable {
    let id: String
    let sessionID: String
    let item: PlannedImportItem
    let destinationURL: URL
    let partialURL: URL
    let status: ImportAttemptStatus
    let copiedBytes: Int64
    let finalSHA256: String?
    let lastError: CopyInterruptionReason?
}

struct CopySessionRecord: Identifiable, Hashable, Sendable {
    let id: String
    let sourceVolumeID: String
    let destinationURL: URL
    let status: ImportSessionStatus
    let skippedFiles: Int
    let attempts: [CopyAttemptRecord]
}

struct CopyProgress: Hashable, Sendable {
    let currentFile: String
    let currentFileBytes: Int64
    let currentFileTotalBytes: Int64
    let completedFiles: Int
    let skippedFiles: Int
    let failedFiles: Int
    let copiedBytes: Int64
    let totalBytes: Int64
}

protocol CopyStatePersisting: Sendable {
    func createSession(for plan: ImportPlan, destination: URL) async throws -> CopySessionRecord
    func loadSession(id: String) async throws -> CopySessionRecord?
    func loadRecoverableSessions() async throws -> [CopySessionRecord]
    func loadCheckpoint(attemptID: String) async throws -> CopyCheckpoint?
    func saveCheckpoint(_ checkpoint: CopyCheckpoint) async throws
    func transitionAttempt(id: String, status: ImportAttemptStatus, checksum: String?, error: CopyInterruptionReason?) async throws
    func transitionSession(id: String, status: ImportSessionStatus) async throws
    func discardSession(id: String) async throws
}

protocol ImportHistoryQuerying: Sendable {
    func containsCompleted(_ identity: PrimaryCaptureIdentity) async throws -> Bool
    func completedCandidates(for key: FallbackCaptureKey) async throws -> [HistoricalAsset]
}

protocol ImportHistorySeeding: Sendable {
    func isEmpty() async throws -> Bool
    func recordCompleted(_ assets: [HistoricalAsset]) async throws
}

protocol FileChecksumCalculating: Sendable {
    func sha256(of fileURL: URL) async throws -> String
}
