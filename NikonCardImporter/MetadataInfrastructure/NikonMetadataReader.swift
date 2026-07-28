import Foundation

protocol NikonMetadataReading: Sendable {
    func readMetadata(for files: [URL]) async throws -> [URL: NikonMetadata]
}

enum NikonMetadataReaderError: LocalizedError {
    case exifToolNotFound
    case processFailed(status: Int32, message: String)
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .exifToolNotFound:
            "ExifTool was not found in /usr/local/bin or /opt/homebrew/bin."
        case let .processFailed(status, message):
            "ExifTool failed with status \(status): \(message)"
        case .invalidJSON:
            "ExifTool returned metadata in an unexpected format."
        }
    }
}

struct ExifToolJSONDecoder: Sendable {
    private static let flashKeys = [
        "FlashSetting", "FlashType", "FlashSource", "ExternalFlashFirmware",
        "ExternalFlashFlags", "FlashCommanderMode", "FlashControlMode",
        "FlashCompensation", "FlashExposureComp", "FlashExposureCompArea",
        "FlashPowerCode0301", "FlashGroupAControlMode",
        "FlashGroupACompensation0301", "FlashGroupAOutput",
        "FlashGroupBControlMode", "FlashGroupBCompensation0301",
        "FlashGroupBOutput", "FlashGroupCControlMode",
        "FlashGroupCCompensation0301", "FlashGroupCOutput"
    ]

    func decode(_ data: Data) throws -> [URL: NikonMetadata] {
        guard let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw NikonMetadataReaderError.invalidJSON
        }

        var result: [URL: NikonMetadata] = [:]
        for record in records {
            guard let path = string(record["SourceFile"]) else { continue }
            var flash: [String: String] = [:]
            for key in Self.flashKeys {
                if let value = string(record[key]) {
                    flash[key] = value
                }
            }

            let url = URL(fileURLWithPath: path).standardizedFileURL
            result[url] = NikonMetadata(
                fileType: string(record["FileType"]) ?? url.pathExtension.uppercased(),
                cameraModel: string(record["Model"]),
                cameraSerialNumber: string(record["SerialNumber"]),
                shutterCount: int64(record["ShutterCount"]),
                captureTimestamp: string(record["DateTimeOriginal"]),
                captureSubseconds: string(record["SubSecTimeOriginal"]),
                colorSpace: string(record["ColorSpace"]),
                pictureControlName: string(record["PictureControlName"]),
                flash: NikonFlashMetadata(values: flash)
            )
        }
        return result
    }

    private func string(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string == "-" ? nil : string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            return number.int64Value
        case let string as String:
            return Int64(string)
        default:
            return nil
        }
    }
}

actor ExifToolNikonMetadataReader: NikonMetadataReading {
    private let executableURL: URL?
    private let configurationURL: URL?
    private let batchSize: Int
    private let decoder = ExifToolJSONDecoder()

    init(
        executableURL: URL? = ExifToolNikonMetadataReader.defaultExecutableURL(),
        configurationURL: URL? = Bundle.main.url(forResource: "NikonFlash", withExtension: "config"),
        batchSize: Int = 100
    ) {
        self.executableURL = executableURL
        self.configurationURL = configurationURL
        self.batchSize = max(1, batchSize)
    }

    func readMetadata(for files: [URL]) async throws -> [URL: NikonMetadata] {
        guard !files.isEmpty else { return [:] }
        guard let executableURL else { throw NikonMetadataReaderError.exifToolNotFound }

        var result: [URL: NikonMetadata] = [:]
        for start in stride(from: 0, to: files.count, by: batchSize) {
            let end = min(start + batchSize, files.count)
            let batch = Array(files[start..<end])
            let data = try runExifTool(executableURL: executableURL, files: batch)
            result.merge(try decoder.decode(data), uniquingKeysWith: { _, latest in latest })
        }
        return result
    }

    private func runExifTool(executableURL: URL, files: [URL]) throws -> Data {
        let process = Process()
        process.executableURL = executableURL

        var arguments: [String] = []
        if let configurationURL {
            arguments += ["-config", configurationURL.path]
        }
        arguments += [
            "-json", "-n", "-charset", "filename=UTF8",
            "-FileType", "-Model", "-SerialNumber", "-ShutterCount",
            "-DateTimeOriginal", "-SubSecTimeOriginal", "-ColorSpace",
            "-PictureControlName", "-FlashSetting", "-FlashType",
            "-FlashSource", "-ExternalFlashFirmware", "-ExternalFlashFlags",
            "-FlashCommanderMode", "-FlashControlMode", "-FlashCompensation",
            "-FlashExposureComp", "-FlashExposureCompArea", "-FlashPowerCode0301",
            "-FlashGroupAControlMode", "-FlashGroupACompensation0301", "-FlashGroupAOutput",
            "-FlashGroupBControlMode", "-FlashGroupBCompensation0301", "-FlashGroupBOutput",
            "-FlashGroupCControlMode", "-FlashGroupCCompensation0301", "-FlashGroupCOutput"
        ]
        arguments += files.map(\.path)
        process.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let error = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw NikonMetadataReaderError.processFailed(
                status: process.terminationStatus,
                message: String(decoding: error, as: UTF8.self)
            )
        }
        return output
    }

    nonisolated static func defaultExecutableURL(fileManager: FileManager = .default) -> URL? {
        ["/usr/local/bin/exiftool", "/opt/homebrew/bin/exiftool", "/usr/bin/exiftool"]
            .first(where: fileManager.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }
}

