import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The Machine menu's or the context menu's items for several machines: what they take together says for how many, and
// the menu keeps the rest, off (ADR-0284).
struct SeveralMachineItems: View {
    @Environment(\.libraryHandlers) private var handlers
    let entries: [LibraryEntry]
    let placement: ActionPlacement

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 {
                Divider()
            }
            ForEach(group, id: \.self) { action in
                if action == .tags {
                    TagsMenu(entries: entries)
                } else {
                    SeveralMachinesButton(action: action, entries: entries, inMenu: placement == .machineMenu)
                }
            }
        }
    }

    private var groups: [[MachineAction]] {
        if placement == .machineMenu {
            return MachineActionItems.unselected(placement).map { $0.map(\.action) }
        }
        guard handlers.isAvailable else { return [] }
        let machines = SeveralMachines(entries)
        return [[.start, .suspend, .shutDown], [.takeSnapshot], [.tags], [.delete]]
            .map { group in group.filter { !machines.targets(of: $0).isEmpty } }
            .filter { !$0.isEmpty }
    }
}

struct TagsMenu: View {
    @Environment(\.libraryHandlers) private var handlers
    let entries: [LibraryEntry]

    var body: some View {
        let targets = SeveralMachines(entries).targets(of: .tags)
        Menu(MachineAction.tags.title) {
            MachineTagItems(entries: targets)
        }
        .disabled(targets.isEmpty || !handlers.isAvailable || handlers.togetherProgress != nil)
        .accessibilityIdentifier("machine.tags")
    }
}

// Delete has no shortcut here: Command-A, Command-Delete must not reach a whole library.
struct SeveralMachinesButton: View {
    @Environment(\.libraryHandlers) private var handlers
    let action: MachineAction
    let entries: [LibraryEntry]
    var inMenu = false

    var body: some View {
        let targets = SeveralMachines(entries).targets(of: action)
        Button(SeveralWords.title(of: action, machines: targets.count)) {
            handlers.performTogether(action, entries)
        }
        .keyboardShortcut(inMenu && action != .delete ? action.menuShortcut : nil)
        .disabled(targets.isEmpty || !handlers.isAvailable || handlers.togetherProgress != nil)
        .help(SeveralWords.help(of: action))
        .accessibilityIdentifier("machines.\(action.rawValue)")
    }
}

// The detail for several: how many, their states, what they take together, then each machine.
struct SeveralMachinesView: View {
    @Environment(\.libraryHandlers) private var handlers
    let entries: [LibraryEntry]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeading(title: SeveralWords.selected(entries.count)) {
                    Text(verbatim: SeveralWords.states(of: entries))
                        .accessibilityIdentifier("machines.states")
                } detail: {
                    EmptyView()
                } actions: {
                    buttons([.shutDown, .start], prominent: .start)
                }
                if let progress = handlers.togetherProgress {
                    ProgressView(value: Double(progress.number - 1), total: Double(progress.total)) {
                        Text(verbatim: SeveralWords.progress(progress))
                    }
                    .accessibilityIdentifier("machines.progress")
                }
                ButtonRow {
                    buttons([.suspend, .takeSnapshot])
                    TagsMenu(entries: entries)
                        .fixedSize()
                    SeveralMachinesButton(action: .delete, entries: entries)
                        .help(SeveralWords.deleteRefusal(entries) ?? SeveralWords.help(of: .delete))
                }
                .controlSize(.large)
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(entries) { entry in
                        row(entry)
                    }
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
            .scenePadding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .plainToolbar()
        .accessibilityIdentifier("library.machines")
    }

    private func buttons(_ actions: [MachineAction], prominent: MachineAction? = nil) -> some View {
        ForEach(actions.filter { !SeveralMachines(entries).targets(of: $0).isEmpty }, id: \.self) { action in
            if action == prominent {
                SeveralMachinesButton(action: action, entries: entries)
                    .buttonStyle(.glassProminent)
            } else {
                SeveralMachinesButton(action: action, entries: entries)
            }
        }
    }

    private func row(_ entry: LibraryEntry) -> some View {
        ItemRow(symbol: LibraryWords.symbolName(of: entry)) {
            Text(verbatim: entry.name)
        } detail: {
            Text(verbatim: LibraryWords.status(of: entry))
        } control: {
            if !entry.tags.isEmpty {
                Label {
                    Text(verbatim: entry.tags.formatted(.list(type: .and)))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: MachineAction.tags.symbolName)
                }
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
