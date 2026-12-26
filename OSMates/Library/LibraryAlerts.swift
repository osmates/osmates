import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The library's failure and a store's rollback told while the app is in front, over the library window or, from
// `isShown`, over a sheet on it that would hold them until it closes (ADR-0104, ADR-0260 points 6 and 23).
struct LibraryAlerts: ViewModifier {
    @Environment(LibraryModel.self) private var model
    @Environment(SettingsNavigation.self) private var settings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    let isShown: Bool

    func body(content: Content) -> some View {
        content
            // OK first and the default; an action is never the default, and a destructive one asks again (ADR-0104).
            .alert(
                isPresented: Binding(
                    get: { isShown && model.failure != nil }, set: { if !$0 { model.failure = nil } }),
                error: model.failure.map { $0.recoverable(title: title(of: $0)) }
            ) { [failure = model.failure] recoverable in
                Button("OK", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
                ForEach(recoverable.actions, id: \.self) { action in
                    Button(
                        RecoveryText.title(of: action, needsFile: needsFile(action)),
                        role: action.isDestructive ? .destructive : nil
                    ) {
                        perform(action, for: failure)
                    }
                    .accessibilityIdentifier(RecoveryText.identifier(of: action))
                }
            } message: { recoverable in
                Text(recoverable.shownSuggestion)
            }
            .alert(
                model.togetherFailure.map(SeveralWords.title) ?? "",
                isPresented: Binding(
                    get: { isShown && model.togetherFailure != nil }, set: { if !$0 { model.togetherFailure = nil } }),
                presenting: model.togetherFailure
            ) { _ in
                Button("OK", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
            } message: { failure in
                Text(verbatim: SeveralWords.message(of: failure))
            }
            .alert(
                model.rollback?.title ?? "",
                isPresented: Binding(
                    get: { isShown && model.rollback != nil }, set: { if !$0 { model.rollback = nil } }),
                presenting: model.rollback
            ) { _ in
                Button("OK", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
                Button(RecoveryAction.roamingSettings(store: nil).title()) { settings.show(.roaming, with: openWindow) }
            } message: { notice in
                Text(verbatim: notice.body(in: .app))
            }
    }

    private func needsFile(_ action: RecoveryAction) -> Bool {
        model.items.first { $0.name == action.machineName }?.needsInstallationFile ?? true
    }

    private func perform(_ action: RecoveryAction, for failure: LibraryModel.Failure?) {
        LibraryActions.perform(
            action, for: failure, in: model, openURL: openURL, settings: settings, openWindow: openWindow)
    }

    private func title(of failure: LibraryModel.Failure) -> String {
        let name = failure.machine ?? ""
        return switch failure.action {
        case .start, .startWithoutSaving: String(localized: "\(name) could not start")
        case .keep: String(localized: "\(name) could not be kept")
        case .shutDown: String(localized: "\(name) could not shut down")
        case .restart: String(localized: "\(name) could not restart")
        case .forceStop: String(localized: "\(name) could not be forced to stop")
        case .delete: String(localized: "\(name) could not be deleted")
        case .cancel: String(localized: "The creation of \(name) could not stop")
        case .resume: String(localized: "The creation of \(name) could not resume")
        case .create: String(localized: "\(name) could not be created")
        case .compact: String(localized: "The disk of \(name) could not be compacted")
        case .move: String(localized: "\(name) could not be moved")
        case .export: String(localized: "The disk of \(name) could not be exported")
        case .open: String(localized: "The machine could not be opened")
        case .ssh: String(localized: "\(name) could not be reached with ssh")
        case .renewHostKey: String(localized: "The host key of \(name) changed")
        case .controlAgent: String(localized: "The agent on \(name) could not be changed")
        case .undoAgentSession: String(localized: "The agent’s session on \(name) could not be undone")
        case .pause: String(localized: "\(name) could not pause")
        case .resumeMachine: String(localized: "\(name) could not resume")
        case .suspend: String(localized: "\(name) could not be suspended")
        case .disc: String(localized: "The disc of \(name) could not change")
        case .showWindow: String(localized: "“\(name)” could not be opened")
        case .makeTemplate: String(localized: "\(name) could not become a template")
        case .removeTemplate: String(localized: "\(name) could not become a machine again")
        case .rename: String(localized: "\(name) could not be renamed")
        case .duplicate: String(localized: "\(name) could not be duplicated")
        case .tags: String(localized: "The tags of \(name) could not change")
        case .takeSnapshot: String(localized: "A snapshot of \(name) could not be taken")
        case .isolate: String(localized: "\(name) could not be fully isolated")
        case .checkpoint: String(localized: "\(name) could not take a checkpoint")
        case .park: String(localized: "\(name) could not be parked")
        case .moveHere: String(localized: "\(name) could not move here")
        case .prefetch: String(localized: "\(name) could not be downloaded ahead")
        case .roam: String(localized: "\(name) could not start roaming")
        case .stopRoaming: String(localized: "\(name) could not stop roaming")
        case .putOffStoreKey: String(localized: "The store’s recovery key could not be put off")
        case .authorize: LibraryWords.newTPMFailure(machine: name)
        }
    }
}
