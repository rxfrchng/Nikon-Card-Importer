import Foundation
import Testing
@testable import NikonCardImporter

@Suite("Milestone 5 release readiness")
struct Milestone5Tests {
    @Test("Successful preflight maps every required capability without blocking on privacy guidance")
    func preflightSuccess() async {
        let root = URL(fileURLWithPath: "/private/tmp/fixture-release-readiness", isDirectory: true)
        let inspector = FixtureReleaseInspector()
        let service = ReleasePreflightService(
            inspector: inspector,
            databaseURL: root.appendingPathComponent("history.sqlite"),
            tempRootURL: root.appendingPathComponent("TEMP", isDirectory: true)
        )

        let report = await service.run()

        #expect(report.canStartMonitoring)
        #expect(report.checks.count == PreflightCheckID.allCases.count)
        #expect(report.checks.first(where: { $0.id == .privacy })?.status == .warning)
        #expect(report.exifToolVersion == "13.59")
        #expect(await inspector.invocationCount() == 5)
    }

    @Test("Each failed prerequisite maps to an actionable blocking check")
    func preflightFailures() async {
        let root = URL(fileURLWithPath: "/private/tmp/fixture-release-readiness", isDirectory: true)
        let inspector = FixtureReleaseInspector(failing: [.exifTool, .nikonConfiguration, .tempDestination, .database, .diskArbitration])
        let service = ReleasePreflightService(
            inspector: inspector,
            databaseURL: root.appendingPathComponent("history.sqlite"),
            tempRootURL: root.appendingPathComponent("TEMP", isDirectory: true)
        )

        let report = await service.run()

        #expect(!report.canStartMonitoring)
        let failures = report.checks.filter { $0.status == .failed }
        #expect(failures.count == 5)
        #expect(failures.allSatisfy { $0.action?.isEmpty == false })
    }

    @Test("Bootstrap isolates XCTest, previews, and fixtures from live services")
    func bootstrapIsolation() {
        #expect(AppRuntimePolicy.currentMode() == .xctest)
        #expect(AppRuntimePolicy.mode(environment: [:], xctestClassPresent: false, testBundlePresent: false, arguments: []) == .production)
        #expect(AppRuntimePolicy.mode(environment: ["XCTestBundlePath": "/tmp/tests.xctest"], xctestClassPresent: false, testBundlePresent: false, arguments: []) == .xctest)
        #expect(AppRuntimePolicy.mode(environment: [:], xctestClassPresent: false, testBundlePresent: true, arguments: []) == .xctest)
        #expect(AppRuntimePolicy.mode(environment: [:], xctestClassPresent: false, testBundlePresent: false, arguments: ["-XCTestConfigurationFilePath", "/tmp/run.xctestconfiguration"]) == .xctest)
        #expect(AppRuntimePolicy.mode(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"], xctestClassPresent: false, testBundlePresent: false, arguments: []) == .preview)
        #expect(AppRuntimePolicy.mode(environment: ["NIKON_IMPORTER_FIXTURE_MODE": "1"], xctestClassPresent: false, testBundlePresent: false, arguments: []) == .fixture)
        #expect(!AppBootstrapMode.xctest.permitsLiveServices)
        #expect(!AppBootstrapMode.preview.permitsLiveServices)
        #expect(!AppBootstrapMode.fixture.permitsLiveServices)
        #expect(AppBootstrapMode.production.permitsLiveServices)
        #expect(!AppCompositionPolicy.shouldConstructLiveServices(mode: .production, preflightPassed: false, liveMonitoringAuthorized: true))
        #expect(!AppCompositionPolicy.shouldConstructLiveServices(mode: .production, preflightPassed: true, liveMonitoringAuthorized: false))
        #expect(AppCompositionPolicy.shouldConstructLiveServices(mode: .production, preflightPassed: true, liveMonitoringAuthorized: true))
        #expect(!AppCompositionPolicy.shouldConstructLiveServices(mode: .xctest, preflightPassed: true, liveMonitoringAuthorized: true))
        #expect(!AppCompositionPolicy.shouldConstructLiveServices(mode: .preview, preflightPassed: true, liveMonitoringAuthorized: true))
        #expect(!AppCompositionPolicy.shouldConstructLiveServices(mode: .fixture, preflightPassed: true, liveMonitoringAuthorized: true))
    }

    @Test("Diagnostics contain only declared status and configured locations")
    func diagnosticsContentAndRedaction() {
        let report = PreflightReport(
            checks: [],
            exifToolVersion: "13.59",
            configurationStatus: "Bundled configuration is readable.",
            databaseURL: URL(fileURLWithPath: "/fixture/Application Support/ImportHistory.sqlite"),
            tempRootURL: URL(fileURLWithPath: "/fixture/Pictures/TEMP")
        )
        let diagnostics = AppDiagnostics(report: report, mode: .fixture)

        #expect(diagnostics.copyText.contains("ExifTool: Available (version 13.59)"))
        #expect(diagnostics.copyText.contains("/fixture/Application Support/ImportHistory.sqlite"))
        #expect(diagnostics.copyText.contains("/fixture/Pictures/TEMP"))
        #expect(diagnostics.copyText.contains("Mode: fixture"))
        #expect(!diagnostics.copyText.contains("SerialNumber"))
        #expect(!diagnostics.copyText.contains("ShutterCount"))
        #expect(!diagnostics.copyText.contains("DCIM"))
    }

    @Test("Generated Info plist settings preserve identity and removable-volume purpose")
    func infoPlistMetadata() {
        #expect(Bundle.main.bundleIdentifier?.hasSuffix(".NikonCardImporter") == true)
        let purpose = Bundle.main.object(forInfoDictionaryKey: "NSRemovableVolumesUsageDescription") as? String
        #expect(purpose?.contains("Nikon camera cards") == true)
        #expect(purpose?.contains("ejects a card only after") == true)
    }

    @Test("Database preflight closes its handle on success and validation failure", arguments: [false, true])
    func databasePreflightClosesHandle(validationFails: Bool) async {
        let database = FixturePreflightDatabase(validationFails: validationFails)
        let factory = FixturePreflightDatabaseFactory(database: database)
        let inspector = SystemReleaseEnvironmentInspector(
            databaseURL: URL(fileURLWithPath: "/private/tmp/fixture-preflight.sqlite"),
            tempRootURL: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
            databaseFactory: factory
        )

        let result = await inspector.inspectDatabase()
        let snapshot = await database.snapshot()

        #expect(result.succeeded == !validationFails)
        #expect(snapshot.validationCount == 1)
        #expect(snapshot.closeCount == 1)
        #expect(snapshot.isClosed)
    }

    @Test("Live monitor controller permits one loop and records lifecycle cancellation")
    func liveMonitorControllerLifecycle() async {
        let controller = LiveMonitorTaskController()

        let testModeStarted = await controller.begin(mode: .xctest, preflightPassed: true, authorized: true)
        #expect(!testModeStarted)
        let monitoringTask = Task {
            guard await controller.begin(mode: .production, preflightPassed: true, authorized: true) else { return }
            do { try await Task.sleep(for: .seconds(60)) } catch {}
            await controller.finish(cancelled: Task.isCancelled)
        }
        while !(await controller.snapshot().isRunning) { await Task.yield() }
        let duplicateStarted = await controller.begin(mode: .production, preflightPassed: true, authorized: true)
        #expect(!duplicateStarted)
        monitoringTask.cancel()
        await monitoringTask.value

        let cancelled = await controller.snapshot()
        #expect(!cancelled.isRunning)
        #expect(cancelled.startCount == 1)
        #expect(cancelled.cancellationCount == 1)

        #expect(await controller.begin(mode: .production, preflightPassed: true, authorized: true))
        await controller.finish(cancelled: false)
        let completed = await controller.snapshot()
        #expect(completed.startCount == 2)
        #expect(completed.cancellationCount == 1)
    }
}

private struct FixtureDatabaseSnapshot: Sendable {
    let validationCount: Int
    let closeCount: Int
    let isClosed: Bool
}

private actor FixturePreflightDatabase: PreflightDatabaseChecking {
    private let validationFails: Bool
    private var validationCount = 0
    private var closeCount = 0
    private var isClosed = false

    init(validationFails: Bool) {
        self.validationFails = validationFails
    }

    func validateMigrationReadiness() throws {
        validationCount += 1
        if validationFails { throw ImportHistoryError.statement("Injected validation failure") }
    }

    func close() {
        closeCount += 1
        isClosed = true
    }

    func snapshot() -> FixtureDatabaseSnapshot {
        FixtureDatabaseSnapshot(validationCount: validationCount, closeCount: closeCount, isClosed: isClosed)
    }
}

private struct FixturePreflightDatabaseFactory: PreflightDatabaseOpening {
    let database: FixturePreflightDatabase

    func openDatabase(at url: URL) -> any PreflightDatabaseChecking { database }
}

private actor FixtureReleaseInspector: ReleaseEnvironmentInspecting {
    private let failing: Set<PreflightCheckID>
    private var calls = 0

    init(failing: Set<PreflightCheckID> = []) {
        self.failing = failing
    }

    func inspectExifTool() -> PreflightProbeResult {
        calls += 1
        return result(for: .exifTool, success: .success("ExifTool 13.59 is available.", value: "13.59"))
    }

    func inspectNikonConfiguration() -> PreflightProbeResult {
        calls += 1
        return result(for: .nikonConfiguration, success: .success("Bundled configuration is readable."))
    }

    func inspectTEMPParent() -> PreflightProbeResult {
        calls += 1
        return result(for: .tempDestination, success: .success("Fixture destination is writable."))
    }

    func inspectDatabase() -> PreflightProbeResult {
        calls += 1
        return result(for: .database, success: .success("Fixture database is ready."))
    }

    func inspectDiskArbitration() -> PreflightProbeResult {
        calls += 1
        return result(for: .diskArbitration, success: .success("Fixture service is available."))
    }

    func invocationCount() -> Int { calls }

    private func result(for id: PreflightCheckID, success: PreflightProbeResult) -> PreflightProbeResult {
        failing.contains(id) ? .failure("Injected \(id.rawValue) failure.") : success
    }
}

@Suite("Stage C acceptance composition")
struct StageCAcceptanceCompositionTests {
    @Test("Stage C launcher builds only clean reviewed source and has no prebuilt override")
    func launchHelperEnforcesReviewedSource() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let helperURL = projectRoot.appendingPathComponent("Scripts/launch-stage-c-acceptance.sh")
        let helper = try String(contentsOf: helperURL, encoding: .utf8)

        #expect(!helper.contains("NIKON_STAGE_C_APP_PATH"))
        #expect(helper.contains("${DEVELOPMENT_TEAM:?"))
        #expect(helper.contains("status --porcelain"))
        #expect(helper.contains("rev-parse HEAD"))
        #expect(helper.contains("NIKON_STAGE_C_EXPECTED_HEAD"))
        #expect(helper.contains("clean build"))
        #expect(helper.contains("codesign --verify --deep --strict"))
        #expect(helper.contains("NIKON_IMPORTER_MODE=acceptance"))
        #expect(helper.contains(AppRuntimePolicy.acceptanceAcknowledgementArgument))
        #expect(helper.contains("LLVM_PROFILE_FILE=\"${profile_output_pattern}\""))
        #expect(helper.contains("profile_output_dir=\"${derived_data}/ProfileData\""))
        #expect(helper.contains("NikonCardImporter-%p-%m.profraw"))
        #expect(helper.contains("/bin/mkdir -p -- \"${profile_output_dir}\""))
        #expect(helper.contains("print \"LLVM profile output: ${profile_output_pattern}\""))
        #expect(helper.contains("stage_c_require_profile_outside_project"))
        #expect(!helper.contains("LLVM_PROFILE_FILE=default.profraw"))
        #expect(!helper.contains("LLVM_PROFILE_FILE=\"default.profraw\""))

        let teamCheck = try #require(helper.range(of: "${DEVELOPMENT_TEAM:?"))
        let build = try #require(helper.range(of: "/usr/bin/xcodebuild"))
        let signature = try #require(helper.range(of: "/usr/bin/codesign --verify"))
        let profileDirectory = try #require(helper.range(of: "/bin/mkdir -p -- \"${profile_output_dir}\""))
        let launch = try #require(helper.range(of: "LLVM_PROFILE_FILE=\"${profile_output_pattern}\""))
        #expect(teamCheck.lowerBound < build.lowerBound)
        #expect(build.lowerBound < signature.lowerBound)
        #expect(signature.lowerBound < profileDirectory.lowerBound)
        #expect(profileDirectory.lowerBound < launch.lowerBound)
    }

    @Test("Stage C profile containment policy rejects canonical project aliases but permits siblings")
    func profileContainmentPolicyIsCanonicalAndBoundarySafe() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let policyURL = projectRoot.appendingPathComponent("Scripts/stage-c-path-safety.zsh")
        let root = try stageCTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let checkout = root.appendingPathComponent("Nikon Card Importer", isDirectory: true)
        let sibling = root.appendingPathComponent("Nikon Card Importer-Signed", isDirectory: true)
        let outside = root.appendingPathComponent("DerivedData", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("checkout-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)

        #expect(try runStageCPathPolicy(
            policyURL: policyURL,
            projectRoot: checkout,
            candidate: checkout.appendingPathComponent("ProfileData")
        ) != 0)
        #expect(try runStageCPathPolicy(
            policyURL: policyURL,
            projectRoot: checkout,
            candidate: checkout.appendingPathComponent("../Nikon Card Importer/ProfileData")
        ) != 0)
        #expect(try runStageCPathPolicy(
            policyURL: policyURL,
            projectRoot: checkout,
            candidate: alias.appendingPathComponent("ProfileData")
        ) != 0)
        #expect(try runStageCPathPolicy(
            policyURL: policyURL,
            projectRoot: checkout,
            candidate: sibling.appendingPathComponent("ProfileData")
        ) == 0)
        #expect(try runStageCPathPolicy(
            policyURL: policyURL,
            projectRoot: checkout,
            candidate: outside.appendingPathComponent("ProfileData")
        ) == 0)
    }

    @Test("Acceptance activation requires the exact paired opt-in and production remains default")
    func activationIsExplicitAndFailClosed() {
        let clean = AppRuntimePolicy.resolve(
            environment: [:],
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: []
        )
        #expect(clean == .ready(.production))

        let accepted = AppRuntimePolicy.resolve(
            environment: [AppRuntimePolicy.acceptanceEnvironmentKey: AppRuntimePolicy.acceptanceEnvironmentValue],
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: [AppRuntimePolicy.acceptanceAcknowledgementArgument]
        )
        #expect(accepted == .ready(.acceptance))

        let environmentOnly = AppRuntimePolicy.resolve(
            environment: [AppRuntimePolicy.acceptanceEnvironmentKey: AppRuntimePolicy.acceptanceEnvironmentValue],
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: []
        )
        let argumentOnly = AppRuntimePolicy.resolve(
            environment: [:],
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: [AppRuntimePolicy.acceptanceAcknowledgementArgument]
        )
        guard case let .blocked(environmentMessage) = environmentOnly,
              case let .blocked(argumentMessage) = argumentOnly else {
            Issue.record("Partial acceptance activation must fail closed")
            return
        }
        #expect(environmentMessage.contains("incomplete"))
        #expect(argumentMessage.contains("incomplete"))
    }

    @Test("XCTest, preview, and fixture isolation override acceptance flags")
    func isolatedModesCannotActivateAcceptance() {
        let activation = [
            AppRuntimePolicy.acceptanceEnvironmentKey: AppRuntimePolicy.acceptanceEnvironmentValue
        ]
        let acknowledgement = [AppRuntimePolicy.acceptanceAcknowledgementArgument]

        #expect(AppRuntimePolicy.resolve(
            environment: activation,
            xctestClassPresent: true,
            testBundlePresent: false,
            arguments: acknowledgement
        ) == .ready(.xctest))
        #expect(AppRuntimePolicy.resolve(
            environment: activation.merging(["XCODE_RUNNING_FOR_PREVIEWS": "1"]) { _, new in new },
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: acknowledgement
        ) == .ready(.preview))
        #expect(AppRuntimePolicy.resolve(
            environment: activation.merging(["NIKON_IMPORTER_FIXTURE_MODE": "1"]) { _, new in new },
            xctestClassPresent: false,
            testBundlePresent: false,
            arguments: acknowledgement
        ) == .ready(.fixture))
        #expect(!AppBootstrapMode.xctest.permitsLiveServices)
        #expect(!AppBootstrapMode.preview.permitsLiveServices)
        #expect(!AppBootstrapMode.fixture.permitsLiveServices)
        #expect(AppBootstrapMode.acceptance.permitsLiveServices)
    }

    @Test("Portable production and acceptance storage never alias")
    func storageResolutionIsPortableAndSeparate() {
        let home = URL(fileURLWithPath: "/fixture/home", isDirectory: true)
        let production = AppCompositionConfiguration.resolve(mode: .production, homeDirectory: home)
        let acceptance = AppCompositionConfiguration.resolve(mode: .acceptance, homeDirectory: home)

        #expect(production.storage.destinationRoot.path == "/fixture/home/Pictures/TEMP")
        #expect(acceptance.storage.destinationRoot.path == "/fixture/home/Pictures/NikonCardImporter-Acceptance")
        #expect(production.storage.databaseURL.path == "/fixture/home/Library/Application Support/Nikon Card Importer/ImportHistory.sqlite")
        #expect(acceptance.storage.databaseURL.path == "/fixture/home/Library/Application Support/Nikon Card Importer Acceptance/ImportHistory.sqlite")
        #expect(production.storage.destinationRoot != acceptance.storage.destinationRoot)
        #expect(production.storage.databaseURL != acceptance.storage.databaseURL)
        #expect(production.ejectionCapability == .automaticProduction)
        #expect(acceptance.ejectionCapability == .suppressedAcceptance)
    }

    @Test("Acceptance preflight checks and closes only its selected database without creating the scratch root")
    func preflightUsesOnlyAcceptanceStorageAndCreatesNoDestination() async throws {
        let home = try stageCTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Pictures", isDirectory: true),
            withIntermediateDirectories: true
        )
        let configuration = AppCompositionConfiguration.resolve(mode: .acceptance, homeDirectory: home)
        let database = StageCPreflightDatabase()
        let factory = StageCPreflightFactory(database: database)
        let inspector = SystemReleaseEnvironmentInspector(
            databaseURL: configuration.storage.databaseURL,
            tempRootURL: configuration.storage.destinationRoot,
            databaseFactory: factory
        )

        let destination = await inspector.inspectTEMPParent()
        let history = await inspector.inspectDatabase()

        #expect(destination.succeeded)
        #expect(history.succeeded)
        #expect(factory.openedURLs == [configuration.storage.databaseURL])
        #expect(await database.validationCount == 1)
        #expect(await database.closeCount == 1)
        #expect(!FileManager.default.fileExists(atPath: configuration.storage.destinationRoot.path))
        #expect(!FileManager.default.fileExists(atPath: configuration.storage.databaseURL.path))
        #expect(!FileManager.default.fileExists(atPath: configuration.storage.databaseURL.deletingLastPathComponent().path))
    }

    @Test("Acceptance history is independent and its planner previews only the scratch root")
    func separateHistoryAndScratchPlan() async throws {
        let root = try stageCTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let productionConfiguration = AppCompositionConfiguration.resolve(mode: .production, homeDirectory: root)
        let acceptanceConfiguration = AppCompositionConfiguration.resolve(mode: .acceptance, homeDirectory: root)
        let production = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("production.sqlite"))
        let acceptance = try SQLiteImportHistory(databaseURL: root.appendingPathComponent("acceptance.sqlite"))
        let identity = PrimaryCaptureIdentity(cameraSerialNumber: "stage-c-camera", shutterCount: 42, fileType: "JPG")
        try await production.recordCompleted([
            HistoricalAsset(primaryIdentity: identity, fallbackKey: nil, sha256: "production-only")
        ])
        let source = root.appendingPathComponent("Card/DCIM/100NIKON/DSC_0042.JPG")
        let metadata = NikonMetadata(
            fileType: "JPG",
            cameraModel: "NIKON Z 8",
            cameraSerialNumber: identity.cameraSerialNumber,
            shutterCount: identity.shutterCount,
            captureTimestamp: "2026:07:28 10:00:00",
            captureSubseconds: "01",
            colorSpace: "sRGB",
            pictureControlName: "Standard",
            flash: NikonFlashMetadata()
        )
        let volume = MountedVolume(id: "stage-c-volume", name: "NIKON Z 8", mountURL: root.appendingPathComponent("Card"))
        let scan = CardScan(
            volume: volume,
            dcimURL: root.appendingPathComponent("Card/DCIM"),
            files: [ScannedFile(sourceURL: source, dcimRelativePath: "100NIKON/DSC_0042.JPG", byteCount: 10, metadata: metadata)]
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let productionPlan = try await ImportPlanner(
            history: production,
            destinationRoot: productionConfiguration.storage.destinationRoot,
            now: { now }
        ).makePlan(from: scan)
        let acceptancePlan = try await ImportPlanner(
            history: acceptance,
            destinationRoot: acceptanceConfiguration.storage.destinationRoot,
            now: { now }
        ).makePlan(from: scan)

        #expect(productionPlan.previouslyImportedCount == 1)
        #expect(acceptancePlan.newCount == 1)
        #expect(acceptancePlan.destinationPreview?.deletingLastPathComponent() == acceptanceConfiguration.storage.destinationRoot)
        #expect(!FileManager.default.fileExists(atPath: acceptanceConfiguration.storage.destinationRoot.path))
        try await production.close()
        try await acceptance.close()
    }

    @Test("Acceptance banner, acknowledgement, eject controls, and diagnostics state the active guardrails")
    func presentationAndDiagnosticsAreExplicit() {
        let configuration = AppCompositionConfiguration.resolve(
            mode: .acceptance,
            homeDirectory: URL(fileURLWithPath: "/fixture/home", isDirectory: true)
        )
        let banner = AcceptanceUIPolicy.banner(configuration: configuration)
        #expect(banner?.contains("STAGE C ACCEPTANCE MODE") == true)
        #expect(banner?.contains(configuration.storage.destinationRoot.path) == true)
        #expect(banner?.contains(configuration.storage.databaseURL.path) == true)
        #expect(banner?.contains("Automatic ejection disabled") == true)
        #expect(AcceptanceUIPolicy.requiresMonitoringAcknowledgement(mode: .acceptance))
        #expect(!AcceptanceUIPolicy.canAuthorizeMonitoring(mode: .acceptance, acknowledged: false))
        #expect(AcceptanceUIPolicy.canAuthorizeMonitoring(mode: .acceptance, acknowledged: true))
        #expect(!AcceptanceUIPolicy.showsExplicitEject(mode: .acceptance))
        #expect(AcceptanceUIPolicy.showsExplicitEject(mode: .production))

        let report = PreflightReport(
            checks: [],
            exifToolVersion: "13.59",
            configurationStatus: "Bundled NikonFlash.config is readable.",
            databaseURL: configuration.storage.databaseURL,
            tempRootURL: configuration.storage.destinationRoot
        )
        let diagnostics = AppDiagnostics(
            report: report,
            mode: .acceptance,
            ejectionCapability: configuration.ejectionCapability
        )
        #expect(diagnostics.copyText.contains("Mode: acceptance"))
        #expect(diagnostics.copyText.contains(configuration.storage.destinationRoot.path))
        #expect(diagnostics.copyText.contains(configuration.storage.databaseURL.path))
        #expect(diagnostics.copyText.contains("suppressed for controlled acceptance"))
        #expect(!diagnostics.copyText.contains("SerialNumber"))
        #expect(!diagnostics.copyText.contains("ShutterCount"))
        #expect(!diagnostics.copyText.contains("DCIM"))
    }

    @Test("Acceptance coordinator records suppression and never calls an ejector across finalization, empty, recovery, or retry paths")
    @MainActor
    func ejectionIsStructurallySuppressed() async throws {
        let fixture = stageCCoordinatorFixture()
        let ejector = StageCFailingEjector()
        let finalization = StageCFinalizationStore(
            awaiting: fixture.unfinalizedSession,
            finalized: fixture.finalizedSession
        )
        let finalizingModel = stageCModel(
            fixture: fixture,
            finalizer: finalization,
            ejectPersistence: finalization,
            ejector: ejector,
            state: .waitingForCard
        )

        await finalizingModel.restorePersistedState()

        guard case let .completed(completed) = finalizingModel.state else {
            Issue.record("Acceptance finalization should complete without ejection")
            return
        }
        #expect(completed.ejectAttempt.ejectResult == .suppressedAcceptance)
        #expect(completed.ejectAttempt.errorMessage?.contains("card remains mounted") == true)
        #expect(await finalization.recordedAttempts.count == 1)

        let emptyPlan = ImportPlan(scan: fixture.scan, items: [], requiredBytes: 0, destinationPreview: nil)
        let emptyModel = stageCModel(
            fixture: fixture,
            finalizer: nil,
            ejectPersistence: finalization,
            ejector: ejector,
            state: .preview(emptyPlan)
        )
        await emptyModel.ejectEmptyPlan()
        guard case .preview = emptyModel.state else {
            Issue.record("Acceptance empty plan must remain a preview without an eject control")
            return
        }

        let recoveryModel = stageCModel(
            fixture: fixture,
            finalizer: nil,
            ejectPersistence: finalization,
            ejector: ejector,
            state: .recoverable(fixture.recoverableSession, .cancelled)
        )
        await recoveryModel.ejectRecoverable(fixture.recoverableSession, reason: .cancelled)
        #expect(recoveryModel.recoveryEjectMessage?.contains("disabled") == true)

        let failedAttempt = EjectAttemptRecord(
            id: "failed-eject",
            sessionID: fixture.finalizedSession.id,
            sourceVolumeID: fixture.volume.id,
            sourceVolumeName: fixture.volume.name,
            mountURL: fixture.volume.mountURL,
            deviceEvidence: nil,
            mode: .automatic,
            attemptedAt: Date(),
            unmountResult: .failed,
            ejectResult: .failed,
            errorCode: "injected",
            errorMessage: "Injected failure"
        )
        let retrySummary = ImportCompletionSummary(
            session: fixture.finalizedSession,
            sourceVolume: fixture.volume,
            destinationURL: fixture.finalizedSession.destinationURL,
            copiedCount: 1,
            skippedCount: 0,
            failedCount: 0,
            metadataComplete: true,
            ejectAttempt: failedAttempt
        )
        let retryModel = stageCModel(
            fixture: fixture,
            finalizer: nil,
            ejectPersistence: finalization,
            ejector: ejector,
            state: .ejectFailed(retrySummary)
        )
        await retryModel.retryEject(retrySummary)
        guard case let .completed(retried) = retryModel.state else {
            Issue.record("Acceptance retry path should resolve as suppressed without calling eject")
            return
        }
        #expect(retried.ejectAttempt.ejectResult == .suppressedAcceptance)
        #expect(await ejector.calls == 0)
        #expect(finalizingModel.ejectionCapabilityPolicy == .suppressedAcceptance)
        #expect(EjectionCapabilityPolicy.automaticProduction.permitsAutomaticEjection)
        #expect(EjectionCapabilityPolicy.automaticProduction.permitsExplicitEjection)
    }
}

private actor StageCPreflightDatabase: PreflightDatabaseChecking {
    private(set) var validationCount = 0
    private(set) var closeCount = 0

    func validateMigrationReadiness() {
        validationCount += 1
    }

    func close() {
        closeCount += 1
    }
}

private final class StageCPreflightFactory: @unchecked Sendable, PreflightDatabaseOpening {
    let database: StageCPreflightDatabase
    private let lock = NSLock()
    private var _openedURLs: [URL] = []

    init(database: StageCPreflightDatabase) {
        self.database = database
    }

    var openedURLs: [URL] {
        lock.withLock { _openedURLs }
    }

    func openDatabase(at url: URL) -> any PreflightDatabaseChecking {
        lock.withLock { _openedURLs.append(url) }
        return database
    }
}

private struct StageCEmptyVolumeProvider: MountedVolumeProviding {
    func mountedVolumes() -> [MountedVolume] { [] }
}

private actor StageCEmptyMetadataReader: NikonMetadataReading {
    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] { [:] }
}

private actor StageCEmptyHistory: ImportHistoryQuerying {
    func containsCompleted(_ identity: PrimaryCaptureIdentity) -> Bool { false }
    func completedCandidates(for key: FallbackCaptureKey) -> [HistoricalAsset] { [] }
}

private actor StageCFailingEjector: SafeEjecting {
    private(set) var calls = 0

    func eject(_ expected: MountedVolume) throws -> EjectExecution {
        calls += 1
        throw SafeEjectError.ejectFailed("The acceptance ejector must never be called")
    }
}

private actor StageCFinalizationStore: SessionFinalizing, EjectStatePersisting {
    private var awaiting: CopySessionRecord?
    private let finalized: CopySessionRecord
    private(set) var recordedAttempts: [EjectAttemptRecord] = []

    init(awaiting: CopySessionRecord?, finalized: CopySessionRecord) {
        self.awaiting = awaiting
        self.finalized = finalized
    }

    func finalizeSession(id: String) -> CopySessionRecord {
        awaiting = nil
        return finalized
    }

    func sessionsAwaitingFinalization() -> [CopySessionRecord] {
        awaiting.map { [$0] } ?? []
    }

    func recordEjectAttempt(_ attempt: EjectAttemptRecord) {
        recordedAttempts.append(attempt)
    }

    func latestEjectAttempt(sessionID: String) -> EjectAttemptRecord? {
        recordedAttempts.last(where: { $0.sessionID == sessionID })
    }

    func completedSessionsNeedingEjectResolution() -> [(CopySessionRecord, EjectAttemptRecord?)] { [] }
    func legacyCompletedSessionsNeedingManualResolution() -> [CopySessionRecord] { [] }
    func latestResolvedCompletedSession() -> (CopySessionRecord, EjectAttemptRecord)? { nil }
}

private struct StageCCoordinatorFixture {
    let volume: MountedVolume
    let scan: CardScan
    let unfinalizedSession: CopySessionRecord
    let finalizedSession: CopySessionRecord
    let recoverableSession: CopySessionRecord
}

private func stageCCoordinatorFixture() -> StageCCoordinatorFixture {
    let root = URL(fileURLWithPath: "/private/tmp/StageC-Coordinator-Fixture", isDirectory: true)
    let volume = MountedVolume(id: "stage-c-volume", name: "NIKON Z 8", mountURL: root.appendingPathComponent("Card"))
    let metadata = NikonMetadata(
        fileType: "JPG",
        cameraModel: "NIKON Z 8",
        cameraSerialNumber: "stage-c-camera",
        shutterCount: 1,
        captureTimestamp: "2026:07:28 10:00:00",
        captureSubseconds: "01",
        colorSpace: "sRGB",
        pictureControlName: "Standard",
        flash: NikonFlashMetadata()
    )
    let file = ScannedFile(
        sourceURL: volume.mountURL.appendingPathComponent("DCIM/100NIKON/DSC_0001.JPG"),
        dcimRelativePath: "100NIKON/DSC_0001.JPG",
        byteCount: 10,
        metadata: metadata
    )
    let scan = CardScan(volume: volume, dcimURL: volume.mountURL.appendingPathComponent("DCIM"), files: [file])
    let item = PlannedImportItem(file: file, disposition: .new, attentionReason: nil)
    let destination = root.appendingPathComponent("Acceptance/2026-07-28 10-00-00")
    let attempt = CopyAttemptRecord(
        id: "stage-c-attempt",
        sessionID: "stage-c-session",
        item: item,
        destinationURL: destination.appendingPathComponent(item.file.dcimRelativePath),
        partialURL: destination.appendingPathComponent(item.file.dcimRelativePath + ".partial"),
        status: .complete,
        copiedBytes: item.file.byteCount,
        finalSHA256: "fixture",
        lastError: nil
    )
    let unfinalized = CopySessionRecord(
        id: "stage-c-session",
        sourceVolumeID: volume.id,
        sourceVolumeName: volume.name,
        sourceMountURL: volume.mountURL,
        sourceMountPathWasRecorded: true,
        destinationURL: destination,
        status: .completed,
        finalizedAt: nil,
        skippedFiles: 0,
        attempts: [attempt]
    )
    let finalized = CopySessionRecord(
        id: unfinalized.id,
        sourceVolumeID: unfinalized.sourceVolumeID,
        sourceVolumeName: unfinalized.sourceVolumeName,
        sourceMountURL: unfinalized.sourceMountURL,
        sourceMountPathWasRecorded: true,
        destinationURL: unfinalized.destinationURL,
        status: .completed,
        finalizedAt: Date(),
        skippedFiles: 0,
        attempts: [attempt]
    )
    let recoverable = CopySessionRecord(
        id: unfinalized.id,
        sourceVolumeID: unfinalized.sourceVolumeID,
        sourceVolumeName: unfinalized.sourceVolumeName,
        sourceMountURL: unfinalized.sourceMountURL,
        sourceMountPathWasRecorded: true,
        destinationURL: unfinalized.destinationURL,
        status: .recoverable,
        finalizedAt: nil,
        skippedFiles: 0,
        attempts: [attempt]
    )
    return StageCCoordinatorFixture(
        volume: volume,
        scan: scan,
        unfinalizedSession: unfinalized,
        finalizedSession: finalized,
        recoverableSession: recoverable
    )
}

@MainActor
private func stageCModel(
    fixture: StageCCoordinatorFixture,
    finalizer: (any SessionFinalizing)?,
    ejectPersistence: (any EjectStatePersisting)?,
    ejector: any SafeEjecting,
    state: ImportDashboardModel.State
) -> ImportDashboardModel {
    let root = URL(fileURLWithPath: "/private/tmp/StageC-Coordinator-Fixture/Acceptance", isDirectory: true)
    return ImportDashboardModel(
        monitor: CardMonitor(provider: StageCEmptyVolumeProvider()),
        scanner: CardScanner(metadataReader: StageCEmptyMetadataReader()),
        planner: ImportPlanner(history: StageCEmptyHistory(), destinationRoot: root),
        seeder: nil,
        tempRoot: root,
        finalizer: finalizer,
        ejectPersistence: ejectPersistence,
        ejector: ejector,
        ejectionCapability: .suppressedAcceptance,
        initialState: state,
        initialVolume: fixture.volume
    )
}

private func stageCTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("NikonCardImporter-StageC-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func runStageCPathPolicy(
    policyURL: URL,
    projectRoot: URL,
    candidate: URL
) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = [
        "-c",
        ". \"$1\"; stage_c_require_profile_outside_project \"$2\" \"$3\"",
        "--",
        policyURL.path,
        projectRoot.path,
        candidate.path
    ]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}
