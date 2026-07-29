import Foundation

struct MountedVolume: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let mountURL: URL
}

struct NikonFlashMetadata: Hashable, Sendable {
    var values: [String: String] = [:]
    var normalized: NormalizedNikonFlash?

    var returnStatus: FlashReturnStatus? {
        guard normalized != nil, let rawFlash = Int(values["Flash"] ?? "") else { return nil }
        return switch (rawFlash >> 1) & 0x03 {
        case 0x03: .detected
        case 0x02: .notDetected
        default: nil
        }
    }
}

enum FlashReturnStatus: Hashable, Sendable {
    case detected
    case notDetected

    var keyword: String {
        switch self {
        case .detected: "flash_ok"
        case .notDetected: "flash_misfire"
        }
    }
}

enum FlashControlKind: Hashable, Sendable { case ttl, manual }
enum FlashCurtainMode: Hashable, Sendable { case front, rear, redEye }
enum FlashIlluminationArea: Hashable, Sendable { case entireFrame, backgroundOnly }

struct NormalizedFlashUnit: Hashable, Sendable {
    let kind: FlashControlKind
    let cameraCompensation: Double
    let unitCompensation: Double
    let manualPower: String?
}

struct NormalizedFlashGroup: Hashable, Sendable {
    let label: String
    let unit: NormalizedFlashUnit
}

struct NormalizedNikonFlash: Hashable, Sendable {
    let master: NormalizedFlashUnit
    let groups: [NormalizedFlashGroup]
    let wireless: Bool
    let curtainMode: FlashCurtainMode
    let illuminationArea: FlashIlluminationArea
    let bounce: Bool
    let wideAdapter: Bool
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

    /// The workflow/ownership type is determined by the source filename, never by
    /// ExifTool's descriptive FileType value. Nikon High Efficiency files retain a
    /// .NEF filename even though ExifTool describes their contents as NRW.
    static func workflowFileType(forSourceURL url: URL) -> String {
        url.pathExtension.uppercased()
    }

    static func requiresNEFMetadata(forSourceURL url: URL) -> Bool {
        workflowFileType(forSourceURL: url) == "NEF"
    }

    var workflowFileType: String { Self.workflowFileType(forSourceURL: sourceURL) }

    /// Compatibility spelling for persistence and identity call sites. This is the
    /// canonical workflow type, not `metadata.fileType`.
    var fileType: String { workflowFileType }

    var requiresNEFMetadata: Bool { Self.requiresNEFMetadata(forSourceURL: sourceURL) }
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
        let futureSidecars = Int64(files.count(where: \.requiresNEFMetadata)) * 262_144
        let safetyReserve = max(Int64(67_108_864), (originals + workingOverhead + futureSidecars) / 20)
        return originals + workingOverhead + futureSidecars + safetyReserve
    }
}

enum ImportSessionStatus: String, Hashable, Sendable {
    case copying, paused, recoverable, awaitingMetadata, processingMetadata, metadataRecoverable, completed, failed, discarded
}

enum ImportAttemptStatus: String, Hashable, Sendable {
    case planned, copying, copyVerified, metadataPending, metadataProcessing, metadataRecoverable, complete, recoverable, failed
}

enum SidecarBaseline: String, Hashable, Sendable { case existingSidecar, embeddedXMP, minimalPacket }
enum MetadataStatus: String, Hashable, Sendable { case processing, complete, recoverable }
enum MetadataFailureStage: String, Hashable, Sendable, LocalizedError {
    case ownership, extraction, merge, write, parse, readBack, validation, persistence
    var errorDescription: String? { "Metadata processing failed during \(rawValue)." }
}

struct MetadataOutcome: Identifiable, Hashable, Sendable {
    let id: String
    let attemptID: String
    let status: MetadataStatus
    let sidecarURL: URL?
    let sidecarForExtension: String?
    let baseline: SidecarBaseline?
    let embeddedXMPFound: Bool
    let cameraDefaultsPreserved: Bool
    let existingEditsPreserved: Bool
    let hlgDetected: Bool
    let hlgEvidence: String?
    let flashMetadataWritten: Bool
    let validationSummary: String?
    let exifToolVersion: String?
    let configVersion: String?
    let failureStage: MetadataFailureStage?
    let lastError: String?

    init(id: String, attemptID: String, status: MetadataStatus, sidecarURL: URL?, sidecarForExtension: String?,
         baseline: SidecarBaseline?, embeddedXMPFound: Bool, cameraDefaultsPreserved: Bool,
         existingEditsPreserved: Bool, hlgDetected: Bool, hlgEvidence: String?, flashMetadataWritten: Bool,
         validationSummary: String?, exifToolVersion: String? = nil, configVersion: String? = nil,
         failureStage: MetadataFailureStage?, lastError: String?) {
        self.id = id; self.attemptID = attemptID; self.status = status; self.sidecarURL = sidecarURL
        self.sidecarForExtension = sidecarForExtension; self.baseline = baseline
        self.embeddedXMPFound = embeddedXMPFound; self.cameraDefaultsPreserved = cameraDefaultsPreserved
        self.existingEditsPreserved = existingEditsPreserved; self.hlgDetected = hlgDetected
        self.hlgEvidence = hlgEvidence; self.flashMetadataWritten = flashMetadataWritten
        self.validationSummary = validationSummary; self.exifToolVersion = exifToolVersion
        self.configVersion = configVersion; self.failureStage = failureStage; self.lastError = lastError
    }
}

struct MetadataProgress: Hashable, Sendable {
    let currentFile: String
    let completedFiles: Int
    let totalFiles: Int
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
    let sourceVolumeName: String
    let sourceMountURL: URL
    let sourceMountPathWasRecorded: Bool
    let destinationURL: URL
    let status: ImportSessionStatus
    let finalizedAt: Date?
    let skippedFiles: Int
    let attempts: [CopyAttemptRecord]

    var requiredNEFMetadataAttempts: [CopyAttemptRecord] {
        attempts.filter { $0.item.file.requiresNEFMetadata }
    }

    var requiredNEFMetadataIsComplete: Bool {
        let required = requiredNEFMetadataAttempts
        if required.isEmpty { return true }
        return required.allSatisfy { $0.status == .complete }
    }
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

protocol MetadataStatePersisting: Sendable {
    func beginMetadata(attemptID: String) async throws
    func completeMetadata(_ outcome: MetadataOutcome, checksum: String) async throws
    func failMetadata(_ outcome: MetadataOutcome) async throws
    func loadMetadataOutcome(attemptID: String) async throws -> MetadataOutcome?
    func loadMetadataRecoverableSessions() async throws -> [CopySessionRecord]
}
