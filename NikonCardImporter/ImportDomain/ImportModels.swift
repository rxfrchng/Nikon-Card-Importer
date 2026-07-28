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
    var previouslyImportedCount: Int { items.count(where: { $0.disposition == .previouslyImported }) }
    var needsAttentionCount: Int { items.count(where: { $0.disposition == .needsAttention }) }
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

