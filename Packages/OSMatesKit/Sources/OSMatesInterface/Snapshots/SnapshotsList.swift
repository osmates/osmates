import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine's snapshots by their screens, the one being taken first.
struct SnapshotsList: View {
    struct Actions {
        var revert: @MainActor (SnapshotDetails) -> Void
        var rename: @MainActor (SnapshotDetails) -> Void
        var keep: @MainActor (SnapshotDetails, Bool) -> Void
        var preview: @MainActor (SnapshotDetails) -> Void
        var delete: @MainActor ([SnapshotDetails]) -> Void
    }

    @Bindable var model: SnapshotsModel
    let actions: Actions

    var body: some View {
        List(selection: $model.selection) {
            if let pending = model.pending {
                PendingRow(pending: pending)
            }
            ForEach(model.rows, id: \.id) { details in
                SnapshotRow(
                    model: model, details: details,
                    revert: model.selected?.id == details.id && model.canRevert ? { actions.revert(details) } : nil)
            }
        }
        .pageList()
        // The row clicked, selected or not.
        .contextMenu(forSelectionType: UUID.self) { items in
            if items.count > 1 {
                let chosen = model.rows.filter { items.contains($0.id) }
                Button(SnapshotWords.deleteTitle(chosen.count)) { actions.delete(chosen) }
            } else if let details = items.first.flatMap(model.details(of:)) {
                menu(for: details)
            }
        } primaryAction: { items in
            if items.count == 1, let details = items.first.flatMap(model.details(of:)) { actions.rename(details) }
        }
        .onKeyPress(.return) { act(actions.rename) }
        .onKeyPress(.space) { act(actions.preview) }
        .onDeleteCommand {
            if !model.selectedRows.isEmpty { actions.delete(model.selectedRows) }
        }
        // The saved name, which the command line and an agent find it by (ADR-0275).
        .copyable(model.selectedRows.map(\.record.name))
        .accessibilityLabel(Text("Snapshots", bundle: .module))
        .accessibilityIdentifier("snapshots.list")
    }

    private func act(_ action: @MainActor (SnapshotDetails) -> Void) -> KeyPress.Result {
        guard let details = model.selected else { return .ignored }
        action(details)
        return .handled
    }

    @ViewBuilder private func menu(for details: SnapshotDetails) -> some View {
        Button(String(localized: "Revert…", bundle: .module)) { actions.revert(details) }
            .disabled(!model.canRevert)
        Divider()
        Button(String(localized: "Rename…", bundle: .module)) { actions.rename(details) }
        Button(
            details.record.isKept
                ? String(localized: "Don’t Keep", bundle: .module) : String(localized: "Keep", bundle: .module)
        ) { actions.keep(details, !details.record.isKept) }
        Button(String(localized: "Quick Look", bundle: .module)) { actions.preview(details) }
            .disabled(!details.hasScreen)
        Divider()
        Button(String(localized: "Delete…", bundle: .module)) { actions.delete([details]) }
    }
}

private struct SnapshotRow: View {
    let model: SnapshotsModel
    let details: SnapshotDetails
    // Nil on a row that isn't the chosen one, and while nothing can be reverted.
    let revert: (() -> Void)?

    private var record: SnapshotRecord { details.record }

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 14) {
                SnapshotPicture(model: model, details: details)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: record.shownName)
                        .font(.headline)
                        .lineLimit(2)
                    Text(verbatim: SnapshotWords.line(record))
                        .foregroundStyle(.secondary)
                        .help(Formats.precise(record.createdAt))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if record.isKept {
                    Image(systemName: "pin.fill")
                        .foregroundStyle(.secondary)
                        .help(String(localized: "OSMates never deletes it by itself", bundle: .module))
                }
                if let size = SnapshotWords.size(details) {
                    Text(verbatim: size)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .help(SnapshotWords.sizeHelp)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: SnapshotWords.label(details)))
            .accessibilityValue(Text(verbatim: SnapshotWords.value(details) ?? ""))
            if let revert {
                Button(String(localized: "Revert…", bundle: .module), action: revert)
                    .controlSize(.large)
                    .help(String(localized: "Return the machine to this snapshot", bundle: .module))
                    .accessibilityIdentifier("snapshots.revert")
            }
        }
        .padding(.vertical, 6)
    }
}

private struct PendingRow: View {
    let pending: SnapshotsModel.PendingSnapshot

    var body: some View {
        HStack(spacing: 14) {
            SnapshotFrame {
                ProgressView()
                    .controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: pending.name ?? SnapshotWords.newSnapshot)
                    .font(.headline)
                Text(verbatim: SnapshotWords.saving(includesMemory: pending.includesMemory))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .selectionDisabled()
        .accessibilityElement(children: .combine)
    }
}

private struct SnapshotPicture: View {
    let model: SnapshotsModel
    let details: SnapshotDetails
    @State private var image: CGImage?

    var body: some View {
        SnapshotFrame {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if !details.hasScreen {
                Image(systemName: SnapshotWords.symbolName(of: details.record.origin))
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: details.id) {
            image = SnapshotImages.shared.image(of: details.id)
            guard image == nil, details.hasScreen else { return }
            // A cancelled load is another row's.
            do {
                image = try await SnapshotImages.shared.load(details.id, from: model)
            } catch {}
        }
    }
}

private struct SnapshotFrame<Content: View>: View {
    @ViewBuilder let content: Content
    @ScaledMetric private var width: CGFloat = 92

    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .aspectRatio(16 / 10, contentMode: .fit)
            .frame(maxWidth: width)
            .overlay { content }
            .clipShape(.rect(corners: .concentric(minimum: 6), isUniform: true))
            .accessibilityHidden(true)
    }
}

struct SnapshotsSortMenu: View {
    @Bindable var model: SnapshotsModel

    var body: some View {
        Menu {
            Picker(String(localized: "Sort By", bundle: .module), selection: key) {
                ForEach(SnapshotSort.Key.allCases, id: \.self) { key in
                    Text(verbatim: SnapshotWords.title(of: key)).tag(key)
                }
            }
            .pickerStyle(.inline)
            Picker(String(localized: "Order", bundle: .module), selection: $model.sort.ascending) {
                Text("Ascending", bundle: .module).tag(true)
                Text("Descending", bundle: .module).tag(false)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(String(localized: "Sort", bundle: .module), systemImage: "arrow.up.arrow.down")
        }
        .help(String(localized: "Choose the order of the snapshots", bundle: .module))
        .accessibilityIdentifier("snapshots.sort")
    }

    // Another key starts in its own order: names from A, dates and sizes from the newest and the largest.
    private var key: Binding<SnapshotSort.Key> {
        Binding {
            model.sort.key
        } set: { key in
            if key != model.sort.key { model.sort = SnapshotSort(key, ascending: key.startsAscending) }
        }
    }
}
