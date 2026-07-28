import Foundation
import Testing
@testable import NikonCardImporter

struct CardScannerTests {
    @Test
    func excludesMetadataFilesAndPreservesNestedDCIMPaths() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dcim = root.appendingPathComponent("DCIM", isDirectory: true)
        let folder = dcim.appendingPathComponent("100NIKON", isDirectory: true)
        let nested = folder.appendingPathComponent("VIDEO", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let nef = folder.appendingPathComponent("Z8D_0001.NEF")
        let mov = nested.appendingPathComponent("Z8D_0002.MOV")
        try Data("nef".utf8).write(to: nef)
        try Data("mov".utf8).write(to: mov)
        try Data("appledouble".utf8).write(to: folder.appendingPathComponent("._Z8D_0001.NEF"))
        try Data("index".utf8).write(to: folder.appendingPathComponent("NC_FLLST.DAT"))
        try Data("unsupported".utf8).write(to: folder.appendingPathComponent("README.TXT"))

        let reader = RecordingMetadataReader(metadata: [
            nef: fixtureMetadata(fileType: "NEF", shutter: 1),
            mov: fixtureMetadata(fileType: "MOV", shutter: 2)
        ])
        let scanner = CardScanner(metadataReader: reader)
        let volume = MountedVolume(id: "fixture-card", name: "NIKON Z8", mountURL: root)

        let result = try await scanner.scan(volume)

        #expect(result.files.map(\.dcimRelativePath) == [
            "100NIKON/VIDEO/Z8D_0002.MOV",
            "100NIKON/Z8D_0001.NEF"
        ])
        #expect(await reader.pathsRead() == Set([nef.resolvingSymlinksInPath(), mov.resolvingSymlinksInPath()]))
    }

    @Test
    func rejectsVolumeWithoutDCIM() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = CardScanner(metadataReader: RecordingMetadataReader(metadata: [:]))
        let volume = MountedVolume(id: "not-a-card", name: "NIKON", mountURL: root)

        await #expect(throws: CardScannerError.self) {
            try await scanner.scan(volume)
        }
    }
}

struct CardMonitorTests {
    @Test
    func detectsOnlyMountedVolumesNamedForNikon() async throws {
        let provider = FixtureVolumeProvider(volumes: [
            MountedVolume(id: "system", name: "Macintosh HD", mountURL: URL(fileURLWithPath: "/")),
            MountedVolume(id: "nikon", name: "NIKON Z8", mountURL: URL(fileURLWithPath: "/Volumes/NIKON Z8")),
            MountedVolume(id: "backup", name: "Backup", mountURL: URL(fileURLWithPath: "/Volumes/Backup"))
        ])

        let detected = try await CardMonitor(provider: provider).detectMountedNikonVolumes()

        #expect(detected.map(\.id) == ["nikon"])
    }
}

struct ImportPlannerTests {
    @Test
    func classifiesNewPreviousAndNeedsAttentionWithoutWritingDestination() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destinationRoot = root.appendingPathComponent("TEMP", isDirectory: true)
        let previousURL = root.appendingPathComponent("previous.NEF")
        let newURL = root.appendingPathComponent("new.JPG")
        let attentionURL = root.appendingPathComponent("unknown.MOV")
        try Data(repeating: 1, count: 10).write(to: previousURL)
        try Data(repeating: 2, count: 20).write(to: newURL)
        try Data(repeating: 3, count: 30).write(to: attentionURL)

        let previousIdentity = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 7, fileType: "NEF")
        let history = FixtureHistory(completed: [previousIdentity])
        let scan = CardScan(
            volume: MountedVolume(id: "card", name: "NIKON Z8", mountURL: root),
            dcimURL: root,
            files: [
                ScannedFile(sourceURL: previousURL, dcimRelativePath: "100NIKON/previous.NEF", byteCount: 10, metadata: fixtureMetadata(fileType: "NEF", shutter: 7)),
                ScannedFile(sourceURL: newURL, dcimRelativePath: "100NIKON/new.JPG", byteCount: 20, metadata: fixtureMetadata(fileType: "JPG", shutter: 8)),
                ScannedFile(sourceURL: attentionURL, dcimRelativePath: "100NIKON/unknown.MOV", byteCount: 30, metadata: NikonMetadata(fileType: "MOV", cameraModel: "NIKON Z 8", cameraSerialNumber: nil, shutterCount: nil, captureTimestamp: nil, captureSubseconds: nil, colorSpace: nil, pictureControlName: nil, flash: NikonFlashMetadata()))
            ]
        )
        let planner = ImportPlanner(history: history, destinationRoot: destinationRoot, now: { Date(timeIntervalSince1970: 1_700_000_000) })

        let plan = try await planner.makePlan(from: scan)

        #expect(plan.totalCount == 3)
        #expect(plan.newCount == 1)
        #expect(plan.previouslyImportedCount == 1)
        #expect(plan.needsAttentionCount == 1)
        #expect(plan.requiredBytes > 20)
        #expect(plan.destinationPreview != nil)
        #expect(!FileManager.default.fileExists(atPath: destinationRoot.path))
    }

    @Test
    func fallbackCandidateRequiresChecksumEquality() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("clip.MOV")
        try Data("same capture".utf8).write(to: file)
        let key = FallbackCaptureKey(captureTimestamp: "2026:07:27 12:00:00", captureSubseconds: "12", fileType: "MOV", byteCount: 12)
        let history = FixtureHistory(candidates: [key: [HistoricalAsset(primaryIdentity: nil, fallbackKey: key, sha256: "fixture-checksum")]])
        let scan = CardScan(
            volume: MountedVolume(id: "card", name: "NIKON", mountURL: root),
            dcimURL: root,
            files: [ScannedFile(
                sourceURL: file,
                dcimRelativePath: "100NIKON/clip.MOV",
                byteCount: 12,
                metadata: NikonMetadata(fileType: "MOV", cameraModel: "NIKON Z 8", cameraSerialNumber: nil, shutterCount: nil, captureTimestamp: key.captureTimestamp, captureSubseconds: key.captureSubseconds, colorSpace: nil, pictureControlName: nil, flash: NikonFlashMetadata())
            )]
        )
        let planner = ImportPlanner(history: history, checksumCalculator: FixtureChecksum(value: "fixture-checksum"), destinationRoot: root)

        let plan = try await planner.makePlan(from: scan)

        #expect(plan.previouslyImportedCount == 1)
        #expect(plan.destinationPreview == nil)
        #expect(plan.requiredBytes == 0)
    }
}

struct MetadataAndPersistenceTests {
    @Test
    func decodesBatchExifToolFixtureIncludingNikonFields() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ExifToolBatch.json")
        let metadata = try ExifToolJSONDecoder().decode(Data(contentsOf: fixture))
        let first = metadata[URL(fileURLWithPath: "/Volumes/NIKON/DCIM/100NIKON/Z8D_0001.NEF")]

        #expect(metadata.count == 2)
        #expect(first?.cameraSerialNumber == "3001234")
        #expect(first?.shutterCount == 991)
        #expect(first?.colorSpace == "BT.2100")
        #expect(first?.flash.values["FlashPowerCode0301"] == "18")
    }

    @Test
    func sqliteHistoryQueriesPrimaryAndFallbackCompletedAssets() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let primary = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 991, fileType: "NEF")
        let fallback = FallbackCaptureKey(captureTimestamp: "2026:07:27 12:00:00", captureSubseconds: "12", fileType: "MOV", byteCount: 123)

        try await history.recordCompleted([
            HistoricalAsset(primaryIdentity: primary, fallbackKey: nil, sha256: nil),
            HistoricalAsset(primaryIdentity: nil, fallbackKey: fallback, sha256: "abc")
        ])

        #expect(try await history.containsCompleted(primary))
        #expect(try await history.completedCandidates(for: fallback).first?.sha256 == "abc")
    }
}

private actor RecordingMetadataReader: NikonMetadataReading {
    private let metadata: [URL: NikonMetadata]
    private var recorded: Set<URL> = []

    init(metadata: [URL: NikonMetadata]) {
        self.metadata = Dictionary(uniqueKeysWithValues: metadata.map { ($0.key.resolvingSymlinksInPath(), $0.value) })
    }

    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] {
        recorded.formUnion(files.map { $0.resolvingSymlinksInPath() })
        return metadata.filter { recorded.contains($0.key) }
    }

    func pathsRead() -> Set<URL> { recorded }
}

private actor FixtureHistory: ImportHistoryQuerying {
    private let completed: Set<PrimaryCaptureIdentity>
    private let candidates: [FallbackCaptureKey: [HistoricalAsset]]

    init(completed: Set<PrimaryCaptureIdentity> = [], candidates: [FallbackCaptureKey: [HistoricalAsset]] = [:]) {
        self.completed = completed
        self.candidates = candidates
    }

    func containsCompleted(_ identity: PrimaryCaptureIdentity) -> Bool { completed.contains(identity) }
    func completedCandidates(for key: FallbackCaptureKey) -> [HistoricalAsset] { candidates[key] ?? [] }
}

private struct FixtureChecksum: FileChecksumCalculating {
    let value: String
    func sha256(of fileURL: URL) async throws -> String { value }
}

private struct FixtureVolumeProvider: MountedVolumeProviding {
    let volumes: [MountedVolume]
    func mountedVolumes() throws -> [MountedVolume] { volumes }
}

private func fixtureMetadata(fileType: String, shutter: Int64) -> NikonMetadata {
    NikonMetadata(
        fileType: fileType,
        cameraModel: "NIKON Z 8",
        cameraSerialNumber: "3001234",
        shutterCount: shutter,
        captureTimestamp: "2026:07:27 12:00:00",
        captureSubseconds: "12",
        colorSpace: "sRGB",
        pictureControlName: "Neutral",
        flash: NikonFlashMetadata()
    )
}

private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("NikonCardImporterTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
