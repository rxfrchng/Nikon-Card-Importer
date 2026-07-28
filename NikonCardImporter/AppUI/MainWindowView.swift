import SwiftUI

struct MainWindowView: View {
    @State private var model = ImportDashboardModel.live()
    @State private var pendingDiscard: CopySessionRecord?

    var body: some View {
        NavigationStack {
            Group {
                switch model.state {
                case .preparingHistory:
                    progressView(title: "Preparing import history", detail: "Reading existing TEMP folders")
                case .waitingForCard:
                    ContentUnavailableView(
                        "Waiting for a Nikon card",
                        systemImage: "externaldrive.badge.plus",
                        description: Text("Insert a mounted Nikon volume containing a DCIM folder.")
                    )
                case let .scanning(volume):
                    progressView(title: "Scanning \(volume.name)", detail: "Reading file identity and Nikon metadata")
                case let .preview(plan):
                    planPreview(plan)
                case let .copying(progress):
                    copyProgress(progress)
                case let .processingMetadata(progress):
                    metadataProgress(progress)
                case let .paused(session, reason):
                    recoveryView(session: session, reason: reason, paused: true)
                case let .recoverable(session, reason):
                    recoveryView(session: session, reason: reason, paused: false)
                case let .metadataRecoverable(session, outcome):
                    metadataRecoveryView(session: session, outcome: outcome)
                case let .completed(session):
                    completionView(session)
                case let .failed(message):
                    ContentUnavailableView(
                        "Unable to prepare import plan",
                        systemImage: "exclamationmark.triangle",
                        description: Text(message)
                    )
                }
            }
            .navigationTitle("Nikon Card Importer")
            .toolbar {
                ToolbarItem {
                    Button("Rescan", systemImage: "arrow.clockwise") {
                        Task { await model.rescan() }
                    }
                }
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .task { await model.monitorCards() }
        .confirmationDialog("Discard partial import?", isPresented: Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } }), titleVisibility: .visible) {
            Button("Discard Partial Import", role: .destructive) {
                if let session = pendingDiscard { Task { await model.discardPartialSession(session) } }
                pendingDiscard = nil
            }
            Button("Keep for Recovery", role: .cancel) { pendingDiscard = nil }
        } message: { Text("This deletes only this session’s partial files and checkpoints. Verified originals are retained.") }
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

                Divider()

                HStack {
                    Text("Import plan")
                        .font(.headline)
                    Spacer()
                    Label("Read-only preview", systemImage: "eye")
                        .foregroundStyle(.secondary)
                    Button("Copy") { Task { await model.startCopy() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(plan.copyItems.isEmpty || !model.hasSufficientSpace)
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
            }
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

    private func completionView(_ session: CopySessionRecord) -> some View {
        ContentUnavailableView(
            "Import complete",
            systemImage: "checkmark.circle",
            description: Text(session.destinationURL.path)
        )
    }
}
