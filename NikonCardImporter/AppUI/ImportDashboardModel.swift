import Foundation
import Observation

@MainActor
@Observable
final class ImportDashboardModel {
    enum State: Hashable {
        case preparingHistory
        case waitingForCard
        case scanning(MountedVolume)
        case preview(ImportPlan)
        case failed(String)
    }

    private(set) var state: State = .preparingHistory

    @ObservationIgnored private let monitor: CardMonitor
    @ObservationIgnored private let scanner: CardScanner
    @ObservationIgnored private let planner: ImportPlanner
    @ObservationIgnored private let seeder: HistorySeeder?
    @ObservationIgnored private let tempRoot: URL
    @ObservationIgnored private let startupError: String?
    @ObservationIgnored private var currentVolumeID: String?

    init(
        monitor: CardMonitor,
        scanner: CardScanner,
        planner: ImportPlanner,
        seeder: HistorySeeder?,
        tempRoot: URL,
        startupError: String? = nil
    ) {
        self.monitor = monitor
        self.scanner = scanner
        self.planner = planner
        self.seeder = seeder
        self.tempRoot = tempRoot
        self.startupError = startupError
    }

    static func live(fileManager: FileManager = .default) -> ImportDashboardModel {
        let metadata = ExifToolNikonMetadataReader()
        let monitor = CardMonitor()
        let scanner = CardScanner(metadataReader: metadata)
        let pictures = fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        let tempRoot = pictures.appendingPathComponent("TEMP", isDirectory: true)

        do {
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let databaseURL = support
                .appendingPathComponent("Nikon Card Importer", isDirectory: true)
                .appendingPathComponent("ImportHistory.sqlite")
            let history = try SQLiteImportHistory(databaseURL: databaseURL)
            return ImportDashboardModel(
                monitor: monitor,
                scanner: scanner,
                planner: ImportPlanner(history: history, destinationRoot: tempRoot),
                seeder: HistorySeeder(history: history, metadataReader: metadata),
                tempRoot: tempRoot
            )
        } catch {
            let unavailable = UnavailableImportHistory(message: error.localizedDescription)
            return ImportDashboardModel(
                monitor: monitor,
                scanner: scanner,
                planner: ImportPlanner(history: unavailable, destinationRoot: tempRoot),
                seeder: nil,
                tempRoot: tempRoot,
                startupError: error.localizedDescription
            )
        }
    }

    func monitorCards() async {
        if let startupError {
            state = .failed(startupError)
            return
        }

        do {
            state = .preparingHistory
            try await seeder?.seedIfNeeded(from: tempRoot)
        } catch {
            state = .failed("Import history could not be prepared: \(error.localizedDescription)")
            return
        }

        while !Task.isCancelled {
            await refreshDetectedCard()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func rescan() async {
        currentVolumeID = nil
        await refreshDetectedCard()
    }

    private func refreshDetectedCard() async {
        do {
            let volumes = try await monitor.detectMountedNikonVolumes()
            guard let volume = volumes.first else {
                currentVolumeID = nil
                state = .waitingForCard
                return
            }
            guard volume.id != currentVolumeID else { return }

            currentVolumeID = volume.id
            state = .scanning(volume)
            let scan = try await scanner.scan(volume)
            state = .preview(try await planner.makePlan(from: scan))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

private actor UnavailableImportHistory: ImportHistoryQuerying {
    let message: String

    init(message: String) {
        self.message = message
    }

    func containsCompleted(_ identity: PrimaryCaptureIdentity) throws -> Bool {
        throw ImportHistoryError.open(message)
    }

    func completedCandidates(for key: FallbackCaptureKey) throws -> [HistoricalAsset] {
        throw ImportHistoryError.open(message)
    }
}
