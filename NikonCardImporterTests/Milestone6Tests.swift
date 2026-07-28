import Foundation
import Testing
@testable import NikonCardImporter

@Suite("Milestone 6 multiple Nikon volume safety")
struct Milestone6Tests {
    @Test("A second card appearing during scan prevents preview publication")
    @MainActor
    func secondCardDuringScanFailsClosed() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA])
        let metadata = M6BlockingMetadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        let refresh = Task { @MainActor in await model.refreshCardAvailability() }
        await metadata.waitUntilStarted()
        provider.set([fixture.volumeA, fixture.volumeB])
        await metadata.release()
        await refresh.value

        guard case let .multipleNikonVolumes(volumes) = model.state else {
            Issue.record("The post-scan revalidation should discard the stale plan")
            return
        }
        #expect(volumes.map(\.id) == ["volume-a", "volume-b"])
        #expect(model.actionableVolume == nil)
        #expect(await metadata.readBatches() == [[fixture.fileA.resolvingSymlinksInPath()]])
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationRoot.path))
    }

    @Test("Copy revalidates the complete volume set before any side effect")
    @MainActor
    func copyActionFailsClosedWhenSecondCardAppears() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let persistence = M6CopyPersistence()
        let engine = RecoverableCopyEngine(persistence: persistence, capacityChecker: M6Capacity())
        let model = fixture.model(
            provider: provider,
            metadata: metadata,
            history: history,
            copyEngine: engine
        )

        await model.refreshCardAvailability()
        guard case .preview = model.state else { Issue.record("Expected initial single-card preview"); return }
        #expect(model.hasSufficientSpace)
        provider.set([fixture.volumeA, fixture.volumeB])

        await model.startCopy()

        guard case .multipleNikonVolumes = model.state else {
            Issue.record("Copy should fail closed when the set becomes ambiguous")
            return
        }
        #expect(model.actionableVolume == nil)
        #expect(await persistence.touchCount() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationRoot.path))
    }

    @Test("Empty-plan eject revalidates before persistence or ejector calls")
    @MainActor
    func emptyPlanEjectFailsClosedWhenSecondCardAppears() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History(completed: true)
        let persistence = M6EjectPersistence()
        let ejector = M6Ejector()
        let model = fixture.model(
            provider: provider,
            metadata: metadata,
            history: history,
            ejectPersistence: persistence,
            ejector: ejector
        )

        await model.refreshCardAvailability()
        guard case let .preview(plan) = model.state else { Issue.record("Expected initial empty plan"); return }
        #expect(plan.copyItems.isEmpty)
        #expect(plan.destinationPreview == nil)
        provider.set([fixture.volumeA, fixture.volumeB])

        await model.ejectEmptyPlan()

        guard case .multipleNikonVolumes = model.state else {
            Issue.record("Eject should fail closed when the set becomes ambiguous")
            return
        }
        #expect(model.actionableVolume == nil)
        #expect(await persistence.touchCount() == 0)
        #expect(await ejector.callCount() == 0)
    }

    @Test("Normal refresh from one card to two clears the prior preview")
    @MainActor
    func oneToTwoRefreshFailsClosed() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        await model.refreshCardAvailability()
        guard case .preview = model.state else { Issue.record("Expected initial preview"); return }
        #expect(model.actionableVolume == fixture.volumeA)

        provider.set([fixture.volumeA, fixture.volumeB])
        await model.refreshCardAvailability()

        guard case .multipleNikonVolumes = model.state else { Issue.record("Expected ambiguous state"); return }
        #expect(model.actionableVolume == nil)
        #expect(!model.hasSufficientSpace)
        #expect(await metadata.readBatches().count == 1)
        #expect(await history.queryCount() == 1)
    }

    @Test("Source identity requires stable ID and normalized mount path")
    func sourceIdentityUsesIDAndNormalizedMountPath() throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let equivalentPath = fixture.root
            .appendingPathComponent("CardB", isDirectory: true)
            .appendingPathComponent("..", isDirectory: true)
            .appendingPathComponent("CardA", isDirectory: true)
        let normalizedEquivalent = MountedVolume(
            id: fixture.volumeA.id,
            name: fixture.volumeA.name,
            mountURL: equivalentPath
        )
        let sameIDWrongPath = MountedVolume(
            id: fixture.volumeA.id,
            name: fixture.volumeA.name,
            mountURL: fixture.volumeB.mountURL
        )
        let wrongIDSamePath = MountedVolume(
            id: fixture.volumeB.id,
            name: fixture.volumeA.name,
            mountURL: fixture.volumeA.mountURL
        )

        #expect(ImportDashboardModel.sourceIdentityMatches(fixture.volumeA, normalizedEquivalent))
        #expect(!ImportDashboardModel.sourceIdentityMatches(fixture.volumeA, sameIDWrongPath))
        #expect(!ImportDashboardModel.sourceIdentityMatches(fixture.volumeA, wrongIDSamePath))
    }

    @Test("Two Nikon volumes fail closed without scanning, planning, or actionable controls")
    @MainActor
    func twoVolumesFailClosed() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let volumes = [fixture.volumeA, fixture.volumeB]
        let provider = M6Volumes(volumes)
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        await model.refreshCardAvailability()

        guard case let .multipleNikonVolumes(detected) = model.state else {
            Issue.record("Expected the fail-closed multiple-volume state")
            return
        }
        #expect(detected.map(\.id) == ["volume-a", "volume-b"])
        #expect(model.actionableVolume == nil)
        #expect(await metadata.readBatches().isEmpty)
        #expect(await history.queryCount() == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationRoot.path))

        let presentation = MultipleNikonVolumesPresentation(volumes: Array(detected.reversed()))
        #expect(presentation.rows.map(\.name) == ["NIKON Z 8", "NIKON Z 8"])
        #expect(presentation.rows.map(\.volumeID) == ["volume-a", "volume-b"])
        #expect(presentation.rows.map(\.mountPath) == [fixture.volumeA.mountURL.path, fixture.volumeB.mountURL.path])
        #expect(!presentation.allowsCopy)
        #expect(!presentation.allowsCopyAgain)
        #expect(!presentation.allowsEject)
    }

    @Test("Refresh from two volumes to one scans only the remaining card")
    @MainActor
    func twoToOneScansRemainingVolume() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA, fixture.volumeB])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        await model.refreshCardAvailability()
        provider.set([fixture.volumeB])
        await model.refreshCardAvailability()

        guard case let .preview(plan) = model.state else {
            Issue.record("Expected the remaining volume to produce the normal plan preview")
            return
        }
        #expect(plan.scan.volume == fixture.volumeB)
        #expect(plan.totalCount == 1)
        #expect(plan.newCount == 1)
        #expect(plan.destinationPreview?.path.hasPrefix(fixture.destinationRoot.path) == true)
        #expect(model.actionableVolume == fixture.volumeB)
        #expect(await metadata.readBatches() == [[fixture.fileB.resolvingSymlinksInPath()]])
        #expect(await history.queryCount() == 1)
    }

    @Test("Refresh from two volumes to zero returns to waiting")
    @MainActor
    func twoToZeroWaits() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA, fixture.volumeB])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        await model.refreshCardAvailability()
        provider.set([])
        await model.refreshCardAvailability()

        #expect(model.state == .waitingForCard)
        #expect(model.actionableVolume == nil)
        #expect(await metadata.readBatches().isEmpty)
        #expect(await history.queryCount() == 0)
    }

    @Test("A changed ambiguous set refreshes the displayed identities without scanning")
    @MainActor
    func changedAmbiguousSetRefreshes() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeA, fixture.volumeB])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let model = fixture.model(provider: provider, metadata: metadata, history: history)

        await model.refreshCardAvailability()
        provider.set([fixture.volumeC, fixture.volumeB])
        await model.refreshCardAvailability()

        guard case let .multipleNikonVolumes(volumes) = model.state else {
            Issue.record("Expected ambiguity to remain fail-closed")
            return
        }
        #expect(volumes.map(\.id) == ["volume-b", "volume-c"])
        #expect(volumes.map(\.mountURL.path) == [fixture.volumeB.mountURL.path, fixture.volumeC.mountURL.path])
        #expect(model.actionableVolume == nil)
        #expect(await metadata.readBatches().isEmpty)
        #expect(await history.queryCount() == 0)
    }

    @Test("Paused recovery matches only its exact source among multiple Nikon volumes")
    @MainActor
    func pausedRecoveryKeepsExactSource() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeB, fixture.volumeA])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let session = fixture.session(source: fixture.volumeA)
        let model = fixture.model(
            provider: provider,
            metadata: metadata,
            history: history,
            initialState: .paused(session, .paused),
            initialVolume: nil
        )

        await model.refreshCardAvailability()
        #expect(model.canResume(session))
        guard case .paused = model.state else { Issue.record("Paused UI state changed"); return }

        provider.set([fixture.volumeB])
        await model.refreshCardAvailability()
        #expect(!model.canResume(session))
        guard case .paused = model.state else { Issue.record("Paused UI state changed after removal"); return }
        #expect(await metadata.readBatches().isEmpty)
        #expect(await history.queryCount() == 0)
    }

    @Test("Recoverable work never substitutes another Nikon volume for its exact source")
    @MainActor
    func recoverableRecoveryKeepsExactSource() async throws {
        let fixture = try M6Fixture()
        defer { fixture.remove() }
        let provider = M6Volumes([fixture.volumeB, fixture.volumeA])
        let metadata = M6Metadata(fixture.metadata)
        let history = M6History()
        let session = fixture.session(source: fixture.volumeA)
        let model = fixture.model(
            provider: provider,
            metadata: metadata,
            history: history,
            initialState: .recoverable(session, .processInterrupted),
            initialVolume: nil
        )

        await model.refreshCardAvailability()
        #expect(model.canResume(session))
        guard case .recoverable = model.state else { Issue.record("Recovery UI state changed"); return }

        provider.set([fixture.volumeB, fixture.volumeC])
        await model.refreshCardAvailability()
        #expect(!model.canResume(session))
        guard case .recoverable = model.state else { Issue.record("Recovery UI state changed after source removal"); return }
        #expect(await metadata.readBatches().isEmpty)
        #expect(await history.queryCount() == 0)
    }
}

private final class M6Volumes: MountedVolumeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MountedVolume]

    init(_ values: [MountedVolume]) { self.values = values }
    func mountedVolumes() throws -> [MountedVolume] { lock.withLock { values } }
    func set(_ values: [MountedVolume]) { lock.withLock { self.values = values } }
}

private actor M6Metadata: NikonMetadataReading {
    private let values: [URL: NikonMetadata]
    private var batches: [[URL]] = []

    init(_ values: [URL: NikonMetadata]) { self.values = values }

    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] {
        let normalized = files.map { $0.resolvingSymlinksInPath() }
        batches.append(normalized)
        return Dictionary(uniqueKeysWithValues: normalized.compactMap { url in values[url].map { (url, $0) } })
    }

    func readBatches() -> [[URL]] { batches }
}

private actor M6History: ImportHistoryQuerying {
    private let completed: Bool
    private var queries = 0

    init(completed: Bool = false) { self.completed = completed }

    func containsCompleted(_ identity: PrimaryCaptureIdentity) -> Bool {
        queries += 1
        return completed
    }

    func completedCandidates(for key: FallbackCaptureKey) -> [HistoricalAsset] {
        queries += 1
        return []
    }

    func queryCount() -> Int { queries }
}

private actor M6BlockingMetadata: NikonMetadataReading {
    private let values: [URL: NikonMetadata]
    private var batches: [[URL]] = []
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(_ values: [URL: NikonMetadata]) { self.values = values }

    func readMetadata(for files: [URL]) async -> [URL: NikonMetadata] {
        let normalized = files.map { $0.resolvingSymlinksInPath() }
        batches.append(normalized)
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
        return Dictionary(uniqueKeysWithValues: normalized.compactMap { url in values[url].map { (url, $0) } })
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func readBatches() -> [[URL]] { batches }
}

private actor M6CopyPersistence: CopyStatePersisting {
    private var touches = 0

    func createSession(for plan: ImportPlan, destination: URL) throws -> CopySessionRecord {
        touches += 1
        throw CopyInterruptionReason.destinationWriteFailure
    }
    func loadSession(id: String) -> CopySessionRecord? { touches += 1; return nil }
    func loadRecoverableSessions() -> [CopySessionRecord] { touches += 1; return [] }
    func loadCheckpoint(attemptID: String) -> CopyCheckpoint? { touches += 1; return nil }
    func saveCheckpoint(_ checkpoint: CopyCheckpoint) { touches += 1 }
    func transitionAttempt(id: String, status: ImportAttemptStatus, checksum: String?, error: CopyInterruptionReason?) { touches += 1 }
    func transitionSession(id: String, status: ImportSessionStatus) { touches += 1 }
    func discardSession(id: String) { touches += 1 }
    func touchCount() -> Int { touches }
}

private actor M6EjectPersistence: EjectStatePersisting {
    private var touches = 0

    func recordEjectAttempt(_ attempt: EjectAttemptRecord) { touches += 1 }
    func latestEjectAttempt(sessionID: String) -> EjectAttemptRecord? { touches += 1; return nil }
    func completedSessionsNeedingEjectResolution() -> [(CopySessionRecord, EjectAttemptRecord?)] { touches += 1; return [] }
    func legacyCompletedSessionsNeedingManualResolution() -> [CopySessionRecord] { touches += 1; return [] }
    func latestResolvedCompletedSession() -> (CopySessionRecord, EjectAttemptRecord)? { touches += 1; return nil }
    func touchCount() -> Int { touches }
}

private actor M6Ejector: SafeEjecting {
    private var calls = 0
    func eject(_ expected: MountedVolume) -> EjectExecution {
        calls += 1
        return EjectExecution(unmountResult: .succeeded, ejectResult: .succeeded, deviceEvidence: "fixture")
    }
    func callCount() -> Int { calls }
}

private struct M6Capacity: DestinationCapacityChecking {
    func availableBytes(at url: URL) throws -> Int64 { .max }
}

private struct M6Fixture {
    let root: URL
    let destinationRoot: URL
    let volumeA: MountedVolume
    let volumeB: MountedVolume
    let volumeC: MountedVolume
    let fileA: URL
    let fileB: URL
    let fileC: URL
    let metadata: [URL: NikonMetadata]

    init() throws {
        let fixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NikonCardImporter-M6-\(UUID().uuidString)", isDirectory: true)
        let fixtureDestination = fixtureRoot.appendingPathComponent("Destination", isDirectory: true)

        func makeCard(root: URL, _ directory: String, fileName: String) throws -> (MountedVolume, URL) {
            let mount = root.appendingPathComponent(directory, isDirectory: true)
            let dcim = mount.appendingPathComponent("DCIM/100NIKON", isDirectory: true)
            try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
            let file = dcim.appendingPathComponent(fileName)
            try Data([1, 2, 3]).write(to: file)
            let suffix = directory.lowercased().replacingOccurrences(of: "card", with: "")
            return (MountedVolume(id: "volume-\(suffix)", name: "NIKON Z 8", mountURL: mount), file)
        }

        let a = try makeCard(root: fixtureRoot, "CardA", fileName: "A.JPG")
        let b = try makeCard(root: fixtureRoot, "CardB", fileName: "B.JPG")
        let c = try makeCard(root: fixtureRoot, "CardC", fileName: "C.JPG")

        let values = Dictionary(uniqueKeysWithValues: [a.1, b.1, c.1].enumerated().map { index, file in
            let value = NikonMetadata(
                fileType: "JPEG",
                cameraModel: "Nikon Z 8",
                cameraSerialNumber: "serial-\(index)",
                shutterCount: Int64(index + 1),
                captureTimestamp: "2026:07:28 12:00:0\(index)",
                captureSubseconds: "00",
                colorSpace: nil,
                pictureControlName: nil,
                flash: NikonFlashMetadata()
            )
            return (file.resolvingSymlinksInPath(), value)
        })

        root = fixtureRoot
        destinationRoot = fixtureDestination
        (volumeA, fileA) = a
        (volumeB, fileB) = b
        (volumeC, fileC) = c
        metadata = values
    }

    @MainActor
    func model(
        provider: M6Volumes,
        metadata: any NikonMetadataReading,
        history: M6History,
        copyEngine: RecoverableCopyEngine? = nil,
        ejectPersistence: (any EjectStatePersisting)? = nil,
        ejector: (any SafeEjecting)? = nil,
        initialState: ImportDashboardModel.State = .waitingForCard,
        initialVolume: MountedVolume? = nil
    ) -> ImportDashboardModel {
        ImportDashboardModel(
            monitor: CardMonitor(provider: provider),
            scanner: CardScanner(metadataReader: metadata),
            planner: ImportPlanner(history: history, destinationRoot: destinationRoot),
            seeder: nil,
            tempRoot: destinationRoot,
            copyEngine: copyEngine,
            ejectPersistence: ejectPersistence,
            ejector: ejector,
            capacityChecker: M6Capacity(),
            initialState: initialState,
            initialVolume: initialVolume
        )
    }

    func session(source: MountedVolume) -> CopySessionRecord {
        CopySessionRecord(
            id: "recoverable-session",
            sourceVolumeID: source.id,
            sourceVolumeName: source.name,
            sourceMountURL: source.mountURL,
            sourceMountPathWasRecorded: true,
            destinationURL: destinationRoot.appendingPathComponent("Session", isDirectory: true),
            status: .recoverable,
            finalizedAt: nil,
            skippedFiles: 0,
            attempts: []
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
