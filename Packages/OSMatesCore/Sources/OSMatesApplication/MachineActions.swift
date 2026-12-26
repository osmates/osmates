import Foundation
import OSMatesDomain

// Everything a person does to one machine from the library, the menus, the menu bar extra or the machine's window.
public enum MachineAction: String, Hashable, Sendable, CaseIterable {
    case start, startWithBasicDisplay
    // A shut-down macOS machine, once in macOS Recovery (ADR-0237).
    case startInRecovery
    // A shut-down machine's temporary copy, which goes with every change once it stops, and a temporary machine made
    // one of the library's (ADR-0286).
    case startWithoutSaving, keep
    // A suspended machine from its saved memory, or a pause the person may lift.
    case resume
    case pause, suspend, shutDown, forceStop, restart, cancelStart
    case showWindow, openTerminal, openVSCode
    case takeControl, resumeAgent, endAgentSession, undoAgentSession
    case takeSnapshot, showSnapshots, openSettings
    // After a question; each part goes back on by hand (ADR-0243).
    case isolate
    // A running library macOS machine saved, then updated by Software Update (ADR-0133).
    case updateMacOS
    case insertDisc, ejectDisc, compactDisk
    // A shut-down machine's disk into a file of the person's, from the app's Machine menu (ADR-0147 point 8).
    case exportDisk
    // A shut-down library machine to the library on another volume, and its bundle in Finder (ADR-0159).
    case moveToVolume, showInFinder
    // A new name, edited in place in the library's sidebar (ADR-0235).
    case rename
    // A copy with a new identity, from the disk as it is now (ADR-0284).
    case duplicate
    // Its tags, for one machine or several.
    case tags
    case stopCreating, resumeCreation, delete
    case showActivity, showRecordings, showInLibrary
    // What the machine writes to its console, in the app's Console window (ADR-0288).
    case showConsole
    // The person's own agent in the app's Agent window for the machine (ADR-0200).
    case askAgent
    // A shut-down machine becomes a template, a template a machine again, and the creator makes a machine from one
    // (ADR-0161).
    case makeTemplate, removeTemplate, newFromTemplate
    // A roaming machine's checkpoint, its park for any Mac of its store, and its move here (ADR-0260 point 23).
    case checkpoint, park, moveHere
}

// Why an action is off now, which a help tag or a disabled item's reason words.
public enum MachineActionRefusal: Hashable, Sendable {
    case phase(MachineCondition.Phase)
    // Not for this kind of machine; nil while osmatesd has not said which kind it is.
    case origin(MachineCondition.Origin?)
    case noWorker
    // A hold the person cannot lift, or one that keeps the snapshot and the suspend the person's (ADR-0073, ADR-0109).
    case heldByHost(PauseReason)
    case compacting
    case exporting
    case moving
    case starting
    case snapshotPending
    case duplicating
    case cannotSuspendNow
    case noAgent
    case agentPaused
    case agentDriving
    case noSessionSnapshot
    case noDisplay
    case notWindowsOnTheEngine
    case disc(DiscNotNow)
    case noDiscDrive
    case noDisc
    case notMacOS
    // macOS writes no console log.
    case noConsole
    // A roaming machine that isn't on this Mac (ADR-0260 points 10 and 12).
    case roaming(RoamingPlace)
    // A roaming machine is never a template (ADR-0260 point 17).
    case roams
    // A checkpoint, a park or a move of it is under way.
    case roamJob
    case notRoaming
    // A temporary machine that ends with a program, a run or an agent's sandbox (ADR-0286).
    case goesWithItsOwner
}

// The one rule for each action, from the machine's condition (ADR-0047, ADR-0048, ADR-0111).
public struct MachineActions: Hashable, Sendable {
    public struct Item: Hashable, Sendable, Identifiable {
        public var action: MachineAction
        public var refusal: MachineActionRefusal?
        // Start's Option alternate in the menus: Start with Basic Display (ADR-0114) or Start in Recovery (ADR-0237).
        public var alternates: [Item]

        public var id: MachineAction { action }
        public var isEnabled: Bool { refusal == nil }
    }

    // Whether Take Snapshot can save memory, and starts with it on: a running machine has it, and a suspended one keeps
    // it (ADR-0064).
    public struct SnapshotMemory: Hashable, Sendable {
        public var canInclude: Bool
        public var includesByDefault: Bool
    }

    public let condition: MachineCondition

    public init(_ condition: MachineCondition) {
        self.condition = condition
    }

    public static func available(_ condition: MachineCondition) -> [Item] {
        MachineActions(condition).all.filter(\.isEnabled)
    }

    public var all: [Item] {
        MachineAction.allCases.map(item)
    }

    public func allows(_ action: MachineAction) -> Bool {
        refusal(of: action) == nil
    }

    public func item(_ action: MachineAction) -> Item {
        Item(action: action, refusal: refusal(of: action), alternates: [])
    }

    public var offersBasicDisplay: Bool {
        condition.system == .windows && condition.engine == .hypervisor
    }

    public var snapshotMemory: SnapshotMemory {
        let hasMemory = condition.phase == .running || condition.isPausedByThePerson || condition.phase == .suspended
        return SnapshotMemory(canInclude: hasMemory, includesByDefault: hasMemory)
    }

    // A failure's recovery actions, as buttons beside it (ADR-0104).
    public var offersRecovery: Bool {
        isKeptByTheLibrary && !condition.phase.isCreation && !condition.isCompacting
    }

    // The clipboard's choices take effect while the guest runs or is paused.
    public var canChooseClipboard: Bool {
        condition.phase == .running || condition.phase == .paused
    }

    // Why drive 1's disc cannot go in or out now: nil while the run takes discs, or with a library machine shut down,
    // which osmatesd records for its next start (ADR-0152).
    public var discBlock: DiscNotNow? {
        if condition.isChangingDisc { return .changing }
        if condition.origin == .installation { return .creating }
        switch condition.phase {
        case .creating, .creationInterrupted: return .creating
        case .running: return condition.takesDiscsWhileRunning == false ? .atStart : nil
        case .paused: return .paused
        case .waitingToStart, .starting: return .starting
        case .stopping: return .stopping
        case .suspended: return .suspended
        // Every action waits for its volume (ADR-0159).
        case .offline: return nil
        case .stopped, .failed:
            switch condition.origin {
            case .specFile: return .fromSpecFile
            // osmatesd deleted the one its window shows.
            case .temporary: return condition.isListed ? nil : .stopping
            default: return nil
            }
        }
    }

    // MARK: - The rules

    public func refusal(of action: MachineAction) -> MachineActionRefusal? {
        // Nothing of a machine whose volume is not attached runs or changes until it is back (ADR-0159).
        if condition.phase == .offline, action != .showActivity, action != .showRecordings {
            return .phase(.offline)
        }
        if let refusal = roamingRefusal(of: action) {
            return refusal
        }
        return switch action {
        case .start: startRefusal
        case .startWithBasicDisplay: basicDisplayRefusal
        case .startInRecovery: recoveryRefusal
        case .startWithoutSaving: first(startRefusal, origin(in: [.library]), busy)
        case .keep: keepRefusal
        case .resume: resumeRefusal
        case .pause: first(phase(is: .running), worker)
        case .suspend: suspendRefusal
        case .shutDown: shutDownRefusal
        case .forceStop: first(phase(in: [.running, .paused, .stopping]), worker)
        case .restart: first(phase(in: [.running, .paused]), origin(in: [.library]))
        case .cancelStart: phase(is: .waitingToStart)
        case .showWindow: first(phase(in: [.running, .paused, .stopping]), worker, display)
        case .openTerminal, .openVSCode: first(phase(is: .running), origin(in: [.library, .temporary]), worker)
        case .takeControl: controlRefusal(paused: false)
        case .resumeAgent: controlRefusal(paused: true)
        case .endAgentSession: condition.agent == nil ? .noAgent : nil
        case .undoAgentSession: condition.canUndoAgentSession ? nil : .noSessionSnapshot
        case .takeSnapshot: snapshotRefusal
        case .showSnapshots: origin(in: [.library, .temporary, .template])
        case .openSettings: origin(in: [.library, .temporary])
        case .isolate: origin(in: [.library, .temporary])
        case .updateMacOS:
            first(
                origin(in: [.library]), condition.system == .macOS ? nil : .notMacOS, phase(is: .running), worker)
        case .insertDisc: first(drive, unchanging, discBlock.map(MachineActionRefusal.disc))
        case .ejectDisc:
            first(drive, unchanging, discBlock.map(MachineActionRefusal.disc), condition.hasDisc ? nil : .noDisc)
        case .compactDisk:
            first(
                off, origin(in: [.library, .temporary]), condition.isCompacting ? .compacting : nil,
                condition.isMoving ? .moving : nil)
        case .exportDisk: exportRefusal
        case .moveToVolume:
            first(phase(in: [.stopped, .failed]), origin(in: [.library]), busy)
        case .showInFinder: origin(in: [.library, .temporary])
        // A creation has no name to change until it is a machine.
        case .rename, .tags:
            first(
                condition.phase.isCreation ? .origin(.installation) : nil,
                origin(in: [.library, .temporary, .template]))
        case .duplicate: duplicateRefusal
        case .stopCreating: stopCreatingRefusal
        case .resumeCreation: phase(is: .creationInterrupted)
        case .delete: deleteRefusal
        case .showActivity, .showRecordings:
            condition.phase.isCreation || condition.origin == .installation ? .origin(.installation) : nil
        case .showConsole:
            first(
                condition.phase.isCreation || condition.origin == .installation ? .origin(.installation) : nil,
                unchanging, condition.system == .macOS ? .noConsole : nil)
        // A template never runs, and a creation is no machine yet.
        case .askAgent:
            first(condition.phase.isCreation ? .origin(.installation) : nil, origin(in: [.library, .temporary]))
        case .showInLibrary: showInLibraryRefusal
        case .makeTemplate:
            first(phase(in: [.stopped, .failed]), origin(in: [.library]), startable)
        case .removeTemplate: first(origin(in: [.template]), startable)
        case .newFromTemplate: first(origin(in: [.template]), condition.isCompacting ? .compacting : nil)
        case .checkpoint: first(phase(in: [.running, .stopped, .failed, .suspended]), origin(in: [.library]), busy)
        case .park: first(phase(in: [.stopped, .failed]), origin(in: [.library]), busy)
        case .moveHere: nil
        }
    }

    // Library and spec-file machines start again. A temporary machine starts while the library lists it, before its
    // first run or kept with its workspace (ADR-0082 point 11); osmatesd deleted the one a stopped window shows.
    private var startRefusal: MachineActionRefusal? {
        let origins: [MachineCondition.Origin] =
            condition.isListed ? [.library, .temporary, .specFile] : [.library, .specFile]
        return first(phase(in: [.stopped, .failed]), origin(in: origins), startable)
    }

    // A spec file says itself whether its machine has the GPU (ADR-0114).
    private var basicDisplayRefusal: MachineActionRefusal? {
        first(
            startRefusal, offersBasicDisplay ? nil : .notWindowsOnTheEngine, origin(in: [.library, .temporary]),
            display)
    }

    // A shut-down library or temporary macOS machine; a spec file says itself where its machine starts (ADR-0237).
    private var recoveryRefusal: MachineActionRefusal? {
        first(startRefusal, condition.system == .macOS ? nil : .notMacOS, origin(in: [.library, .temporary]))
    }

    // osmatesd deleted the one a stopped window shows.
    private var keepRefusal: MachineActionRefusal? {
        first(
            origin(in: [.temporary]), condition.phase.isOff && !condition.isListed ? .phase(condition.phase) : nil,
            condition.phase == .stopping ? .phase(.stopping) : nil,
            condition.goesWithItsOwner ? .goesWithItsOwner : nil,
            busy)
    }

    private var resumeRefusal: MachineActionRefusal? {
        switch condition.phase {
        case .suspended:
            first(origin(in: [.library, .specFile]), startable)
        case .paused:
            first(worker, condition.personCanLiftPause ? nil : hold)
        default:
            .phase(condition.phase)
        }
    }

    // A machine the person paused suspends too; a machine the host holds does not (ADR-0064, ADR-0109).
    private var suspendRefusal: MachineActionRefusal? {
        let state = condition.phase == .paused ? (condition.isPausedByThePerson ? nil : hold) : phase(is: .running)
        let kind: MachineActionRefusal? =
            switch condition.origin {
            case .library: nil
            case .specFile, nil: condition.suspendKeepsWindow ? nil : .origin(condition.origin)
            case .temporary, .installation, .template: .origin(condition.origin)
            }
        return first(
            state, kind, worker, condition.canSuspendNow ? nil : .cannotSuspendNow,
            condition.isSnapshotPending ? .snapshotPending : nil)
    }

    // A guest the host holds at a write it cannot make cannot answer: Force Stop asks instead (ADR-0073).
    private var shutDownRefusal: MachineActionRefusal? {
        let state: MachineActionRefusal? =
            switch condition.phase {
            case .running: nil
            case .paused: condition.pauseReason?.letsTheGuestShutDown == true ? nil : hold
            default: .phase(condition.phase)
            }
        return first(state, worker)
    }

    // A suspended machine runs no agent until it resumes (ADR-0064).
    private func controlRefusal(paused: Bool) -> MachineActionRefusal? {
        guard let agent = condition.agent else { return .noAgent }
        if condition.phase == .suspended { return .phase(.suspended) }
        if agent.isPaused != paused { return paused ? .agentDriving : .agentPaused }
        return nil
    }

    // One rule for the library, the Snapshots view and the window: never a temporary machine, nor one the host holds.
    private var snapshotRefusal: MachineActionRefusal? {
        first(origin(in: [.library]), settled, condition.isSnapshotPending ? .snapshotPending : nil)
    }

    // A template's copies are machines, which New Machine from Template makes (ADR-0161).
    private var duplicateRefusal: MachineActionRefusal? {
        first(origin(in: [.library]), settled, busy, condition.isDuplicating ? .duplicating : nil)
    }

    // Between starts and stops, and not held by the host: its disk can be copied.
    private var settled: MachineActionRefusal? {
        switch condition.phase {
        case .running, .stopped, .failed, .suspended: nil
        case .paused: condition.isPausedByThePerson ? nil : hold
        default: .phase(condition.phase)
        }
    }

    // A disk is exported from a shut-down machine, not a suspended one (ADR-0147 point 8).
    private var exportRefusal: MachineActionRefusal? {
        first(phase(in: [.stopped, .failed]), origin(in: [.library, .temporary]), busy)
    }

    // A compaction, an export or a move holds the machine's files.
    private var busy: MachineActionRefusal? {
        first(
            condition.isCompacting ? .compacting : nil, condition.isExporting ? .exporting : nil,
            condition.isMoving ? .moving : nil)
    }

    // A creation whose worker ends is cancelled already (ADR-0063).
    private var stopCreatingRefusal: MachineActionRefusal? {
        if case .creating(let step) = condition.phase, step != .stopping { return nil }
        return .phase(condition.phase)
    }

    private var deleteRefusal: MachineActionRefusal? {
        if condition.phase == .creationInterrupted { return nil }
        return first(
            off, origin(in: [.library, .temporary, .template]), condition.isCompacting ? .compacting : nil,
            condition.isMoving ? .moving : nil)
    }

    // The library lists a spec-file machine only while it runs.
    private var showInLibraryRefusal: MachineActionRefusal? {
        switch condition.origin {
        case .library, .temporary, .installation, .template: nil
        case .specFile: condition.phase.isUnderway ? nil : .phase(condition.phase)
        case nil: .origin(nil)
        }
    }

    // A roaming machine runs and changes only on its Mac, and its roam job holds it, as osmatesd refuses (ADR-0260
    // points 10, 12 and 17). Where it is unknown, osmatesd decides a start or a change, and what moves it waits.
    private func roamingRefusal(of action: MachineAction) -> MachineActionRefusal? {
        guard let place = condition.roaming else {
            return [.checkpoint, .park, .moveHere].contains(action) ? .notRoaming : nil
        }
        let away: MachineActionRefusal? = place.isAway ? .roaming(place) : nil
        let unknown: MachineActionRefusal? = place == .unknown ? .roaming(place) : nil
        let job: MachineActionRefusal? = condition.isRoamJobRunning ? .roamJob : nil
        return switch action {
        case .checkpoint, .park: first(away, unknown, job)
        case .moveHere: place.movesHere ? job : .roaming(place)
        case .start, .startWithBasicDisplay, .startInRecovery, .startWithoutSaving, .resume, .takeSnapshot,
            .duplicate, .insertDisc, .ejectDisc, .compactDisk, .exportDisk, .updateMacOS:
            first(away, job)
        case .openSettings, .isolate, .rename, .tags: away
        case .makeTemplate: away ?? .roams
        case .moveToVolume, .delete: job
        default: nil
        }
    }

    // MARK: - Parts of the rules

    private var isKeptByTheLibrary: Bool {
        condition.origin == .library || condition.origin == .temporary
    }

    // A template's disc stays as it was made (ADR-0161).
    private var unchanging: MachineActionRefusal? {
        condition.origin == .template ? .origin(.template) : nil
    }

    private var off: MachineActionRefusal? {
        condition.phase.isOff ? nil : .phase(condition.phase)
    }

    private var startable: MachineActionRefusal? {
        first(
            condition.isCompacting ? .compacting : nil, condition.isMoving ? .moving : nil,
            condition.isStartInFlight ? .starting : nil)
    }

    private var worker: MachineActionRefusal? {
        condition.hasWorker ? nil : .noWorker
    }

    private var display: MachineActionRefusal? {
        condition.hasDisplay ? nil : .noDisplay
    }

    private var drive: MachineActionRefusal? {
        condition.hasDiscDrive ? nil : .noDiscDrive
    }

    private var hold: MachineActionRefusal {
        condition.pauseReason.map(MachineActionRefusal.heldByHost) ?? .phase(condition.phase)
    }

    private func phase(is phase: MachineCondition.Phase) -> MachineActionRefusal? {
        condition.phase == phase ? nil : .phase(condition.phase)
    }

    private func phase(in phases: [MachineCondition.Phase]) -> MachineActionRefusal? {
        phases.contains(condition.phase) ? nil : .phase(condition.phase)
    }

    private func origin(in origins: [MachineCondition.Origin]) -> MachineActionRefusal? {
        condition.origin.map { origins.contains($0) } == true ? nil : .origin(condition.origin)
    }

    private func first(_ refusals: MachineActionRefusal?...) -> MachineActionRefusal? {
        refusals.lazy.compactMap { $0 }.first
    }
}
