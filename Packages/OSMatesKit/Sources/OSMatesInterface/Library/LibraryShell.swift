import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The app gives the views it keeps, its destinations and the update's pending view (ADR-0155), and performs the
// background service's buttons through `BackgroundServiceHandlers` (ADR-0232).
public struct LibraryShell<Destination: View, UpdatePending: View>: View {
    @Environment(\.libraryHandlers) private var handlers
    @Binding private var selection: Set<SidebarItem>
    @Binding private var machineView: LibraryNavigation.MachineView
    @Binding private var isInspectorShown: Bool
    @Binding private var columns: NavigationSplitViewVisibility
    @Binding private var search: String
    @Binding private var searchTags: [String]
    @FocusState private var searchFocused: Bool
    private let suggestedTags: [String]
    private let sections: LibrarySections
    private let detail: LibraryDetail
    private let unavailable: LibraryUnavailable
    private let destination: (LibraryDetail) -> Destination
    private let updatePending: () -> UpdatePending

    public init(
        selection: Binding<Set<SidebarItem>>, machineView: Binding<LibraryNavigation.MachineView>,
        isInspectorShown: Binding<Bool> = .constant(true),
        columns: Binding<NavigationSplitViewVisibility> = .constant(.automatic),
        sections: LibrarySections, detail: LibraryDetail, search: Binding<String>,
        searchTags: Binding<[String]> = .constant([]), suggestedTags: [String] = [], unavailable: LibraryUnavailable,
        @ViewBuilder destination: @escaping (LibraryDetail) -> Destination,
        @ViewBuilder updatePending: @escaping () -> UpdatePending
    ) {
        _selection = selection
        _machineView = machineView
        _isInspectorShown = isInspectorShown
        _columns = columns
        self.sections = sections
        self.detail = detail
        _search = search
        _searchTags = searchTags
        self.suggestedTags = suggestedTags
        self.unavailable = unavailable
        self.destination = destination
        self.updatePending = updatePending
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            LibrarySidebar(sections, selection: $selection)
        } detail: {
            detailView
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar(removing: titlesItself ? .title : nil)
        .searchable(
            text: $search, tokens: tokens, suggestedTokens: .constant(suggestions), placement: .toolbar,
            prompt: Text(verbatim: LibraryWords.searchPrompt(scope))
        ) { tag in
            Label {
                Text(verbatim: tag.name)
            } icon: {
                Image(systemName: MachineAction.tags.symbolName)
            }
        }
        .searchFocused($searchFocused)
        .focusedSceneValue(\.find, FindAction { searchFocused = true })
        .toolbar { toolbar }
        // Rename… edits the name where it is, so a hidden sidebar shows (ADR-0235).
        .onChange(of: handlers.renaming?.machine) { _, machine in
            if machine != nil, columns == .detailOnly {
                columns = .all
            }
        }
    }

    // Tags are the machines' alone; another scope's search has none.
    private var tokens: Binding<[SearchTag]> {
        guard scope == .machines else { return .constant([]) }
        return Binding(get: { searchTags.map(SearchTag.init) }, set: { searchTags = $0.map(\.name) })
    }

    private var suggestions: [SearchTag] {
        scope == .machines ? suggestedTags.map(SearchTag.init) : []
    }

    @ViewBuilder private var detailView: some View {
        switch detail {
        case .updatePending:
            updatePending()
        case .unavailable:
            BackgroundServiceUnavailableView(
                unavailable.state, note: unavailable.waitingFile.map(LibraryWords.waitingFile)
            )
            .plainToolbar()
        case .loading:
            ProgressView(LibraryWords.loading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .plainToolbar()
        case .machine, .creation, .destination:
            destination(detail)
        case .machines(let entries):
            SeveralMachinesView(entries: entries)
                .focusedValue(\.libraryFocusArea, .overview)
        case .remoteMac(let mac):
            RemoteMacDetail(mac: mac)
        case .noMachines:
            MessagePage(
                symbol: "macwindow.on.rectangle", title: LibraryWords.noMachines,
                text: LibraryWords.noMachinesDescription
            ) {
                Button(LibraryWords.getStarted) { handlers.getStarted() }
                    .accessibilityIdentifier("library.getStarted")
                Button(LibraryWords.newMachine) { handlers.newMachine() }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("library.emptyNewMachine")
            } footer: {
                Text(verbatim: LibraryWords.dropHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .plainToolbar()
        case .noResults:
            Group {
                if search.isEmpty { ContentUnavailableView.search } else { ContentUnavailableView.search(text: search) }
            }
            .plainToolbar()
        case .noSelection:
            ContentUnavailableView(LibraryWords.noMachineSelected, systemImage: "sidebar.left")
                .plainToolbar()
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                handlers.newMachine()
            } label: {
                Label(LibraryWords.newMachine, systemImage: "plus")
            }
            .disabled(!handlers.isAvailable)
            .help(String(localized: "Create a machine", bundle: .module))
            .accessibilityIdentifier("toolbar.newMachine")
        }
        if case .machine(let entry, _) = detail {
            ToolbarItem(placement: .principal) {
                Picker(String(localized: "View", bundle: .module), selection: $machineView) {
                    ForEach(LibraryNavigation.MachineView.allCases, id: \.self) { view in
                        Text(verbatim: LibraryWords.title(of: view)).tag(view)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!entry.actions.allows(.showSnapshots))
                .help(String(localized: "Show the machine’s overview or its snapshots", bundle: .module))
                .accessibilityIdentifier("toolbar.machineView")
            }
            .visibilityPriority(.low)
            LibraryToolbarActions(entry: entry)
        }
        if hasInspector {
            ToolbarItem(placement: .primaryAction) {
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
                .accessibilityIdentifier("toolbar.inspector")
            }
        }
        UpdateToolbarItem()
    }

    // The destinations that have an inspector, which ⌃⌘I and the toolbar's button show and hide.
    private var hasInspector: Bool {
        switch detail {
        case .machine(_, .overview), .creation, .destination(.permissions), .destination(.activity): true
        default: false
        }
    }

    // A machine's page leads with its name and state.
    private var titlesItself: Bool {
        switch detail {
        case .machine(_, .overview), .creation, .machines, .noMachines: true
        default: false
        }
    }

    private var scope: SidebarItem.Scope {
        selection.count == 1 ? selection.first?.scope ?? .machines : .machines
    }

    private var title: String {
        switch detail {
        case .machine(let entry, _), .creation(let entry): entry.name
        case .destination(let item): LibraryWords.title(of: item) ?? ""
        case .remoteMac(let mac): mac.name
        case .machines(let entries): SeveralWords.selected(entries.count)
        default: "OSMates"
        }
    }

    private var subtitle: String {
        switch detail {
        case .machine(let entry, _), .creation(let entry): LibraryWords.status(of: entry)
        default: ""
        }
    }
}

private struct LibraryToolbarActions: ToolbarContent {
    @Environment(\.libraryHandlers) private var handlers
    let entry: LibraryEntry

    var body: some ToolbarContent {
        let items = handlers.items(of: entry, in: .libraryToolbar).joined()
        ForEach(Array(items)) { item in
            ToolbarItem(placement: .primaryAction) {
                Button {
                    handlers.perform(item.action, entry)
                } label: {
                    Label(item.action.title, systemImage: item.action.symbolName)
                }
                .disabled(!item.isEnabled || !handlers.isAvailable)
                .help(item.action.help)
                .accessibilityIdentifier("toolbar.\(item.action.rawValue)")
            }
            .visibilityPriority(.low)
        }
    }
}

// Why the library can't show machines, and the file that opens in the creator once it can (ADR-0122).
public struct LibraryUnavailable: Hashable, Sendable {
    public var state: BackgroundServiceState
    public var waitingFile: String?

    public init(_ state: BackgroundServiceState, waitingFile: String? = nil) {
        self.state = state
        self.waitingFile = waitingFile
    }
}
