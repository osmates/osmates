import Foundation
import OSMatesApplication
import OSMatesDomain

extension MachineActions {
    // What a surface shows, in its order and groups: an action it hides while off is left out, and a group left empty
    // goes.
    public func items(in placement: ActionPlacement) -> [[Item]] {
        placement.groups.map { group in
            group.compactMap { slot -> Item? in
                let action = resolve(slot.choice)
                var item = self.item(action)
                guard item.isEnabled || !slot.hidesWhenOff else { return nil }
                if placement.hasStartAlternate, action == .start || action == .resume, let alternate = startAlternate {
                    let alternate = self.item(alternate)
                    item.alternates = alternate.isEnabled || !slot.hidesWhenOff ? [alternate] : []
                }
                return item
            }
        }
        .filter { !$0.isEmpty }
    }

    public func resolve(_ choice: ActionPlacement.Choice) -> MachineAction {
        switch choice {
        case .action(let action):
            return action
        case .startOrResume:
            return condition.phase == .suspended || condition.phase == .paused ? .resume : .start
        case .primary:
            switch condition.phase {
            case .stopped, .failed, .waitingToStart, .creating, .creationInterrupted, .offline: return .start
            case .suspended, .paused: return .resume
            case .starting, .running, .stopping: return .pause
            }
        case .lifecycle:
            if allows(.shutDown) { return .shutDown }
            if condition.hostHold != nil, allows(.forceStop) { return .forceStop }
            return resolve(.startOrResume)
        case .window:
            let reachedBySSH = condition.origin == .library || condition.origin == .temporary
            return !condition.hasDisplay && reachedBySSH ? .openTerminal : .showWindow
        case .control:
            return condition.agent?.isPaused == true ? .resumeAgent : .takeControl
        case .template:
            return condition.origin == .template ? .removeTemplate : .makeTemplate
        }
    }

    // A Windows machine on the engine starts on its basic display (ADR-0114), and a macOS machine in macOS Recovery
    // (ADR-0237).
    private var startAlternate: MachineAction? {
        if offersBasicDisplay { return .startWithBasicDisplay }
        return condition.system == .macOS ? .startInRecovery : nil
    }
}

// The surfaces that show a machine's actions, each with its order, its groups between separators and whether it hides
// an action that is off or shows it disabled: menus and toolbars disable, the context menu and the menu bar extra hide.
public enum ActionPlacement: String, Hashable, Sendable, CaseIterable {
    case libraryToolbar, libraryContextMenu, machineMenu, menuBarExtra
    case machineWindowToolbar, machineWindowMenu, dockMenu
    // The overview's heading and the rest of it.
    case overviewHeading, overview
    case stoppedPage

    // One place in a surface, which may name one action of two by the machine's state.
    public enum Choice: Hashable, Sendable {
        case action(MachineAction)
        // Start, or Resume for a suspended or paused machine.
        case startOrResume
        // The window's one button: Start, Pause or Resume.
        case primary
        // The overview heading's: Shut Down, Force Stop for a machine the host holds, else Start or Resume.
        case lifecycle
        // The heading's Open, or Open in Terminal in its place for a headless library machine (ADR-0056).
        case window
        // Take Control, or Resume Agent while the agent's lease is paused (ADR-0085).
        case control
        // Make Template, or Turn Back into Machine for a template (ADR-0161).
        case template
    }

    public struct Slot: Hashable, Sendable {
        public var choice: Choice
        public var hidesWhenOff: Bool
    }

    public var groups: [[Slot]] {
        switch self {
        case .libraryToolbar:
            [shown(.action(.openSettings))]
        case .libraryContextMenu:
            [
                hidden(
                    .startOrResume, .action(.startWithoutSaving), .action(.pause), .action(.suspend),
                    .action(.shutDown), .action(.restart), .action(.forceStop), .action(.cancelStart)),
                hidden(.action(.showWindow), .action(.openTerminal), .action(.openVSCode)),
                hidden(.control, .action(.endAgentSession)),
                hidden(.action(.takeSnapshot), .action(.updateMacOS), .action(.openSettings)),
                hidden(.action(.checkpoint), .action(.park), .action(.moveHere)),
                hidden(
                    .action(.rename), .action(.duplicate), .action(.tags), .action(.showInFinder),
                    .action(.moveToVolume)),
                hidden(.action(.keep)), hidden(.action(.newFromTemplate), .template),
                hidden(.action(.stopCreating), .action(.resumeCreation)), hidden(.action(.delete)),
            ]
        case .machineMenu:
            [
                shown(
                    .startOrResume, .action(.startWithoutSaving), .action(.pause), .action(.suspend),
                    .action(.shutDown), .action(.restart), .action(.forceStop)),
                shown(.action(.showWindow), .action(.openTerminal), .action(.openVSCode)),
                shown(.control, .action(.endAgentSession), .action(.undoAgentSession)),
                shown(
                    .action(.takeSnapshot), .action(.updateMacOS), .action(.insertDisc), .action(.ejectDisc),
                    .action(.compactDisk), .action(.exportDisk)),
                // Roaming's moves beside the snapshots, away from Move to…, which moves the bundle to another drive.
                shown(.action(.checkpoint), .action(.park), .action(.moveHere)),
                shown(.template, .action(.newFromTemplate), .action(.keep)),
                shown(
                    .action(.openSettings), .action(.isolate), .action(.showConsole), .action(.showActivity),
                    .action(.showRecordings), .action(.askAgent)),
                shown(
                    .action(.rename), .action(.duplicate), .action(.tags), .action(.showInFinder),
                    .action(.moveToVolume)),
                shown(.action(.delete)),
            ]
        case .menuBarExtra:
            [
                hidden(.action(.showWindow), .action(.openTerminal)),
                hidden(
                    .control, .action(.endAgentSession), .action(.pause), .action(.resume), .action(.suspend),
                    .action(.cancelStart), .action(.shutDown)),
            ]
        case .machineWindowToolbar:
            [shown(.primary, .action(.shutDown), .action(.takeSnapshot), .action(.forceStop), .action(.restart))]
        // Discs are the window's I/O menu's, beside the person's input.
        case .machineWindowMenu:
            [
                shown(.primary, .action(.suspend), .action(.shutDown), .action(.restart), .action(.forceStop)),
                shown(.action(.takeSnapshot), .action(.showSnapshots), .action(.keep)),
                shown(.action(.openSettings), .action(.isolate)),
                shown(
                    .action(.showInLibrary), .action(.showConsole), .action(.showActivity), .action(.showRecordings),
                    .action(.askAgent)),
                shown(
                    .action(.takeControl), .action(.resumeAgent), .action(.endAgentSession),
                    .action(.undoAgentSession)),
            ]
        case .dockMenu:
            [shown(.primary, .action(.suspend), .action(.shutDown), .action(.takeSnapshot))]
        // The next step comes last, where the heading shows it prominent (ADR-0257).
        case .overviewHeading:
            [
                hidden(
                    .action(.cancelStart), .action(.removeTemplate), .lifecycle, .window, .action(.newFromTemplate),
                    .startOrResume, .action(.moveHere))
            ]
        case .overview:
            [
                hidden(.control, .action(.endAgentSession), .action(.undoAgentSession), .action(.showActivity)),
                shown(.action(.openTerminal), .action(.openVSCode)), hidden(.action(.compactDisk)),
                shown(.action(.insertDisc), .action(.ejectDisc)),
                hidden(.action(.stopCreating), .action(.resumeCreation), .action(.delete)),
            ]
        case .stoppedPage:
            [hidden(.startOrResume, .action(.cancelStart))]
        }
    }

    // Start's Option alternate is in the app's and the window's Machine menus and the library's context menu (ADR-0114,
    // ADR-0237).
    public var hasStartAlternate: Bool {
        self == .machineMenu || self == .machineWindowMenu || self == .libraryContextMenu
    }

    private func shown(_ choices: Choice...) -> [Slot] {
        choices.map { Slot(choice: $0, hidesWhenOff: false) }
    }

    private func hidden(_ choices: Choice...) -> [Slot] {
        choices.map { Slot(choice: $0, hidesWhenOff: true) }
    }
}
