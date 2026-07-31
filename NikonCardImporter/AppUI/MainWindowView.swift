import SwiftUI

struct MainWindowView: View {
    @State private var model: ImportDashboardModel
    @State private var pendingDiscard: CopySessionRecord?
    @State private var pendingHistoryForget = false
    @State private var historySelection: Set<String> = []
    @State private var preflightReport: PreflightReport?
    @State private var isRunningPreflight = false
    @State private var isShowingDiagnostics = false
    @State private var liveMonitoringStarted = false
    @State private var activeBootstrapMode: AppBootstrapMode?
    @State private var activeConfiguration: AppCompositionConfiguration?
    @State private var bootstrapFailure: String?
    @State private var pendingAcceptanceAcknowledgement = false
    @State private var acceptanceAcknowledged = false
    @State private var monitorTaskController = LiveMonitorTaskController()
    private let requestedBootstrapMode: AppBootstrapMode?
    private let usesInjectedModel: Bool
    private let preflightOverride: (any ReleasePreflightChecking)?

    init(
        bootstrapMode: AppBootstrapMode? = nil,
        preflight: (any ReleasePreflightChecking)? = nil,
        model: ImportDashboardModel? = nil
    ) {
        requestedBootstrapMode = bootstrapMode
        usesInjectedModel = model != nil
        preflightOverride = preflight
        _model = State(initialValue: model ?? .isolated())
        _activeBootstrapMode = State(initialValue: bootstrapMode)
        _activeConfiguration = State(initialValue: bootstrapMode.map { .resolve(mode: $0) })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let configuration = activeConfiguration,
                   let banner = AcceptanceUIPolicy.banner(configuration: configuration) {
                    acceptanceBanner(banner)
                }
                Group {
                    if let bootstrapFailure {
                        bootstrapFailureView(bootstrapFailure)
                    } else if activeBootstrapMode == nil {
                        progressView(title: "Preparing application", detail: "Live services remain disabled")
                    } else if activeBootstrapMode?.permitsLiveServices == true, preflightReport == nil {
                        progressView(title: "Checking prerequisites", detail: "No card or destination contents are being scanned")
                    } else if let report = preflightReport, !report.canStartMonitoring {
                        preflightFailureView(report)
                    } else if let report = preflightReport,
                              activeBootstrapMode?.permitsLiveServices == true,
                              !liveMonitoringStarted {
                        preflightReadyView(report)
                    } else {
                        dashboardContent
                    }
                }
            }
            .navigationTitle("Nikon Card Importer")
            .toolbar {
                ToolbarItem {
                    Button("Rescan", systemImage: "arrow.clockwise") {
                        Task { await model.rescan() }
                    }
                    .disabled(activeBootstrapMode?.permitsLiveServices == true && !liveMonitoringStarted)
                    .help("Rescan")
                }
                ToolbarItem {
                    Button("History", systemImage: "clock.arrow.circlepath") { Task { await model.openHistory() } }
                        .disabled(activeBootstrapMode?.permitsLiveServices == true && !liveMonitoringStarted)
                        .help("History")
                }
                ToolbarItem {
                    Button("About & Diagnostics", systemImage: "info.circle") { isShowingDiagnostics = true }
                        .help("Info")
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .task {
            let resolution = requestedBootstrapMode.map(AppBootstrapResolution.ready)
                ?? AppRuntimePolicy.currentResolution()
            switch resolution {
            case let .blocked(message):
                bootstrapFailure = message
                activeBootstrapMode = nil
                activeConfiguration = nil
            case let .ready(resolvedMode):
                bootstrapFailure = nil
                activeBootstrapMode = resolvedMode
                let configuration = AppCompositionConfiguration.resolve(mode: resolvedMode)
                activeConfiguration = configuration
                guard resolvedMode.permitsLiveServices else { return }
                await runPreflight(configuration: configuration)
            }
        }
        .task(id: liveMonitoringStarted) {
            guard liveMonitoringStarted, let report = preflightReport else { return }
            let began = await monitorTaskController.begin(
                mode: activeBootstrapMode ?? .fixture,
                preflightPassed: report.canStartMonitoring,
                authorized: liveMonitoringStarted
            )
            guard began else { return }
            await model.monitorCards()
            await monitorTaskController.finish(cancelled: Task.isCancelled)
        }
        .onDisappear {
            liveMonitoringStarted = false
        }
        .confirmationDialog("Discard partial import?", isPresented: Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } }), titleVisibility: .visible) {
            Button("Discard Partial Import", role: .destructive) {
                if let session = pendingDiscard { Task { await model.discardPartialSession(session) } }
                pendingDiscard = nil
            }
            Button("Keep for Recovery", role: .cancel) { pendingDiscard = nil }
        } message: { Text("This deletes only this session’s partial files and checkpoints. Verified originals are retained.") }
        .sheet(isPresented: Binding(get: { model.isShowingHistory }, set: { if !$0 { model.closeHistory() } })) { historyView }
        .sheet(isPresented: $isShowingDiagnostics) { diagnosticsView }
        .confirmationDialog("Forget selected history?", isPresented: $pendingHistoryForget, titleVisibility: .visible) {
            Button("Forget Selected History", role: .destructive) { Task { await model.forgetHistory(historySelection); historySelection.removeAll() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only database history and duplicate eligibility are removed. Originals, sidecars, TEMP folders, and card files are never deleted.") }
        .confirmationDialog(
            "Authorize Stage C acceptance monitoring?",
            isPresented: $pendingAcceptanceAcknowledgement,
            titleVisibility: .visible
        ) {
            Button("Acknowledge and Start Monitoring") {
                acceptanceAcknowledged = true
                authorizeLiveMonitoring()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let configuration = activeConfiguration {
                Text(
                    "Files will be copied only to \(configuration.storage.destinationRoot.path). "
                    + "A separate acceptance database is in use at \(configuration.storage.databaseURL.path). "
                    + "The card will not be ejected."
                )
            }
        }
    }

    @ViewBuilder
    private var dashboardContent: some View {
        switch model.state {
                case .preparingHistory:
                    progressView(title: "Preparing import history", detail: "Reading existing TEMP folders")
                case .waitingForCard:
                    ContentUnavailableView(
                        "Waiting for a Nikon card",
                        systemImage: "externaldrive.badge.plus",
                        description: Text("Insert a mounted Nikon volume containing a DCIM folder.")
                    )
                case let .multipleNikonVolumes(volumes):
                    multipleNikonVolumesView(volumes)
                case let .scanning(volume):
                    progressView(title: "Scanning \(volume.name)", detail: "Reading file identity and Nikon metadata")
                case let .preview(plan):
                    planPreview(plan)
                case .preparing:
                    progressView(title: "Preparing import", detail: "Creating the transactional session and destination")
                case let .copying(progress):
                    copyProgress(progress)
                case let .processingMetadata(progress):
                    metadataProgress(progress)
                case let .finalizing(session):
                    progressView(title: "Finalizing import", detail: "Committing session \(session.id) before safe ejection")
                case let .ejecting(volume):
                    progressView(title: "Safely ejecting \(volume.name)", detail: "Unmounting exact card identity \(volume.id), then ejecting")
                case let .ejectFailed(summary):
                    ejectFailureView(summary)
                case let .legacyEjectUnavailable(session):
                    legacyEjectUnavailableView(session)
                case let .paused(session, reason):
                    recoveryView(session: session, reason: reason, paused: true)
                case let .recoverable(session, reason):
                    recoveryView(session: session, reason: reason, paused: false)
                case let .metadataRecoverable(session, outcome):
                    metadataRecoveryView(session: session, outcome: outcome)
                case let .completed(summary):
                    completionView(summary)
                case let .historyNeedsAttention(issues):
                    historyAttentionView(issues)
                case let .failed(message):
                    ContentUnavailableView(
                        "Unable to prepare import plan",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message)
                    )
        }
    }

    private func runPreflight(configuration: AppCompositionConfiguration) async {
        guard !isRunningPreflight else { return }
        isRunningPreflight = true
        let checker = preflightOverride ?? ReleasePreflightService.live(configuration: configuration)
        let report = await checker.run()
        preflightReport = report
        isRunningPreflight = false
    }

    private func authorizeLiveMonitoring() {
        guard let report = preflightReport,
              let configuration = activeConfiguration,
              AcceptanceUIPolicy.canAuthorizeMonitoring(
                mode: configuration.mode,
                acknowledged: acceptanceAcknowledged
              ),
              AppCompositionPolicy.shouldConstructLiveServices(
                mode: activeBootstrapMode ?? .fixture,
                preflightPassed: report.canStartMonitoring,
                liveMonitoringAuthorized: true
              ) else { return }
        if !usesInjectedModel { model = .live(configuration: configuration) }
        liveMonitoringStarted = true
    }

    private func bootstrapFailureView(_ message: String) -> some View {
        ContentUnavailableView(
            "Acceptance activation blocked",
            systemImage: "lock.trianglebadge.exclamationmark",
            description: Text(message)
        )
    }

    private func acceptanceBanner(_ text: String) -> some View {
        Text(text)
            .font(.headline.monospaced())
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color.red)
            .accessibilityLabel(text)
    }

    private func preflightFailureView(_ report: PreflightReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Preflight needs attention", systemImage: "exclamationmark.triangle.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Live card monitoring has not started.").foregroundStyle(.secondary)
                ForEach(report.checks) { check in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(check.title, systemImage: check.status == .failed ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .font(.headline)
                        Text(check.detail)
                        if let action = check.action { Text(action).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Button("Retry Preflight") {
                    preflightReport = nil
                    if let configuration = activeConfiguration {
                        Task { await runPreflight(configuration: configuration) }
                    }
                }.buttonStyle(.borderedProminent)
            }.padding(32).frame(maxWidth: 720, alignment: .leading)
        }
    }

    private func preflightReadyView(_ report: PreflightReport) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Ready for live card monitoring", systemImage: "checkmark.circle.fill")
                .font(.title2.weight(.semibold)).foregroundStyle(.green)
            Text("Preflight is complete. No mounted volume or TEMP contents have been scanned.")
                .foregroundStyle(.secondary)
            ForEach(report.checks.filter { $0.status != .warning }) { check in
                Label(check.title, systemImage: "checkmark.circle")
            }
            Text("Starting monitoring will enumerate mounted volumes and may cause macOS to request Removable Volumes access. Card detection and plan review remain read-only.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Start Live Card Monitoring") {
                if AcceptanceUIPolicy.requiresMonitoringAcknowledgement(mode: activeBootstrapMode ?? .fixture) {
                    pendingAcceptanceAcknowledgement = true
                } else {
                    authorizeLiveMonitoring()
                }
            }.buttonStyle(.borderedProminent)
        }.padding(32).frame(maxWidth: 720, alignment: .leading)
    }

    private var diagnosticsView: some View {
        let diagnostics = AppDiagnostics(
            bundle: .main,
            report: preflightReport,
            mode: activeBootstrapMode ?? .fixture,
            ejectionCapability: activeConfiguration?.ejectionCapability
        )
        return NavigationStack {
            Form {
                LabeledContent("Version", value: diagnostics.version)
                LabeledContent("Build", value: diagnostics.build)
                LabeledContent("Mode", value: diagnostics.mode.rawValue)
                LabeledContent("ExifTool", value: diagnostics.exifTool)
                LabeledContent("NikonFlash.config", value: diagnostics.configuration)
                LabeledContent("Database") { Text(diagnostics.databaseLocation).textSelection(.enabled) }
                LabeledContent("Destination root") { Text(diagnostics.tempRoot).textSelection(.enabled) }
                LabeledContent("Ejection policy", value: diagnostics.ejectionPolicy)
                Text("Diagnostics contain status and the displayed configured locations only; image metadata is never included.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .navigationTitle("About & Diagnostics")
            .toolbar {
                Button("Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics.copyText, forType: .string)
                }
                Button("Done") { isShowingDiagnostics = false }
            }
        }.frame(minWidth: 650, minHeight: 430)
    }

    private func progressView(title: String, detail: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text(title)
                .font(.title2.weight(.semibold))
            Text(detail)
                .foregroundStyle(.secondary)
        }
    }

    private func planPreview(_ plan: ImportPlan) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                cardHeader(plan.scan)
                summaryGrid(plan)

                LabeledContent("Destination preview") {
                    Text(plan.destinationPreview?.path(percentEncoded: false) ?? "No folder needed")
                        .textSelection(.enabled)
                }

                if let configuration = activeConfiguration, configuration.mode == .acceptance {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Automatic ejection disabled", systemImage: "externaldrive.badge.xmark")
                            .font(.headline)
                            .foregroundStyle(.red)
                        Text("Stage C scratch root: \(configuration.storage.destinationRoot.path)")
                            .font(.caption)
                            .textSelection(.enabled)
                        Text("Separate acceptance database: \(configuration.storage.databaseURL.path)")
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }

                Divider()

                HStack {
                    Text("Import")
                        .font(.headline)
                    Spacer()
                    Button(plan.previouslyImportedCount == 0 && plan.copyAgainCount > 0 ? "Deselect All" : "Select All Previous") {
                        Task { await model.toggleAllPrevious() }
                    }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(plan.previouslyImportedCount + plan.copyAgainCount == 0)
                    Button("Start Import") { Task { await model.startCopy() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(plan.copyItems.isEmpty || !model.hasSufficientSpace)
                    if plan.copyItems.isEmpty,
                       AcceptanceUIPolicy.showsExplicitEject(mode: activeBootstrapMode ?? .fixture) {
                        Button("Eject Card") {
                            Task {
                                if await model.ejectEmptyPlan() { liveMonitoringStarted = false }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                LazyVStack(spacing: 0) {
                    ForEach(plan.items) { item in
                        fileRow(item)
                        Divider()
                    }
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(24)
        }
    }

    private func multipleNikonVolumesView(_ volumes: [MountedVolume]) -> some View {
        let presentation = MultipleNikonVolumesPresentation(volumes: volumes)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(presentation.title, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(presentation.instruction)
                    .foregroundStyle(.secondary)
                ForEach(presentation.rows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.name).font(.headline)
                        Text("Volume ID: \(row.volumeID)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Text("Mount path: \(row.mountPath)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                }
                Label("No card has been scanned and no import or eject action is available.", systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: 760, alignment: .leading)
        }
    }

    private func cardHeader(_ scan: CardScan) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(scan.volume.name)
                    .font(.title2.weight(.semibold))
                Text([scan.cameraModel, scan.cameraSerialNumber].compactMap { $0 }.joined(separator: " • "))
                    .foregroundStyle(.secondary)
                Text("Volume ID: \(scan.volume.id)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func summaryGrid(_ plan: ImportPlan) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 8) {
            GridRow {
                summary("Total files", value: plan.totalCount.formatted())
                summary("New", value: plan.newCount.formatted())
                summary("Previously imported", value: plan.previouslyImportedCount.formatted())
            }
            GridRow {
                summary("Needs attention", value: plan.needsAttentionCount.formatted())
                summary("Copy Again", value: plan.copyAgainCount.formatted())
                summary("Files on card", value: ByteCountFormatter.string(fromByteCount: plan.scan.totalBytes, countStyle: .file))
            }
            GridRow {
                summary("Estimated space", value: ByteCountFormatter.string(fromByteCount: plan.requiredBytes, countStyle: .file))
            }
        }
    }

    private func summary(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fileRow(_ item: PlannedImportItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(for: item.disposition))
                .foregroundStyle(color(for: item.disposition))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.file.dcimRelativePath)
                if let reason = item.attentionReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: item.file.byteCount, countStyle: .file))
                .foregroundStyle(.secondary)
            Text(label(for: item.disposition))
                .frame(width: 112, alignment: .trailing)
            if item.disposition == .previouslyImported || item.disposition == .copyAgain {
                Toggle("Copy Again", isOn: Binding(
                    get: { item.disposition == .copyAgain },
                    set: { _ in Task { await model.toggleCopyAgain(itemID: item.id) } }
                ))
                .toggleStyle(.checkbox)
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func label(for disposition: ImportDisposition) -> String {
        switch disposition {
        case .new: "New"
        case .previouslyImported: "Previous"
        case .copyAgain: "Copy Again"
        case .needsAttention: "Needs attention"
        }
    }

    private func icon(for disposition: ImportDisposition) -> String {
        switch disposition {
        case .new: "plus.circle.fill"
        case .previouslyImported: "checkmark.circle.fill"
        case .copyAgain: "arrow.clockwise.circle.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        }
    }

    private func color(for disposition: ImportDisposition) -> Color {
        switch disposition {
        case .new: .blue
        case .previouslyImported: .green
        case .copyAgain: .purple
        case .needsAttention: .orange
        }
    }

    private func copyProgress(_ progress: CopyProgress) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(progress.currentFile).font(.title2.weight(.semibold))
            ProgressView(value: Double(progress.currentFileBytes), total: Double(max(1, progress.currentFileTotalBytes)))
            ProgressView(value: Double(progress.copiedBytes), total: Double(max(1, progress.totalBytes)))
            HStack {
                Text("\(progress.completedFiles) completed")
                Text("\(progress.skippedFiles) skipped")
                Text("\(progress.failedFiles) failed")
                Spacer()
                Text("\(ByteCountFormatter.string(fromByteCount: progress.copiedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file))")
            }.foregroundStyle(.secondary)
            HStack {
                Button("Pause") { Task { await model.pauseCopy() } }
                Button("Cancel", role: .destructive) { Task { await model.cancelCopy() } }
            }
        }.padding(32).frame(maxWidth: 720)
    }

    private func recoveryView(session: CopySessionRecord, reason: CopyInterruptionReason, paused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(paused ? "Import paused" : "Import is recoverable", systemImage: "arrow.clockwise.circle")
                .font(.title2.weight(.semibold))
            Text(reason.localizedDescription).foregroundStyle(.secondary)
            if let attempt = session.attempts.first(where: { $0.status == .recoverable || $0.status == .copying || $0.status == .failed }) {
                Text(attempt.item.file.dcimRelativePath)
                ProgressView(value: Double(attempt.copiedBytes), total: Double(max(1, attempt.item.file.byteCount)))
                Text("Durable checkpoint: \(ByteCountFormatter.string(fromByteCount: attempt.copiedBytes, countStyle: .file))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Matching card: \(session.sourceVolumeID)").font(.caption)
            HStack {
                Button("Resume") { Task { await model.resumeCopy(session) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canResume(session))
                Button("Discard Partial Import", role: .destructive) { pendingDiscard = session }
                if AcceptanceUIPolicy.showsExplicitEject(mode: activeBootstrapMode ?? .fixture) {
                    Button("Safely Eject Card") { Task { await model.ejectRecoverable(session, reason: reason) } }
                }
            }
            if let message = model.recoveryEjectMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
        }.padding(32).frame(maxWidth: 680)
    }

    private func metadataProgress(_ progress: MetadataProgress) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Processing NEF metadata", systemImage: "doc.badge.gearshape").font(.title2.weight(.semibold))
            Text(progress.currentFile)
            ProgressView(value: Double(progress.completedFiles), total: Double(max(1, progress.totalFiles)))
            Text("\(progress.completedFiles) of \(progress.totalFiles) sidecars committed").foregroundStyle(.secondary)
        }.padding(32).frame(maxWidth: 680)
    }

    private func metadataRecoveryView(session: CopySessionRecord, outcome: MetadataOutcome) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Metadata is recoverable", systemImage: "doc.badge.exclamationmark").font(.title2.weight(.semibold))
            Text(outcome.lastError ?? "Metadata processing did not complete.").foregroundStyle(.secondary)
            LabeledContent("Failing stage", value: outcome.failureStage?.rawValue ?? "unknown")
            if let sidecar = outcome.sidecarURL {
                Text(sidecar.path).font(.caption).textSelection(.enabled)
                Button("Reveal Sidecar Location") { NSWorkspace.shared.activateFileViewerSelecting([sidecar]) }
                    .buttonStyle(.bordered)
            }
            Text("The verified NEF remains intact. Retry reads only the destination original and does not require the card.").font(.caption)
            Button("Retry Metadata") { Task { await model.retryMetadata(session) } }.buttonStyle(.borderedProminent)
        }.padding(32).frame(maxWidth: 680)
    }

    private func ejectFailureView(_ summary: ImportCompletionSummary) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Import complete; card was not ejected", systemImage: "externaldrive.badge.exclamationmark").font(.title2.weight(.semibold))
            Text(summary.ejectAttempt.errorMessage ?? "The card could not be safely ejected.")
            Text("Completed import history remains committed.").foregroundStyle(.secondary)
            if AcceptanceUIPolicy.showsExplicitEject(mode: activeBootstrapMode ?? .fixture) {
                HStack {
                    Button("Retry Eject") {
                        Task {
                            if await model.retryEject(summary) { liveMonitoringStarted = false }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Finish Without Ejecting") { Task { await model.finishWithoutEjecting(summary) } }
                }
            } else {
                Text("Ejection controls are disabled by the Stage C acceptance composition.")
                    .foregroundStyle(.red)
            }
        }.padding(32).frame(maxWidth: 720)
    }

    private func legacyEjectUnavailableView(_ session: CopySessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Import complete; automatic eject unavailable", systemImage: "externaldrive.badge.questionmark").font(.title2.weight(.semibold))
            Text("This session predates source mount-path auditing. Nikon Card Importer will not guess a device or eject any mounted volume.")
            Text("Card identity: \(session.sourceVolumeID)").font(.caption).textSelection(.enabled)
            Text("Remove the card manually when Finder reports that it is no longer in use.").foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Scan Again") { model.dismissCompletion() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Quit", role: .destructive) { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
            }
        }.padding(32).frame(maxWidth: 720)
    }

    private func completionView(_ summary: ImportCompletionSummary) -> some View {
        let presentation = CompletionPresentation(summary: summary)
        return VStack(alignment: .leading, spacing: 16) {
            Label(presentation.title, systemImage: "checkmark.circle.fill").font(.title2.weight(.semibold)).foregroundStyle(.green)
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow { Text("Copied/new"); Text(summary.copiedCount.formatted()) }
                GridRow { Text("Skipped/previous"); Text(summary.skippedCount.formatted()) }
                GridRow { Text("Failed"); Text(summary.failedCount.formatted()) }
                GridRow { Text("NEF metadata"); Text(summary.metadataComplete ? "Complete" : "Incomplete") }
                GridRow { Text("Eject result"); Text(summary.ejectAttempt.ejectResult.rawValue) }
            }
            if activeBootstrapMode == .acceptance {
                Label(
                    "Automatic ejection was suppressed for controlled acceptance. The card remains mounted.",
                    systemImage: "externaldrive.badge.xmark"
                )
                .foregroundStyle(.red)
            }
            if let destination = summary.destinationURL {
                Text(destination.path).font(.caption).textSelection(.enabled)
                Button("Reveal Destination") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
            }
            Text("The copied files are ready for local browsing.").foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Scan Again") { model.dismissCompletion() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Button("Quit", role: .destructive) { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
            }
        }.padding(32).frame(maxWidth: 720)
    }

    private func historyAttentionView(_ issues: [ReconciliationIssue]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("History Needs Attention", systemImage: "exclamationmark.triangle").font(.title2.weight(.semibold))
            Text("\(issues.count) destination item(s) were not accepted as duplicate-eligible.")
            ForEach(issues.prefix(8)) { issue in VStack(alignment: .leading) { Text(issue.fileURL.lastPathComponent); Text(issue.message).font(.caption).foregroundStyle(.secondary) } }
            HStack {
                Button(model.isReconcilingHistory ? "Reconciling…" : "Retry Reconciliation") {
                    Task { await model.reconcileHistory() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isReconcilingHistory)
                Button("Defer") { model.deferHistoryIssues() }
            }
        }.padding(32).frame(maxWidth: 760)
    }

    private var historyView: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("Search history", text: Binding(get: { model.historySearch }, set: { value in Task { await model.updateHistory(search: value, filter: model.historyFilter) } }))
                    Picker("Filter", selection: Binding(get: { model.historyFilter }, set: { value in Task { await model.updateHistory(search: model.historySearch, filter: value) } })) {
                        ForEach(HistoryFilter.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }.frame(width: 180)
                }
                if let message = model.historyMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                List(model.historyRecords, selection: $historySelection) { record in
                    let evidence = HistoryEvidencePresentation(record: record)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Text("\(record.fileType) • \(record.cameraSerial ?? "No serial")"); Spacer(); Text(record.completionState) }
                        Text("Shutter \(record.shutterCount.map(String.init) ?? "—") • \(record.byteCount.formatted()) bytes • \(record.identityMethod)").font(.caption)
                        Text("Capture: \(evidence.captureTimestamp) • Subseconds: \(evidence.captureSubseconds)").font(.caption2)
                        Text("Checksum: \(evidence.checksum)").font(.caption2).textSelection(.enabled)
                        Text("Session: \(evidence.sessionID) • Copy Again audit: \(evidence.copyAgainAudit)").font(.caption2)
                        Text("Source: \(evidence.sourcePath)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        Text("Destination: \(evidence.destinationPath)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        if let metadata = record.metadataOutcome { Text("Metadata: \(metadata.status.rawValue) • \(metadata.sidecarURL?.path ?? "no sidecar")").font(.caption2) }
                        if let eject = record.ejectAttempt { Text("Eject: \(eject.ejectResult.rawValue)").font(.caption2) }
                    }.tag(record.id)
                }
                HStack {
                    Button(
                        model.isReconcilingHistory
                            ? "Reconciling…"
                            : (activeBootstrapMode == .acceptance
                                ? "Reconcile Acceptance Scratch"
                                : "Reconcile TEMP")
                    ) {
                        Task { await model.reconcileHistory() }
                    }
                    .disabled(model.isReconcilingHistory)
                    Spacer()
                    Button("Forget Selected History", role: .destructive) { pendingHistoryForget = true }.disabled(historySelection.isEmpty)
                }
            }.padding().navigationTitle("Import History").toolbar { Button("Done") { model.closeHistory() } }
        }.frame(minWidth: 900, minHeight: 600)
    }
}

struct CompletionPresentation: Equatable {
    let title: String

    init(summary: ImportCompletionSummary) {
        let timestamp = summary.destinationURL?.lastPathComponent
            ?? Self.timestamp(summary.session?.finalizedAt ?? summary.ejectAttempt.attemptedAt)
        title = "Import of \(summary.sourceVolume.name) completed on \(timestamp)"
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: date)
    }
}

struct MultipleNikonVolumesPresentation: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let volumeID: String
        let mountPath: String
    }

    let title = "Multiple Nikon cards detected"
    let instruction = "Remove all but one Nikon card. Nikon Card Importer will not choose a source while more than one is mounted."
    let rows: [Row]
    let allowsCopy = false
    let allowsCopyAgain = false
    let allowsEject = false

    init(volumes: [MountedVolume]) {
        rows = volumes.sorted { lhs, rhs in
            let name = lhs.name.localizedStandardCompare(rhs.name)
            if name != .orderedSame { return name == .orderedAscending }
            let id = lhs.id.localizedStandardCompare(rhs.id)
            if id != .orderedSame { return id == .orderedAscending }
            return lhs.mountURL.path.localizedStandardCompare(rhs.mountURL.path) == .orderedAscending
        }.map {
            Row(id: "\($0.id)|\($0.mountURL.path)", name: $0.name, volumeID: $0.id, mountPath: $0.mountURL.path)
        }
    }
}

struct HistoryEvidencePresentation: Equatable {
    let captureTimestamp: String
    let captureSubseconds: String
    let checksum: String
    let sessionID: String
    let copyAgainAudit: String
    let sourcePath: String
    let destinationPath: String

    init(record: HistoryRecord) {
        captureTimestamp = record.captureTimestamp?.isEmpty == false ? record.captureTimestamp! : "Not available"
        captureSubseconds = record.captureSubseconds.isEmpty ? "Not available" : record.captureSubseconds
        checksum = record.checksum?.isEmpty == false ? record.checksum! : "Not available"
        sessionID = record.sessionID?.isEmpty == false ? record.sessionID! : "Not available"
        copyAgainAudit = record.copyAgain ? "Yes — deliberate reimport" : "No"
        sourcePath = record.sourcePath?.isEmpty == false ? record.sourcePath! : "Not available"
        destinationPath = record.destinationPath?.isEmpty == false ? record.destinationPath! : "Not available"
    }
}
