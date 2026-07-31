import Foundation
import SQLite3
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

    @Test
    func mountedVolumeObservationSuppressesInitialAndDuplicateNotifications() {
        let first = MountedVolume(id: "first", name: "NIKON Z 8", mountURL: URL(fileURLWithPath: "/Volumes/NIKON Z 8"))
        let second = MountedVolume(id: "second", name: "NIKON Z50_2", mountURL: URL(fileURLWithPath: "/Volumes/NIKON Z50_2"))
        var observation = MountedVolumeObservationState()

        #expect(observation.newlyMountedVolumes(in: [first], notificationsEnabled: false).isEmpty)
        #expect(observation.newlyMountedVolumes(in: [first], notificationsEnabled: true).isEmpty)
        #expect(observation.newlyMountedVolumes(in: [first, second], notificationsEnabled: true) == [second])
        #expect(observation.newlyMountedVolumes(in: [first, second], notificationsEnabled: true).isEmpty)
        #expect(observation.newlyMountedVolumes(in: [first], notificationsEnabled: true).isEmpty)
        #expect(observation.newlyMountedVolumes(in: [first, second], notificationsEnabled: true) == [second])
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

    @Test
    func sourceExtensionCanonicalizesHighEfficiencyNEFIdentity() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let nefURL = root.appendingPathComponent("high-efficiency.NeF")
        try Data("nef".utf8).write(to: nefURL)
        let metadata = fixtureMetadata(fileType: "NRW", shutter: 81)
        let file = ScannedFile(sourceURL: nefURL, dcimRelativePath: "100NIKON/high-efficiency.NeF", byteCount: 3, metadata: metadata)
        let canonicalIdentity = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 81, fileType: "NEF")
        let scan = CardScan(
            volume: MountedVolume(id: "card", name: "NIKON", mountURL: root),
            dcimURL: root,
            files: [file]
        )

        let plan = try await ImportPlanner(
            history: FixtureHistory(completed: [canonicalIdentity]),
            destinationRoot: root.appendingPathComponent("TEMP")
        ).makePlan(from: scan)

        #expect(file.metadata?.fileType == "NRW")
        #expect(file.workflowFileType == "NEF")
        #expect(file.fileType == "NEF")
        #expect(file.requiresNEFMetadata)
        #expect(plan.previouslyImportedCount == 1)

        let actualNRW = ScannedFile(
            sourceURL: root.appendingPathComponent("compact.NRW"),
            dcimRelativePath: "100NIKON/compact.NRW",
            byteCount: 1,
            metadata: fixtureMetadata(fileType: "NEF", shutter: 82)
        )
        #expect(actualNRW.workflowFileType == "NRW")
        #expect(actualNRW.fileType == "NRW")
        #expect(!actualNRW.requiresNEFMetadata)
    }

    @Test
    func fallbackIdentityAlsoUsesCanonicalNEFExtension() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("fallback.NEF")
        try Data("fallback".utf8).write(to: source)
        let metadata = NikonMetadata(
            fileType: "NRW",
            cameraModel: "NIKON Z 8",
            cameraSerialNumber: nil,
            shutterCount: nil,
            captureTimestamp: "2026:07:28 11:00:00",
            captureSubseconds: "01",
            colorSpace: "sRGB",
            pictureControlName: "Neutral",
            flash: NikonFlashMetadata()
        )
        let key = FallbackCaptureKey(
            captureTimestamp: "2026:07:28 11:00:00",
            captureSubseconds: "01",
            fileType: "NEF",
            byteCount: 8
        )
        let history = FixtureHistory(candidates: [
            key: [HistoricalAsset(primaryIdentity: nil, fallbackKey: key, sha256: "matching-sha")]
        ])
        let file = ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/fallback.NEF", byteCount: 8, metadata: metadata)
        let scan = CardScan(
            volume: MountedVolume(id: "card", name: "NIKON", mountURL: root),
            dcimURL: root,
            files: [file]
        )

        let plan = try await ImportPlanner(
            history: history,
            checksumCalculator: FixtureChecksum(value: "matching-sha"),
            destinationRoot: root.appendingPathComponent("TEMP")
        ).makePlan(from: scan)

        #expect(plan.previouslyImportedCount == 1)
        #expect(plan.destinationPreview == nil)
    }
}

struct CanonicalNEFWorkflowRegressionTests {
    @Test
    func copyAndMetadataPipelineProcessNEFDescribedByExifToolAsNRW() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("Card/DCIM/100NIKON", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let source = card.appendingPathComponent("high-efficiency.NEF")
        try Data("verified high efficiency nef".utf8).write(to: source)
        let metadata = fixtureMetadata(fileType: "NRW", shutter: 91)
        let file = ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/high-efficiency.NEF", byteCount: 28, metadata: metadata)
        let volume = MountedVolume(id: "fixture-card", name: "NIKON Z8", mountURL: root.appendingPathComponent("Card"))
        let scan = CardScan(volume: volume, dcimURL: card.deletingLastPathComponent(), files: [file])
        let destination = root.appendingPathComponent("Acceptance/session", isDirectory: true)
        let plan = ImportPlan(
            scan: scan,
            items: [PlannedImportItem(file: file, disposition: .new, attentionReason: nil)],
            requiredBytes: ImportPlan.estimatedRequiredBytes(for: [file]),
            destinationPreview: destination
        )
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))

        let copyResult = try await RecoverableCopyEngine(
            persistence: history,
            capacityChecker: FixedCapacity()
        ).start(plan: plan, control: CopyControl()) { _ in }
        guard case let .completed(copied) = copyResult else {
            Issue.record("Expected verified copy")
            return
        }

        let copiedAttempt = try #require(copied.attempts.first)
        #expect(copied.status == .awaitingMetadata)
        #expect(copiedAttempt.item.file.workflowFileType == "NEF")
        #expect(copiedAttempt.status == .copyVerified)
        #expect(copied.requiredNEFMetadataAttempts.count == 1)
        #expect(!copied.requiredNEFMetadataIsComplete)

        let provider = NRWMetadataProvider(metadata: metadata)
        let progress = MetadataProgressRecorder()
        let pipeline = NEFMetadataPipeline(
            reader: provider,
            writer: LightroomXMPWriter(extractor: provider),
            persistence: history
        )
        let metadataResult = try await pipeline.process(sessionID: copied.id) { value in
            await progress.record(value)
        }
        guard case let .completed(processed) = metadataResult else {
            Issue.record("Expected metadata completion")
            return
        }

        let processedAttempt = try #require(processed.attempts.first)
        let outcome = try #require(try await history.loadMetadataOutcome(attemptID: processedAttempt.id))
        let sidecar = try #require(outcome.sidecarURL)
        let xmp = try String(contentsOf: sidecar, encoding: .utf8)
        #expect(processedAttempt.status == .complete)
        #expect(processed.requiredNEFMetadataIsComplete)
        #expect(outcome.status == .complete)
        #expect(outcome.sidecarForExtension == "NEF")
        #expect(!xmp.contains("xmp:Label"))
        #expect(!xmp.contains("LabelColor"))
        #expect(xmp.contains("SidecarForExtension=\"NEF\"") || xmp.contains("SidecarForExtension='NEF'"))
        #expect(await provider.reportedFileTypes() == ["NRW"])
        #expect(await progress.values().last?.totalFiles == 1)
        #expect(await progress.values().last?.completedFiles == 1)

        let canonical = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 91, fileType: "NEF")
        let descriptive = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 91, fileType: "NRW")
        #expect(try await history.containsCompleted(canonical))
        #expect(!(try await history.containsCompleted(descriptive)))
        #expect(try await history.finalizeSession(id: processed.id).finalizedAt != nil)
    }

    @Test
    func sqliteFinalizerRejectsNEFPathEvenWhenStoredTypeIsNRW() async throws {
        let fixture = try CopyFixture(fileType: "NEF", bytes: 17)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let attempt = try #require(session.attempts.first)
        try await fixture.history.transitionAttempt(id: attempt.id, status: .complete, checksum: "fixture-sha", error: nil)
        try updateStoredFileType(to: "NRW", attemptID: attempt.id, databaseURL: fixture.root.appendingPathComponent("history.sqlite"))

        await #expect(throws: ImportHistoryError.self) {
            try await fixture.history.finalizeSession(id: session.id)
        }
        #expect(try await fixture.history.loadSession(id: session.id)?.finalizedAt == nil)
    }

    @Test
    func actualNRWDoesNotAcquireNEFSidecarRequirement() async throws {
        let fixture = try CopyFixture(fileType: "NRW", bytes: 11)
        defer { fixture.remove() }
        let copyResult = try await RecoverableCopyEngine(
            persistence: fixture.history,
            capacityChecker: FixedCapacity()
        ).start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(copied) = copyResult else {
            Issue.record("Expected NRW copy completion")
            return
        }

        #expect(copied.attempts.first?.item.file.workflowFileType == "NRW")
        #expect(copied.attempts.first?.status == .complete)
        #expect(copied.requiredNEFMetadataAttempts.isEmpty)
        #expect(try await fixture.history.finalizeSession(id: copied.id).finalizedAt != nil)
    }

    @Test
    func metadataPipelineMakesUnprocessableRequiredNEFRecoverable() async throws {
        let fixture = try CopyFixture(fileType: "NEF", bytes: 9)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let provider = NRWMetadataProvider(metadata: fixtureMetadata(fileType: "NRW", shutter: 42))
        let pipeline = NEFMetadataPipeline(reader: provider, writer: LightroomXMPWriter(extractor: provider), persistence: fixture.history)

        let result = try await pipeline.process(sessionID: session.id) { _ in }

        guard case let .recoverable(recovered, outcome) = result else {
            Issue.record("Expected metadata recovery")
            return
        }
        #expect(recovered.status == .metadataRecoverable)
        #expect(recovered.attempts.first?.status == .metadataRecoverable)
        #expect(outcome.failureStage == .persistence)
        #expect(outcome.lastError?.contains("not in a processable metadata state") == true)
        #expect(await provider.requestedFiles().isEmpty)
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

struct RecoverableCopyEngineTests {
    @Test
    func rejectsEmptyPlanWithoutCreatingDestination() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 12)
        defer { fixture.remove() }
        let emptyPlan = ImportPlan(scan: fixture.plan.scan, items: [], requiredBytes: 0, destinationPreview: fixture.destination)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity())

        await #expect(throws: CopyInterruptionReason.self) {
            try await engine.start(plan: emptyPlan, control: CopyControl()) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    @Test
    func preservesRelativePathUsesPartialThenAtomicRenameAndCompletesJPEG() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 19)
        defer { fixture.remove() }
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let result = try await engine.start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(session) = result, let attempt = session.attempts.first else {
            Issue.record("Expected a completed copy session")
            return
        }

        #expect(attempt.destinationURL.path.hasSuffix("100NIKON/NESTED/fixture.JPG"))
        #expect(FileManager.default.fileExists(atPath: attempt.destinationURL.path))
        #expect(!FileManager.default.fileExists(atPath: attempt.partialURL.path))
        #expect(try Data(contentsOf: attempt.destinationURL) == Data(contentsOf: fixture.source))
        #expect(attempt.status == .complete)
        #expect(try await fixture.history.containsCompleted(fixture.primaryIdentity))
    }

    @Test
    func pauseCreatesDurableCheckpointResumeFinishesAndClosesHandles() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 31)
        defer { fixture.remove() }
        let control = CopyControl()
        await control.requestPause()
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 5)

        let paused = try await engine.start(plan: fixture.plan, control: control) { _ in }
        guard case let .paused(session, reason) = paused, let attempt = session.attempts.first else {
            Issue.record("Expected a paused session")
            return
        }
        #expect(reason == .paused)
        let checkpoint = try await fixture.history.loadCheckpoint(attemptID: attempt.id)
        #expect(checkpoint?.copiedBytes == 5)
        let writableHandle = try FileHandle(forWritingTo: attempt.partialURL)
        try writableHandle.close()

        let resumed = try await engine.resume(sessionID: session.id, sourceVolume: fixture.plan.scan.volume, control: control) { _ in }
        guard case let .completed(completed) = resumed else {
            Issue.record("Expected resumed session to complete")
            return
        }
        #expect(completed.attempts.first?.status == .complete)
        #expect(try Data(contentsOf: completed.attempts[0].destinationURL) == Data(contentsOf: fixture.source))
    }

    @Test
    func cancellationPreservesRecoverablePartialAndReleasesIt() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 23)
        defer { fixture.remove() }
        let control = CopyControl()
        await control.requestCancel()
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let result = try await engine.start(plan: fixture.plan, control: control) { _ in }
        guard case let .recoverable(session, reason) = result, let attempt = session.attempts.first else {
            Issue.record("Expected cancelled work to be recoverable")
            return
        }
        #expect(reason == .cancelled)
        #expect(FileManager.default.fileExists(atPath: attempt.partialURL.path))
        let handle = try FileHandle(forWritingTo: attempt.partialURL)
        try handle.close()
    }

    @Test
    func discardFinalizesParentSessionAndIsNotRediscoveredAfterRelaunch() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 23)
        defer { fixture.remove() }
        let control = CopyControl()
        await control.requestCancel()
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let result = try await engine.start(plan: fixture.plan, control: control) { _ in }
        guard case let .recoverable(session, _) = result, let partial = session.attempts.first?.partialURL else {
            Issue.record("Expected a recoverable session before discard")
            return
        }
        #expect(FileManager.default.fileExists(atPath: partial.path))

        try await engine.discard(session)

        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(try await engine.recoverableSessions().isEmpty)
        let finalized = try await fixture.history.loadSession(id: session.id)
        #expect(finalized?.status == .discarded)
        #expect(finalized?.attempts.isEmpty == true)
    }

    @Test(arguments: [
        FailureScenario(point: .sourceRead, threshold: 4, expected: .sourceReadFailure),
        FailureScenario(point: .destinationWrite, threshold: 4, expected: .destinationWriteFailure),
        FailureScenario(point: .verification, threshold: 0, expected: .checksumMismatch)
    ])
    func injectedFailuresRemainRecoverable(scenario: FailureScenario) async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 17)
        defer { fixture.remove() }
        let engine = RecoverableCopyEngine(
            persistence: fixture.history,
            capacityChecker: FixedCapacity(),
            failureInjector: ThresholdFailure(point: scenario.point, threshold: scenario.threshold),
            chunkSize: 4
        )

        let result = try await engine.start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .recoverable(session, reason) = result, let attempt = session.attempts.first else {
            Issue.record("Expected recoverable injected failure")
            return
        }
        #expect(reason == scenario.expected)
        #expect(attempt.status == .recoverable)
        #expect(FileManager.default.fileExists(atPath: attempt.partialURL.path))
        #expect(!FileManager.default.fileExists(atPath: attempt.destinationURL.path))
    }

    @Test
    func refusesUnrelatedDestinationCollisionWithoutOverwriting() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 15)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let finalURL = try #require(session.attempts.first?.destinationURL)
        let unrelated = Data("unrelated".utf8)
        try FileManager.default.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try unrelated.write(to: finalURL)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let result = try await engine.resume(sessionID: session.id, sourceVolume: fixture.plan.scan.volume, control: CopyControl()) { _ in }
        guard case let .recoverable(_, reason) = result else {
            Issue.record("Expected collision recovery state")
            return
        }
        #expect(reason == .destinationCollision)
        #expect(try Data(contentsOf: finalURL) == unrelated)
    }

    @Test
    func copyAgainIsAuditedAndNEFStopsAtCopyVerified() async throws {
        let fixture = try CopyFixture(fileType: "NEF", bytes: 21, disposition: .copyAgain)
        defer { fixture.remove() }
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let result = try await engine.start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(session) = result, let attempt = session.attempts.first else {
            Issue.record("Expected NEF original copy to finish")
            return
        }
        #expect(session.status == .awaitingMetadata)
        #expect(attempt.item.disposition == .copyAgain)
        #expect(attempt.status == .copyVerified)
        #expect(attempt.finalSHA256 != nil)
        #expect(!(try await fixture.history.containsCompleted(fixture.primaryIdentity)))
    }

    @Test
    func resumeRejectsDifferentCardIdentity() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 11)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity())

        await #expect(throws: CopyInterruptionReason.self) {
            let differentVolume = MountedVolume(id: "different-card", name: "NIKON", mountURL: fixture.plan.scan.volume.mountURL)
            _ = try await engine.resume(sessionID: session.id, sourceVolume: differentVolume, control: CopyControl()) { _ in }
        }
    }

    @Test
    func resumeRejectsMissingSourceEvenWhenVolumeIdentityMatches() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 11)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        try FileManager.default.removeItem(at: fixture.source)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity())

        await #expect(throws: CopyInterruptionReason.self) {
            try await engine.resume(sessionID: session.id, sourceVolume: fixture.plan.scan.volume, control: CopyControl()) { _ in }
        }
    }

    @Test
    @MainActor
    func pausedStateRefreshDisablesResumeAfterCardRemoval() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 11)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity())
        let model = ImportDashboardModel(
            monitor: CardMonitor(provider: FixtureVolumeProvider(volumes: [])),
            scanner: CardScanner(metadataReader: RecordingMetadataReader(metadata: [:])),
            planner: ImportPlanner(history: fixture.history, destinationRoot: fixture.root),
            seeder: nil,
            tempRoot: fixture.root,
            copyEngine: engine,
            capacityChecker: FixedCapacity(),
            initialState: .paused(session, .paused),
            initialVolume: fixture.plan.scan.volume
        )

        #expect(model.canResume(session))
        await model.refreshCardAvailability()
        #expect(!model.canResume(session))
        guard case .paused = model.state else {
            Issue.record("Card availability refresh should preserve the paused recovery screen")
            return
        }
    }

    @Test
    func relaunchDiscoveryResumesUncheckpointedPartialFromZero() async throws {
        let fixture = try CopyFixture(fileType: "JPG", bytes: 18)
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let partial = try #require(session.attempts.first?.partialURL)
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 255, count: 12).write(to: partial)
        let engine = RecoverableCopyEngine(persistence: fixture.history, capacityChecker: FixedCapacity(), chunkSize: 4)

        let recovered = try await engine.recoverableSessions()
        #expect(recovered.map(\.id) == [session.id])
        let result = try await engine.resume(sessionID: session.id, sourceVolume: fixture.plan.scan.volume, control: CopyControl()) { _ in }
        guard case let .completed(completed) = result else {
            Issue.record("Expected recovered session to complete")
            return
        }
        #expect(try Data(contentsOf: completed.attempts[0].destinationURL) == Data(contentsOf: fixture.source))
    }
}

struct FailureScenario: Sendable {
    let point: CopyFailurePoint
    let threshold: Int64
    let expected: CopyInterruptionReason
}

private struct ThresholdFailure: CopyFailureInjecting {
    let point: CopyFailurePoint
    let threshold: Int64

    func shouldFail(at point: CopyFailurePoint, copiedBytes: Int64) -> Bool {
        self.point == point && copiedBytes >= threshold
    }
}

private struct FixedCapacity: DestinationCapacityChecking {
    func availableBytes(at url: URL) throws -> Int64 { .max }
}

private struct CopyFixture {
    let root: URL
    let source: URL
    let destination: URL
    let plan: ImportPlan
    let history: SQLiteImportHistory
    let primaryIdentity: PrimaryCaptureIdentity
    let volumeID = "fixture-nikon-card"

    init(fileType: String, bytes: Int, disposition: ImportDisposition = .new) throws {
        root = try makeTemporaryDirectory()
        let card = root.appendingPathComponent("Card", isDirectory: true)
        let folder = card.appendingPathComponent("DCIM/100NIKON/NESTED", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        source = folder.appendingPathComponent("fixture.\(fileType)")
        try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: source)
        destination = root.appendingPathComponent("TEMP/2026-07-27", isDirectory: true)
        primaryIdentity = PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 42, fileType: fileType)
        let metadata = fixtureMetadata(fileType: fileType, shutter: 42)
        let file = ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/NESTED/fixture.\(fileType)", byteCount: Int64(bytes), metadata: metadata)
        let volume = MountedVolume(id: volumeID, name: "NIKON Z8", mountURL: card)
        let scan = CardScan(volume: volume, dcimURL: card.appendingPathComponent("DCIM"), files: [file])
        let item = PlannedImportItem(file: file, disposition: disposition, attentionReason: nil)
        plan = ImportPlan(scan: scan, items: [item], requiredBytes: ImportPlan.estimatedRequiredBytes(for: [file]), destinationPreview: destination)
        history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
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

private actor NRWMetadataProvider: NikonMetadataReading, EmbeddedXMPExtracting {
    private let metadata: NikonMetadata
    private var files: [URL] = []

    init(metadata: NikonMetadata) { self.metadata = metadata }

    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] {
        self.files.append(contentsOf: files.map(\.standardizedFileURL))
        return Dictionary(uniqueKeysWithValues: files.map { ($0.standardizedFileURL, metadata) })
    }

    func extractEmbeddedXMP(from nefURL: URL) -> Data? { nil }

    func requestedFiles() -> [URL] { files }
    func reportedFileTypes() -> [String] { files.map { _ in metadata.fileType } }
}

private actor MetadataProgressRecorder {
    private var recorded: [MetadataProgress] = []
    func record(_ progress: MetadataProgress) { recorded.append(progress) }
    func values() -> [MetadataProgress] { recorded }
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

private func updateStoredFileType(to fileType: String, attemptID: String, databaseURL: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
        throw NSError(domain: "CanonicalNEFWorkflowRegressionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not open fixture database"])
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "UPDATE import_attempts SET file_type=? WHERE id=?;", -1, &statement, nil) == SQLITE_OK, let statement else {
        throw NSError(domain: "CanonicalNEFWorkflowRegressionTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not prepare fixture mutation"])
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(statement, 1, fileType, -1, transient)
    sqlite3_bind_text(statement, 2, attemptID, -1, transient)
    guard sqlite3_step(statement) == SQLITE_DONE else {
        throw NSError(domain: "CanonicalNEFWorkflowRegressionTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not mutate fixture row"])
    }
}
