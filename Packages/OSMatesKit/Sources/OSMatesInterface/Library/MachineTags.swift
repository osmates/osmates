import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A tag in the library's search field.
struct SearchTag: Hashable, Identifiable {
    let name: String

    var id: String { MachineTag.key(name) }
}

// The library's tags, each on or off for the machines, mixed where only some have it, then New Tag… (ADR-0284).
struct MachineTagItems: View {
    @Environment(\.libraryHandlers) private var handlers
    let entries: [LibraryEntry]

    private struct Source {
        var isOn: Binding<Bool>
    }

    var body: some View {
        ForEach(handlers.tags, id: \.self) { tag in
            Toggle(sources: sources(tag), isOn: \.isOn) {
                Text(verbatim: tag)
            }
            .accessibilityIdentifier("machine.tag.\(tag)")
        }
        if !handlers.tags.isEmpty {
            Divider()
        }
        Button(String(localized: "New Tag…", bundle: .module)) { handlers.newTag(entries) }
            .accessibilityIdentifier("machine.newTag")
    }

    // SwiftUI sets every source at once; the first makes the one change for all.
    private func sources(_ tag: String) -> [Source] {
        entries.enumerated().map { index, entry in
            Source(
                isOn: Binding(
                    get: { entry.has(tag: tag) },
                    set: { on in
                        guard index == 0 else { return }
                        handlers.changeTags(
                            on ? MachineTagEdit(adding: [tag]) : MachineTagEdit(removing: [tag]), entries)
                    }))
        }
    }
}

// The inspector's row, whose value is the menu that changes it.
struct MachineTagsRow: View {
    @Environment(\.libraryHandlers) private var handlers
    let entry: LibraryEntry

    var body: some View {
        LabeledContent {
            Menu {
                MachineTagItems(entries: [entry])
            } label: {
                Text(
                    verbatim: entry.tags.isEmpty
                        ? String(localized: "None", bundle: .module) : entry.tags.formatted(.list(type: .and)))
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .disabled(!handlers.isAvailable || handlers.togetherProgress != nil || !entry.actions.allows(.tags))
            .accessibilityIdentifier("info.tags")
        } label: {
            Text("Tags", bundle: .module)
        }
    }
}

// One field, as Rename Snapshot has.
public struct NewTagSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let entries: [LibraryEntry]
    private let add: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    public init(entries: [LibraryEntry], add: @escaping (String) -> Void) {
        self.entries = entries
        self.add = add
    }

    public var body: some View {
        SheetPage(width: SheetWidth.narrow) {
            PageTitle(title: title, font: .title2)
            Form {
                LabeledContent {
                    ValueStack {
                        TextField(text: $text, label: { Text("Tag", bundle: .module) })
                            .labelsHidden()
                            .focused($focused)
                            .accessibilityIdentifier("newTag.name")
                        if let problem {
                            ProblemLabel(problem, severity: .error)
                                .accessibilityIdentifier("newTag.problem")
                        }
                    }
                } label: {
                    Text("Tag", bundle: .module)
                }
            }
            .dialogForm()
        } buttons: {
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Add", bundle: .module)) {
                dismiss()
                add(tag)
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(MachineTag.problem(of: tag) != nil)
            .accessibilityIdentifier("newTag.add")
        }
        .onAppear { focused = true }
    }

    private var tag: String { MachineTag.normalized(text) }

    // An empty field is no mistake yet.
    private var problem: String? {
        tag.isEmpty ? nil : MachineTag.problem(of: tag)?.description(in: .app)
    }

    private var title: String {
        guard entries.count == 1, let entry = entries.first else {
            return String(localized: "New Tag for \(entries.count) Machines", bundle: .module)
        }
        return String(localized: "New Tag for “\(entry.name)”", bundle: .module)
    }
}
