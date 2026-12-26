import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the forward sheet opens on: a new forward, blank or for a listening port, or one to change.
struct ForwardSubject: Identifiable {
    let id = UUID()
    var draft = ForwardDraft()
    var replaces: PortForward.Key?
}

// The Mac's ports that reach the machine (ADR-0084).
struct PortForwardsSection: View {
    let model: MachineSettingsModel
    @Binding var subject: ForwardSubject?
    @State private var selection: Set<PortForward.Key> = []

    var body: some View {
        Section {
            List(selection: $selection) {
                ForEach(model.forwards, id: \.forward.key) { status in
                    LabeledContent {
                        ForwardState(status: status)
                    } label: {
                        Text(verbatim: MachineSettingsWords.forwardFrom(status.forward))
                        Text(verbatim: MachineSettingsWords.forwardTo(status.forward))
                    }
                    .settingsRecords()
                }
            }
            .contextMenu(forSelectionType: PortForward.Key.self) { keys in
                Button {
                    edit(keys)
                } label: {
                    Text("Edit…", bundle: .module)
                }
                .disabled(keys.count != 1)
                Button {
                    remove(keys)
                } label: {
                    Text("Remove", bundle: .module)
                }
                .disabled(keys.isEmpty)
            } primaryAction: { keys in
                edit(keys)
            }
            .onDeleteCommand { remove(selection) }
            .frame(minHeight: 120)
            .accessibilityLabel(Text(MachineSettingsItem.portForwards.title))
            .accessibilityIdentifier("settings.forwards")
            HStack(spacing: 0) {
                Button {
                    subject = ForwardSubject()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text("Add Port Forward", bundle: .module))
                .accessibilityIdentifier("settings.forwards.add")
                Button {
                    remove(selection)
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selected.isEmpty)
                .accessibilityLabel(Text("Remove Port Forward", bundle: .module))
                .accessibilityIdentifier("settings.forwards.remove")
                Spacer()
            }
            .buttonStyle(.borderless)
            SettingProblem(model.error(of: .forwards))
        } header: {
            Text(MachineSettingsItem.portForwards.title)
        } footer: {
            Text("Only this Mac reaches them, at localhost.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .settingsItem(.portForwards)
    }

    // A forward removed elsewhere leaves the selection.
    private var selected: [PortForward] {
        model.forwards.map(\.forward).filter { selection.contains($0.key) }
    }

    private func edit(_ keys: Set<PortForward.Key>) {
        guard keys.count == 1, let forward = model.forwards.map(\.forward).first(where: { keys.contains($0.key) })
        else { return }
        subject = ForwardSubject(draft: ForwardDraft(forward), replaces: forward.key)
    }

    private func remove(_ keys: Set<PortForward.Key>) {
        Task { await model.removeForwards(keys) }
    }
}

private struct ForwardState: View {
    let status: ForwardStatus

    var body: some View {
        if case .unavailable = status.state {
            Label {
                Text(verbatim: MachineSettingsWords.forwardState(status))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
            }
        } else {
            Text(verbatim: MachineSettingsWords.forwardState(status))
                .foregroundStyle(.primary)
        }
    }
}

// The TCP ports programs in the machine listen on, read while the pane shows; none opens on the Mac until a person
// forwards it (ADR-0285).
struct ListeningPortsSection: View {
    let model: MachineSettingsModel
    @Binding var subject: ForwardSubject?
    @State private var showsSystem = false

    var body: some View {
        Section {
            if let listening = model.listening {
                let own = listening.ports.filter { !$0.system }
                let system = listening.ports.filter(\.system)
                if own.isEmpty {
                    Text("None", bundle: .module)
                }
                ForEach(own) { ListeningPortRow(port: $0, model: model, subject: $subject) }
                if !system.isEmpty {
                    DisclosureGroup(isExpanded: $showsSystem) {
                        ForEach(system) { ListeningPortRow(port: $0, model: model, subject: $subject) }
                    } label: {
                        Text("Opened by the System", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.listening.system")
                }
                if listening.truncated {
                    Text("More ports are open than OSMates shows.", bundle: .module)
                }
            } else if model.listeningProblem != nil {
                SettingProblem(model.listeningProblem)
            } else if model.readsListeningPorts {
                ProgressView {
                    Text("Looking for open ports…", bundle: .module)
                }
                .controlSize(.small)
            } else {
                Text("Shown while it runs", bundle: .module)
            }
        } header: {
            Text(MachineSettingsItem.listeningPorts.title)
        } footer: {
            Text("This Mac reaches a port here only once you forward it.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .settingsItem(.listeningPorts)
        .task(id: model.readsListeningPorts) { await model.followListeningPorts() }
    }
}

private struct ListeningPortRow: View {
    let port: ListeningPort
    let model: MachineSettingsModel
    @Binding var subject: ForwardSubject?

    var body: some View {
        LabeledContent {
            if let forward = model.forward(to: port) {
                Text(verbatim: MachineSettingsWords.forwardFrom(forward))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } else if port.guest != nil {
                Button {
                    subject = ForwardSubject(draft: model.draft(for: port))
                } label: {
                    Text("Forward…", bundle: .module, comment: "A button: opens a sheet to forward a port")
                }
                .accessibilityLabel(Text(verbatim: MachineSettingsWords.forward(port)))
            } else {
                Text("Not reachable from this Mac", bundle: .module)
                    .foregroundStyle(.primary)
            }
        } label: {
            Text(verbatim: MachineSettingsWords.listeningAt(port))
            if let program = port.program {
                Text(verbatim: GuestText.inlineEscaped(program))
            }
        }
    }
}

// Both ends of a forward, checked as they are typed; a Mac port in use is known once osmatesd tried it, and leaves the
// sheet open.
struct ForwardSheet: View {
    let model: MachineSettingsModel
    let replaces: PortForward.Key?
    @State var draft: ForwardDraft
    @State private var refusal: (any Error)?
    @State private var isChanging = false
    @Environment(\.dismiss) private var dismiss

    init(model: MachineSettingsModel, subject: ForwardSubject) {
        self.model = model
        replaces = subject.replaces
        _draft = State(initialValue: subject.draft)
    }

    var body: some View {
        let check = model.checkForward(draft, replacing: replaces)
        Form {
            Section {
                TextField(text: $draft.hostPort, prompt: Text(verbatim: "8080")) {
                    Text("Port on This Mac", bundle: .module)
                }
                .onSubmit { set(check) }
                .accessibilityIdentifier("settings.forward.hostPort")
                TextField(text: $draft.guestPort, prompt: Text(verbatim: "80")) {
                    Text("Port in the Machine", bundle: .module)
                }
                .onSubmit { set(check) }
                .accessibilityIdentifier("settings.forward.guestPort")
                TextField(text: $draft.guest, prompt: Text(verbatim: "localhost")) {
                    Text("Address in the Machine", bundle: .module)
                }
                .onSubmit { set(check) }
                .accessibilityIdentifier("settings.forward.guest")
                Picker(selection: $draft.transport) {
                    Text(verbatim: "TCP").tag(ForwardTransport.tcp)
                    Text(verbatim: "UDP").tag(ForwardTransport.udp)
                } label: {
                    Text("Protocol", bundle: .module)
                }
                .accessibilityIdentifier("settings.forward.transport")
                if let problem = problem(check) {
                    Label {
                        Text(verbatim: problem)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.forward.problem")
                }
            } header: {
                if replaces == nil {
                    Text("Add Port Forward", bundle: .module)
                } else {
                    Text("Edit Port Forward", bundle: .module)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 380, idealWidth: 440)
        .presentationSizing(.fitted)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: .module)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    set(check)
                } label: {
                    if replaces == nil {
                        Text("Add", bundle: .module)
                    } else {
                        Text("Change", bundle: .module)
                    }
                }
                .disabled(check.forward == nil || isChanging)
                .accessibilityIdentifier("settings.forward.set")
            }
        }
        .onChange(of: draft) { refusal = nil }
    }

    private func problem(_ check: ForwardCheck) -> String? {
        if let refusal { return Explanation(refusal).shown.description }
        guard case .refused(let error) = check else { return nil }
        return error.description(in: .app)
    }

    private func set(_ check: ForwardCheck) {
        guard let forward = check.forward, !isChanging else { return }
        isChanging = true
        Task {
            let took = await model.setForward(forward, replacing: replaces)
            isChanging = false
            if took {
                dismiss()
            } else {
                refusal = model.error(of: .forward)
            }
        }
    }
}
