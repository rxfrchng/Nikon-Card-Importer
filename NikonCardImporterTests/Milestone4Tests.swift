import Foundation
import SQLite3
import Testing
@testable import NikonCardImporter

struct SafeEjectorMilestone4Tests {
    @Test
    func validatesExactIdentityAndMountBeforeDiskArbitration() async throws {
        let expected = m4Volume(id: "card-a", name: "NIKON Z8", path: "/Volumes/NIKON")
        let service = M4DiskService(result: .success(m4EjectSuccess))

        let wrongIdentity = SafeEjector(volumes: M4Volumes([m4Volume(id: "card-b", name: expected.name, path: expected.mountURL.path)]), diskArbitration: service)
        await #expect(throws: SafeEjectError.self) { try await wrongIdentity.eject(expected) }
        #expect(await service.calls == 0)

        let wrongMount = SafeEjector(volumes: M4Volumes([m4Volume(id: expected.id, name: expected.name, path: "/Volumes/CHANGED")]), diskArbitration: service)
        await #expect(throws: SafeEjectError.self) { try await wrongMount.eject(expected) }
        #expect(await service.calls == 0)
    }

    @Test
    func alreadyRemovedIsNonfatalAndNeverChoosesAnotherDevice() async throws {
        let expected = m4Volume(id: "gone", name: "NIKON Z8", path: "/Volumes/NIKON")
        let service = M4DiskService(result: .success(m4EjectSuccess))
        let ejector = SafeEjector(volumes: M4Volumes([m4Volume(id: "other", name: "BACKUP", path: "/Volumes/BACKUP")]), diskArbitration: service)

        let result = try await ejector.eject(expected)

        #expect(result.ejectResult == .alreadyRemoved)
        #expect(await service.calls == 0)
    }

    @Test(arguments: [
        M4DiskScenario.success,
        .unmountFailure,
        .ejectFailure,
        .timeout,
        .cancelled
    ])
    func diskArbitrationCallbackOutcomesArePropagated(scenario: M4DiskScenario) async throws {
        let volume = m4Volume()
        let service = M4DiskService(result: scenario.result)
        let ejector = SafeEjector(volumes: M4Volumes([volume]), diskArbitration: service)

        if scenario == .success {
            #expect(try await ejector.eject(volume) == m4EjectSuccess)
        } else {
            await #expect(throws: SafeEjectError.self) { try await ejector.eject(volume) }
        }
        #expect(await service.calls == 1)
    }

    @Test
    func cancelBeforeContinuationInstallationCannotOrphanRun() async throws {
        let driver = M4CallbackDriver()
        let operation = try DiskArbitrationOperation(driver: driver, timeout: .seconds(60))
        operation.cancel()

        await #expect(throws: SafeEjectError.self) { try await operation.run() }
        #expect(driver.unmountStarts == 0)
        #expect(driver.ejectStarts == 0)
        #expect(driver.invalidations == 1)
    }

    @Test
    func timeoutDuringUnmountSuppressesLateSuccessfulCallback() async throws {
        let driver = M4CallbackDriver()
        let operation = try DiskArbitrationOperation(driver: driver, timeout: .seconds(60))
        let task = Task { try await operation.run() }
        await m4Wait { driver.unmountStarts == 1 }

        operation.timeOut()
        await #expect(throws: SafeEjectError.self) { try await task.value }
        driver.completeUnmount(.success(()))

        #expect(driver.ejectStarts == 0)
        #expect(driver.invalidations == 1)
    }

    @Test
    func duplicateAndLateCallbacksCannotCompleteTwiceOrStartAnotherPhase() async throws {
        let driver = M4CallbackDriver()
        let operation = try DiskArbitrationOperation(driver: driver, timeout: .seconds(60))
        let task = Task { try await operation.run() }
        await m4Wait { driver.unmountStarts == 1 }
        driver.completeUnmount(.success(()))
        await m4Wait { driver.ejectStarts == 1 }
        driver.completeUnmount(.success(()))
        driver.completeEject(.success(()))
        let result = try await task.value
        driver.completeEject(.failure(.ejectFailed("late")))

        #expect(result == m4EjectSuccess)
        #expect(driver.unmountStarts == 1)
        #expect(driver.ejectStarts == 1)
        #expect(driver.invalidations == 1)
    }

    @Test
    func successfulCallbacksOrderUnmountBeforeEject() async throws {
        let driver = M4CallbackDriver()
        let operation = try DiskArbitrationOperation(driver: driver, timeout: .seconds(60))
        let task = Task { try await operation.run() }
        await m4Wait { driver.unmountStarts == 1 }
        #expect(driver.events == ["unmount"])
        driver.completeUnmount(.success(()))
        await m4Wait { driver.ejectStarts == 1 }
        #expect(driver.events == ["unmount", "eject"])
        driver.completeEject(.success(()))
        #expect(try await task.value == m4EjectSuccess)
    }
}

struct Milestone4PersistenceTests {
    @Test
    func finalizationIsAuthoritativeAndEjectFailureDoesNotRollItBack() async throws {
        let fixture = try M4CopyFixture()
        defer { fixture.remove() }
        let result = try await RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()).start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(copied) = result else { Issue.record("Expected copied session"); return }
        #expect(copied.finalizedAt == nil)
        #expect(try await fixture.history.sessionsAwaitingFinalization().map(\.id) == [copied.id])

        let finalized = try await fixture.history.finalizeSession(id: copied.id)
        #expect(finalized.finalizedAt != nil)
        let failed = EjectAttemptRecord(id: UUID().uuidString, sessionID: finalized.id, sourceVolumeID: finalized.sourceVolumeID, sourceVolumeName: finalized.sourceVolumeName, mountURL: finalized.sourceMountURL, deviceEvidence: "disk9", mode: .automatic, attemptedAt: Date(), unmountResult: .succeeded, ejectResult: .failed, errorCode: "ejectFailed", errorMessage: "busy")
        try await fixture.history.recordEjectAttempt(failed)

        #expect(try await fixture.history.loadSession(id: finalized.id)?.finalizedAt != nil)
        let restored = try #require(try await fixture.history.latestEjectAttempt(sessionID: finalized.id))
        #expect(restored.id == failed.id)
        #expect(restored.ejectResult == .failed)
        #expect(restored.errorCode == "ejectFailed")
        #expect(try await fixture.history.completedSessionsNeedingEjectResolution().first?.0.id == finalized.id)
    }

    @Test
    func historySearchFiltersCopyAgainAndForgetNeverTouchesFiles() async throws {
        let fixture = try M4CopyFixture(disposition: .copyAgain)
        defer { fixture.remove() }
        let result = try await RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()).start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(session) = result else { Issue.record("Expected completed copy"); return }
        _ = try await fixture.history.finalizeSession(id: session.id)
        let destination = try #require(session.attempts.first?.destinationURL)
        let originalBefore = try Data(contentsOf: destination)

        let records = try await fixture.history.historyRecords(search: "3001234", filter: .copyAgain)
        #expect(records.count == 1)
        try await fixture.history.forgetHistory(recordIDs: Set(records.map(\.id)))

        #expect(try await fixture.history.historyRecords(search: "", filter: .all).isEmpty)
        #expect(try Data(contentsOf: destination) == originalBefore)
    }

    @Test
    func forgettingActiveWorkIsRejected() async throws {
        let fixture = try M4CopyFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
        let session = try await fixture.history.createSession(for: fixture.plan, destination: fixture.destination)
        let records = try await fixture.history.historyRecords(search: "", filter: .incomplete)
        #expect(records.count == 1)
        await #expect(throws: HistoryForgetError.self) {
            try await fixture.history.forgetHistory(recordIDs: [records[0].id])
        }
        #expect(try await fixture.history.loadSession(id: session.id) != nil)
    }

    @Test
    func ejectAttemptsRestoreRetryAndFinishWithoutEjectAudit() async throws {
        let fixture = try M4CopyFixture()
        defer { fixture.remove() }
        let result = try await RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()).start(plan: fixture.plan, control: CopyControl()) { _ in }
        guard case let .completed(session) = result else { return }
        let finalized = try await fixture.history.finalizeSession(id: session.id)
        let finish = EjectAttemptRecord(id: UUID().uuidString, sessionID: finalized.id, sourceVolumeID: finalized.sourceVolumeID, sourceVolumeName: finalized.sourceVolumeName, mountURL: finalized.sourceMountURL, deviceEvidence: nil, mode: .automatic, attemptedAt: Date(), unmountResult: .finishedWithoutEjecting, ejectResult: .finishedWithoutEjecting, errorCode: nil, errorMessage: nil)
        try await fixture.history.recordEjectAttempt(finish)

        #expect(try await fixture.history.latestEjectAttempt(sessionID: finalized.id)?.ejectResult == .finishedWithoutEjecting)
        #expect(try await fixture.history.completedSessionsNeedingEjectResolution().isEmpty)
    }
}

struct Milestone4ReconciliationTests {
    @Test
    func reconciliationIsIdempotentAndIncompleteNEFRemainsVisibleAndIneligible() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("TEMP/2026-07-28/100NIKON", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let jpg = temp.appendingPathComponent("good.JPG"); try Data("jpg".utf8).write(to: jpg)
        let nef = temp.appendingPathComponent("incomplete.NEF"); try Data("nef".utf8).write(to: nef)
        let metadata = M4Metadata(values: [jpg.standardizedFileURL: m4Metadata(type: "JPG", shutter: 1), nef.standardizedFileURL: m4Metadata(type: "NEF", shutter: 2)])
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let seeder = HistorySeeder(history: history, metadataReader: metadata)

        let first = try await seeder.reconcile(from: root.appendingPathComponent("TEMP"))
        let second = try await seeder.reconcile(from: root.appendingPathComponent("TEMP"))

        #expect(first.assetsAccepted == 1)
        #expect(first.issues.count == 1)
        #expect(second.assetsAccepted == 1)
        #expect(try await history.historyRecords(search: "", filter: .seeded).count == 1)
        #expect(try await history.reconciliationIssues().first?.fileURL == nef)
        #expect(!(try await history.containsCompleted(PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 2, fileType: "NEF"))))
    }

    @Test
    func checksumFallbackReconciliationIsIdempotentAndStillRequiresChecksumEquality() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("TEMP/one", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let file = temp.appendingPathComponent("fallback.JPG"); try Data("fallback".utf8).write(to: file)
        let fallbackMetadata = NikonMetadata(fileType: "JPG", cameraModel: "NIKON Z 8", cameraSerialNumber: nil, shutterCount: nil, captureTimestamp: "2026:07:28 01:02:03", captureSubseconds: "45", colorSpace: "sRGB", pictureControlName: "Neutral", flash: NikonFlashMetadata())
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let seeder = HistorySeeder(history: history, metadataReader: M4Metadata(values: [file.standardizedFileURL: fallbackMetadata]), checksumCalculator: M4Checksum(value: "same"))

        _ = try await seeder.reconcile(from: root.appendingPathComponent("TEMP"))
        _ = try await seeder.reconcile(from: root.appendingPathComponent("TEMP"))

        #expect(try await history.historyRecords(search: "", filter: .seeded).count == 1)
        let scanned = ScannedFile(sourceURL: file, dcimRelativePath: "100NIKON/fallback.JPG", byteCount: 8, metadata: fallbackMetadata)
        let scan = CardScan(volume: m4Volume(path: root.appendingPathComponent("Card").path), dcimURL: root, files: [scanned])
        let matching = try await ImportPlanner(history: history, checksumCalculator: M4Checksum(value: "same"), destinationRoot: root).makePlan(from: scan)
        let different = try await ImportPlanner(history: history, checksumCalculator: M4Checksum(value: "different"), destinationRoot: root).makePlan(from: scan)
        #expect(matching.previouslyImportedCount == 1)
        #expect(different.newCount == 1)
    }

    @Test
    func historicalNEFWithoutSidecarIsSafelyProcessedAndBecomesEligible() async throws {
        let fixture = try M4HistoricalNEFFixture(name: "plain", metadata: m4Metadata(type: "NEF", shutter: 70))
        defer { fixture.remove() }
        let writer = LightroomXMPWriter(extractor: M4NoEmbeddedXMP())
        let report = try await HistorySeeder(history: fixture.history, metadataReader: fixture.reader, xmpWriter: writer).reconcile(from: fixture.tempRoot)

        #expect(report.assetsAccepted == 1)
        #expect(report.issues.isEmpty)
        #expect(try NEFSidecarResolver().owner(of: fixture.nef.deletingPathExtension().appendingPathExtension("xmp")) == "NEF")
        #expect(try await fixture.history.containsCompleted(PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 70, fileType: "NEF")))
    }

    @Test
    func historicalHIFSidecarIsInvariantAndNEFUsesQualifiedSidecar() async throws {
        let fixture = try M4HistoricalNEFFixture(name: "pair", metadata: m4Metadata(type: "NEF", shutter: 71), createHIF: true)
        defer { fixture.remove() }
        let hifSidecar = fixture.nef.deletingPathExtension().appendingPathExtension("xmp")
        let protected = m4OwnedPacket(owner: "HIF", extra: "xmp:Rating='4'")
        try protected.write(to: hifSidecar)

        let report = try await HistorySeeder(history: fixture.history, metadataReader: fixture.reader, xmpWriter: LightroomXMPWriter(extractor: M4NoEmbeddedXMP())).reconcile(from: fixture.tempRoot)

        #expect(report.assetsAccepted == 2)
        #expect(try Data(contentsOf: hifSidecar) == protected)
        let qualified = URL(fileURLWithPath: fixture.nef.deletingPathExtension().path + ".nef_xmp")
        #expect(try NEFSidecarResolver().owner(of: qualified) == "NEF")
    }

    @Test
    func historicalBT2100NEFReceivesHLGKeywordAndHDRActivation() async throws {
        let metadata = NikonMetadata(fileType: "NEF", cameraModel: "NIKON Z 8", cameraSerialNumber: "3001234", shutterCount: 72, captureTimestamp: "2026:07:28 00:00:00", captureSubseconds: "01", colorSpace: "BT.2100", pictureControlName: "Camera HLG Standard", flash: NikonFlashMetadata())
        let fixture = try M4HistoricalNEFFixture(name: "hlg", metadata: metadata)
        defer { fixture.remove() }

        let report = try await HistorySeeder(history: fixture.history, metadataReader: fixture.reader, xmpWriter: LightroomXMPWriter(extractor: M4NoEmbeddedXMP())).reconcile(from: fixture.tempRoot)
        let sidecar = fixture.nef.deletingPathExtension().appendingPathExtension("xmp")
        let text = try String(contentsOf: sidecar, encoding: .utf8)
        let document = try XMLDocument(data: Data(contentsOf: sidecar))

        #expect(report.assetsAccepted == 1)
        #expect(try XMPKeywordBag.values(in: document) == ["HLG"])
        #expect(text.contains("IsMergedHDR=\"True\"") || text.contains("IsMergedHDR='True'"))
        #expect(text.contains("HDREditMode=\"1\"") || text.contains("HDREditMode='1'"))
    }

    @Test(arguments: [XMPFailurePoint.write, .validation])
    func historicalNEFFailureRollsBackAndStaysAttention(point: XMPFailurePoint) async throws {
        let fixture = try M4HistoricalNEFFixture(name: "failure", metadata: m4Metadata(type: "NEF", shutter: 73))
        defer { fixture.remove() }
        let sidecar = fixture.nef.deletingPathExtension().appendingPathExtension("xmp")
        let existing = m4OwnedPacket(owner: "NEF", extra: "xmp:Rating='5'")
        try existing.write(to: sidecar)
        let writer = LightroomXMPWriter(extractor: M4NoEmbeddedXMP(), failures: M4XMPFailure(point: point))

        let report = try await HistorySeeder(history: fixture.history, metadataReader: fixture.reader, xmpWriter: writer).reconcile(from: fixture.tempRoot)

        #expect(report.assetsAccepted == 0)
        #expect(report.issues.count == 1)
        #expect(try Data(contentsOf: sidecar) == existing)
        #expect(!(try await fixture.history.containsCompleted(PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 73, fileType: "NEF"))))
    }

    @Test @MainActor
    func reconciliationMessagePersistsAndConcurrentStartIsSuppressed() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("TEMP/one", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: temp.appendingPathComponent("one.JPG"))
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let metadata = M4BlockingMetadata(value: m4Metadata(type: "JPG", shutter: 74))
        let seeder = HistorySeeder(history: history, metadataReader: metadata)
        let model = ImportDashboardModel(
            monitor: CardMonitor(provider: M4Volumes([])),
            scanner: CardScanner(metadataReader: M4Metadata(values: [:])),
            planner: ImportPlanner(history: history, destinationRoot: temp),
            seeder: seeder,
            tempRoot: root.appendingPathComponent("TEMP"),
            historyManager: history,
            capacityChecker: M4Capacity()
        )

        let first = Task { await model.reconcileHistory() }
        for _ in 0..<1_000 {
            if await metadata.callCount == 1 { break }
            await Task.yield()
        }

        #expect(await metadata.callCount == 1)
        #expect(model.isReconcilingHistory)
        await model.reconcileHistory()
        #expect(await metadata.callCount == 1)

        await metadata.release()
        await first.value

        #expect(!model.isReconcilingHistory)
        #expect(model.historyMessage == "Reconciled 1 assets; 0 need attention.")
        #expect(model.historyRecords.count == 1)
    }

    @Test @MainActor
    func successfulReconciliationClearsStaleHistoryAttentionState() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("TEMP", isDirectory: true)
        let folder = tempRoot.appendingPathComponent("one", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("one.JPG")
        try Data("fixture".utf8).write(to: file)
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let metadata = M4Metadata(values: [file.standardizedFileURL: m4Metadata(type: "JPG", shutter: 75)])
        let stale = ReconciliationIssue(id: "stale", fileURL: root.appendingPathComponent("stale.NEF"), message: "Stale issue")
        let model = ImportDashboardModel(
            monitor: CardMonitor(provider: M4Volumes([])),
            scanner: CardScanner(metadataReader: metadata),
            planner: ImportPlanner(history: history, destinationRoot: tempRoot),
            seeder: HistorySeeder(history: history, metadataReader: metadata),
            tempRoot: tempRoot,
            historyManager: history,
            capacityChecker: M4Capacity(),
            initialState: .historyNeedsAttention([stale])
        )

        await model.reconcileHistory()

        #expect(model.state == .waitingForCard)
        #expect(model.historyMessage == "Reconciled 1 assets; 0 need attention.")
    }

    @Test @MainActor
    func successfulReconciliationReplacesStaleAttentionWithCurrentIssues() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("TEMP", isDirectory: true)
        let folder = tempRoot.appendingPathComponent("one", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("unresolved.NEF")
        try Data("fixture".utf8).write(to: file)
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let metadata = M4Metadata(values: [file.standardizedFileURL: m4Metadata(type: "NEF", shutter: 76)])
        let stale = ReconciliationIssue(id: "stale", fileURL: root.appendingPathComponent("stale.NEF"), message: "Stale issue")
        let model = ImportDashboardModel(
            monitor: CardMonitor(provider: M4Volumes([])),
            scanner: CardScanner(metadataReader: metadata),
            planner: ImportPlanner(history: history, destinationRoot: tempRoot),
            seeder: HistorySeeder(history: history, metadataReader: metadata),
            tempRoot: tempRoot,
            historyManager: history,
            capacityChecker: M4Capacity(),
            initialState: .historyNeedsAttention([stale])
        )

        await model.reconcileHistory()

        guard case let .historyNeedsAttention(issues) = model.state else {
            Issue.record("Expected refreshed History Needs Attention state")
            return
        }
        #expect(issues.count == 1)
        #expect(issues.first?.fileURL == file)
        #expect(issues.first?.id != stale.id)
        #expect(model.historyMessage == "Reconciled 0 assets; 1 need attention.")
    }
}

struct Milestone4EndToEndTests {
    @Test
    func fixtureFlowCopiesProcessesFinalizesEjectsSkipsAndAuditsCopyAgain() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("Card", isDirectory: true)
        let dcim = card.appendingPathComponent("DCIM/100NIKON/NESTED", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        for name in ["previous.JPG", "new.JPG", "pair.NEF", "pair.HIF", "sdr.NEF", "hlg.NEF"] {
            try Data("fixture-\(name)".utf8).write(to: dcim.appendingPathComponent(name))
        }
        try Data("excluded".utf8).write(to: dcim.appendingPathComponent("NC_FLLST.DAT"))
        try Data("excluded".utf8).write(to: dcim.appendingPathComponent("._pair.NEF"))
        let volume = MountedVolume(id: "e2e-card", name: "NIKON Z8", mountURL: card)
        let metadata = M4EndToEndMetadata()
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        try await history.recordCompleted([HistoricalAsset(primaryIdentity: PrimaryCaptureIdentity(cameraSerialNumber: "3001234", shutterCount: 1, fileType: "JPG"), fallbackKey: nil, sha256: nil)])
        let scanner = CardScanner(metadataReader: metadata)
        let planner = ImportPlanner(history: history, destinationRoot: root.appendingPathComponent("TEMP"), now: { Date(timeIntervalSince1970: 1_775_000_000) })

        let scan = try await scanner.scan(volume)
        let plan = try await planner.makePlan(from: scan)
        #expect(scan.files.count == 6)
        #expect(plan.newCount == 5)
        #expect(plan.previouslyImportedCount == 1)

        let copyResult = try await RecoverableCopyEngine(persistence: history, capacityChecker: M4Capacity()).start(plan: plan, control: CopyControl()) { _ in }
        guard case let .completed(copied) = copyResult else { Issue.record("Expected copy completion"); return }
        #expect(copied.attempts.count == 5)
        guard case let .completed(metadataComplete) = try await NEFMetadataPipeline(reader: metadata, writer: LightroomXMPWriter(extractor: M4NoEmbeddedXMP()), persistence: history).process(sessionID: copied.id, progress: { _ in }) else {
            Issue.record("Expected metadata completion"); return
        }
        let finalized = try await history.finalizeSession(id: metadataComplete.id)
        #expect(finalized.finalizedAt != nil)
        #expect(finalized.attempts.allSatisfy { $0.status == .complete })
        let hlgSidecar = finalized.destinationURL.appendingPathComponent("100NIKON/NESTED/hlg.xmp")
        let hlgDocument = try XMLDocument(data: Data(contentsOf: hlgSidecar))
        #expect(try XMPKeywordBag.values(in: hlgDocument) == ["HLG"])
        #expect(try hlgDocument.nodes(forXPath: "//@*[local-name()='HDREditMode'] | //*[local-name()='HDREditMode']")
            .first(where: { $0.uri == "http://ns.adobe.com/camera-raw-settings/1.0/" })?.stringValue == "1")
        #expect(try hlgDocument.nodes(forXPath: "//@*[local-name()='IsMergedHDR'] | //*[local-name()='IsMergedHDR']")
            .first(where: { $0.uri == "http://ns.adobe.com/exif/1.0/aux/" })?.stringValue == "True")

        let disk = M4DiskService(result: .success(m4EjectSuccess))
        let ejectExecution = try await SafeEjector(volumes: M4Volumes([volume]), diskArbitration: disk).eject(volume)
        let eject = EjectAttemptRecord(id: UUID().uuidString, sessionID: finalized.id, sourceVolumeID: volume.id, sourceVolumeName: volume.name, mountURL: volume.mountURL, deviceEvidence: ejectExecution.deviceEvidence, mode: .automatic, attemptedAt: Date(), unmountResult: ejectExecution.unmountResult, ejectResult: ejectExecution.ejectResult, errorCode: nil, errorMessage: nil)
        try await history.recordEjectAttempt(eject)
        #expect(await disk.calls == 1)

        let secondPlan = try await planner.makePlan(from: try await scanner.scan(volume))
        #expect(secondPlan.previouslyImportedCount == 6)
        #expect(secondPlan.destinationPreview == nil)
        let selected = try #require(secondPlan.items.first(where: { $0.file.sourceURL.lastPathComponent == "new.JPG" }))
        let copyAgain = secondPlan.selectingCopyAgain([selected.id], destination: root.appendingPathComponent("TEMP/copy-again"))
        #expect(copyAgain.copyAgainCount == 1)
        let auditResult = try await RecoverableCopyEngine(persistence: history, capacityChecker: M4Capacity()).start(plan: copyAgain, control: CopyControl()) { _ in }
        guard case let .completed(auditSession) = auditResult else { return }
        #expect(auditSession.attempts.first?.item.disposition == .copyAgain)
    }
}

struct Milestone4EmptyPlanUITests {
    @Test @MainActor
    func bulkPreviousSelectionTogglesBetweenCopyAgainAndPrevious() async throws {
        let fixture = try M4CopyFixture(disposition: .previouslyImported)
        defer { fixture.remove() }
        let model = m4Model(
            fixture: fixture,
            disk: M4SafeEjector(result: .success(m4EjectSuccess)),
            copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()),
            finalizer: fixture.history
        )

        await model.toggleAllPrevious()

        guard case let .preview(selectedPlan) = model.state else { Issue.record("Expected selected preview"); return }
        #expect(selectedPlan.previouslyImportedCount == 0)
        #expect(selectedPlan.copyAgainCount == 1)
        #expect(selectedPlan.requiredBytes > 0)
        #expect(model.hasSufficientSpace)

        await model.toggleAllPrevious()

        guard case let .preview(deselectedPlan) = model.state else { Issue.record("Expected deselected preview"); return }
        #expect(deselectedPlan.previouslyImportedCount == 1)
        #expect(deselectedPlan.copyAgainCount == 0)
        #expect(deselectedPlan.copyItems.isEmpty)
    }

    @Test @MainActor
    func coordinatorFinalizesThenAutoEjectsExactlyOnce() async throws {
        let fixture = try M4CopyFixture()
        defer { fixture.remove() }
        let disk = M4SafeEjector(result: .success(m4EjectSuccess))
        let model = ImportDashboardModel(monitor: CardMonitor(provider: M4Volumes([fixture.plan.scan.volume])), scanner: CardScanner(metadataReader: M4Metadata(values: [:])), planner: ImportPlanner(history: fixture.history, destinationRoot: fixture.root.appendingPathComponent("TEMP")), seeder: nil, tempRoot: fixture.root.appendingPathComponent("TEMP"), copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()), finalizer: fixture.history, ejectPersistence: fixture.history, historyManager: fixture.history, ejector: disk, capacityChecker: M4Capacity(), initialState: .preview(fixture.plan), initialVolume: fixture.plan.scan.volume)
        await model.toggleCopyAgain(itemID: "capacity-refresh")

        await model.startCopy()

        guard case let .completed(summary) = model.state else { Issue.record("Expected completed session"); return }
        #expect(summary.session?.finalizedAt != nil)
        #expect(summary.ejectAttempt.ejectResult == .succeeded)
        #expect(await disk.calls == 1)
        #expect(try await fixture.history.latestEjectAttempt(sessionID: summary.session!.id)?.ejectResult == .succeeded)
    }

    @Test @MainActor
    func incompleteNEFNeverAutoEjects() async throws {
        let fixture = try M4CopyFixture(fileType: "NEF")
        defer { fixture.remove() }
        let disk = M4SafeEjector(result: .success(m4EjectSuccess))
        let model = ImportDashboardModel(monitor: CardMonitor(provider: M4Volumes([fixture.plan.scan.volume])), scanner: CardScanner(metadataReader: M4Metadata(values: [:])), planner: ImportPlanner(history: fixture.history, destinationRoot: fixture.root.appendingPathComponent("TEMP")), seeder: nil, tempRoot: fixture.root.appendingPathComponent("TEMP"), copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()), metadataPipeline: nil, finalizer: fixture.history, ejectPersistence: fixture.history, historyManager: fixture.history, ejector: disk, capacityChecker: M4Capacity(), initialState: .preview(fixture.plan), initialVolume: fixture.plan.scan.volume)
        await model.toggleCopyAgain(itemID: "capacity-refresh")

        await model.startCopy()

        guard case .failed = model.state else { Issue.record("Expected metadata-unavailable failure"); return }
        #expect(await disk.calls == 0)
        #expect(try await fixture.history.completedSessionsNeedingEjectResolution().isEmpty)
    }

    @Test @MainActor
    func explicitEmptyPlanEjectCreatesNoSessionOrDestination() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        let volume = m4Volume(path: root.appendingPathComponent("Card").path)
        let scan = CardScan(volume: volume, dcimURL: volume.mountURL.appendingPathComponent("DCIM"), files: [])
        let plan = ImportPlan(scan: scan, items: [], requiredBytes: 0, destinationPreview: nil)
        let disk = M4SafeEjector(result: .success(m4EjectSuccess))
        let model = ImportDashboardModel(monitor: CardMonitor(provider: M4Volumes([volume])), scanner: CardScanner(metadataReader: M4Metadata(values: [:])), planner: ImportPlanner(history: history, destinationRoot: root.appendingPathComponent("TEMP")), seeder: nil, tempRoot: root.appendingPathComponent("TEMP"), finalizer: history, ejectPersistence: history, historyManager: history, ejector: disk, capacityChecker: M4Capacity(), initialState: .preview(plan), initialVolume: volume)

        await model.ejectEmptyPlan()

        guard case let .completed(summary) = model.state else { Issue.record("Expected explicit-eject completion"); return }
        #expect(summary.session == nil)
        #expect(summary.destinationURL == nil)
        #expect(await disk.calls == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("TEMP").path))
        #expect(try await history.historyRecords(search: "", filter: .all).isEmpty)
    }
}

struct Milestone4CoordinatorReviewTests {
    @Test(arguments: [
        M4PolicyScenario.paused,
        .cancelledRecoverable,
        .verificationFailed,
        .metadataRecoverable,
        .finalizationIncomplete,
        .activeLease
    ])
    func automaticEjectPolicyRejectsEveryIncompleteCoordinatorState(scenario: M4PolicyScenario) {
        #expect(!AutomaticEjectionPolicy().allows(session: scenario.session, activeLeases: scenario.activeLeases))
    }

    @Test @MainActor
    func pausedCancelledVerificationAndMetadataRecoveryNeverAutoEject() async throws {
        for mode in M4InterruptedMode.allCases {
            let fixture = try M4CopyFixture(fileType: mode == .metadata ? "NEF" : "JPG")
            defer { fixture.remove() }
            let disk = M4SafeEjector(result: .success(m4EjectSuccess))
            let copyFailures: any CopyFailureInjecting = mode == .verification ? M4CopyFailure(point: .verification) : NoCopyFailures()
            let metadataPipeline: NEFMetadataPipeline? = mode == .metadata ? NEFMetadataPipeline(reader: M4Metadata(values: [:]), writer: LightroomXMPWriter(extractor: M4NoEmbeddedXMP(), failures: M4XMPFailure(point: .validation)), persistence: fixture.history) : nil
            let model = m4Model(fixture: fixture, disk: disk, copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity(), failureInjector: copyFailures), metadataPipeline: metadataPipeline, finalizer: fixture.history)
            await model.toggleCopyAgain(itemID: "capacity")
            if mode == .paused { await model.pauseCopy() }
            if mode == .cancelled { await model.cancelCopy() }
            await model.startCopy()
            #expect(await disk.calls == 0)
            switch mode {
            case .paused:
                guard case .paused = model.state else { Issue.record("Expected paused coordinator state"); continue }
            case .cancelled, .verification:
                guard case .recoverable = model.state else { Issue.record("Expected recoverable coordinator state"); continue }
            case .metadata:
                guard case .metadataRecoverable = model.state else { Issue.record("Expected metadata-recoverable coordinator state"); continue }
            }
        }
    }

    @Test @MainActor
    func finalizationFailureAndActiveLeaseSuppressAutoEject() async throws {
        for activeLeases in [0, 1] {
            let fixture = try M4CopyFixture(); defer { fixture.remove() }
            let disk = M4SafeEjector(result: .success(m4EjectSuccess))
            let finalizer: any SessionFinalizing = activeLeases == 0 ? M4FailingFinalizer() : fixture.history
            let model = m4Model(fixture: fixture, disk: disk, copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()), finalizer: finalizer, leaseChecker: M4Leases(count: activeLeases))
            await model.toggleCopyAgain(itemID: "capacity")
            await model.startCopy()
            #expect(await disk.calls == 0)
            guard case .failed = model.state else { Issue.record("Expected coordinator failure without ejection"); continue }
        }
    }

    @Test @MainActor
    func retryEjectRevalidatesExactIdentityAndMount() async throws {
        let fixture = try M4CopyFixture(); defer { fixture.remove() }
        let expected = fixture.plan.scan.volume
        let volumes = M4MutableVolumes([m4Volume(id: "wrong-card", name: expected.name, path: expected.mountURL.path)])
        let diskService = M4DiskService(result: .success(m4EjectSuccess))
        let safeEjector = SafeEjector(volumes: volumes, diskArbitration: diskService)
        let model = m4Model(fixture: fixture, disk: safeEjector, copyEngine: RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()), finalizer: fixture.history)
        await model.toggleCopyAgain(itemID: "capacity")
        await model.startCopy()
        guard case let .ejectFailed(summary) = model.state else { Issue.record("Expected identity rejection"); return }
        #expect(await diskService.calls == 0)

        volumes.set([expected])
        await model.retryEject(summary)
        guard case .completed = model.state else { Issue.record("Expected retry success"); return }
        #expect(await diskService.calls == 1)
    }

    @Test @MainActor
    func relaunchReturnsResolvedCompletionToWaitingAndRestoresUnresolvedStatesWithoutUnsafeEject() async throws {
        let resolved = try M4CopyFixture(); defer { resolved.remove() }
        let resolvedSession = try await m4CompleteAndFinalize(resolved)
        let alreadyGone = EjectAttemptRecord(id: UUID().uuidString, sessionID: resolvedSession.id, sourceVolumeID: resolvedSession.sourceVolumeID, sourceVolumeName: resolvedSession.sourceVolumeName, mountURL: resolvedSession.sourceMountURL, deviceEvidence: nil, mode: .automatic, attemptedAt: Date(), unmountResult: .alreadyRemoved, ejectResult: .alreadyRemoved, errorCode: nil, errorMessage: nil)
        try await resolved.history.recordEjectAttempt(alreadyGone)
        let resolvedDisk = M4SafeEjector(result: .success(m4EjectSuccess))
        let resolvedModel = m4Model(fixture: resolved, disk: resolvedDisk, copyEngine: RecoverableCopyEngine(persistence: resolved.history), finalizer: resolved.history)
        resolvedModel.dismissCompletion()
        await resolvedModel.restorePersistedState()
        guard case .waitingForCard = resolvedModel.state else { Issue.record("Expected resolved history to remain in waiting state"); return }
        #expect(await resolvedDisk.calls == 0)

        let failed = try M4CopyFixture(); defer { failed.remove() }
        let failedSession = try await m4CompleteAndFinalize(failed)
        try await failed.history.recordEjectAttempt(EjectAttemptRecord(id: UUID().uuidString, sessionID: failedSession.id, sourceVolumeID: failedSession.sourceVolumeID, sourceVolumeName: failedSession.sourceVolumeName, mountURL: failedSession.sourceMountURL, deviceEvidence: nil, mode: .automatic, attemptedAt: Date(), unmountResult: .failed, ejectResult: .failed, errorCode: "failure", errorMessage: "failure"))
        let failedDisk = M4SafeEjector(result: .success(m4EjectSuccess))
        let failedModel = m4Model(fixture: failed, disk: failedDisk, copyEngine: RecoverableCopyEngine(persistence: failed.history), finalizer: failed.history)
        await failedModel.restorePersistedState()
        guard case .ejectFailed = failedModel.state else { Issue.record("Expected retry restoration"); return }
        #expect(await failedDisk.calls == 0)

        let incomplete = try M4CopyFixture(); defer { incomplete.remove() }
        try FileManager.default.createDirectory(at: incomplete.destination, withIntermediateDirectories: true)
        _ = try await incomplete.history.createSession(for: incomplete.plan, destination: incomplete.destination)
        let incompleteDisk = M4SafeEjector(result: .success(m4EjectSuccess))
        let incompleteModel = m4Model(fixture: incomplete, disk: incompleteDisk, copyEngine: RecoverableCopyEngine(persistence: incomplete.history), finalizer: incomplete.history)
        await incompleteModel.restorePersistedState()
        guard case .recoverable = incompleteModel.state else { Issue.record("Expected incomplete restoration"); return }
        #expect(await incompleteDisk.calls == 0)
    }
}

struct Milestone4MigrationAndPresentationTests {
    @Test
    func productionEraSchemaMigratesEveryManagedColumnBeforeRecovery() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("legacy.sqlite")
        try m4SQLite(database, """
            CREATE TABLE capture_assets (
                id INTEGER PRIMARY KEY, camera_serial TEXT, shutter_count INTEGER,
                file_type TEXT NOT NULL, capture_timestamp TEXT,
                capture_subseconds TEXT NOT NULL DEFAULT '', byte_count INTEGER NOT NULL,
                sha256 TEXT, completion_state TEXT NOT NULL, completed_at REAL NOT NULL
            );
            CREATE TABLE import_sessions (
                id TEXT PRIMARY KEY, source_volume_id TEXT NOT NULL,
                source_volume_name TEXT NOT NULL, destination_path TEXT NOT NULL,
                status TEXT NOT NULL, planned_bytes INTEGER NOT NULL,
                created_at REAL NOT NULL, last_error TEXT,
                source_mount_path TEXT NOT NULL DEFAULT '', finalized_at REAL
            );
            CREATE TABLE import_attempts (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL REFERENCES import_sessions(id) ON DELETE CASCADE,
                source_path TEXT NOT NULL, relative_path TEXT NOT NULL,
                destination_path TEXT NOT NULL, partial_path TEXT NOT NULL,
                expected_bytes INTEGER NOT NULL, file_type TEXT NOT NULL,
                camera_serial TEXT, shutter_count INTEGER, capture_timestamp TEXT,
                capture_subseconds TEXT NOT NULL DEFAULT '', copy_again INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL, copied_bytes INTEGER NOT NULL DEFAULT 0,
                final_sha256 TEXT, last_error TEXT, UNIQUE(session_id, relative_path)
            );
            CREATE TABLE copy_checkpoints (
                attempt_id TEXT PRIMARY KEY REFERENCES import_attempts(id) ON DELETE CASCADE,
                copied_bytes INTEGER NOT NULL, expected_bytes INTEGER NOT NULL,
                source_fingerprint TEXT NOT NULL, partial_path TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE metadata_outcomes (
                id TEXT PRIMARY KEY, attempt_id TEXT NOT NULL UNIQUE REFERENCES import_attempts(id) ON DELETE CASCADE,
                status TEXT NOT NULL, sidecar_path TEXT, sidecar_for_extension TEXT, baseline TEXT,
                embedded_xmp_found INTEGER NOT NULL DEFAULT 0, camera_defaults_preserved INTEGER NOT NULL DEFAULT 0,
                existing_edits_preserved INTEGER NOT NULL DEFAULT 0, hlg_detected INTEGER NOT NULL DEFAULT 0,
                hlg_evidence TEXT, flash_metadata_written INTEGER NOT NULL DEFAULT 0,
                validation_summary TEXT, failure_stage TEXT, last_error TEXT, completed_at REAL
            );
            """)

        let history = try SQLiteImportHistory(databaseURL: database)
        let requiredColumns: [String: Set<String>] = [
            "capture_assets": ["id", "camera_serial", "shutter_count", "file_type", "capture_timestamp", "capture_subseconds", "byte_count", "sha256", "completion_state", "completed_at", "identity_method", "seeded", "history_visible"],
            "import_sessions": ["id", "source_volume_id", "source_volume_name", "destination_path", "status", "planned_bytes", "skipped_files", "created_at", "last_error", "source_mount_path", "finalized_at"],
            "import_attempts": ["id", "session_id", "source_path", "relative_path", "destination_path", "partial_path", "expected_bytes", "file_type", "camera_serial", "shutter_count", "capture_timestamp", "capture_subseconds", "copy_again", "status", "copied_bytes", "final_sha256", "last_error", "history_visible"],
            "copy_checkpoints": ["attempt_id", "copied_bytes", "expected_bytes", "source_fingerprint", "partial_path", "updated_at"],
            "metadata_outcomes": ["id", "attempt_id", "status", "sidecar_path", "sidecar_for_extension", "baseline", "embedded_xmp_found", "camera_defaults_preserved", "existing_edits_preserved", "hlg_detected", "hlg_evidence", "flash_metadata_written", "validation_summary", "exiftool_version", "config_version", "failure_stage", "last_error", "completed_at"],
            "eject_attempts": ["id", "session_id", "source_volume_id", "source_volume_name", "mount_path", "device_evidence", "requested_mode", "attempted_at", "unmount_result", "eject_result", "error_code", "error_message"],
            "reconciliation_issues": ["id", "file_path", "message", "resolved", "discovered_at"]
        ]
        for (table, expected) in requiredColumns {
            #expect(try m4TableColumns(database, table) == expected)
        }

        let card = root.appendingPathComponent("Card", isDirectory: true)
        let source = card.appendingPathComponent("DCIM/100NIKON/fixture.JPG")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture bytes".utf8).write(to: source)
        let file = ScannedFile(
            sourceURL: source,
            dcimRelativePath: "100NIKON/fixture.JPG",
            byteCount: 13,
            metadata: m4Metadata(type: "JPG", shutter: 42)
        )
        let scan = CardScan(
            volume: MountedVolume(id: "legacy-card", name: "NIKON Z8", mountURL: card),
            dcimURL: card.appendingPathComponent("DCIM"),
            files: [file]
        )
        let item = PlannedImportItem(file: file, disposition: .new, attentionReason: nil)
        let destination = root.appendingPathComponent("TEMP/2026-07-28")
        let plan = ImportPlan(
            scan: scan,
            items: [item],
            requiredBytes: ImportPlan.estimatedRequiredBytes(for: [file]),
            destinationPreview: destination
        )

        let session = try await history.createSession(for: plan, destination: destination)
        let attempt = try #require(session.attempts.first)
        let outcome = MetadataOutcome(
            id: UUID().uuidString,
            attemptID: attempt.id,
            status: .recoverable,
            sidecarURL: destination.appendingPathComponent("101NIKON/fixture.xmp"),
            sidecarForExtension: "NEF",
            baseline: .minimalPacket,
            embeddedXMPFound: false,
            cameraDefaultsPreserved: true,
            existingEditsPreserved: true,
            hlgDetected: false,
            hlgEvidence: nil,
            flashMetadataWritten: false,
            validationSummary: "legacy migration fixture",
            exifToolVersion: "13.59-test",
            configVersion: "fixture-config",
            failureStage: .persistence,
            lastError: "fixture"
        )
        try await history.failMetadata(outcome)
        let persisted = try #require(await history.loadMetadataOutcome(attemptID: attempt.id))

        #expect(session.skippedFiles == 0)
        #expect(session.sourceMountPathWasRecorded)
        #expect(persisted.exifToolVersion == "13.59-test")
        #expect(persisted.configVersion == "fixture-config")
    }

    @Test
    func appHostSuppressesLiveMonitoringUnderXCTestButEnablesProductionBootstrap() {
        #expect(!AppRuntimePolicy.shouldStartLiveMonitoring(environment: ["XCTestConfigurationFilePath": "/tmp/tests.xctestconfiguration"], xctestClassPresent: false))
        #expect(!AppRuntimePolicy.shouldStartLiveMonitoring(environment: [:], xctestClassPresent: true))
        #expect(AppRuntimePolicy.shouldStartLiveMonitoring(environment: [:], xctestClassPresent: false))
    }

    @Test @MainActor
    func preM4SessionWithEmptyMountPathRestoresManualResolutionAndNeverEjects() async throws {
        let root = try m4Temp(); defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("legacy.sqlite")
        try m4SQLite(database, "CREATE TABLE import_sessions (id TEXT PRIMARY KEY,source_volume_id TEXT NOT NULL,source_volume_name TEXT NOT NULL,destination_path TEXT NOT NULL,status TEXT NOT NULL,planned_bytes INTEGER NOT NULL,skipped_files INTEGER NOT NULL DEFAULT 0,created_at REAL NOT NULL,last_error TEXT); INSERT INTO import_sessions VALUES ('legacy','legacy-card','NIKON Z8','/tmp/legacy-destination','completed',0,0,1,NULL);")
        let history = try SQLiteImportHistory(databaseURL: database)
        let legacy = try #require(try await history.loadSession(id: "legacy"))
        #expect(!legacy.sourceMountPathWasRecorded)
        #expect(try await history.sessionsAwaitingFinalization().map(\.id) == ["legacy"])
        #expect(try await history.completedSessionsNeedingEjectResolution().isEmpty)
        let disk = M4SafeEjector(result: .success(m4EjectSuccess))
        let model = ImportDashboardModel(monitor: CardMonitor(provider: M4Volumes([])), scanner: CardScanner(metadataReader: M4Metadata(values: [:])), planner: ImportPlanner(history: history, destinationRoot: root), seeder: nil, tempRoot: root, finalizer: history, ejectPersistence: history, historyManager: history, ejector: disk, capacityChecker: M4Capacity())
        await model.restorePersistedState()
        guard case .legacyEjectUnavailable = model.state else { Issue.record("Expected conservative legacy state"); return }
        #expect(await disk.calls == 0)
        #expect(try await history.legacyCompletedSessionsNeedingManualResolution().map(\.id) == ["legacy"])
    }

    @Test
    func historyEvidencePresentationShowsRequiredValuesAndUnavailableLabels() {
        let populated = HistoryEvidencePresentation(record: m4HistoryRecord(copyAgain: true))
        #expect(populated.captureTimestamp == "2026:07:28 00:00:00")
        #expect(populated.captureSubseconds == "01")
        #expect(populated.checksum == "abc")
        #expect(populated.sessionID == "session")
        #expect(populated.copyAgainAudit == "Yes — deliberate reimport")
        let missing = HistoryEvidencePresentation(record: m4HistoryRecord(copyAgain: false, includeEvidence: false))
        #expect(missing.captureTimestamp == "Not available")
        #expect(missing.checksum == "Not available")
        #expect(missing.sessionID == "Not available")
        #expect(missing.copyAgainAudit == "No")
    }

    @Test
    func completionPresentationUsesVolumeNameAndDestinationTimestamp() {
        let volume = m4Volume(name: "NIKON Z 8")
        let summary = ImportCompletionSummary(
            session: nil,
            sourceVolume: volume,
            destinationURL: URL(fileURLWithPath: "/Users/fixture/Pictures/TEMP/2026-07-31 13-14-43"),
            copiedCount: 2,
            skippedCount: 17,
            failedCount: 0,
            metadataComplete: true,
            ejectAttempt: EjectAttemptRecord(
                id: "eject", sessionID: nil, sourceVolumeID: volume.id,
                sourceVolumeName: volume.name, mountURL: volume.mountURL,
                deviceEvidence: nil, mode: .automatic,
                attemptedAt: Date(timeIntervalSince1970: 0),
                unmountResult: .succeeded, ejectResult: .succeeded,
                errorCode: nil, errorMessage: nil
            )
        )

        #expect(CompletionPresentation(summary: summary).title == "Import of NIKON Z 8 completed on 2026-07-31 13-14-43")
    }
}

enum M4DiskScenario: CaseIterable, Sendable {
    case success, unmountFailure, ejectFailure, timeout, cancelled
    var result: Result<EjectExecution, Error> {
        switch self {
        case .success: .success(m4EjectSuccess)
        case .unmountFailure: .failure(SafeEjectError.unmountFailed("busy"))
        case .ejectFailure: .failure(SafeEjectError.ejectFailed("denied"))
        case .timeout: .failure(SafeEjectError.timedOut)
        case .cancelled: .failure(SafeEjectError.cancelled)
        }
    }
}

private let m4EjectSuccess = EjectExecution(unmountResult: .succeeded, ejectResult: .succeeded, deviceEvidence: "disk9")

private actor M4DiskService: DiskArbitrationServicing {
    let result: Result<EjectExecution, Error>
    private(set) var calls = 0
    init(result: Result<EjectExecution, Error>) { self.result = result }
    func unmountAndEject(volume: MountedVolume) async throws -> EjectExecution { calls += 1; return try result.get() }
}

private final class M4CallbackDriver: @unchecked Sendable, DiskArbitrationCallbackDriving {
    private let lock = NSLock()
    private var unmountCallback: (@Sendable (Result<Void, SafeEjectError>) -> Void)?
    private var ejectCallback: (@Sendable (Result<Void, SafeEjectError>) -> Void)?
    private var _events: [String] = []
    private var _invalidations = 0

    var deviceEvidence: String? { "disk9" }
    var events: [String] { lock.withLock { _events } }
    var unmountStarts: Int { events.count(where: { $0 == "unmount" }) }
    var ejectStarts: Int { events.count(where: { $0 == "eject" }) }
    var invalidations: Int { lock.withLock { _invalidations } }

    func beginUnmount(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void) {
        lock.withLock { _events.append("unmount"); unmountCallback = completion }
    }

    func beginEject(_ completion: @escaping @Sendable (Result<Void, SafeEjectError>) -> Void) {
        lock.withLock { _events.append("eject"); ejectCallback = completion }
    }

    func invalidate() { lock.withLock { _invalidations += 1 } }
    func completeUnmount(_ result: Result<Void, SafeEjectError>) { lock.withLock { unmountCallback }?(result) }
    func completeEject(_ result: Result<Void, SafeEjectError>) { lock.withLock { ejectCallback }?(result) }
}

private actor M4SafeEjector: SafeEjecting {
    let result: Result<EjectExecution, Error>
    private(set) var calls = 0
    init(result: Result<EjectExecution, Error>) { self.result = result }
    func eject(_ expected: MountedVolume) async throws -> EjectExecution { calls += 1; return try result.get() }
}

private actor M4FailingFinalizer: SessionFinalizing {
    func finalizeSession(id: String) throws -> CopySessionRecord { throw ImportHistoryError.statement("Injected finalization failure") }
    func sessionsAwaitingFinalization() -> [CopySessionRecord] { [] }
}

private actor M4Leases: CardIOLeaseChecking {
    let count: Int
    init(count: Int) { self.count = count }
    func activeLeaseCount() -> Int { count }
}

private struct M4Volumes: MountedVolumeProviding {
    let values: [MountedVolume]
    init(_ values: [MountedVolume]) { self.values = values }
    func mountedVolumes() throws -> [MountedVolume] { values }
}

private final class M4MutableVolumes: @unchecked Sendable, MountedVolumeProviding {
    private let lock = NSLock()
    private var values: [MountedVolume]
    init(_ values: [MountedVolume]) { self.values = values }
    func mountedVolumes() throws -> [MountedVolume] { lock.withLock { values } }
    func set(_ values: [MountedVolume]) { lock.withLock { self.values = values } }
}

private struct M4Capacity: DestinationCapacityChecking { func availableBytes(at url: URL) throws -> Int64 { .max } }
private struct M4Checksum: FileChecksumCalculating { let value: String; func sha256(of fileURL: URL) async throws -> String { value } }
private struct M4XMPFailure: XMPFailureInjecting { let point: XMPFailurePoint; func shouldFail(at point: XMPFailurePoint) -> Bool { self.point == point } }
private struct M4CopyFailure: CopyFailureInjecting { let point: CopyFailurePoint; func shouldFail(at point: CopyFailurePoint, copiedBytes: Int64) -> Bool { self.point == point } }

private actor M4Metadata: NikonMetadataReading {
    let values: [URL: NikonMetadata]
    init(values: [URL: NikonMetadata]) { self.values = values }
    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] { Dictionary(uniqueKeysWithValues: files.compactMap { url in values[url.standardizedFileURL].map { (url.standardizedFileURL, $0) } }) }
}

private actor M4BlockingMetadata: NikonMetadataReading {
    let value: NikonMetadata
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var callCount = 0

    init(value: NikonMetadata) {
        self.value = value
    }

    func readMetadata(for files: [URL]) async -> [URL: NikonMetadata] {
        callCount += 1
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
        return Dictionary(uniqueKeysWithValues: files.map { ($0.standardizedFileURL, value) })
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor M4EndToEndMetadata: NikonMetadataReading {
    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] {
        Dictionary(uniqueKeysWithValues: files.map { url in
            let name = url.lastPathComponent.lowercased()
            let shutter: Int64 = name.hasPrefix("previous") ? 1 : name.hasPrefix("new") ? 2 : name.hasPrefix("pair") ? 3 : name.hasPrefix("sdr") ? 4 : 5
            let type = url.pathExtension.uppercased()
            let flash: NikonFlashMetadata
            if name.hasPrefix("sdr") {
                flash = NikonFlashMetadata(values: [:], normalized: NormalizedNikonFlash(master: NormalizedFlashUnit(kind: .manual, cameraCompensation: 0, unitCompensation: 0, manualPower: "1/8"), groups: [], wireless: false, curtainMode: .front, illuminationArea: .entireFrame, bounce: false, wideAdapter: false))
            } else { flash = NikonFlashMetadata() }
            return (url.standardizedFileURL, NikonMetadata(fileType: type, cameraModel: "NIKON Z 8", cameraSerialNumber: "3001234", shutterCount: shutter, captureTimestamp: "2026:07:28 00:00:0\(shutter)", captureSubseconds: "01", colorSpace: name.hasPrefix("hlg") ? "BT.2100" : "sRGB", pictureControlName: name.hasPrefix("hlg") ? "Camera HLG Standard" : "Neutral", flash: flash))
        })
    }
}

private struct M4NoEmbeddedXMP: EmbeddedXMPExtracting {
    func extractEmbeddedXMP(from fileURL: URL) async throws -> Data? { nil }
}

private struct M4CopyFixture {
    let root: URL
    let destination: URL
    let plan: ImportPlan
    let history: SQLiteImportHistory

    init(disposition: ImportDisposition = .new, fileType: String = "JPG") throws {
        root = try m4Temp()
        let card = root.appendingPathComponent("Card", isDirectory: true)
        let dcim = card.appendingPathComponent("DCIM/100NIKON", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        let source = dcim.appendingPathComponent("fixture.\(fileType)"); try Data("fixture bytes".utf8).write(to: source)
        destination = root.appendingPathComponent("TEMP/2026-07-28", isDirectory: true)
        let file = ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/fixture.\(fileType)", byteCount: 13, metadata: m4Metadata(type: fileType, shutter: 42))
        let scan = CardScan(volume: MountedVolume(id: "fixture-card", name: "NIKON Z8", mountURL: card), dcimURL: card.appendingPathComponent("DCIM"), files: [file])
        plan = ImportPlan(scan: scan, items: [PlannedImportItem(file: file, disposition: disposition, attentionReason: nil)], requiredBytes: ImportPlan.estimatedRequiredBytes(for: [file]), destinationPreview: destination)
        history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct M4HistoricalNEFFixture {
    let root: URL
    let tempRoot: URL
    let nef: URL
    let history: SQLiteImportHistory
    let reader: M4Metadata

    init(name: String, metadata: NikonMetadata, createHIF: Bool = false) throws {
        root = try m4Temp()
        tempRoot = root.appendingPathComponent("TEMP/2026-07-28/100NIKON", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        nef = tempRoot.appendingPathComponent("\(name).NEF")
        try Data("nef-fixture".utf8).write(to: nef)
        if createHIF { try Data("hif-fixture".utf8).write(to: tempRoot.appendingPathComponent("\(name).HIF")) }
        history = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("history.sqlite"))
        var values = [nef.standardizedFileURL: metadata]
        if createHIF { values[tempRoot.appendingPathComponent("\(name).HIF").standardizedFileURL] = m4Metadata(type: "HIF", shutter: metadata.shutterCount ?? 0) }
        reader = M4Metadata(values: values)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private enum M4InterruptedMode: CaseIterable { case paused, cancelled, verification, metadata }

enum M4PolicyScenario: CaseIterable, Sendable {
    case paused, cancelledRecoverable, verificationFailed, metadataRecoverable, finalizationIncomplete, activeLease
    var activeLeases: Int { self == .activeLease ? 1 : 0 }
    var session: CopySessionRecord {
        let status: ImportSessionStatus
        let attemptStatus: ImportAttemptStatus
        let finalized: Date?
        switch self {
        case .paused: status = .paused; attemptStatus = .recoverable; finalized = nil
        case .cancelledRecoverable: status = .recoverable; attemptStatus = .recoverable; finalized = nil
        case .verificationFailed: status = .recoverable; attemptStatus = .failed; finalized = nil
        case .metadataRecoverable: status = .metadataRecoverable; attemptStatus = .metadataRecoverable; finalized = nil
        case .finalizationIncomplete: status = .completed; attemptStatus = .complete; finalized = nil
        case .activeLease: status = .completed; attemptStatus = .complete; finalized = Date()
        }
        let file = ScannedFile(sourceURL: URL(fileURLWithPath: "/fixture.JPG"), dcimRelativePath: "100NIKON/fixture.JPG", byteCount: 1, metadata: m4Metadata(type: "JPG", shutter: 1))
        let item = PlannedImportItem(file: file, disposition: .new, attentionReason: nil)
        let attempt = CopyAttemptRecord(id: "attempt", sessionID: "session", item: item, destinationURL: URL(fileURLWithPath: "/destination.JPG"), partialURL: URL(fileURLWithPath: "/destination.JPG.partial"), status: attemptStatus, copiedBytes: 1, finalSHA256: "abc", lastError: nil)
        return CopySessionRecord(id: "session", sourceVolumeID: "card", sourceVolumeName: "NIKON", sourceMountURL: URL(fileURLWithPath: "/Volumes/NIKON"), sourceMountPathWasRecorded: true, destinationURL: URL(fileURLWithPath: "/destination"), status: status, finalizedAt: finalized, skippedFiles: 0, attempts: [attempt])
    }
}

private func m4Volume(id: String = "fixture-card", name: String = "NIKON Z8", path: String = "/Volumes/NIKON") -> MountedVolume {
    MountedVolume(id: id, name: name, mountURL: URL(fileURLWithPath: path))
}

private func m4Metadata(type: String, shutter: Int64) -> NikonMetadata {
    NikonMetadata(fileType: type, cameraModel: "NIKON Z 8", cameraSerialNumber: "3001234", shutterCount: shutter, captureTimestamp: "2026:07:28 00:00:00", captureSubseconds: "01", colorSpace: "sRGB", pictureControlName: "Neutral", flash: NikonFlashMetadata())
}

private func m4OwnedPacket(owner: String, extra: String = "") -> Data {
    Data("""
    <x:xmpmeta xmlns:x='adobe:ns:meta/' xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:RDF><rdf:Description xmlns:xmp='http://ns.adobe.com/xap/1.0/' xmlns:photoshop='http://ns.adobe.com/photoshop/1.0/' photoshop:SidecarForExtension='\(owner)' \(extra)/></rdf:RDF></x:xmpmeta>
    """.utf8)
}

@MainActor
private func m4Model(fixture: M4CopyFixture, disk: any SafeEjecting, copyEngine: RecoverableCopyEngine, metadataPipeline: NEFMetadataPipeline? = nil, finalizer: any SessionFinalizing, leaseChecker: any CardIOLeaseChecking = NoCardIOLeases()) -> ImportDashboardModel {
    ImportDashboardModel(monitor: CardMonitor(provider: M4Volumes([fixture.plan.scan.volume])), scanner: CardScanner(metadataReader: M4Metadata(values: [:])), planner: ImportPlanner(history: fixture.history, destinationRoot: fixture.root.appendingPathComponent("TEMP")), seeder: nil, tempRoot: fixture.root.appendingPathComponent("TEMP"), copyEngine: copyEngine, metadataPipeline: metadataPipeline, finalizer: finalizer, ejectPersistence: fixture.history, historyManager: fixture.history, ejector: disk, leaseChecker: leaseChecker, capacityChecker: M4Capacity(), initialState: .preview(fixture.plan), initialVolume: fixture.plan.scan.volume)
}

private func m4CompleteAndFinalize(_ fixture: M4CopyFixture) async throws -> CopySessionRecord {
    let result = try await RecoverableCopyEngine(persistence: fixture.history, capacityChecker: M4Capacity()).start(plan: fixture.plan, control: CopyControl()) { _ in }
    guard case let .completed(session) = result else { throw ImportHistoryError.statement("Fixture did not complete") }
    return try await fixture.history.finalizeSession(id: session.id)
}

private func m4HistoryRecord(copyAgain: Bool, includeEvidence: Bool = true) -> HistoryRecord {
    HistoryRecord(id: "history", captureAssetID: 1, attemptID: "attempt", sessionID: includeEvidence ? "session" : nil, cameraSerial: "3001234", shutterCount: 1, fileType: "NEF", captureTimestamp: includeEvidence ? "2026:07:28 00:00:00" : nil, captureSubseconds: includeEvidence ? "01" : "", byteCount: 10, checksum: includeEvidence ? "abc" : nil, identityMethod: "primary", completionState: "complete", copyAgain: copyAgain, seeded: false, attemptStatus: .complete, sourcePath: includeEvidence ? "/source" : nil, destinationPath: includeEvidence ? "/destination" : nil, metadataOutcome: nil, ejectAttempt: nil)
}

private func m4SQLite(_ databaseURL: URL, _ sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK, let database else { throw ImportHistoryError.open("Fixture database") }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw ImportHistoryError.statement(String(cString: sqlite3_errmsg(database))) }
}

private func m4TableColumns(_ databaseURL: URL, _ table: String) throws -> Set<String> {
    var database: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK, let database else {
        throw ImportHistoryError.open("Fixture database")
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw ImportHistoryError.statement(String(cString: sqlite3_errmsg(database)))
    }
    defer { sqlite3_finalize(statement) }
    var columns: Set<String> = []
    while sqlite3_step(statement) == SQLITE_ROW {
        if let name = sqlite3_column_text(statement, 1) { columns.insert(String(cString: name)) }
    }
    return columns
}

private func m4Temp() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("NikonCardImporterM4-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func m4Wait(_ condition: @escaping @Sendable () -> Bool) async {
    for _ in 0..<1_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("Timed out waiting for deterministic fixture callback registration")
}
