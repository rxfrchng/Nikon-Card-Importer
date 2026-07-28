import Foundation

actor HistorySeeder {
    private let history: any HistoryReconciliationPersisting
    private let metadataReader: any NikonMetadataReading
    private let checksumCalculator: any FileChecksumCalculating
    private let policy: CardFileEnumerationPolicy
    private let xmpWriter: LightroomXMPWriter?

    init(
        history: any HistoryReconciliationPersisting,
        metadataReader: any NikonMetadataReading,
        checksumCalculator: any FileChecksumCalculating = SHA256ChecksumCalculator(),
        policy: CardFileEnumerationPolicy = .nikonMedia,
        xmpWriter: LightroomXMPWriter? = nil
    ) {
        self.history = history
        self.metadataReader = metadataReader
        self.checksumCalculator = checksumCalculator
        self.policy = policy
        self.xmpWriter = xmpWriter
    }

    func seedIfNeeded(from tempRoot: URL) async throws {
        guard try await history.isEmpty() else { return }
        _ = try await reconcile(from: tempRoot)
    }

    func reconcile(from tempRoot: URL) async throws -> ReconciliationReport {
        let files = try enumerateOriginals(in: tempRoot)
        guard !files.isEmpty else { try await history.replaceReconciliationIssues([]); return ReconciliationReport(foldersScanned: 0, assetsAccepted: 0, issues: []) }

        let metadata = try await metadataReader.readMetadata(for: files)
        var assets: [HistoricalAsset] = []
        var issues: [ReconciliationIssue] = []
        for file in files {
            guard let item = metadata[file.standardizedFileURL] else { issues.append(issue(file, "Metadata could not be read.")); continue }
            let workflowFileType = ScannedFile.workflowFileType(forSourceURL: file)
            if ScannedFile.requiresNEFMetadata(forSourceURL: file) {
                do {
                    guard let xmpWriter else {
                        throw MetadataPipelineError(stage: .persistence, message: "The safe NEF sidecar writer is unavailable.")
                    }
                    _ = try await xmpWriter.process(nefURL: file, metadata: item)
                    _ = try ReconciledNEFValidator().validate(nefURL: file, metadata: item)
                }
                catch { issues.append(issue(file, error.localizedDescription)); continue }
            }
            let byteCount = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let primary: PrimaryCaptureIdentity?
            if let serial = item.cameraSerialNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
               !serial.isEmpty,
               let shutter = item.shutterCount {
                primary = PrimaryCaptureIdentity(cameraSerialNumber: serial, shutterCount: shutter, fileType: workflowFileType)
            } else {
                primary = nil
            }

            let fallback = item.captureTimestamp.map {
                FallbackCaptureKey(
                    captureTimestamp: $0,
                    captureSubseconds: item.captureSubseconds ?? "",
                    fileType: workflowFileType,
                    byteCount: byteCount
                )
            }
            guard primary != nil || fallback != nil else { issues.append(issue(file, "No safe capture identity could be established.")); continue }
            let checksum = primary == nil ? try await checksumCalculator.sha256(of: file) : nil
            assets.append(HistoricalAsset(primaryIdentity: primary, fallbackKey: fallback, sha256: checksum))
        }
        try await history.recordReconciled(assets)
        try await history.replaceReconciliationIssues(issues)
        let folders = Set(files.map { $0.deletingLastPathComponent().path }).count
        return ReconciliationReport(foldersScanned: folders, assetsAccepted: assets.count, issues: issues)
    }

    private func enumerateOriginals(in root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [URL] = []
        for case let url as URL in enumerator {
            guard policy.accepts(url) else { continue }
            let isRegular = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            guard isRegular else { continue }
            files.append(url.standardizedFileURL)
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func issue(_ file: URL, _ message: String) -> ReconciliationIssue {
        ReconciliationIssue(id: UUID().uuidString, fileURL: file, message: message)
    }
}
