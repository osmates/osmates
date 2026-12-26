import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The one wording of a machine's status, which the library, the menu bar extra, the update sheet and the machine's
// window share. Symbols tell no state by color alone (ADR-0047 point 2).
extension MachineStatus.Phase {
    // The phase of a machine known only by its state, as a listing's row or an update's row gives it.
    public init(_ phase: MachineCondition.Phase) {
        self = MachineStatus(MachineCondition(phase: phase)).phase
    }

    // A creation's step, with how far it is where it is measured: "Downloading 34%". Windows and macOS install in a
    // step of the same kind, which the system names.
    public func title(system: GuestOperatingSystem? = nil) -> String {
        switch self {
        case .creating(let progress):
            let step = Self.step(progress.phase, system: system)
            guard let fraction = progress.fraction else { return step }
            return String(
                localized: "\(step) \(Formats.percent(fraction))", bundle: .module,
                comment: "A creation's step and how far it is, as Downloading 34%")
        case .creationStopped: return String(localized: "Creation Stopped", bundle: .module)
        case .waitingToStart: return String(localized: "Waiting to Start", bundle: .module)
        case .starting: return String(localized: "Starting", bundle: .module)
        case .running: return String(localized: "Running", bundle: .module)
        case .paused: return String(localized: "Paused", bundle: .module)
        case .stopping: return String(localized: "Shutting Down", bundle: .module)
        case .stopped:
            return String(
                localized: "machine.off", defaultValue: "Off", bundle: .module, comment: "A machine is shut down")
        case .failed: return String(localized: "Failed", bundle: .module)
        case .suspended: return String(localized: "Suspended", bundle: .module)
        case .offline: return String(localized: "Offline", bundle: .module)
        case .away(let place): return Self.title(of: place)
        }
    }

    // "Parked", "On “Studio” since today at 10:41": where a roaming machine is, from what this Mac kept.
    static func title(of place: RoamingPlace) -> String {
        switch place {
        case .here: String(localized: "On This Mac", bundle: .module)
        case .parked: String(localized: "Parked", bundle: .module)
        case .elsewhere(let mac?, let since?):
            String(
                localized: "On “\(mac)” since \(Formats.moment(since, context: .middleOfSentence))", bundle: .module,
                comment: "A roaming machine on another Mac, and the time of its last checkpoint")
        case .elsewhere(nil, let since?):
            String(
                localized: "On another Mac since \(Formats.moment(since, context: .middleOfSentence))",
                bundle: .module, comment: "A roaming machine on a Mac whose name doesn't open here")
        case .elsewhere(let mac?, nil): String(localized: "On “\(mac)”", bundle: .module)
        case .elsewhere(nil, nil): String(localized: "On Another Mac", bundle: .module)
        case .fork(let mac?): String(localized: "Moved to “\(mac)”", bundle: .module)
        case .fork(nil): String(localized: "Moved to Another Mac", bundle: .module)
        case .enabling: String(localized: "First Checkpoint Not Done", bundle: .module)
        case .arriving: String(localized: "Moving Here", bundle: .module)
        case .missing: String(localized: "No Pointer in Its Store", bundle: .module)
        case .unknown:
            String(
                localized: "roaming.place.unknown", defaultValue: "Unknown", bundle: .module,
                comment: "Where a roaming machine is")
        }
    }

    public var symbolName: String {
        switch self {
        case .creating: "arrow.down.circle"
        case .creationStopped: "exclamationmark.circle"
        case .waitingToStart, .starting: "clock"
        case .running: "play.circle"
        case .paused: "pause.circle"
        case .stopping: "power"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.triangle"
        case .suspended: "moon.zzz"
        case .offline: "externaldrive.badge.xmark"
        case .away(.parked): "parkingsign"
        case .away(.fork): "arrow.triangle.branch"
        case .away(.arriving): "arrow.down.circle"
        case .away: "laptopcomputer"
        }
    }

    private static func step(_ phase: CreationProgress.Phase, system: GuestOperatingSystem?) -> String {
        switch phase {
        case .preparing: String(localized: "Preparing", bundle: .module)
        case .downloading: String(localized: "Downloading", bundle: .module)
        case .verifying: String(localized: "Verifying", bundle: .module)
        case .unpacking: String(localized: "Expanding", bundle: .module)
        case .copying: String(localized: "Copying", bundle: .module)
        case .waitingForMacOS: String(localized: "Waiting", bundle: .module)
        case .installing:
            switch system {
            case .windows: String(localized: "Installing Windows", bundle: .module)
            case .macOS: String(localized: "Installing macOS", bundle: .module)
            case .linux, .freeBSD, nil: String(localized: "Installing", bundle: .module)
            }
        case .installingDesktop: String(localized: "Installing the Desktop", bundle: .module)
        case .installingLinux(let installer): String(localized: "Installing \(installer.title)", bundle: .module)
        case .settingUpTemplate: String(localized: "Setting Up the Template", bundle: .module)
        case .startingMacOS: String(localized: "Starting macOS", bundle: .module)
        case .installingGuestAgent: String(localized: "Installing OSMates Agent", bundle: .module)
        case .copyingXcode: String(localized: "Copying Xcode", bundle: .module)
        case .settingUpXcode: String(localized: "Setting Up Xcode", bundle: .module)
        case .downloadingSimulator: String(localized: "Downloading the iOS Simulator", bundle: .module)
        case .readingMachine: String(localized: "Reading the Machine", bundle: .module)
        case .converting: String(localized: "Converting the Disk", bundle: .module)
        case .finishing: String(localized: "Finishing", bundle: .module)
        case .stopping: String(localized: "Stopping", bundle: .module)
        }
    }
}

extension MachineStatus.Overlay {
    public var title: String {
        switch self {
        case .otherBuild(let version):
            String(localized: "Runs OSMates \(version); suspend or quit it to finish the update", bundle: .module)
        case .installationPaused: String(localized: "Paused", bundle: .module)
        case .savingMemory: String(localized: "Saving Memory", bundle: .module)
        case .installingUpdates(let percent?):
            String(
                localized: "Installing Updates \(Formats.percent(Double(percent) / 100))", bundle: .module,
                comment: "Windows' update screen during a shutdown, with its own percentage")
        case .installingUpdates(nil): String(localized: "Installing Updates", bundle: .module)
        case .shuttingDown: String(localized: "Shutting Down", bundle: .module)
        case .didNotShutDown: String(localized: "Did Not Shut Down", bundle: .module)
        case .takingSnapshot: String(localized: "Taking Snapshot", bundle: .module)
        case .installingDrivers: String(localized: "Installing Windows Drivers", bundle: .module)
        case .basicDisplay: String(localized: "Basic Display", bundle: .module)
        case .recovery: String(localized: "macOS Recovery", bundle: .module)
        case .vulkanOffUntilRestart: String(localized: "Vulkan Off Until Restart", bundle: .module)
        case .network(let network): Self.title(of: network)
        case .temporary: String(localized: "Deleted When It Stops", bundle: .module)
        case .agent(let name, isPaused: false): String(localized: "\(name) is using it", bundle: .module)
        case .agent(let name, isPaused: true): String(localized: "\(name) is paused", bundle: .module)
        case .recorded: String(localized: "Recorded", bundle: .module)
        case .microphone: String(localized: "Using the microphone", bundle: .module)
        case .roamsHere: String(localized: "On this Mac", bundle: .module)
        }
    }

    public var symbolName: String {
        switch self {
        case .otherBuild: "arrow.triangle.2.circlepath"
        case .installationPaused: "pause.circle"
        case .savingMemory: "memorychip"
        case .installingUpdates: "arrow.down.circle"
        case .shuttingDown: "power"
        case .didNotShutDown: "exclamationmark.triangle"
        case .takingSnapshot: "camera"
        case .installingDrivers: "gearshape.2"
        case .basicDisplay: "display"
        case .recovery: "lifepreserver"
        case .vulkanOffUntilRestart: "cube.transparent"
        case .network: "network.slash"
        case .temporary: "hourglass"
        case .agent: "cursorarrow.rays"
        case .recorded: "record.circle"
        case .microphone: "mic"
        case .roamsHere: "arrow.left.arrow.right"
        }
    }

    // What the machine's window names in its subtitle in place of the phase: what the machine is busy with, and a
    // network it lacks. The agent, the recording, the microphone and a temporary machine's end have places of their own
    // there.
    var qualifiesThePhase: Bool {
        switch self {
        case .agent, .recorded, .microphone, .installationPaused, .roamsHere, .temporary: false
        default: true
        }
    }

    // A machine is told apart by what it lacks: no network, a filter that blocks all, a network off until a restart
    // by OSMates (ADR-0086), or no way out.
    private static func title(of network: GuestNetwork) -> String {
        switch network {
        case .off: String(localized: "No Network", bundle: .module)
        case .detached: String(localized: "Network Off Until Restart", bundle: .module)
        case .restricted(.blocked): String(localized: "Network Blocked", bundle: .module)
        default: String(localized: "No Internet Connection", bundle: .module)
        }
    }
}

extension MachineStatus {
    // A status line's word and symbol: the phase, or a person's Shut Down that is open.
    public func title(system: GuestOperatingSystem? = nil) -> String {
        openShutDown?.title ?? phase.title(system: system)
    }

    public var symbolName: String { openShutDown?.symbolName ?? phase.symbolName }

    // The machine window's subtitle: what qualifies the phase, the hold of a paused machine, or the phase while the
    // machine does not simply run.
    public var windowSubtitle: String? {
        let runsOtherBuild = overlays.contains { if case .otherBuild = $0 { true } else { false } }
        if case .paused(let reason) = phase, !runsOtherBuild {
            return Self.pausedTitle(reason)
        }
        if let overlay = overlays.first(where: \.qualifiesThePhase) {
            return overlay.title
        }
        return phase == .running ? nil : phase.title()
    }

    // The overlays a status line does not show beside the phase, as VoiceOver reads them after it.
    public var details: String {
        overlays.map(\.title).formatted(.list(type: .and, width: .narrow))
    }

    // "Paused" with what holds the machine, on one line.
    public static func pausedTitle(_ reason: PauseReason?) -> String {
        switch reason {
        case .volumeFull: String(localized: "Paused: the Mac’s disk is full", bundle: .module)
        case .volumeLow: String(localized: "Paused: the Mac’s disk is nearly full", bundle: .module)
        case .tpmStateUnsaved: String(localized: "Paused: the TPM cannot save its state", bundle: .module)
        case .hostAsleep: String(localized: "Paused: the Mac is asleep", bundle: .module)
        case .person, nil: String(localized: "Paused", bundle: .module)
        }
    }

    // What a paused machine waits for, under its title.
    public static func pausedDetail(_ reason: PauseReason?) -> String? {
        switch reason {
        case .volumeFull:
            String(localized: "It continues by itself once the Mac’s disk has room.", bundle: .module)
        // Shut Down works: the guest shuts down on the room the machine kept (ADR-0073).
        case .volumeLow(_, let resumesAt):
            String(
                localized:
                    "It continues by itself once the Mac’s disk has \(Formats.fileSize(resumesAt)) free. Finder’s figure also counts purgeable space.",
                bundle: .module)
        case .tpmStateUnsaved(let path, let reason):
            String(
                localized:
                    "\(path) cannot be written: \(reason.clause). It continues by itself once it can.",
                bundle: .module)
        case .hostAsleep: String(localized: "It continues by itself once the Mac is awake.", bundle: .module)
        case .person, nil: nil
        }
    }
}

extension LibraryEntry.RoamJob {
    // What a roaming machine's row says while its job runs; a job started elsewhere has no kind until it is read.
    public var title: String {
        switch kind {
        case .enable: String(localized: "Starting to Roam", bundle: .module)
        case .checkpoint: String(localized: "Taking a Checkpoint", bundle: .module)
        case .park: String(localized: "Parking", bundle: .module)
        case .moveHere: String(localized: "Moving Here", bundle: .module)
        case .prefetch: String(localized: "Downloading Ahead", bundle: .module)
        case .disable: String(localized: "Stopping Roaming", bundle: .module)
        case nil: String(localized: "Working with Its Store", bundle: .module)
        }
    }
}
