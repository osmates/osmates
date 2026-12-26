import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import QuickLook
import SwiftUI

// The app's part: an alert before what cannot be taken back, and Machine Settings' Snapshots pane.
public struct SnapshotsHost {
    public var ask: @MainActor (SnapshotQuestion) async -> Bool
    public var showAutomaticSnapshots: @MainActor () -> Void

    public init(
        ask: @escaping @MainActor (SnapshotQuestion) async -> Bool = { _ in false },
        showAutomaticSnapshots: @escaping @MainActor () -> Void = {}
    ) {
        self.ask = ask
        self.showAutomaticSnapshots = showAutomaticSnapshots
    }
}

public struct SnapshotQuestion: Hashable, Sendable {
    public enum Button: Hashable, Sendable {
        // Return takes it: the machine is saved first.
        case byDefault
        case withoutDefault
        case destructive
    }

    public var words: ConfirmationWords
    public var button: Button
}

// A machine's snapshots in the library: the list, the inspector, the sheets and Quick Look (ADR-0155 point 10).
public struct SnapshotsView: View {
    @Bindable private var model: SnapshotsModel
    @Binding private var showsTakeSheet: Bool
    @Binding private var isInspectorShown: Bool
    private let host: SnapshotsHost
    @State private var renaming: SnapshotRecord?
    @State private var previewURL: URL?
    @State private var previewing: Task<Void, Never>?

    public init(
        model: SnapshotsModel, showsTakeSheet: Binding<Bool>, isInspectorShown: Binding<Bool>, host: SnapshotsHost
    ) {
        self.model = model
        _showsTakeSheet = showsTakeSheet
        _isInspectorShown = isInspectorShown
        self.host = host
    }

    public var body: some View {
        SnapshotsList(
            model: model,
            actions: SnapshotsList.Actions(
                revert: revert, rename: { renaming = $0.record },
                keep: { details, kept in
                    Task { await model.setKept(details.record, kept) }
                }, preview: preview, delete: delete)
        )
        // Over the list, which keeps the focus a click beside the words gives it, and with it Delete and ⌘⌫.
        .overlay {
            if isEmpty {
                MessagePage(
                    symbol: "camera", title: String(localized: "No Snapshots", bundle: .module),
                    text: String(
                        localized: "Take a snapshot to save this machine as it is now.", bundle: .module)
                ) {
                    takeButton
                        .accessibilityIdentifier("snapshots.emptyTake")
                }
            }
        }
        .safeAreaBar(edge: .bottom) {
            ActionBar {
                Button(String(localized: "Automatic Snapshots…", bundle: .module)) {
                    host.showAutomaticSnapshots()
                }
                .buttonStyle(.glass)
                .controlSize(.extraLarge)
                .help(String(localized: "Choose when OSMates takes snapshots by itself", bundle: .module))
                .accessibilityIdentifier("snapshots.automatic")
            } buttons: {
                if !isEmpty {
                    takeButton
                        .accessibilityIdentifier("snapshots.take")
                }
            }
        }
        .plainToolbar()
        .inspector(isPresented: $isInspectorShown) {
            SnapshotInspector(model: model, revert: revert, delete: delete)
                .inspectorColumnWidth(min: 220, ideal: 280, max: 420)
        }
        .toolbar { toolbar }
        .sheet(isPresented: $showsTakeSheet) {
            TakeSnapshotSheet(model: model)
        }
        .sheet(item: $renaming) { record in
            RenameSnapshotSheet(model: model, snapshot: record)
        }
        .alert(
            model.failure.map { SnapshotWords.failureTitle($0, machine: model.name) } ?? "",
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            presenting: model.failure
        ) { failure in
            Button(String(localized: "OK", bundle: .module), role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            ForEach(model.actions(of: failure), id: \.self) { action in
                Button(action.title()) { Task { await model.perform(action, for: failure) } }
            }
        } message: { failure in
            Text(verbatim: SnapshotWords.failureMessage(failure))
        }
        .quickLookPreview($previewURL)
        // Quick Look closed its panel: its copy goes.
        .onChange(of: previewURL) { _, url in
            if url == nil {
                model.closeQuickLook()
            }
        }
        .onDisappear(perform: closePreview)
    }

    private var isEmpty: Bool {
        model.rows.isEmpty && model.pending == nil
    }

    private var takeButton: some View {
        Button(MachineAction.takeSnapshot.title) { showsTakeSheet = true }
            .buttonStyle(.glassProminent)
            .disabled(!model.canTakeSnapshot)
            .help(MachineAction.takeSnapshot.help)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            SnapshotsSortMenu(model: model)
            Button {
                isInspectorShown.toggle()
            } label: {
                Label(String(localized: "Inspector", bundle: .module), systemImage: "info.circle")
            }
            .help(
                isInspectorShown
                    ? String(localized: "Hide the inspector", bundle: .module)
                    : String(localized: "Show the inspector", bundle: .module)
            )
            .accessibilityIdentifier("snapshots.inspector")
        }
    }

    private func revert(_ details: SnapshotDetails) {
        guard model.canRevert, let plan = model.revertPlan(for: details.record) else { return }
        Task {
            let question = SnapshotQuestion(
                words: SnapshotWords.revert(plan), button: plan.revertIsDefault ? .byDefault : .withoutDefault)
            guard await host.ask(question) else { return }
            await model.revert(to: details.record)
        }
    }

    private func delete(_ snapshots: [SnapshotDetails]) {
        Task {
            guard await host.ask(SnapshotQuestion(words: SnapshotWords.delete(snapshots), button: .destructive)) else {
                return
            }
            await model.delete(snapshots.map(\.id))
        }
    }

    // Space again, or the panel's close, closes it, also while its copy is being made.
    private func preview(_ details: SnapshotDetails) {
        guard details.hasScreen else { return }
        if previewURL != nil || previewing != nil {
            closePreview()
            return
        }
        previewing = Task {
            let url = await model.quickLookCopy(of: details.id)
            guard !Task.isCancelled else { return }
            previewing = nil
            previewURL = url
        }
    }

    private func closePreview() {
        previewing?.cancel()
        previewing = nil
        previewURL = nil
        model.closeQuickLook()
    }
}
