import Foundation
import OSMatesDomain

// A machine of this Mac as an order or a read finds it, with what it allows now.
struct FoundMachine: Sendable {
    let listed: ListedMachine
    let info: MachineInfo?
    let condition: MachineCondition
    let running: [ServedJob]
    // This Mac has another to send machines to.
    let canSend: Bool

    init(_ listed: ListedMachine, info: MachineInfo? = nil, jobs: [JobChange] = [], canSend: Bool = false) {
        self.listed = listed
        self.info = info
        condition = MachineCondition(listed, info: info)
        running = jobs.filter { $0.machine == listed.id && !$0.status.state.isFinal }
            .compactMap { ServedJob($0, creations: []) }
            .sorted { $0.createdAt < $1.createdAt }
        self.canSend = canSend
    }

    var id: VirtualMachineID { listed.id }
    var name: String { listed.configuration?.name ?? listed.status.name }
    // What this Mac's own calls take, which no other machine's name can match.
    var reference: String { id.description }
    var hasTPM: Bool { listed.configuration?.operatingSystem == .windows }
    var snapshotCount: Int { info?.snapshots.count ?? 0 }

    // A revert cuts it off, whatever it does afterwards.
    var turnsOff: Bool { condition.phase.isUnderway }

    var savesFirst: (saved: ServedSavedFirst, problem: ServedProblem?) {
        guard let configuration = listed.configuration else { return (.nothing, nil) }
        switch configuration.savedBeforeRevert(state: listed.status.state, pauseReason: listed.status.pauseReason) {
        case .disk: return (.disk, nil)
        case .wholeMachine: return (.diskAndMemory, nil)
        case .nothing(let reason):
            return (.nothing, ServedProblem(.snapshotFailed, "Nothing can be saved first, because \(reason.cause)."))
        case .notAsked:
            return (.nothing, ServedProblem(.snapshotFailed, "“\(name)” is set to save nothing before a revert."))
        }
    }

    // MARK: - Actions

    var actions: [ServedAction] {
        ServedAction.Kind.allCases.compactMap { kind in
            offers(kind) ? ServedAction(kind, problem(of: kind)) : nil
        }
    }

    func check(_ kind: ServedAction.Kind) throws {
        guard offers(kind) else {
            if condition.origin == .template {
                throw ServedProblem(.isTemplate, "“\(name)” is a template, which never runs or changes.", machine: id)
            }
            if kind == .resume, condition.phase != .offline {
                throw ServedProblem(.notPaused, "“\(name)” isn’t paused.", machine: id)
            }
            throw problem(of: kind) ?? ServedProblem(.callerNotAllowed, "“\(name)” doesn’t do this.", machine: id)
        }
        if let problem = problem(of: kind) { throw problem }
    }

    // Whether this machine ever does it; one that has no such thing now doesn't list it.
    private func offers(_ kind: ServedAction.Kind) -> Bool {
        switch kind {
        case .startFromDisk: condition.phase == .suspended
        case .resume: condition.phase == .paused
        case .takeControl: condition.agent?.isPaused == false
        case .returnControl: condition.agent?.isPaused == true
        case .endSession: condition.agent != nil
        case .undoSession: condition.canUndoAgentSession
        case .move: condition.roaming != nil && !isBetweenMacs && canSend
        case .takeBack: isBetweenMacs
        case .clone: condition.origin == .library || condition.origin == .template
        case .revert, .deleteSnapshot: condition.origin == .library
        case .open: condition.origin != .template
        // FreeBSD has no guest agent.
        case .openTerminal, .acceptHostKeys, .sendFiles, .getFiles, .readClipboard, .writeClipboard:
            condition.origin != .template && listed.configuration?.operatingSystem.hasGuestAgent == true
        default:
            switch refusal(of: kind) {
            case .origin, .notRoaming, .noDisplay: false
            default: true
            }
        }
    }

    private var isBetweenMacs: Bool {
        condition.roaming == .parked || condition.roaming == .arriving
    }

    private static let needsGuest: Set<ServedAction.Kind> = [
        .openTerminal, .acceptHostKeys, .sendFiles, .getFiles, .readClipboard, .writeClipboard,
    ]

    // This Mac's own rule for it.
    private func refusal(of kind: ServedAction.Kind) -> MachineActionRefusal? {
        let actions = MachineActions(condition)
        let away: MachineActionRefusal? = condition.roaming.flatMap { $0.isAway ? .roaming($0) : nil }
        let offline: MachineActionRefusal? = condition.phase == .offline ? .phase(.offline) : nil
        let needsOff: MachineActionRefusal? =
            [.stopped, .failed].contains(condition.phase) ? nil : .phase(condition.phase)
        return switch kind {
        case .open: actions.refusal(of: .showWindow)
        case .start: actions.refusal(of: condition.phase == .suspended ? .resume : .start)
        case .startFromDisk: actions.refusal(of: .resume)
        case .suspend: actions.refusal(of: .suspend)
        case .resume: actions.refusal(of: .resume)
        case .restart: actions.refusal(of: .shutDown) ?? actions.refusal(of: .restart)
        case .shutDown: actions.refusal(of: .shutDown)
        case .forceStop: actions.refusal(of: .forceStop)
        case .takeControl: actions.refusal(of: .takeControl)
        case .returnControl: actions.refusal(of: .resumeAgent)
        case .endSession: actions.refusal(of: .endAgentSession)
        case .undoSession: actions.refusal(of: .undoAgentSession)
        case .takeSnapshot:
            actions.refusal(of: .takeSnapshot)
                ?? (actions.snapshotMemory.canInclude ? nil : .phase(condition.phase))
        case .takeSnapshotWithoutMemory: actions.refusal(of: .takeSnapshot)
        case .revert, .deleteSnapshot, .clone: offline ?? away
        case .rename: actions.refusal(of: .rename)
        case .changeSettings, .changeNetwork: actions.refusal(of: .openSettings)
        case .growDisk: actions.refusal(of: .openSettings) ?? needsOff
        case .delete: actions.refusal(of: .delete)
        case .move: actions.refusal(of: .park)
        case .takeBack: actions.refusal(of: .moveHere)
        case .openTerminal, .acceptHostKeys, .sendFiles, .getFiles, .readClipboard, .writeClipboard:
            away ?? (condition.phase == .running ? nil : .phase(condition.phase))
        }
    }

    func problem(of kind: ServedAction.Kind) -> ServedProblem? {
        // The way out when a machine hangs on its way down, and what a person watches or ends meanwhile.
        let goesOnWhileBusy: Set<ServedAction.Kind> = [
            .open, .forceStop, .takeControl, .returnControl, .endSession, .rename, .openTerminal, .acceptHostKeys,
            .sendFiles, .getFiles, .readClipboard, .writeClipboard,
        ]
        if !goesOnWhileBusy.contains(kind), let job = running.first { return busy(job.title, job.id) }
        return refusal(of: kind).map { say($0, for: kind) } ?? guestProblem(of: kind)
    }

    // What goes through the guest agent needs the agent, and only one read on its own says whether it is there.
    private func guestProblem(of kind: ServedAction.Kind) -> ServedProblem? {
        let shares = listed.configuration?.clipboard ?? .off
        switch kind {
        case .openTerminal, .acceptHostKeys, .sendFiles, .getFiles: break
        case .readClipboard where !shares.carriesToMac, .writeClipboard where !shares.carriesToGuest:
            return ServedProblem(
                .clipboardOff, "“\(name)” doesn’t share its clipboard this way. Its settings at the Mac say so.",
                machine: id)
        case .writeClipboard where condition.agent?.isPaused == false:
            return ServedProblem(
                .controlNeeded, "\(condition.agent?.name ?? "An agent") uses “\(name)” now. Take control first.",
                machine: id)
        case .readClipboard, .writeClipboard: break
        default: return nil
        }
        guard info != nil else { return nil }
        return switch guest.agent {
        case .running: nil
        case .starting:
            ServedProblem(
                .guestUnavailable, "“\(name)” is still starting up.", kind: .temporary, machine: id)
        case .outdated:
            ServedProblem(
                .guestUnavailable, "“\(name)” has an older guest agent that couldn’t be updated.", machine: id)
        case .missing:
            ServedProblem(.guestUnavailable, "“\(name)” has no OSMates guest agent.", machine: id)
        }
    }

    func busy(with job: JobChange) -> ServedProblem {
        busy(ServedJob.Kind(job.status.kind, arrives: job.arrives)?.title ?? "Working", job.status.id)
    }

    private func busy(_ what: String, _ job: JobID? = nil) -> ServedProblem {
        ServedProblem(.machineBusy, "“\(name)” is busy: \(what).", kind: .temporary, machine: id, job: job)
    }

    private func say(_ refusal: MachineActionRefusal, for kind: ServedAction.Kind) -> ServedProblem {
        func problem(_ code: ServedProblem.Code, _ title: String) -> ServedProblem {
            ServedProblem(code, title, machine: id)
        }
        switch refusal {
        case .phase(let phase): return say(phase, for: kind)
        case .noWorker, .starting: return busy("Starting")
        case .heldByHost(let reason):
            return problem(
                kind == .resume ? .notPausedByPerson : .machinePaused, "“\(name)” is paused: \(reason.cause).")
        case .compacting: return busy("Compacting the Disk", listed.compaction)
        case .exporting: return busy("Exporting the Disk")
        case .moving: return busy("Moving", listed.move)
        case .roamJob: return busy("Moving", listed.roam)
        case .snapshotPending: return busy("Taking a Snapshot")
        case .duplicating: return busy("Duplicating")
        case .cannotSuspendNow: return problem(.cannotSuspend, "“\(name)” can’t be suspended now.")
        case .noAgent, .agentPaused, .agentDriving: return problem(.noAgent, "No agent uses “\(name)” now.")
        case .noSessionSnapshot:
            return problem(.nothingToUndo, "No agent’s session on “\(name)” can be undone.")
        case .noDisplay: return problem(.noDisplay, "“\(name)” has no display.")
        case .roaming(let place): return problem(.machineInUse, Self.title(place, of: name))
        case .origin(.template): return problem(.isTemplate, "“\(name)” is a template, which never runs or changes.")
        case .notRoaming: return problem(.moveUnavailable, "“\(name)” isn’t set up to move between Macs.")
        case .origin, .notWindowsOnTheEngine, .disc, .noDiscDrive, .noDisc, .notMacOS, .noConsole, .roams,
            .goesWithItsOwner:
            return problem(.callerNotAllowed, "“\(name)” doesn’t do this.")
        }
    }

    private func say(_ phase: MachineCondition.Phase, for kind: ServedAction.Kind) -> ServedProblem {
        func problem(_ code: ServedProblem.Code, _ title: String) -> ServedProblem {
            ServedProblem(code, title, machine: id)
        }
        let starts = kind == .start
        switch phase {
        case .running where kind == .growDisk, .paused where kind == .growDisk:
            return problem(.settingNeedsMachineOff, "Shut down “\(name)” to change this.")
        case .suspended where kind == .growDisk:
            return problem(
                .settingNeedsMachineOff, "“\(name)” is suspended. Start it, then shut it down, to change this.")
        case .paused where Self.needsGuest.contains(kind):
            return problem(.machinePaused, "“\(name)” is paused. Resume it first.")
        case .running, .paused:
            return problem(
                .machineRunning,
                starts ? "“\(name)” is already running." : "“\(name)” is running. Shut it down first.")
        case .suspended:
            let title =
                switch kind {
                case .suspend: "“\(name)” is already suspended."
                case .delete, .move, .changeSettings, .changeNetwork:
                    "“\(name)” is suspended. Start it, then shut it down, to change this."
                default: "“\(name)” is suspended. Start it first."
                }
            return problem(.machineSuspended, title)
        case .stopped where kind == .startFromDisk, .failed where kind == .startFromDisk:
            return problem(.machineNotRunning, "“\(name)” has no saved memory. Start it instead.")
        case .stopped, .failed: return problem(.machineNotRunning, "“\(name)” isn’t running. Start it first.")
        case .offline:
            return problem(
                .machineOffline,
                "“\(name)” is on “\(listed.volume ?? "a volume")”, which isn’t connected to the Mac.")
        case .waitingToStart, .starting: return busy("Starting")
        case .stopping: return busy("Shutting Down")
        case .creating, .creationInterrupted: return busy("Creating")
        }
    }

    // MARK: - What it is

    private static func title(_ place: RoamingPlace, of name: String) -> String {
        switch place {
        case .here, .unknown: "“\(name)” is on this Mac."
        case .parked: "“\(name)” is on no Mac now."
        case .elsewhere(let mac, _), .fork(let mac): "“\(name)” is on \(mac.map { "“\($0)”" } ?? "another Mac") now."
        case .enabling: "“\(name)” is still being set up to move between Macs."
        case .arriving: "“\(name)” is still on its way to this Mac."
        case .missing(let store): "“\(store)” no longer holds “\(name)”."
        }
    }

    private var place: ServedSummary.Place? {
        guard let roaming = condition.roaming else { return nil }
        if running.contains(where: { $0.kind == .move }) { return .init(.leaving, title: "Leaving This Mac") }
        return switch roaming {
        case .here, .unknown: .init(.thisMac, title: "On This Mac")
        case .parked: .init(.parked, title: "On No Mac")
        case .elsewhere(let mac, let since):
            .init(.otherMac, title: mac.map { "On \($0)" } ?? "On Another Mac", macName: mac, since: since)
        case .fork(let mac):
            .init(.moved, title: mac.map { "Moved to \($0)" } ?? "Moved to Another Mac", macName: mac)
        case .enabling: .init(.preparing, title: "Preparing to Move")
        case .arriving: .init(.arriving, title: "Arriving")
        case .missing(let store): .init(.missing, title: "Not in \(store) Any More", storeName: store)
        }
    }

    private var state: ServedSummary.State {
        switch condition.phase {
        case .waitingToStart: .waitingToStart
        case .creating, .creationInterrupted, .starting: .starting
        case .running: .running
        case .paused: .paused
        case .stopping: .stopping
        case .stopped: .off
        case .failed: .failed
        case .suspended: .suspended
        case .offline: .offline
        }
    }

    // Only what says more than the state's own word.
    private var stateDetail: ServedSummary.StateDetail? {
        let status = listed.status
        if let wait = status.startWait {
            return .init(.waitingForMachines, title: wait.description, waitsFor: wait.running)
        }
        if let wait = status.shutdownWait, wait.work == .installingUpdates {
            return .init(
                .installingUpdates, title: wait.percent.map { "Installing Updates, \($0)%" } ?? "Installing Updates",
                percent: wait.percent)
        }
        return nil
    }

    private var stateProblem: ServedProblem? {
        switch condition.phase {
        case .failed: listed.status.failure.map { ServedProblem($0, else: .machineNotAnswering, machine: id) }
        case .offline: say(.offline, for: .start)
        case .paused where condition.pauseReason != .person:
            condition.pauseReason.map { say(.heldByHost($0), for: .open) }
        default: nil
        }
    }

    var summary: ServedSummary {
        let configuration = listed.configuration
        return ServedSummary(
            id: id, name: name, state: state, stateDetail: stateDetail, stateProblem: stateProblem,
            system: configuration.map { ServedSummary.System($0.operatingSystem) },
            systemTitle: configuration?.source.flatMap { MachineTemplate.named($0.image)?.title },
            cpuCount: configuration?.cpuCount, memorySize: configuration?.memorySize,
            diskSize: configuration?.diskSize, isTemplate: configuration?.isTemplate == true,
            isTemporary: configuration?.isEphemeral == true,
            agent: condition.agent.map { agent in
                ServedSummary.Agent(
                    name: agent.name, isPaused: agent.isPaused, sessionID: info?.control?.holder.session.description,
                    since: info?.control?.acquiredAt)
            },
            jobs: running.map(\.id), place: place, actions: actions)
    }

    func served(lastStep: ServedStep? = nil) -> ServedMachine {
        ServedMachine(
            summary: summary, displays: displays, guest: guest, hardware: hardware, snapshotCount: snapshotCount,
            hasEveryKey: hasEveryKey, lastStep: lastStep, forceStopWarning: forceStopWarning)
    }

    private var hasEveryKey: Bool {
        listed.configuration.map {
            SendKeys.Keyboard(engine: $0.engine, acceleratedGraphics: $0.acceleratedGraphics == true) == .everyKey
        } ?? false
    }

    private var displays: [ServedMachine.Display] {
        guard condition.phase == .running || condition.phase == .paused else { return [] }
        if let ports = info?.displays?.displays.filter(\.connected), !ports.isEmpty {
            return ports.compactMap { port in
                guard let width = port.width, let height = port.height else { return nil }
                return .init(
                    number: port.display, width: width, height: height,
                    isPrimary: port.place?.primary ?? (port.display == 0))
            }
        }
        guard let display = listed.status.display ?? listed.configuration?.display else { return [] }
        return [.init(number: 0, width: display.width, height: display.height, isPrimary: true)]
    }

    private var guest: ServedMachine.Guest {
        let agent = info?.agent
        let state: ServedMachine.Guest.AgentState =
            if agent?.identity?.failedUpdate != nil {
                .outdated
            } else if agent?.identity != nil {
                .running
            } else if condition.phase.isUnderway, info?.agentNeverAnswered != true {
                .starting
            } else {
                .missing
            }
        let growth = listed.configuration?.partitionGrowth?.problem
        return .init(
            agent: state, userName: agent?.session?.user, isLocked: agent?.session?.isLocked,
            version: agent?.guest?.operatingSystem,
            growth: growth.map { ServedProblem(.diskNotGrowable, $0.description, machine: id) })
    }

    private var hardware: ServedMachine.Hardware {
        guard let configuration = listed.configuration else { return .init() }
        return .init(
            folders: configuration.shares.map { .init(name: $0.name, isReadOnly: $0.readOnly) },
            usbDevices: (configuration.usbDevices ?? []).map { .init(name: $0.name ?? $0.description) },
            camera: configuration.camera?.on, microphone: configuration.sound?.microphone,
            secureBoot: configuration.secureBoot, tpm: hasTPM, nestedVirtualization: configuration.nestedVirtualization)
    }

    private var forceStopWarning: ServedMachine.StopWarning? {
        guard condition.phase.isUnderway else { return nil }
        if let wait = listed.status.shutdownWait {
            return wait.work == .installingUpdates ? .breaksUpdate : .breaksShutdown
        }
        return .losesUnsavedWork
    }
}
