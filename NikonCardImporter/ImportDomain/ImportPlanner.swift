import CryptoKit
import Foundation

struct SHA256ChecksumCalculator: FileChecksumCalculating {
    func sha256(of fileURL: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            var digest = SHA256()
            while true {
                let data = try handle.read(upToCount: 1_048_576) ?? Data()
                if data.isEmpty { break }
                digest.update(data: data)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

struct ImportPlanner: Sendable {
    private let history: any ImportHistoryQuerying
    private let checksumCalculator: any FileChecksumCalculating
    private let destinationRoot: URL
    private let now: @Sendable () -> Date

    init(
        history: any ImportHistoryQuerying,
        checksumCalculator: any FileChecksumCalculating = SHA256ChecksumCalculator(),
        destinationRoot: URL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.history = history
        self.checksumCalculator = checksumCalculator
        self.destinationRoot = destinationRoot
        self.now = now
    }

    func makePlan(from scan: CardScan) async throws -> ImportPlan {
        var items: [PlannedImportItem] = []

        for file in scan.files {
            items.append(try await classify(file))
        }

        let newFiles = items.filter { $0.disposition == .new }.map(\.file)
        let requiredBytes = estimatedRequiredBytes(for: newFiles)
        let destination = newFiles.isEmpty ? nil : destinationRoot.appendingPathComponent(Self.folderName(for: now()), isDirectory: true)

        return ImportPlan(
            scan: scan,
            items: items,
            requiredBytes: requiredBytes,
            destinationPreview: destination
        )
    }

    private func classify(_ file: ScannedFile) async throws -> PlannedImportItem {
        guard let metadata = file.metadata else {
            return PlannedImportItem(file: file, disposition: .needsAttention, attentionReason: "Metadata could not be read")
        }

        if let serial = metadata.cameraSerialNumber?.nilIfBlank,
           let shutterCount = metadata.shutterCount {
            let identity = PrimaryCaptureIdentity(
                cameraSerialNumber: serial,
                shutterCount: shutterCount,
                fileType: metadata.fileType.uppercased()
            )
            let exists = try await history.containsCompleted(identity)
            return PlannedImportItem(
                file: file,
                disposition: exists ? .previouslyImported : .new,
                attentionReason: nil
            )
        }

        guard let timestamp = metadata.captureTimestamp?.nilIfBlank else {
            return PlannedImportItem(
                file: file,
                disposition: .needsAttention,
                attentionReason: "Camera serial/shutter identity and capture timestamp are unavailable"
            )
        }

        let key = FallbackCaptureKey(
            captureTimestamp: timestamp,
            captureSubseconds: metadata.captureSubseconds?.nilIfBlank ?? "",
            fileType: metadata.fileType.uppercased(),
            byteCount: file.byteCount
        )
        let candidates = try await history.completedCandidates(for: key)
        guard !candidates.isEmpty else {
            return PlannedImportItem(file: file, disposition: .new, attentionReason: nil)
        }

        let sourceChecksum = try await checksumCalculator.sha256(of: file.sourceURL)
        if candidates.contains(where: { $0.sha256 == sourceChecksum }) {
            return PlannedImportItem(file: file, disposition: .previouslyImported, attentionReason: nil)
        }

        if candidates.allSatisfy({ $0.sha256 != nil }) {
            return PlannedImportItem(file: file, disposition: .new, attentionReason: nil)
        }

        return PlannedImportItem(
            file: file,
            disposition: .needsAttention,
            attentionReason: "A possible prior import lacks a checksum"
        )
    }

    private func estimatedRequiredBytes(for files: [ScannedFile]) -> Int64 {
        guard !files.isEmpty else { return 0 }
        let originals = files.reduce(Int64(0)) { $0 + $1.byteCount }
        let estimatedSidecars = Int64(files.count(where: { $0.fileType.caseInsensitiveCompare("NEF") == .orderedSame })) * 262_144
        let safetyReserve = max(Int64(67_108_864), (originals + estimatedSidecars) / 20)
        return originals + estimatedSidecars + safetyReserve
    }

    private static func folderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: date)
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

