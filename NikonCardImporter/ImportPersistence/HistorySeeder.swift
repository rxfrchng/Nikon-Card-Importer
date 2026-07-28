import Foundation

actor HistorySeeder {
    private let history: any ImportHistorySeeding
    private let metadataReader: any NikonMetadataReading
    private let checksumCalculator: any FileChecksumCalculating
    private let policy: CardFileEnumerationPolicy

    init(
        history: any ImportHistorySeeding,
        metadataReader: any NikonMetadataReading,
        checksumCalculator: any FileChecksumCalculating = SHA256ChecksumCalculator(),
        policy: CardFileEnumerationPolicy = .nikonMedia
    ) {
        self.history = history
        self.metadataReader = metadataReader
        self.checksumCalculator = checksumCalculator
        self.policy = policy
    }

    func seedIfNeeded(from tempRoot: URL) async throws {
        guard try await history.isEmpty() else { return }
        let files = try enumerateCompletedOriginals(in: tempRoot)
        guard !files.isEmpty else { return }

        let metadata = try await metadataReader.readMetadata(for: files)
        var assets: [HistoricalAsset] = []
        for file in files {
            guard let item = metadata[file.standardizedFileURL] else { continue }
            let byteCount = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let primary: PrimaryCaptureIdentity?
            if let serial = item.cameraSerialNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
               !serial.isEmpty,
               let shutter = item.shutterCount {
                primary = PrimaryCaptureIdentity(cameraSerialNumber: serial, shutterCount: shutter, fileType: item.fileType.uppercased())
            } else {
                primary = nil
            }

            let fallback = item.captureTimestamp.map {
                FallbackCaptureKey(
                    captureTimestamp: $0,
                    captureSubseconds: item.captureSubseconds ?? "",
                    fileType: item.fileType.uppercased(),
                    byteCount: byteCount
                )
            }
            guard primary != nil || fallback != nil else { continue }
            let checksum = primary == nil ? try await checksumCalculator.sha256(of: file) : nil
            assets.append(HistoricalAsset(primaryIdentity: primary, fallbackKey: fallback, sha256: checksum))
        }
        try await history.recordCompleted(assets)
    }

    private func enumerateCompletedOriginals(in root: URL) throws -> [URL] {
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
            if url.pathExtension.caseInsensitiveCompare("NEF") == .orderedSame,
               !hasExistingSidecar(for: url) {
                continue
            }
            files.append(url.standardizedFileURL)
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func hasExistingSidecar(for nef: URL) -> Bool {
        let base = nef.deletingPathExtension()
        let plain = base.appendingPathExtension("xmp")
        let qualified = URL(fileURLWithPath: base.path + ".nef_xmp")
        return FileManager.default.fileExists(atPath: plain.path) || FileManager.default.fileExists(atPath: qualified.path)
    }
}

