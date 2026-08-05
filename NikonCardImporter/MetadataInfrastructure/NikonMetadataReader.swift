import CryptoKit
import Foundation

protocol NikonMetadataReading: Sendable {
    func readMetadata(for files: [URL]) async throws -> [URL: NikonMetadata]
}

protocol EmbeddedXMPExtracting: Sendable {
    func extractEmbeddedXMP(from nefURL: URL) async throws -> Data?
}

struct MetadataToolVersions: Hashable, Sendable {
    let exifTool: String?
    let configuration: String?
}

protocol MetadataToolVersionProviding: Sendable {
    func metadataToolVersions() async -> MetadataToolVersions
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
        "FlashCameraCompensation0301", "FlashPowerCode0301", "FlashGroupAControlMode",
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
                flash: NikonFlashMetadata(values: flash, normalized: normalizeFlash(flash))
            )
        }
        return result
    }

    private func normalizeFlash(_ values: [String: String]) -> NormalizedNikonFlash? {
        guard Int(values["FlashSource"] ?? "") == 1, values["ExternalFlashFirmware"] != nil,
              let master = unit(mode: values["FlashControlMode"], powerCode: values["FlashPowerCode0301"], output: nil,
                                camera: cameraCompensation(values), unit: values["FlashCompensation"]) else { return nil }
        let wireless = (Int(values["FlashCommanderMode"] ?? "0") ?? 0) != 0
        let groupSpecs = [("GA", "A"), ("GB", "B"), ("G[C]", "C")]
        let groups = groupSpecs.compactMap { label, key -> NormalizedFlashGroup? in
            guard let value = unit(mode: values["FlashGroup\(key)ControlMode"], powerCode: nil,
                                   output: values["FlashGroup\(key)Output"], camera: cameraCompensation(values),
                                   unit: values["FlashGroup\(key)Compensation0301"]) else { return nil }
            return NormalizedFlashGroup(label: label, unit: value)
        }
        let setting = (values["FlashSetting"] ?? "").uppercased()
        let curtain: FlashCurtainMode = setting.hasPrefix("REAR") ? .rear : (setting.hasPrefix("RED-EYE") ? .redEye : .front)
        let areaValue = values["FlashExposureCompArea"] ?? ""
        let area: FlashIlluminationArea = areaValue.caseInsensitiveCompare("Background Only") == .orderedSame || Int(areaValue) == 1 ? .backgroundOnly : .entireFrame
        let flags = Int(values["ExternalFlashFlags"] ?? "0") ?? 0
        return NormalizedNikonFlash(master: master, groups: wireless ? groups : [], wireless: wireless,
                                    curtainMode: curtain, illuminationArea: area,
                                    bounce: flags & 0x04 != 0, wideAdapter: flags & 0x10 != 0)
    }

    private func cameraCompensation(_ values: [String: String]) -> String? {
        values["FlashCameraCompensation0301"] ?? values["FlashExposureComp"]
    }

    private func unit(mode: String?, powerCode: String?, output: String?, camera: String?, unit: String?) -> NormalizedFlashUnit? {
        guard let mode = Int(mode ?? "") else { return nil }
        if mode == 1 || mode == 2 {
            return NormalizedFlashUnit(kind: .ttl, cameraCompensation: Double(camera ?? "0") ?? 0,
                                       unitCompensation: Double(unit ?? "0") ?? 0, manualPower: nil)
        }
        guard mode == 6 else { return nil }
        let stops: Double?
        if let code = Double(powerCode ?? "") { stops = code / 6 }
        else if let ratio = Double(output ?? ""), ratio > 0 { stops = -log2(ratio) }
        else { stops = nil }
        return NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0,
                                   manualPower: stops.map(manualPower))
    }

    private func manualPower(stops: Double) -> String {
        let whole = Int(ceil(stops - 0.0001))
        let denominator = Int(pow(2.0, Double(whole)))
        let adjustment = Double(whole) - stops
        return adjustment < 0.05 ? "1/\(denominator)" : String(format: "1/%d (+%.1fEV)", denominator, adjustment)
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

actor ExifToolNikonMetadataReader: NikonMetadataReading, EmbeddedXMPExtracting, MetadataToolVersionProviding {
    private let executableURL: URL?
    private let configurationURL: URL?
    private let batchSize: Int
    private let decoder = ExifToolJSONDecoder()
    private var cachedVersions: MetadataToolVersions?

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

    func extractEmbeddedXMP(from nefURL: URL) throws -> Data? {
        guard let executableURL else { throw NikonMetadataReaderError.exifToolNotFound }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-b", "-XMP", nefURL.path]
        let outputPipe = Pipe(); let errorPipe = Pipe()
        process.standardOutput = outputPipe; process.standardError = errorPipe
        try process.run()
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let error = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NikonMetadataReaderError.processFailed(status: process.terminationStatus, message: String(decoding: error, as: UTF8.self))
        }
        return output.isEmpty ? nil : output
    }

    func metadataToolVersions() -> MetadataToolVersions {
        if let cachedVersions { return cachedVersions }
        var exifToolVersion: String?
        if let executableURL {
            let process = Process(); let output = Pipe()
            process.executableURL = executableURL; process.arguments = ["-ver"]; process.standardOutput = output
            if (try? process.run()) != nil {
                let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
                if process.terminationStatus == 0 { exifToolVersion = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        let configVersion = configurationURL.flatMap { url -> String? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let versions = MetadataToolVersions(exifTool: exifToolVersion, configuration: configVersion)
        cachedVersions = versions
        return versions
    }

    private func runExifTool(executableURL: URL, files: [URL]) throws -> Data {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = Self.metadataArguments(configurationURL: configurationURL, files: files)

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

    nonisolated static func metadataArguments(configurationURL: URL?, files: [URL]) -> [String] {
        var arguments = configurationURL.map { ["-config", $0.path] } ?? []
        arguments += [
            "-json", "-charset", "filename=UTF8",
            "-FileType", "-Model", "-SerialNumber", "-ShutterCount#",
            "-DateTimeOriginal", "-SubSecTimeOriginal", "-ColorSpace",
            "-PictureControlName", "-FlashSetting", "-FlashType",
            "-FlashSource#", "-ExternalFlashFirmware", "-ExternalFlashFlags#",
            "-FlashCommanderMode#", "-FlashControlMode#", "-FlashCompensation#",
            "-FlashExposureComp#", "-FlashExposureCompArea", "-FlashCameraCompensation0301#", "-FlashPowerCode0301#",
            "-FlashGroupAControlMode#", "-FlashGroupACompensation0301#", "-FlashGroupAOutput#",
            "-FlashGroupBControlMode#", "-FlashGroupBCompensation0301#", "-FlashGroupBOutput#",
            "-FlashGroupCControlMode#", "-FlashGroupCCompensation0301#", "-FlashGroupCOutput#"
        ]
        arguments += files.map(\.path)
        return arguments
    }

    nonisolated static func defaultExecutableURL(fileManager: FileManager = .default) -> URL? {
        ["/usr/local/bin/exiftool", "/opt/homebrew/bin/exiftool", "/usr/bin/exiftool"]
            .first(where: fileManager.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }
}
