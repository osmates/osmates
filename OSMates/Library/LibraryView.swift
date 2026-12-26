import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI
import os

struct LibraryView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(ServiceRegistration.self) private var registration
    @Environment(WelcomeWindowModel.self) private var welcome
    @Environment(WindowRequests.self) private var requests
    @Environment(AgentQuestions.self) private var questions
    @Environment(CloudConsentsModel.self) private var cloudConsents
    @Environment(PairedDevicesModel.self) private var pairedDevices
    @Environment(RemoteMacsModel.self) private var remoteMacs
    @Environment(UpdateModel.self) private var update
    @Environment(ActivityModel.self) private var activity
    @Environment(RecordingsModel.self) private var recordings
    @Environment(CredentialsModel.self) private var credentials
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(SettingsNavigation.self) private var settings
    @Environment(\.diagnostics) private var diagnosticsFactory
    @Environment(\.daemon) private var daemon
    @Environment(\.scenePhase) private var scenePhase
    // Written here, read once at launch by LibraryNavigation.restore(from:).
    @AppStorage(LibraryNavigation.selectionKey) private var storedSelection = ""
    @AppStorage(LibraryNavigation.machineViewKey) private var storedView = LibraryNavigation.MachineView.overview
    @AppStorage(LibraryNavigation.inspectorKey) private var storedInspector = true
    @State private var columns = NavigationSplitViewVisibility.automatic
    @State private var showsCreator = false
    @State private var diagnostics: DiagnosticsModel?
    @State private var unopenedBundle: URL?
    // The recovery key's offer, once the creator it may come with has closed (ADR-0260 point 15).
    @State private var recoveryKeyOffer: RecoveryKeyOffer?
    @State private var recoveryKeySheet: TPMRecoveryKeyModel?

    var body: some View {
        LibraryShell(
            selection: Bindable(navigation).selectedItems, machineView: Bindable(navigation).machineView,
            isInspectorShown: Bindable(navigation).isInspectorShown, columns: $columns,
            sections: LibrarySections(
                entries: model.visibleItems,
                waitingQuestions: questions.all.count,
                remoteMacs: remoteMacs.macs),
            detail: navigation.detail(
                updatePending: update.showsPending, serviceRegistered: registration.isEnabled,
                remoteMacs: remoteMacs.macs),
            search: search, searchTags: Bindable(model).searchTags, suggestedTags: model.suggestedTags,
            unavailable: unavailable,
            destination: { LibraryDestination(detail: $0) },
            updatePending: { UpdatePendingView() }
        )
        .environment(\.libraryHandlers, handlers)
        // Where an opened file goes (ADR-0122).
        .dropDestination(for: URL.self, isEnabled: model.status != nil) { urls, _ in
            #if DEBUG
                DropLog.took(urls, at: "library")
            #endif
            if let url = urls.first(where: \.isFileURL) {
                open(url)
            }
        }
        .dropConfiguration { _ in .oneFile }
        .accessibilityDropPoint(.center, description: Text("Create a machine from this file"))
        .sheet(isPresented: $showsCreator, onDismiss: creatorDismissed) {
            MachineCreatorSheet()
        }
        .sheet(isPresented: Binding(get: { update.isSheetShown }, set: { if !$0 { update.later() } })) {
            FinishUpdatingView()
        }
        .sheet(isPresented: Binding(get: { requests.moveSheet != nil }, set: { if !$0 { requests.endMoveSheet() } })) {
            if let id = requests.moveSheet, let entry = model.items.first(where: { $0.id == id }) {
                MoveMachineSheet(
                    entry: entry, volumes: model.volumes, size: { await model.moveSize(of: entry) },
                    move: { volume in Task { await model.move(entry, to: volume) } })
            }
        }
        .sheet(
            isPresented: Binding(
                get: { requests.updateMacOSSheet != nil }, set: { if !$0 { requests.endUpdateMacOSSheet() } })
        ) {
            if let id = requests.updateMacOSSheet, let entry = model.items.first(where: { $0.id == id }),
                let daemon
            {
                UpdateMacOSSheet(
                    model: UpdateMacOSModel(machine: entry.name, service: daemon.service, jobs: daemon.jobs),
                    account: entry.configuration?.account.user)
            }
        }
        .sheet(
            isPresented: Binding(
                get: { !model.newTagMachines.isEmpty }, set: { if !$0 { model.newTagMachines = [] } })
        ) {
            let entries = model.newTagMachines.compactMap(model.item)
            NewTagSheet(entries: entries) { tag in
                Task { await model.change(MachineTagEdit(adding: [tag]), of: entries) }
            }
        }
        .sheet(isPresented: Binding(get: { diagnostics != nil }, set: { if !$0 { diagnostics = nil } })) {
            if let diagnostics {
                DiagnosticsView(model: diagnostics)
            }
        }
        .sheet(item: $recoveryKeyOffer) { offer in
            RecoveryKeySheet(offer: offer)
        }
        // Use Recovery Key… of a machine whose TPM key this Mac can't open (ADR-0260 point 16).
        .sheet(isPresented: Binding(get: { recoveryKeySheet != nil }, set: { if !$0 { recoveryKeySheet = nil } })) {
            if let recoveryKeySheet {
                TPMRecoveryKeySheet(model: recoveryKeySheet)
            }
        }
        .onChange(of: model.recoveryKeyRequest, initial: true) { _, id in
            guard let id else { return }
            model.recoveryKeyRequestTaken()
            guard let entry = model.items.first(where: { $0.id == id }) else { return }
            recoveryKeySheet = TPMRecoveryKeyModel(machine: entry.name) { [model] in
                await model.authorizeTPM(entry, with: .recoveryKey, recoveryKey: $0)
            }
        }
        .modifier(
            LibraryRoamingPresentations(
                asksElsewhere: showsCreator || recoveryKeyOffer != nil, perform: { perform($0, for: nil) })
        )
        .onChange(of: model.recoveryKeyOffer, initial: true) { offerRecoveryKey() }
        .onChange(of: showsCreator) { offerRecoveryKey() }
        // Help > Collect Diagnostics…, with the selected machine (ADR-0100 point 14).
        .onChange(of: requests.diagnostics, initial: true) { _, asked in
            if asked {
                openDiagnostics()
            }
        }
        // New Machine from Template… opens the creator at the template's form (ADR-0161).
        .onChange(of: requests.creatorTemplate) { _, template in
            if template != nil, !showsCreator {
                newMachine()
            }
        }
        // An open creator takes the file itself, or the library opens a new one once it has gone.
        .onChange(of: fileWaits, initial: true) { _, waits in
            if waits, !showsCreator {
                openCreatorForFile()
            }
        }
        // Move Machine Here… shows them while it's open.
        .modifier(LibraryAlerts(isShown: requests.moveHereSheet == nil))
        .focusedSceneValue(
            \.library,
            LibraryFocus(
                model: model, navigation: navigation, handlers: handlers, newMachine: newMachine, open: chooseFile,
                moveHere: moveHere)
        )
        .focusedSceneValue(\.sidebarVisibility, $columns)
        .onOpenURL { open($0) }
        .onChange(of: model.isLoaded) { _, loaded in
            if loaded, let bundle = unopenedBundle {
                unopenedBundle = nil
                openBundle(bundle)
            }
        }
        // A deleted machine's Settings window forgets its last pane (ADR-0079).
        .onChange(of: model.items.map(\.id)) { _, ids in
            if model.isLoaded {
                MachineSettingsMemory().forget(besides: Set(ids))
            }
        }
        // The model follows osmatesd for the app's life; the window asks for what it shows (ADR-0111).
        .onAppear {
            model.isActive = scenePhase == .active
            model.isShown = true
        }
        .onDisappear {
            model.isShown = false
            model.isActive = false
        }
        .onChange(of: navigation.selection) { _, selection in
            storedSelection = selection?.rawValue ?? ""
        }
        // Their models keep their own search, which goes with the destination as LibraryNavigation's do.
        .onChange(of: navigation.scope) { left, _ in
            switch left {
            case .activity: activity.filter.search = ""
            case .recordings: recordings.search = ""
            case .credentials: credentials.search = ""
            case .machines, .permissions: break
            }
        }
        .onChange(of: navigation.machineView) { _, view in
            storedView = view
        }
        .onChange(of: navigation.isInspectorShown) { _, shown in
            storedInspector = shown
        }
        .onChange(of: scenePhase) { _, phase in
            model.isActive = phase == .active
            if phase == .active {
                registration.refresh()
                Task {
                    await model.refreshThumbnails()
                    await model.refreshSSH()
                }
            }
        }
        .performsBackgroundServiceActions()
    }

    private var handlers: LibraryHandlers {
        let performer = LibraryPerformer(
            model: model, navigation: navigation, requests: requests, openWindow: openWindow)
        return LibraryHandlers(
            actions: { model.actions(of: $0) },
            offers: { LibraryPerformer.offers($0, $1, in: model) },
            perform: { performer.perform($0, on: $1) },
            primary: { entry in
                guard model.isAvailable else { return }
                Task { await model.performPrimaryAction(on: entry) }
            },
            newMachine: newMachine, getStarted: { welcome.open(.emptyLibrary, with: openWindow) }, open: chooseFile,
            openRemote: { mac, machine in
                openWindow(id: RemoteMachineWindow.id, value: RemoteMachineWindow.Key(mac: mac, machine: machine.id))
            },
            isAvailable: model.isAvailable,
            renaming: model.renaming.map { LibraryRenaming(machine: $0, refusal: model.renameRefusal) },
            rename: { entry, text in Task { await model.rename(entry, to: text) } },
            cancelRename: { model.cancelRenaming() },
            dismissRenameRefusal: { model.renameRefusal = nil },
            tags: model.tags,
            changeTags: { edit, entries in Task { await model.change(edit, of: entries) } },
            newTag: { model.newTagMachines = $0.map(\.id) },
            performTogether: { performer.perform($0, on: $1) },
            togetherProgress: model.togetherProgress)
    }

    private var search: Binding<String> {
        switch navigation.scope {
        case .machines: Bindable(model).searchText
        case .activity: Bindable(activity).filter.search
        case .recordings: Bindable(recordings).search
        case .credentials: Bindable(credentials).search
        case .permissions: Bindable(navigation).destinationSearch
        }
    }

    // Each problem with its own words and next step (ADR-0232).
    private var unavailable: LibraryUnavailable {
        LibraryUnavailable(
            registration.state(connectionProblem: model.connectionProblem), waitingFile: requests.creationFile?.name)
    }

    // Each osmates:// link or a dropped file opens its window or sheet; anything else is dropped (ADR-0164).
    private func open(_ url: URL) {
        if url.isFileURL, url.pathExtension == MachineBundle.pathExtension {
            openBundle(url)
            return
        }
        if url.isFileURL {
            requests.requestCreation(ChosenFiles.opened(url))
            return
        }
        if CloudConsentID(url: url) != nil {
            if cloudConsents.open(url) {
                openWindow(id: CloudConsentWindow.id)
            }
            return
        }
        if let question = PairedDevicesModel.question(in: url) {
            if pairedDevices.question?.id == question {
                openWindow(id: DeviceQuestionWindow.id)
            }
            return
        }
        if UpdateModel.isLink(url) {
            update.change()
            return
        }
        if let link = AccountLink(url) {
            settings.open(link, account: account, with: openWindow)
            return
        }
        guard let link = AppLink(url) else {
            Logger(subsystem: "com.osmates.OSMates", category: "app").notice(
                "Dropped a link the app does not take: \(url.absoluteString, privacy: .public)")
            return
        }
        switch link.destination {
        case .library:
            navigation.show(machine: link.machine)
        case .snapshots:
            navigation.show(machine: link.machine, in: .snapshots)
        case .settings(let pane):
            if let pane {
                requests.requestPane(pane, of: link.machine)
            }
            openWindow(id: MachineSettingsWindow.id, value: link.machine)
        case .console:
            openWindow(id: ConsoleWindow.id, value: link.machine)
        case .activity:
            navigation.show(.activity, machine: link.machine)
        case .recordings:
            navigation.show(.recordings, machine: link.machine)
        case .agent:
            openWindow(id: LocalAgentWindow.machineID, value: link.machine)
        // A machine window's Use Recovery Key… or Give It a New TPM…, which a worker never sends (ADR-0260 point 24).
        case .authorize(let authorization):
            navigation.show(machine: link.machine)
            Task {
                guard await model.waitUntilLoaded(within: .seconds(30)) else { return }
                LibraryActions.perform(
                    .authorize(machine: "", authorization), on: link.machine, in: model, openURL: openURL,
                    settings: settings, openWindow: openWindow)
            }
        }
    }

    // A bundle where the library keeps it selects its machine; a copy, as Finder's Duplicate makes, stays out of the
    // library (ADR-0159).
    private func openBundle(_ url: URL) {
        switch model.opened(bundle: url) {
        case .machine(let id):
            navigation.show(machine: id)
        case .unknown:
            unopenedBundle = url
        case .copy:
            reportCopy(url)
        }
    }

    private func reportCopy(_ url: URL) {
        let copy = Explanation(
            problem: String(
                localized:
                    "“\(url.lastPathComponent)” is a copy of a machine, and OSMates keeps copies out of the library."
            ),
            suggestion: String(
                localized: "To run a copy of a machine, duplicate it in OSMates. You can delete this copy in Finder."),
            kind: .wrongInput)
        model.report(
            .open, machine: url.deletingPathExtension().lastPathComponent, error: ServiceFailure(explanation: copy))
    }

    // A question waits in a window of its own, which blocks no sheet.
    private var othersBlockTheCreator: Bool {
        diagnostics != nil || update.isSheetShown || update.showsPending
    }

    // A file waits for the creator, which opens once osmatesd answers and no other sheet is up (ADR-0122).
    private var fileWaits: Bool {
        requests.creationFile != nil && model.status != nil && !othersBlockTheCreator
    }

    private func openCreatorForFile() {
        showsCreator = true
    }

    private func creatorDismissed() {
        if fileWaits {
            openCreatorForFile()
        }
    }

    private func newMachine() {
        showsCreator = true
    }

    // File > Move Machine Here… again brings the open sheet forward, with the move it runs.
    private func moveHere() {
        guard requests.moveHereSheet == nil else {
            NSApp.windows.first { $0.identifier?.rawValue == OSMatesApp.libraryWindow }?.frontmostSheet
                .makeKeyAndOrderFront(nil)
            return
        }
        requests.moveHereSheet = MoveHereModel(library: model)
    }

    // File > Open…, which also takes another app's machine, as Import Machine… did (ADR-0117, ADR-0122).
    private func chooseFile() {
        LibraryPerformer.chooseFile { url in
            requests.requestCreation(ChosenFiles.opened(url))
        }
    }

    private func openDiagnostics() {
        if requests.takeDiagnostics(), diagnostics == nil, let diagnosticsFactory {
            let selected = model.selectedItem.flatMap { $0.isCreation ? nil : $0.name }
            diagnostics = diagnosticsFactory.model(machine: selected)
        }
    }

    private func offerRecoveryKey() {
        guard !showsCreator, recoveryKeyOffer == nil, let offer = model.recoveryKeyOffer else { return }
        recoveryKeyOffer = offer
    }

    private func perform(_ action: RecoveryAction, for failure: LibraryModel.Failure?) {
        LibraryActions.perform(
            action, for: failure, in: model, openURL: openURL, settings: settings, openWindow: openWindow)
    }
}
