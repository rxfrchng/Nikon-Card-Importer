import SwiftUI

struct MainWindowView: View {
    @State private var model = ImportDashboardModel.live()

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
                summary("Files on card", value: ByteCountFormatter.string(fromByteCount: plan.scan.totalBytes, countStyle: .file))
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func label(for disposition: ImportDisposition) -> String {
        switch disposition {
        case .new: "New"
        case .previouslyImported: "Previous"
        case .needsAttention: "Needs attention"
        }
    }

    private func icon(for disposition: ImportDisposition) -> String {
        switch disposition {
        case .new: "plus.circle.fill"
        case .previouslyImported: "checkmark.circle.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        }
    }

    private func color(for disposition: ImportDisposition) -> Color {
        switch disposition {
        case .new: .blue
        case .previouslyImported: .green
        case .needsAttention: .orange
        }
    }
}
