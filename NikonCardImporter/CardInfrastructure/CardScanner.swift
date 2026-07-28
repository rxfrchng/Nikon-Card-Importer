import Foundation

enum CardScannerError: LocalizedError {
    case missingDCIM(volumeName: String)
    case unreadableDCIM(URL)

    var errorDescription: String? {
        switch self {
        case let .missingDCIM(volumeName):
            "The mounted volume “\(volumeName)” does not contain a DCIM folder."
        case let .unreadableDCIM(url):
            "The DCIM folder is not readable: \(url.path)"
        }
    }
}

struct CardFileEnumerationPolicy: Sendable {
    let supportedExtensions: Set<String>

    static let nikonMedia = CardFileEnumerationPolicy(supportedExtensions: [
        "NEF", "NRW", "JPG", "JPEG", "HIF", "HEIF", "MOV", "MP4", "WAV"
    ])

    func accepts(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard !name.hasPrefix("._") else { return false }
        guard name.caseInsensitiveCompare("NC_FLLST.DAT") != .orderedSame else { return false }
        return supportedExtensions.contains(url.pathExtension.uppercased())
    }
}

actor CardScanner {
    private let metadataReader: any NikonMetadataReading
    private let policy: CardFileEnumerationPolicy
    private let fileManager: FileManager

    init(
        metadataReader: any NikonMetadataReading,
        policy: CardFileEnumerationPolicy = .nikonMedia,
        fileManager: FileManager = .default
    ) {
        self.metadataReader = metadataReader
        self.policy = policy
        self.fileManager = fileManager
    }

    func scan(_ volume: MountedVolume) async throws -> CardScan {
        let dcimURL = volume.mountURL
            .appendingPathComponent("DCIM", isDirectory: true)
            .resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: dcimURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CardScannerError.missingDCIM(volumeName: volume.name)
        }
        guard fileManager.isReadableFile(atPath: dcimURL.path) else {
            throw CardScannerError.unreadableDCIM(dcimURL)
        }

        let enumerated = try enumerateFiles(in: dcimURL)
        let metadata = try await metadataReader.readMetadata(for: enumerated.map(\.url))
        let files = enumerated.map { item in
            ScannedFile(
                sourceURL: item.url,
                dcimRelativePath: item.relativePath,
                byteCount: item.byteCount,
                metadata: metadata[item.url.standardizedFileURL]
            )
        }
        return CardScan(volume: volume, dcimURL: dcimURL, files: files)
    }

    private func enumerateFiles(in dcimURL: URL) throws -> [(url: URL, relativePath: String, byteCount: Int64)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: dcimURL,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            throw CardScannerError.unreadableDCIM(dcimURL)
        }

        var files: [(URL, String, Int64)] = []
        for case let url as URL in enumerator {
            guard policy.accepts(url) else { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            let resolvedURL = url.resolvingSymlinksInPath()
            let relativePath = resolvedURL.pathComponents
                .dropFirst(dcimURL.pathComponents.count)
                .joined(separator: "/")
            files.append((resolvedURL, relativePath, Int64(values.fileSize ?? 0)))
        }
        return files.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }
}
