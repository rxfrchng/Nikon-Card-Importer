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
        #expect(Bundle.main.bundleIdentifier == "com.webbie.NikonCardImporter")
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
