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
        case copying(CopyProgress)
        case processingMetadata(MetadataProgress)
        case paused(CopySessionRecord, CopyInterruptionReason)
        case recoverable(CopySessionRecord, CopyInterruptionReason)
        case metadataRecoverable(CopySessionRecord, MetadataOutcome)
        case completed(CopySessionRecord)
        case failed(String)
    }

    private(set) var state: State = .preparingHistory
    private(set) var hasSufficientSpace = false

    @ObservationIgnored private let monitor: CardMonitor
    @ObservationIgnored private let scanner: CardScanner
    @ObservationIgnored private let planner: ImportPlanner
    @ObservationIgnored private let seeder: HistorySeeder?
    @ObservationIgnored private let tempRoot: URL
    @ObservationIgnored private let copyEngine: RecoverableCopyEngine?
    @ObservationIgnored private let metadataPipeline: NEFMetadataPipeline?
    @ObservationIgnored private let copyControl = CopyControl()
    @ObservationIgnored private let capacityChecker: any DestinationCapacityChecking
    @ObservationIgnored private let startupError: String?
    private var currentVolume: MountedVolume?

    init(
        monitor: CardMonitor,
        scanner: CardScanner,
        planner: ImportPlanner,
        seeder: HistorySeeder?,
        tempRoot: URL,
        copyEngine: RecoverableCopyEngine? = nil,
        metadataPipeline: NEFMetadataPipeline? = nil,
        capacityChecker: any DestinationCapacityChecking = SystemDestinationCapacityChecker(),
        startupError: String? = nil,
        initialState: State = .preparingHistory,
        initialVolume: MountedVolume? = nil
    ) {
        self.monitor = monitor
        self.scanner = scanner
        self.planner = planner
        self.seeder = seeder
        self.tempRoot = tempRoot
        self.copyEngine = copyEngine
        self.metadataPipeline = metadataPipeline
        self.capacityChecker = capacityChecker
        self.startupError = startupError
        self.state = initialState
        self.currentVolume = initialVolume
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
            let writer = LightroomXMPWriter(extractor: metadata)
            return ImportDashboardModel(
                monitor: monitor,
                scanner: scanner,
                planner: ImportPlanner(history: history, destinationRoot: tempRoot),
                seeder: HistorySeeder(history: history, metadataReader: metadata),
                tempRoot: tempRoot,
                copyEngine: RecoverableCopyEngine(persistence: history),
                metadataPipeline: NEFMetadataPipeline(reader: metadata, writer: writer, persistence: history)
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
            if let recovered = try await metadataPipeline?.recoverableSessions().first,
               let attempt = recovered.attempts.first(where: { $0.status == .metadataRecoverable || $0.status == .metadataProcessing || $0.status == .copyVerified }) {
                let outcome = try await metadataPipeline?.outcome(attemptID: attempt.id) ?? MetadataOutcome(id: UUID().uuidString, attemptID: attempt.id, status: .recoverable, sidecarURL: nil, sidecarForExtension: nil, baseline: nil, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: false, hlgEvidence: nil, flashMetadataWritten: false, validationSummary: nil, failureStage: .persistence, lastError: "Metadata processing was interrupted.")
                state = .metadataRecoverable(recovered, outcome)
            } else if let recovered = try await copyEngine?.recoverableSessions().first {
                state = .recoverable(recovered, recovered.attempts.compactMap(\.lastError).first ?? .processInterrupted)
            }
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
        currentVolume = nil
        await refreshDetectedCard()
    }

    func toggleCopyAgain(itemID: String) async {
        guard case let .preview(plan) = state else { return }
        var selected = Set(plan.items.filter { $0.disposition == .copyAgain }.map(\.id))
        if selected.contains(itemID) { selected.remove(itemID) } else { selected.insert(itemID) }
        let destination = tempRoot.appendingPathComponent(Self.destinationFolderName(), isDirectory: true)
        let revised = plan.selectingCopyAgain(selected, destination: destination)
        state = .preview(revised)
        await updateCapacity(for: revised)
    }

    func startCopy() async {
        guard case let .preview(plan) = state, !plan.copyItems.isEmpty, hasSufficientSpace, let copyEngine else { return }
        let total = plan.copyItems.reduce(Int64(0)) { $0 + $1.file.byteCount }
        state = .copying(CopyProgress(currentFile: "Preparing", currentFileBytes: 0, currentFileTotalBytes: 0, completedFiles: 0, skippedFiles: plan.previouslyImportedCount, failedFiles: 0, copiedBytes: 0, totalBytes: total))
        do {
            let result = try await copyEngine.start(plan: plan, control: copyControl) { [weak self] progress in
                await MainActor.run { self?.state = .copying(progress) }
            }
            await present(result)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func pauseCopy() async { await copyControl.requestPause() }
    func cancelCopy() async { await copyControl.requestCancel() }

    func resumeCopy(_ session: CopySessionRecord) async {
        guard let copyEngine, let sourceVolume = currentVolume, sourceVolume.id == session.sourceVolumeID else {
            state = .recoverable(session, .sourceMismatch)
            return
        }
        do {
            let result = try await copyEngine.resume(sessionID: session.id, sourceVolume: sourceVolume, control: copyControl) { [weak self] progress in
                await MainActor.run { self?.state = .copying(progress) }
            }
            await present(result)
        } catch { state = .recoverable(session, (error as? CopyInterruptionReason) ?? .sourceMismatch) }
    }

    func discardPartialSession(_ session: CopySessionRecord) async {
        guard let copyEngine else { return }
        do {
            try await copyEngine.discard(session)
            currentVolume = nil
            state = .waitingForCard
            await refreshDetectedCard()
        } catch { state = .failed(error.localizedDescription) }
    }

    func canResume(_ session: CopySessionRecord) -> Bool {
        currentVolume?.id == session.sourceVolumeID
    }

    func retryMetadata(_ session: CopySessionRecord) async { await processMetadata(session) }

    func refreshCardAvailability() async { await refreshDetectedCard() }

    private func refreshDetectedCard() async {
        let recoverySession: CopySessionRecord?
        switch state {
        case let .paused(session, _), let .recoverable(session, _): recoverySession = session
        default: recoverySession = nil
        }
        if let recoverySession {
            do {
                let volumes = try await monitor.detectMountedNikonVolumes()
                currentVolume = volumes.first(where: { $0.id == recoverySession.sourceVolumeID })
            } catch {
                currentVolume = nil
            }
            return
        }
        switch state {
        case .copying, .processingMetadata, .metadataRecoverable, .completed: return
        default: break
        }
        do {
            let volumes = try await monitor.detectMountedNikonVolumes()
            guard let volume = volumes.first else {
                currentVolume = nil
                state = .waitingForCard
                return
            }
            guard volume.id != currentVolume?.id else { return }

            currentVolume = volume
            state = .scanning(volume)
            let scan = try await scanner.scan(volume)
            let plan = try await planner.makePlan(from: scan)
            state = .preview(plan)
            await updateCapacity(for: plan)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func updateCapacity(for plan: ImportPlan) async {
        guard let destination = plan.destinationPreview, !plan.copyItems.isEmpty else { hasSufficientSpace = false; return }
        let checker = capacityChecker
        do {
            let available = try await Task.detached(priority: .utility) {
                try checker.availableBytes(at: destination)
            }.value
            hasSufficientSpace = available >= plan.requiredBytes
        }
        catch { hasSufficientSpace = false }
    }

    private func present(_ result: CopyRunResult) async {
        switch result {
        case let .completed(session):
            if session.status == .awaitingMetadata { await processMetadata(session) }
            else { state = .completed(session) }
        case let .paused(session, reason): state = .paused(session, reason)
        case let .recoverable(session, reason): state = .recoverable(session, reason)
        }
    }

    private func processMetadata(_ session: CopySessionRecord) async {
        guard let metadataPipeline else { state = .failed("Metadata pipeline is unavailable."); return }
        let total = session.attempts.count { $0.item.file.fileType.caseInsensitiveCompare("NEF") == .orderedSame && $0.status != .complete }
        state = .processingMetadata(MetadataProgress(currentFile: "Preparing metadata", completedFiles: 0, totalFiles: total))
        do {
            switch try await metadataPipeline.process(sessionID: session.id, progress: { [weak self] progress in
                await MainActor.run { self?.state = .processingMetadata(progress) }
            }) {
            case let .completed(updated): state = .completed(updated)
            case let .recoverable(updated, outcome): state = .metadataRecoverable(updated, outcome)
            }
        } catch {
            let outcome = MetadataOutcome(id: UUID().uuidString, attemptID: session.attempts.first(where: { $0.status == .copyVerified || $0.status == .metadataRecoverable })?.id ?? "", status: .recoverable, sidecarURL: nil, sidecarForExtension: nil, baseline: nil, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: false, hlgEvidence: nil, flashMetadataWritten: false, validationSummary: nil, failureStage: .persistence, lastError: error.localizedDescription)
            state = .metadataRecoverable(session, outcome)
        }
    }

    private static func destinationFolderName() -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = .current; formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: Date())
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
