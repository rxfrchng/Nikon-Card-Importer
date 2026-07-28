import AppKit
import DiskArbitration
import Foundation

enum AppBootstrapMode: String, Hashable, Sendable {
    case production
    case acceptance
    case xctest
    case preview
    case fixture

    var permitsLiveServices: Bool { self == .production || self == .acceptance }
}

enum EjectionCapabilityPolicy: String, Hashable, Sendable {
    case automaticProduction
    case suppressedAcceptance

    var permitsAutomaticEjection: Bool { self == .automaticProduction }
    var permitsExplicitEjection: Bool { self == .automaticProduction }

    var diagnosticDescription: String {
        switch self {
        case .automaticProduction:
            "Production automatic and explicit safe ejection enabled"
        case .suppressedAcceptance:
            "Automatic and explicit ejection suppressed for controlled acceptance"
        }
    }
}

struct AppStorageConfiguration: Equatable, Sendable {
    let destinationRoot: URL
    let databaseURL: URL

    static func resolve(mode: AppBootstrapMode, homeDirectory: URL) -> AppStorageConfiguration {
        let pictures = homeDirectory.appendingPathComponent("Pictures", isDirectory: true)
        let applicationSupport = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        switch mode {
        case .acceptance:
            return AppStorageConfiguration(
                destinationRoot: pictures.appendingPathComponent("NikonCardImporter-Acceptance", isDirectory: true),
                databaseURL: applicationSupport
                    .appendingPathComponent("Nikon Card Importer Acceptance", isDirectory: true)
                    .appendingPathComponent("ImportHistory.sqlite")
            )
        case .production:
            return AppStorageConfiguration(
                destinationRoot: pictures.appendingPathComponent("TEMP", isDirectory: true),
                databaseURL: applicationSupport
                    .appendingPathComponent("Nikon Card Importer", isDirectory: true)
                    .appendingPathComponent("ImportHistory.sqlite")
            )
        case .xctest, .preview, .fixture:
            return AppStorageConfiguration(
                destinationRoot: URL(fileURLWithPath: "/private/tmp/NikonCardImporter-Isolated", isDirectory: true),
                databaseURL: URL(fileURLWithPath: "/private/tmp/NikonCardImporter-Isolated/ImportHistory.sqlite")
            )
        }
    }
}

struct AppCompositionConfiguration: Equatable, Sendable {
    let mode: AppBootstrapMode
    let storage: AppStorageConfiguration
    let ejectionCapability: EjectionCapabilityPolicy

    static func resolve(
        mode: AppBootstrapMode,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AppCompositionConfiguration {
        AppCompositionConfiguration(
            mode: mode,
            storage: .resolve(mode: mode, homeDirectory: homeDirectory),
            ejectionCapability: mode == .acceptance ? .suppressedAcceptance : .automaticProduction
        )
    }
}

enum AppBootstrapResolution: Equatable, Sendable {
    case ready(AppBootstrapMode)
    case blocked(String)

    var mode: AppBootstrapMode? {
        guard case let .ready(mode) = self else { return nil }
        return mode
    }
}

struct AppRuntimePolicy {
    static let acceptanceEnvironmentKey = "NIKON_IMPORTER_MODE"
    static let acceptanceEnvironmentValue = "acceptance"
    static let acceptanceAcknowledgementArgument = "--nikon-stage-c-ack=STAGE-C-ACCEPTANCE-COPY-TO-SCRATCH-NO-EJECT"

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        xctestClassPresent: Bool = NSClassFromString("XCTestCase") != nil,
        testBundlePresent: Bool = Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }),
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppBootstrapResolution {
        if environment["NIKON_IMPORTER_FIXTURE_MODE"] == "1" { return .ready(.fixture) }
        let hasTestArgument = arguments.contains { argument in
            let value = argument.lowercased()
            return value.contains("xctest") || value.contains("testconfiguration")
        }
        if xctestClassPresent || testBundlePresent || hasTestArgument
            || ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCInjectBundleInto", "XCTestSessionIdentifier"].contains(where: { environment[$0] != nil }) {
            return .ready(.xctest)
        }
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return .ready(.preview) }

        let requestedValue = environment[acceptanceEnvironmentKey]
        let acceptanceRequested = requestedValue == acceptanceEnvironmentValue
        let acknowledgementPresent = arguments.contains(acceptanceAcknowledgementArgument)
        if acceptanceRequested || acknowledgementPresent {
            guard acceptanceRequested, acknowledgementPresent else {
                return .blocked(
                    "Stage C acceptance activation is incomplete. Set \(acceptanceEnvironmentKey)=\(acceptanceEnvironmentValue) and pass the exact acknowledgement argument. Live monitoring remains disabled."
                )
            }
            return .ready(.acceptance)
        }
        if let requestedValue, requestedValue != "production" {
            return .blocked(
                "Unknown \(acceptanceEnvironmentKey) value “\(requestedValue)”. Use production or the documented paired Stage C acceptance activation. Live monitoring remains disabled."
            )
        }
        return .ready(.production)
    }

    static func mode(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        xctestClassPresent: Bool = NSClassFromString("XCTestCase") != nil,
        testBundlePresent: Bool = Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }),
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppBootstrapMode {
        resolve(
            environment: environment,
            xctestClassPresent: xctestClassPresent,
            testBundlePresent: testBundlePresent,
            arguments: arguments
        ).mode ?? .fixture
    }

    static func shouldStartLiveMonitoring(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        xctestClassPresent: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        mode(
            environment: environment,
            xctestClassPresent: xctestClassPresent,
            testBundlePresent: false,
            arguments: []
        ).permitsLiveServices
    }

    static func currentMode() -> AppBootstrapMode {
        mode()
    }

    static func currentResolution() -> AppBootstrapResolution {
        resolve()
    }
}

struct AppCompositionPolicy {
    static func shouldConstructLiveServices(
        mode: AppBootstrapMode,
        preflightPassed: Bool,
        liveMonitoringAuthorized: Bool
    ) -> Bool {
        mode.permitsLiveServices && preflightPassed && liveMonitoringAuthorized
    }
}

struct AcceptanceUIPolicy: Equatable, Sendable {
    static func requiresMonitoringAcknowledgement(mode: AppBootstrapMode) -> Bool {
        mode == .acceptance
    }

    static func canAuthorizeMonitoring(mode: AppBootstrapMode, acknowledged: Bool) -> Bool {
        mode != .acceptance || acknowledged
    }

    static func showsExplicitEject(mode: AppBootstrapMode) -> Bool {
        mode != .acceptance
    }

    static func banner(configuration: AppCompositionConfiguration) -> String? {
        guard configuration.mode == .acceptance else { return nil }
        return """
        STAGE C ACCEPTANCE MODE
        Scratch root: \(configuration.storage.destinationRoot.path)
        Separate database: \(configuration.storage.databaseURL.path)
        Automatic ejection disabled
        """
    }
}

struct LiveMonitorTaskSnapshot: Equatable, Sendable {
    let isRunning: Bool
    let startCount: Int
    let cancellationCount: Int
}

actor LiveMonitorTaskController {
    private var isRunning = false
    private var startCount = 0
    private var cancellationCount = 0

    func begin(mode: AppBootstrapMode, preflightPassed: Bool, authorized: Bool) -> Bool {
        guard AppCompositionPolicy.shouldConstructLiveServices(
            mode: mode,
            preflightPassed: preflightPassed,
            liveMonitoringAuthorized: authorized
        ), !isRunning else { return false }
        isRunning = true
        startCount += 1
        return true
    }

    func finish(cancelled: Bool) {
        guard isRunning else { return }
        isRunning = false
        if cancelled { cancellationCount += 1 }
    }

    func snapshot() -> LiveMonitorTaskSnapshot {
        LiveMonitorTaskSnapshot(isRunning: isRunning, startCount: startCount, cancellationCount: cancellationCount)
    }
}

enum PreflightCheckID: String, CaseIterable, Hashable, Sendable {
    case exifTool
    case nikonConfiguration
    case tempDestination
    case database
    case diskArbitration
    case privacy
}

enum PreflightStatus: String, Hashable, Sendable {
    case passed
    case warning
    case failed
}

struct PreflightCheck: Identifiable, Hashable, Sendable {
    var id: PreflightCheckID
    let title: String
    let status: PreflightStatus
    let detail: String
    let action: String?
}

struct PreflightReport: Hashable, Sendable {
    let checks: [PreflightCheck]
    let exifToolVersion: String?
    let configurationStatus: String
    let databaseURL: URL
    let tempRootURL: URL

    var canStartMonitoring: Bool { !checks.contains(where: { $0.status == .failed }) }
}

struct PreflightProbeResult: Hashable, Sendable {
    let succeeded: Bool
    let detail: String
    let value: String?

    static func success(_ detail: String, value: String? = nil) -> Self {
        Self(succeeded: true, detail: detail, value: value)
    }

    static func failure(_ detail: String) -> Self {
        Self(succeeded: false, detail: detail, value: nil)
    }
}

protocol ReleaseEnvironmentInspecting: Sendable {
    func inspectExifTool() async -> PreflightProbeResult
    func inspectNikonConfiguration() async -> PreflightProbeResult
    func inspectTEMPParent() async -> PreflightProbeResult
    func inspectDatabase() async -> PreflightProbeResult
    func inspectDiskArbitration() async -> PreflightProbeResult
}

protocol ReleasePreflightChecking: Sendable {
    func run() async -> PreflightReport
}

protocol PreflightDatabaseChecking: Sendable {
    func validateMigrationReadiness() async throws
    func close() async throws
}

protocol PreflightDatabaseOpening: Sendable {
    func openDatabase(at url: URL) throws -> any PreflightDatabaseChecking
}

struct SQLitePreflightDatabaseFactory: PreflightDatabaseOpening {
    func openDatabase(at url: URL) throws -> any PreflightDatabaseChecking {
        try SQLiteImportHistory(databaseURL: url)
    }
}

extension SQLiteImportHistory: PreflightDatabaseChecking {
    func validateMigrationReadiness() throws {
        _ = try isEmpty()
    }
}

actor ReleasePreflightService: ReleasePreflightChecking {
    private let inspector: any ReleaseEnvironmentInspecting
    private let databaseURL: URL
    private let tempRootURL: URL
    private let destinationTitle: String

    init(
        inspector: any ReleaseEnvironmentInspecting,
        databaseURL: URL,
        tempRootURL: URL,
        destinationTitle: String = "Pictures/TEMP destination"
    ) {
        self.inspector = inspector
        self.databaseURL = databaseURL
        self.tempRootURL = tempRootURL
        self.destinationTitle = destinationTitle
    }

    static func live(fileManager: FileManager = .default) -> ReleasePreflightService {
        live(configuration: .resolve(mode: .production, homeDirectory: fileManager.homeDirectoryForCurrentUser), fileManager: fileManager)
    }

    static func live(
        configuration: AppCompositionConfiguration,
        fileManager: FileManager = .default
    ) -> ReleasePreflightService {
        let destination = configuration.storage.destinationRoot
        let database = configuration.storage.databaseURL
        return ReleasePreflightService(
            inspector: SystemReleaseEnvironmentInspector(
                databaseURL: database,
                tempRootURL: destination
            ),
            databaseURL: database,
            tempRootURL: destination,
            destinationTitle: configuration.mode == .acceptance
                ? "Stage C acceptance scratch destination"
                : "Pictures/TEMP destination"
        )
    }

    func run() async -> PreflightReport {
        async let exifTool = inspector.inspectExifTool()
        async let configuration = inspector.inspectNikonConfiguration()
        async let temp = inspector.inspectTEMPParent()
        async let database = inspector.inspectDatabase()
        async let diskArbitration = inspector.inspectDiskArbitration()
        let (tool, config, destination, history, disk) = await (exifTool, configuration, temp, database, diskArbitration)

        return PreflightReport(
            checks: [
                check(.exifTool, "ExifTool", tool, "Install ExifTool in /usr/local/bin or /opt/homebrew/bin, then retry."),
                check(.nikonConfiguration, "Nikon flash configuration", config, "Rebuild the app with NikonFlash.config in the Resources phase."),
                check(.tempDestination, destinationTitle, destination, "Make Pictures writable or choose an account with access, then retry."),
                check(.database, "Import history database", history, "Check Application Support permissions and available disk space, then retry."),
                check(.diskArbitration, "Disk Arbitration", disk, "Restart macOS if Disk Arbitration is unavailable. No disk operation was attempted."),
                PreflightCheck(
                    id: .privacy,
                    title: "Removable-volume privacy",
                    status: .warning,
                    detail: "macOS may request Removable Volumes access when live card monitoring begins.",
                    action: "Allow access only when you are ready to review a Nikon card; automated tests never request it."
                )
            ],
            exifToolVersion: tool.value,
            configurationStatus: config.detail,
            databaseURL: databaseURL,
            tempRootURL: tempRootURL
        )
    }

    private func check(_ id: PreflightCheckID, _ title: String, _ result: PreflightProbeResult, _ action: String) -> PreflightCheck {
        PreflightCheck(id: id, title: title, status: result.succeeded ? .passed : .failed, detail: result.detail, action: result.succeeded ? nil : action)
    }
}

actor SystemReleaseEnvironmentInspector: ReleaseEnvironmentInspecting {
    private let databaseURL: URL
    private let tempRootURL: URL
    private let fileManager: FileManager
    private let databaseFactory: any PreflightDatabaseOpening

    init(
        databaseURL: URL,
        tempRootURL: URL,
        fileManager: FileManager = .default,
        databaseFactory: any PreflightDatabaseOpening = SQLitePreflightDatabaseFactory()
    ) {
        self.databaseURL = databaseURL
        self.tempRootURL = tempRootURL
        self.fileManager = fileManager
        self.databaseFactory = databaseFactory
    }

    func inspectExifTool() -> PreflightProbeResult {
        guard let executable = ExifToolNikonMetadataReader.defaultExecutableURL(fileManager: fileManager) else {
            return .failure("ExifTool executable was not found.")
        }
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = executable
        process.arguments = ["-ver"]
        process.standardOutput = output
        process.standardError = error
        do {
            try process.run()
            let versionData = output.fileHandleForReading.readDataToEndOfFile()
            let errorData = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(message.isEmpty ? "ExifTool could not run." : "ExifTool could not run: \(message)")
            }
            let version = String(decoding: versionData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .success("ExifTool \(version) is available.", value: version)
        } catch {
            return .failure("ExifTool could not launch: \(error.localizedDescription)")
        }
    }

    func inspectNikonConfiguration() -> PreflightProbeResult {
        guard let url = Bundle.main.url(forResource: "NikonFlash", withExtension: "config"),
              fileManager.isReadableFile(atPath: url.path) else {
            return .failure("Bundled NikonFlash.config is missing or unreadable.")
        }
        return .success("Bundled NikonFlash.config is readable.")
    }

    func inspectTEMPParent() -> PreflightProbeResult {
        let candidate = fileManager.fileExists(atPath: tempRootURL.path) ? tempRootURL : tempRootURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure("The destination parent does not exist: \(candidate.path)")
        }
        guard fileManager.isWritableFile(atPath: candidate.path) else {
            return .failure("The destination parent is not writable: \(candidate.path)")
        }
        return .success("Destination parent is available and reports writable. No import folder or probe file was created.")
    }

    func inspectDatabase() async -> PreflightProbeResult {
        let history: any PreflightDatabaseChecking
        do {
            history = try databaseFactory.openDatabase(at: databaseURL)
        } catch {
            return .failure("SQLite history is unavailable: \(error.localizedDescription)")
        }

        do {
            try await history.validateMigrationReadiness()
        } catch {
            try? await history.close()
            return .failure("SQLite history is unavailable: \(error.localizedDescription)")
        }
        do {
            try await history.close()
            return .success("SQLite history opened and migrations completed.")
        } catch {
            return .failure("SQLite history was validated but could not be closed: \(error.localizedDescription)")
        }
    }

    func inspectDiskArbitration() -> PreflightProbeResult {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return .failure("A Disk Arbitration session could not be created.")
        }
        _ = session
        return .success("Disk Arbitration service is available. No unmount or eject was requested.")
    }
}

struct AppDiagnostics: Equatable, Sendable {
    let version: String
    let build: String
    let exifTool: String
    let configuration: String
    let databaseLocation: String
    let tempRoot: String
    let mode: AppBootstrapMode
    let ejectionPolicy: String

    init(
        bundle: Bundle = .main,
        report: PreflightReport?,
        mode: AppBootstrapMode,
        ejectionCapability: EjectionCapabilityPolicy? = nil
    ) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Not available"
        build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Not available"
        exifTool = report?.exifToolVersion.map { "Available (version \($0))" } ?? "Not checked or unavailable"
        configuration = report?.configurationStatus ?? "Not checked"
        databaseLocation = report?.databaseURL.path ?? "Not available"
        tempRoot = report?.tempRootURL.path ?? "Not available"
        self.mode = mode
        self.ejectionPolicy = (ejectionCapability ?? (mode == .acceptance ? .suppressedAcceptance : .automaticProduction)).diagnosticDescription
    }

    var copyText: String {
        """
        Nikon Card Importer \(version) (\(build))
        Mode: \(mode.rawValue)
        ExifTool: \(exifTool)
        NikonFlash.config: \(configuration)
        Database: \(databaseLocation)
        Destination root: \(tempRoot)
        Ejection policy: \(ejectionPolicy)
        """
    }
}

private struct EmptyMountedVolumeProvider: MountedVolumeProviding {
    func mountedVolumes() -> [MountedVolume] { [] }
}

private actor EmptyMetadataReader: NikonMetadataReading {
    func readMetadata(for files: [URL]) -> [URL: NikonMetadata] { [:] }
}

private actor EmptyImportHistory: ImportHistoryQuerying {
    func containsCompleted(_ identity: PrimaryCaptureIdentity) -> Bool { false }
    func completedCandidates(for key: FallbackCaptureKey) -> [HistoricalAsset] { [] }
}

extension ImportDashboardModel {
    static func isolated() -> ImportDashboardModel {
        let root = URL(fileURLWithPath: "/private/tmp/NikonCardImporter-Isolated", isDirectory: true)
        return ImportDashboardModel(
            monitor: CardMonitor(provider: EmptyMountedVolumeProvider()),
            scanner: CardScanner(metadataReader: EmptyMetadataReader()),
            planner: ImportPlanner(history: EmptyImportHistory(), destinationRoot: root),
            seeder: nil,
            tempRoot: root,
            initialState: .waitingForCard
        )
    }
}
