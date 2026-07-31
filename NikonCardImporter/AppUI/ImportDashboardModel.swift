import Foundation
import Observation

@MainActor
@Observable
final class ImportDashboardModel {
    enum State: Hashable {
        case preparingHistory
        case waitingForCard
        case multipleNikonVolumes([MountedVolume])
        case scanning(MountedVolume)
        case preview(ImportPlan)
        case preparing(ImportPlan)
        case copying(CopyProgress)
        case processingMetadata(MetadataProgress)
        case finalizing(CopySessionRecord)
        case ejecting(MountedVolume)
        case ejectFailed(ImportCompletionSummary)
        case legacyEjectUnavailable(CopySessionRecord)
        case paused(CopySessionRecord, CopyInterruptionReason)
        case recoverable(CopySessionRecord, CopyInterruptionReason)
        case metadataRecoverable(CopySessionRecord, MetadataOutcome)
        case completed(ImportCompletionSummary)
        case historyNeedsAttention([ReconciliationIssue])
        case failed(String)
    }

    private(set) var state: State = .preparingHistory
    private(set) var hasSufficientSpace = false
    private(set) var isShowingHistory = false
    private(set) var historyRecords: [HistoryRecord] = []
    private(set) var historyFilter: HistoryFilter = .all
    private(set) var historySearch = ""
    private(set) var historyMessage: String?
    private(set) var isReconcilingHistory = false
    private(set) var recoveryEjectMessage: String?

    @ObservationIgnored private let monitor: CardMonitor
    @ObservationIgnored private let scanner: CardScanner
    @ObservationIgnored private let planner: ImportPlanner
    @ObservationIgnored private let seeder: HistorySeeder?
    @ObservationIgnored private let tempRoot: URL
    @ObservationIgnored private let copyEngine: RecoverableCopyEngine?
    @ObservationIgnored private let metadataPipeline: NEFMetadataPipeline?
    @ObservationIgnored private let finalizer: (any SessionFinalizing)?
    @ObservationIgnored private let ejectPersistence: (any EjectStatePersisting)?
    @ObservationIgnored private let historyManager: (any HistoryManaging)?
    @ObservationIgnored private let ejector: (any SafeEjecting)?
    @ObservationIgnored private let leaseChecker: any CardIOLeaseChecking
    @ObservationIgnored private let copyControl = CopyControl()
    @ObservationIgnored private let capacityChecker: any DestinationCapacityChecking
    @ObservationIgnored private let volumeNotificationSender: any NikonVolumeNotificationSending
    @ObservationIgnored private let automaticEjectionPolicy = AutomaticEjectionPolicy()
    @ObservationIgnored private let ejectionCapability: EjectionCapabilityPolicy
    @ObservationIgnored private let startupError: String?
    private var currentVolume: MountedVolume?
    private var volumeObservation = MountedVolumeObservationState()

    var ejectionCapabilityPolicy: EjectionCapabilityPolicy { ejectionCapability }
    var actionableVolume: MountedVolume? { currentVolume }

    init(
        monitor: CardMonitor,
        scanner: CardScanner,
        planner: ImportPlanner,
        seeder: HistorySeeder?,
        tempRoot: URL,
        copyEngine: RecoverableCopyEngine? = nil,
        metadataPipeline: NEFMetadataPipeline? = nil,
        finalizer: (any SessionFinalizing)? = nil,
        ejectPersistence: (any EjectStatePersisting)? = nil,
        historyManager: (any HistoryManaging)? = nil,
        ejector: (any SafeEjecting)? = nil,
        leaseChecker: any CardIOLeaseChecking = NoCardIOLeases(),
        capacityChecker: any DestinationCapacityChecking = SystemDestinationCapacityChecker(),
        volumeNotificationSender: any NikonVolumeNotificationSending = NoopNikonVolumeNotificationSender(),
        ejectionCapability: EjectionCapabilityPolicy = .automaticProduction,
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
        self.finalizer = finalizer
        self.ejectPersistence = ejectPersistence
        self.historyManager = historyManager
        self.ejector = ejector
        self.leaseChecker = leaseChecker
        self.capacityChecker = capacityChecker
        self.volumeNotificationSender = volumeNotificationSender
        self.ejectionCapability = ejectionCapability
        self.startupError = startupError
        self.state = initialState
        self.currentVolume = initialVolume
    }

    static func live(fileManager: FileManager = .default) -> ImportDashboardModel {
        live(
            configuration: .resolve(mode: .production, homeDirectory: fileManager.homeDirectoryForCurrentUser),
            fileManager: fileManager
        )
    }

    static func live(
        configuration: AppCompositionConfiguration,
        fileManager: FileManager = .default
    ) -> ImportDashboardModel {
        let metadata = ExifToolNikonMetadataReader()
        let monitor = CardMonitor()
        let scanner = CardScanner(metadataReader: metadata)
        let destinationRoot = configuration.storage.destinationRoot

        do {
            let history = try SQLiteImportHistory(databaseURL: configuration.storage.databaseURL)
            let writer = LightroomXMPWriter(extractor: metadata)
            return ImportDashboardModel(
                monitor: monitor,
                scanner: scanner,
                planner: ImportPlanner(history: history, destinationRoot: destinationRoot),
                seeder: HistorySeeder(history: history, metadataReader: metadata, xmpWriter: writer),
                tempRoot: destinationRoot,
                copyEngine: RecoverableCopyEngine(persistence: history),
                metadataPipeline: NEFMetadataPipeline(reader: metadata, writer: writer, persistence: history),
                finalizer: history,
                ejectPersistence: history,
                historyManager: history,
                ejector: configuration.ejectionCapability.permitsAutomaticEjection ? SafeEjector() : nil,
                volumeNotificationSender: SystemNikonVolumeNotificationSender(),
                ejectionCapability: configuration.ejectionCapability
            )
        } catch {
            let unavailable = UnavailableImportHistory(message: error.localizedDescription)
            return ImportDashboardModel(
                monitor: monitor,
                scanner: scanner,
                planner: ImportPlanner(history: unavailable, destinationRoot: destinationRoot),
                seeder: nil,
                tempRoot: destinationRoot,
                ejectionCapability: configuration.ejectionCapability,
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
            await restorePersistedState()
        } catch {
            state = .failed("Import history could not be prepared: \(error.localizedDescription)")
            return
        }

        await volumeNotificationSender.requestAuthorization()
        await refreshDetectedCard(notificationsEnabled: false)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await refreshDetectedCard(notificationsEnabled: true)
        }
    }

    func restorePersistedState() async {
        do {
            if let issues = try await historyManager?.reconciliationIssues(), !issues.isEmpty {
                state = .historyNeedsAttention(issues)
            } else if let recovered = try await metadataPipeline?.recoverableSessions().first,
                      let attempt = recovered.attempts.first(where: { $0.status == .metadataRecoverable || $0.status == .metadataProcessing || $0.status == .copyVerified }) {
                let outcome = try await metadataPipeline?.outcome(attemptID: attempt.id) ?? MetadataOutcome(id: UUID().uuidString, attemptID: attempt.id, status: .recoverable, sidecarURL: nil, sidecarForExtension: nil, baseline: nil, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: false, hlgEvidence: nil, flashMetadataWritten: false, validationSummary: nil, failureStage: .persistence, lastError: "Metadata processing was interrupted.")
                state = .metadataRecoverable(recovered, outcome)
            } else if let recovered = try await copyEngine?.recoverableSessions().first {
                state = .recoverable(recovered, recovered.attempts.compactMap(\.lastError).first ?? .processInterrupted)
            } else if let unfinalized = try await finalizer?.sessionsAwaitingFinalization().first {
                await finalizeAndEject(unfinalized)
            } else if let legacy = try await ejectPersistence?.legacyCompletedSessionsNeedingManualResolution().first {
                state = .legacyEjectUnavailable(legacy)
            } else if let pending = try await ejectPersistence?.completedSessionsNeedingEjectResolution().first {
                let summary = completionSummary(session: pending.0, eject: pending.1 ?? pendingEjectAttempt(for: pending.0))
                if !ejectionCapability.permitsAutomaticEjection || pending.1 == nil {
                    await performEject(summary: summary, mode: .automatic)
                }
                else { state = .ejectFailed(summary) }
            }
        } catch {
            state = .failed("Import history could not be restored: \(error.localizedDescription)")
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

    func toggleAllPrevious() async {
        guard case let .preview(plan) = state else { return }
        let eligible = Set(plan.items.compactMap { item in
            item.disposition == .previouslyImported || item.disposition == .copyAgain ? item.id : nil
        })
        guard !eligible.isEmpty else { return }
        let selected = Set(plan.items.filter { $0.disposition == .copyAgain }.map(\.id))
        let revisedSelection = selected == eligible ? Set<String>() : eligible
        let destination = tempRoot.appendingPathComponent(Self.destinationFolderName(), isDirectory: true)
        let revised = plan.selectingCopyAgain(revisedSelection, destination: destination)
        state = .preview(revised)
        await updateCapacity(for: revised)
    }

    func startCopy() async {
        guard case let .preview(plan) = state, !plan.copyItems.isEmpty, hasSufficientSpace, let copyEngine else { return }
        guard await revalidateExactSingleSource(plan.scan.volume),
              case let .preview(currentPlan) = state,
              currentPlan == plan else { return }
        let total = plan.copyItems.reduce(Int64(0)) { $0 + $1.file.byteCount }
        state = .preparing(plan)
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

    @discardableResult
    func ejectEmptyPlan() async -> Bool {
        guard ejectionCapability.permitsExplicitEjection,
              case let .preview(plan) = state,
              plan.copyItems.isEmpty else { return false }
        guard await revalidateExactSingleSource(plan.scan.volume),
              case let .preview(currentPlan) = state,
              currentPlan == plan else { return false }
        let pending = EjectAttemptRecord(id: UUID().uuidString, sessionID: nil, sourceVolumeID: plan.scan.volume.id, sourceVolumeName: plan.scan.volume.name, mountURL: plan.scan.volume.mountURL, deviceEvidence: nil, mode: .explicit, attemptedAt: Date(), unmountResult: .notAttempted, ejectResult: .notAttempted, errorCode: nil, errorMessage: nil)
        let summary = ImportCompletionSummary(session: nil, sourceVolume: plan.scan.volume, destinationURL: nil, copiedCount: 0, skippedCount: plan.previouslyImportedCount, failedCount: plan.needsAttentionCount, metadataComplete: true, ejectAttempt: pending)
        await performEject(summary: summary, mode: .explicit)
        return finishEmptyPlanEjectIfSuccessful(summary)
    }

    @discardableResult
    func retryEject(_ summary: ImportCompletionSummary) async -> Bool {
        await performEject(summary: summary, mode: summary.session == nil ? .explicit : .automatic)
        return finishEmptyPlanEjectIfSuccessful(summary)
    }

    func finishWithoutEjecting(_ summary: ImportCompletionSummary) async {
        guard let ejectPersistence else { return }
        let attempt = EjectAttemptRecord(id: UUID().uuidString, sessionID: summary.session?.id, sourceVolumeID: summary.sourceVolume.id, sourceVolumeName: summary.sourceVolume.name, mountURL: summary.sourceVolume.mountURL, deviceEvidence: nil, mode: summary.session == nil ? .explicit : .automatic, attemptedAt: Date(), unmountResult: .finishedWithoutEjecting, ejectResult: .finishedWithoutEjecting, errorCode: nil, errorMessage: "User chose to finish without ejecting.")
        do { try await ejectPersistence.recordEjectAttempt(attempt); state = .completed(replacingEject(summary, attempt)) }
        catch { state = .failed(error.localizedDescription) }
    }

    func ejectRecoverable(_ session: CopySessionRecord, reason: CopyInterruptionReason) async {
        guard ejectionCapability.permitsExplicitEjection else {
            recoveryEjectMessage = "Safe ejection is disabled in Stage C acceptance mode. The card remains mounted for controlled verification."
            return
        }
        guard await leaseChecker.activeLeaseCount() == 0, let ejector, let ejectPersistence else { return }
        guard session.sourceMountPathWasRecorded else {
            recoveryEjectMessage = "This legacy session has no trustworthy source mount path. Reinsert the matching card to recover, or remove it manually."
            return
        }
        let volume = MountedVolume(id: session.sourceVolumeID, name: session.sourceVolumeName, mountURL: session.sourceMountURL)
        state = .ejecting(volume)
        do {
            let result = try await ejector.eject(volume)
            let attempt = ejectRecord(sessionID: session.id, volume: volume, mode: .explicit, execution: result, error: nil)
            try await ejectPersistence.recordEjectAttempt(attempt); recoveryEjectMessage = "Card safely ejected. Reinsert this matching card to resume recovery."; currentVolume = nil; state = .recoverable(session, reason)
        } catch {
            let attempt = ejectRecord(sessionID: session.id, volume: volume, mode: .explicit, execution: nil, error: error)
            try? await ejectPersistence.recordEjectAttempt(attempt); recoveryEjectMessage = error.localizedDescription; state = .recoverable(session, reason)
        }
    }

    func dismissCompletion() { currentVolume = nil; state = .waitingForCard }

    func openHistory() async { isShowingHistory = true; await reloadHistory() }
    func closeHistory() { isShowingHistory = false }
    func updateHistory(search: String, filter: HistoryFilter) async { historySearch = search; historyFilter = filter; await reloadHistory() }
    func forgetHistory(_ ids: Set<String>) async { do { try await historyManager?.forgetHistory(recordIDs: ids); historyMessage = nil; await reloadHistory() } catch { historyMessage = error.localizedDescription } }
    func reconcileHistory() async {
        guard !isReconcilingHistory else { return }
        isReconcilingHistory = true
        defer { isReconcilingHistory = false }

        do {
            let report = try await seeder?.reconcile(from: tempRoot)
            guard await reloadHistory(clearMessage: false) else { return }
            historyMessage = report.map { "Reconciled \($0.assetsAccepted) assets; \($0.issues.count) need attention." }
            if case .historyNeedsAttention = state, let report {
                state = report.issues.isEmpty ? .waitingForCard : .historyNeedsAttention(report.issues)
            }
        } catch { historyMessage = error.localizedDescription }
    }
    func deferHistoryIssues() { state = .waitingForCard }

    func refreshCardAvailability() async { await refreshDetectedCard() }

    private func refreshDetectedCard(notificationsEnabled: Bool = false) async {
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
        case .copying, .processingMetadata, .finalizing, .ejecting, .ejectFailed, .legacyEjectUnavailable, .metadataRecoverable, .completed, .historyNeedsAttention: return
        default: break
        }
        do {
            let detected = try await detectedVolumeSet()
            let newlyMounted = volumeObservation.newlyMountedVolumes(
                in: detected.volumes,
                notificationsEnabled: notificationsEnabled
            )
            if !newlyMounted.isEmpty {
                await volumeNotificationSender.notifyMounted(volumes: newlyMounted)
            }
            guard let volume = applyDetectedVolumeSet(detected) else { return }
            guard currentVolume.map({ !Self.sourceIdentityMatches($0, volume) }) ?? true else { return }

            currentVolume = volume
            state = .scanning(volume)
            let scan = try await scanner.scan(volume)
            let plan = try await planner.makePlan(from: scan)
            guard await revalidateExactSingleSource(scan.volume) else { return }
            state = .preview(plan)
            await updateCapacity(for: plan)
        } catch {
            currentVolume = nil
            hasSufficientSpace = false
            state = .failed(error.localizedDescription)
        }
    }

    private enum DetectedVolumeSet {
        case none
        case single(MountedVolume)
        case multiple([MountedVolume])

        var volumes: [MountedVolume] {
            switch self {
            case .none: []
            case let .single(volume): [volume]
            case let .multiple(volumes): volumes
            }
        }
    }

    private func detectedVolumeSet() async throws -> DetectedVolumeSet {
        let volumes = Self.orderedVolumes(try await monitor.detectMountedNikonVolumes())
        switch volumes.count {
        case 0: return .none
        case 1: return .single(volumes[0])
        default: return .multiple(volumes)
        }
    }

    private func applyDetectedVolumeSet(_ detected: DetectedVolumeSet) -> MountedVolume? {
        switch detected {
        case .none:
            currentVolume = nil
            hasSufficientSpace = false
            state = .waitingForCard
            return nil
        case let .multiple(volumes):
            currentVolume = nil
            hasSufficientSpace = false
            state = .multipleNikonVolumes(volumes)
            return nil
        case let .single(volume):
            return volume
        }
    }

    private func revalidateExactSingleSource(_ expected: MountedVolume) async -> Bool {
        do {
            guard let detected = applyDetectedVolumeSet(try await detectedVolumeSet()) else { return false }
            guard Self.sourceIdentityMatches(detected, expected) else {
                currentVolume = nil
                hasSufficientSpace = false
                state = .failed("The mounted Nikon card changed before the requested action. Review a new card plan before continuing.")
                return false
            }
            currentVolume = detected
            return true
        } catch {
            currentVolume = nil
            hasSufficientSpace = false
            state = .failed("Nikon card identity could not be revalidated: \(error.localizedDescription)")
            return false
        }
    }

    nonisolated static func sourceIdentityMatches(_ lhs: MountedVolume, _ rhs: MountedVolume) -> Bool {
        lhs.id == rhs.id && normalizedMountPath(lhs.mountURL) == normalizedMountPath(rhs.mountURL)
    }

    nonisolated private static func normalizedMountPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private static func orderedVolumes(_ volumes: [MountedVolume]) -> [MountedVolume] {
        volumes.sorted { lhs, rhs in
            let name = lhs.name.localizedStandardCompare(rhs.name)
            if name != .orderedSame { return name == .orderedAscending }
            let id = lhs.id.localizedStandardCompare(rhs.id)
            if id != .orderedSame { return id == .orderedAscending }
            return lhs.mountURL.path.localizedStandardCompare(rhs.mountURL.path) == .orderedAscending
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
            else { await finalizeAndEject(session) }
        case let .paused(session, reason): state = .paused(session, reason)
        case let .recoverable(session, reason): state = .recoverable(session, reason)
        }
    }

    private func processMetadata(_ session: CopySessionRecord) async {
        guard let metadataPipeline else { state = .failed("Metadata pipeline is unavailable."); return }
        let required = session.requiredNEFMetadataAttempts
        let completed = required.count(where: { $0.status == .complete })
        state = .processingMetadata(MetadataProgress(currentFile: "Preparing metadata", completedFiles: completed, totalFiles: required.count))
        do {
            switch try await metadataPipeline.process(sessionID: session.id, progress: { [weak self] progress in
                await MainActor.run { self?.state = .processingMetadata(progress) }
            }) {
            case let .completed(updated): await finalizeAndEject(updated)
            case let .recoverable(updated, outcome): state = .metadataRecoverable(updated, outcome)
            }
        } catch {
            let outcome = MetadataOutcome(id: UUID().uuidString, attemptID: session.attempts.first(where: { $0.status == .copyVerified || $0.status == .metadataRecoverable })?.id ?? "", status: .recoverable, sidecarURL: nil, sidecarForExtension: nil, baseline: nil, embeddedXMPFound: false, cameraDefaultsPreserved: false, existingEditsPreserved: false, hlgDetected: false, hlgEvidence: nil, flashMetadataWritten: false, validationSummary: nil, failureStage: .persistence, lastError: error.localizedDescription)
            state = .metadataRecoverable(session, outcome)
        }
    }

    private func finalizeAndEject(_ session: CopySessionRecord) async {
        guard let finalizer else { state = .failed("Session finalizer is unavailable."); return }
        state = .finalizing(session)
        guard await leaseChecker.activeLeaseCount() == 0 else { state = .failed("Card I/O is still active; automatic ejection was suppressed."); return }
        do {
            let finalized = try await finalizer.finalizeSession(id: session.id)
            guard finalized.sourceMountPathWasRecorded else {
                state = .legacyEjectUnavailable(finalized)
                return
            }
            let volume = MountedVolume(id: finalized.sourceVolumeID, name: finalized.sourceVolumeName, mountURL: finalized.sourceMountURL)
            let summary = ImportCompletionSummary(session: finalized, sourceVolume: volume, destinationURL: finalized.destinationURL, copiedCount: finalized.attempts.count, skippedCount: finalized.skippedFiles, failedCount: finalized.attempts.count(where: { $0.status != .complete }), metadataComplete: finalized.requiredNEFMetadataIsComplete, ejectAttempt: pendingEjectAttempt(for: finalized))
            await performEject(summary: summary, mode: .automatic)
        } catch { state = .failed("Finalization failed; the card was not ejected. \(error.localizedDescription)") }
    }

    private func performEject(summary: ImportCompletionSummary, mode: EjectRequestMode) async {
        guard ejectionCapability.permitsAutomaticEjection else {
            guard let session = summary.session, let ejectPersistence else { return }
            let attempt = EjectAttemptRecord(
                id: UUID().uuidString,
                sessionID: session.id,
                sourceVolumeID: summary.sourceVolume.id,
                sourceVolumeName: summary.sourceVolume.name,
                mountURL: summary.sourceVolume.mountURL,
                deviceEvidence: "suppressed-by-acceptance-composition",
                mode: mode,
                attemptedAt: Date(),
                unmountResult: .suppressedAcceptance,
                ejectResult: .suppressedAcceptance,
                errorCode: nil,
                errorMessage: "Automatic ejection was suppressed for controlled Stage C acceptance. The card remains mounted."
            )
            do {
                try await ejectPersistence.recordEjectAttempt(attempt)
                state = .completed(replacingEject(summary, attempt))
            } catch {
                state = .failed("The completed import could not record acceptance ejection suppression: \(error.localizedDescription)")
            }
            return
        }
        guard let ejector, let ejectPersistence else { state = .ejectFailed(summary); return }
        let leases = await leaseChecker.activeLeaseCount()
        guard summary.session == nil || (summary.session.map { automaticEjectionPolicy.allows(session: $0, activeLeases: leases) } == true) else { state = .failed("Automatic ejection is prohibited for an incomplete session or while card I/O remains active."); return }
        guard leases == 0 else { state = .failed("Card I/O is still active; ejection was suppressed."); return }
        state = .ejecting(summary.sourceVolume)
        do {
            let result = try await ejector.eject(summary.sourceVolume)
            let attempt = ejectRecord(sessionID: summary.session?.id, volume: summary.sourceVolume, mode: mode, execution: result, error: nil)
            try await ejectPersistence.recordEjectAttempt(attempt)
            currentVolume = nil; state = .completed(replacingEject(summary, attempt))
        } catch {
            let attempt = ejectRecord(sessionID: summary.session?.id, volume: summary.sourceVolume, mode: mode, execution: nil, error: error)
            do { try await ejectPersistence.recordEjectAttempt(attempt); state = .ejectFailed(replacingEject(summary, attempt)) }
            catch { state = .failed("Ejection failed and its audit record could not be saved: \(error.localizedDescription)") }
        }
    }

    private func ejectRecord(sessionID: String?, volume: MountedVolume, mode: EjectRequestMode, execution: EjectExecution?, error: Error?) -> EjectAttemptRecord {
        let safeError = error as? SafeEjectError
        let unmount: EjectStepResult = execution?.unmountResult ?? (safeError.map { if case .ejectFailed = $0 { return .succeeded }; if case .unmountFailed = $0 { return .failed }; return .notAttempted } ?? .failed)
        return EjectAttemptRecord(id: UUID().uuidString, sessionID: sessionID, sourceVolumeID: volume.id, sourceVolumeName: volume.name, mountURL: volume.mountURL, deviceEvidence: execution?.deviceEvidence, mode: mode, attemptedAt: Date(), unmountResult: unmount, ejectResult: execution?.ejectResult ?? .failed, errorCode: safeError?.code, errorMessage: error?.localizedDescription)
    }

    private func pendingEjectAttempt(for session: CopySessionRecord) -> EjectAttemptRecord {
        EjectAttemptRecord(id: UUID().uuidString, sessionID: session.id, sourceVolumeID: session.sourceVolumeID, sourceVolumeName: session.sourceVolumeName, mountURL: session.sourceMountURL, deviceEvidence: nil, mode: .automatic, attemptedAt: Date(), unmountResult: .notAttempted, ejectResult: .notAttempted, errorCode: nil, errorMessage: nil)
    }

    private func completionSummary(session: CopySessionRecord, eject: EjectAttemptRecord) -> ImportCompletionSummary {
        ImportCompletionSummary(session: session, sourceVolume: MountedVolume(id: session.sourceVolumeID, name: session.sourceVolumeName, mountURL: session.sourceMountURL), destinationURL: session.destinationURL, copiedCount: session.attempts.count, skippedCount: session.skippedFiles, failedCount: session.attempts.count(where: { $0.status != .complete }), metadataComplete: session.requiredNEFMetadataIsComplete, ejectAttempt: eject)
    }

    private func replacingEject(_ summary: ImportCompletionSummary, _ eject: EjectAttemptRecord) -> ImportCompletionSummary {
        ImportCompletionSummary(session: summary.session, sourceVolume: summary.sourceVolume, destinationURL: summary.destinationURL, copiedCount: summary.copiedCount, skippedCount: summary.skippedCount, failedCount: summary.failedCount, metadataComplete: summary.metadataComplete, ejectAttempt: eject)
    }

    private func finishEmptyPlanEjectIfSuccessful(_ summary: ImportCompletionSummary) -> Bool {
        guard summary.session == nil, case .completed = state else { return false }
        currentVolume = nil
        hasSufficientSpace = false
        state = .waitingForCard
        return true
    }

    @discardableResult
    private func reloadHistory(clearMessage: Bool = true) async -> Bool {
        do {
            historyRecords = try await historyManager?.historyRecords(search: historySearch, filter: historyFilter) ?? []
            if clearMessage { historyMessage = nil }
            return true
        } catch {
            historyMessage = error.localizedDescription
            return false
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
