import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The words of a machine's Overview, its Info inspector and a creation's detail that depend on the machine.
public enum OverviewWords {
    static func didNotShutDown(_ name: String) -> String {
        String(localized: "“\(name)” did not shut down", bundle: .module)
    }

    static func didNotShutDownDetail(_ obstacle: ShutDownObstacle?) -> String {
        switch obstacle {
        case .screenLocked: screenWasLocked
        case nil:
            String(
                localized: "It is still on. It may be asking about unsaved work in its window.", bundle: .module,
                comment: "A machine whose system was asked to shut down and runs on")
        }
    }

    static var screenWasLocked: String {
        String(
            localized: "Windows was locked. Unlock it, then choose Shut Down again.", bundle: .module,
            comment: "A machine whose system was asked to shut down and runs on")
    }

    // Why one of the Overview's actions is off, in its help tag; nil leaves the action's own help.
    public static func reason(_ refusal: MachineActionRefusal, of entry: LibraryEntry) -> String? {
        switch refusal {
        case .phase(.paused), .phase(.suspended): String(localized: "Resume it first.", bundle: .module)
        case .phase(.stopped), .phase(.failed): String(localized: "Start it first.", bundle: .module)
        case .phase(.starting), .phase(.waitingToStart): String(localized: "It is starting.", bundle: .module)
        case .phase(.stopping): String(localized: "It is shutting down.", bundle: .module)
        case .phase(.creating), .phase(.creationInterrupted):
            String(localized: "It is being created.", bundle: .module)
        case .compacting: String(localized: "Its disk is being compacted.", bundle: .module)
        case .moving: String(localized: "It is moving to another volume.", bundle: .module)
        case .duplicating: String(localized: "A copy of it is being made.", bundle: .module)
        case .phase(.offline): offline(entry.volume)
        case .disc(let reason): disc(reason)
        case .noDisc: String(localized: "Its drive is empty.", bundle: .module)
        case .origin(.template):
            String(localized: "A template never changes. Turn it back into a machine first.", bundle: .module)
        case .roaming(let place): away(place)
        case .roams: String(localized: "A machine that roams can’t be a template.", bundle: .module)
        case .goesWithItsOwner:
            String(localized: "It goes with the agent or program that started it.", bundle: .module)
        case .roamJob: String(localized: "Its checkpoint or move isn’t done yet.", bundle: .module)
        default: nil
        }
    }

    // A roaming machine's notice: where it is and what that means for this copy; none for one here (ADR-0260 point 23).
    public static func roaming(_ status: RoamingMachineStatus, isRunning: Bool) -> (title: String, text: String)? {
        let mac = status.macName.map { "“\($0)”" }
        switch status.place {
        case .parked:
            return (
                String(localized: "Parked in “\(status.store)”", bundle: .module),
                String(
                    localized: "Its disks wait here. Any Mac of the store can move it, and this one can move it back.",
                    bundle: .module)
            )
        case .anotherMac:
            let title =
                mac.map { String(localized: "On \($0)", bundle: .module) }
                ?? String(localized: "On another Mac", bundle: .module)
            guard let sequence = status.sequence, let at = status.checkpointAt else {
                return (title, String(localized: "Move it here to start it on this Mac.", bundle: .module))
            }
            let when = Formats.moment(at, context: .middleOfSentence)
            return (
                title,
                String(
                    localized:
                        "Its last checkpoint is \(sequence), from \(when). Move it here to start it on this Mac.",
                    bundle: .module)
            )
        case .fork:
            let runner = mac ?? String(localized: "Another Mac", bundle: .module)
            let title = String(localized: "A forced move took this machine", bundle: .module)
            let text =
                isRunning
                ? String(
                    localized: """
                        \(runner) runs it now. This copy stops sending checkpoints. Shut it down, then delete it or \
                        move the machine back.
                        """, bundle: .module)
                : String(
                    localized:
                        "\(runner) runs it now. This copy keeps what it had, but it no longer starts as the machine.",
                    bundle: .module)
            return (title, text)
        case .missing:
            return (
                String(localized: "No pointer in “\(status.store)”", bundle: .module),
                String(
                    localized:
                        "This copy doesn’t start. Roam Again on the Mac that has the machine makes its pointer again.",
                    bundle: .module)
            )
        case .thisMac, .enabling, .moving:
            return nil
        }
    }

    public static func cancelHelp(_ roam: LibraryEntry.RoamJob) -> String {
        switch roam.kind {
        case .checkpoint, .park:
            String(localized: "Stop sending; the next checkpoint sends what this one didn’t", bundle: .module)
        case .enable:
            String(
                localized: "Stop sending; the machine doesn’t start until you roam it again or stop roaming",
                bundle: .module)
        default: String(localized: "Stop; the machine stays where it is", bundle: .module)
        }
    }

    // Why a roaming machine that isn't here neither starts nor changes, naming the Mac that has it (ADR-0260 point 23).
    public static func away(_ place: RoamingPlace) -> String? {
        switch place {
        case .parked: String(localized: "It’s parked. Move it here first.", bundle: .module)
        case .elsewhere(let mac?, _): String(localized: "It’s on “\(mac)”. Move it here first.", bundle: .module)
        case .elsewhere(nil, _): String(localized: "It’s on another Mac. Move it here first.", bundle: .module)
        case .fork(let mac?):
            String(localized: "A forced move took it to “\(mac)”. This copy no longer starts.", bundle: .module)
        case .fork(nil):
            String(localized: "A forced move took it to another Mac. This copy no longer starts.", bundle: .module)
        case .enabling: String(localized: "Its first checkpoint isn’t done.", bundle: .module)
        case .arriving: String(localized: "It’s moving here.", bundle: .module)
        case .missing: String(localized: "Its store holds no pointer for it.", bundle: .module)
        case .unknown: String(localized: "This Mac can’t read where it is.", bundle: .module)
        case .here: nil
        }
    }

    // A machine whose volume is not attached (ADR-0159).
    public static func offline(_ volume: String?) -> String {
        guard let volume else { return String(localized: "Its volume isn’t attached.", bundle: .module) }
        return String(localized: "“\(volume)” isn’t attached. Attach it to use the machine.", bundle: .module)
    }

    // Why drive 1's disc cannot change now (ADR-0152).
    public static func disc(_ reason: DiscNotNow) -> String {
        switch reason {
        case .suspended:
            String(localized: "Its saved memory holds the drive: start it, or start it from its disk.", bundle: .module)
        case .paused: String(localized: "Resume it to change its disc.", bundle: .module)
        case .starting: String(localized: "It is starting.", bundle: .module)
        case .stopping: String(localized: "It is shutting down.", bundle: .module)
        case .creating: String(localized: "It is being created.", bundle: .module)
        case .changing: String(localized: "Its disc is changing.", bundle: .module)
        case .fromSpecFile:
            String(localized: "Its spec file keeps no disc: change it while the machine runs.", bundle: .module)
        case .atStart: String(localized: "It takes a disc at its start: shut it down first.", bundle: .module)
        }
    }

    public static func disc(_ block: LibraryEntry.DiscBlock) -> String {
        switch block {
        case .suspended: disc(DiscNotNow.suspended)
        case .paused: disc(DiscNotNow.paused)
        case .starting: disc(DiscNotNow.starting)
        case .stopping: disc(DiscNotNow.stopping)
        case .creating: disc(DiscNotNow.creating)
        case .changing: disc(DiscNotNow.changing)
        }
    }

    // A throwaway clone osmatesd kept when it stopped (ADR-0082 point 11).
    public static func kept(because reason: FailureReason, in words: Wording = .app) -> String {
        String(localized: "Kept because \(reason.text(in: words).clause.description).", bundle: .module)
    }

    public static var keptDetail: String {
        String(
            localized:
                "Its workspace’s changes come out when it shuts down after a start, which then deletes it. Delete Machine… deletes them with it.",
            bundle: .module)
    }

    // When a suspended machine's memory was saved, and what it takes.
    public static func saved(_ suspension: Suspension) -> String {
        String(
            localized:
                "Saved \(Formats.precise(suspension.savedAt)), with \(Formats.size(suspension.bytes)) of memory.",
            bundle: .module)
    }

    // Who uses the machine, and since when they or the person again (ADR-0085).
    public static func agent(_ control: ControlSummary) -> String {
        control.isPaused
            ? String(localized: "\(control.holder) is paused", bundle: .module)
            : String(localized: "\(control.holder) is using it", bundle: .module)
    }

    public static func agentSince(_ lease: MachineLease) -> String {
        lease.pausedSince.map { String(localized: "You took control at \(Formats.time($0)).", bundle: .module) }
            ?? String(localized: "Since \(Formats.time(lease.acquiredAt))", bundle: .module)
    }

    // An agent's session the person can undo, after its lease ended.
    public static func session(of snapshot: SnapshotRecord) -> String {
        let agent = snapshot.session?.clientName ?? String(localized: "An agent", bundle: .module)
        return String(localized: "\(agent)’s session began at \(Formats.time(snapshot.createdAt)).", bundle: .module)
    }

    // What ssh needs before it reaches the machine; nil when nothing.
    public static func sshNote(_ entry: LibraryEntry) -> String? {
        guard entry.canOpenSSH else {
            return entry.isPaused || entry.isSuspended
                ? String(localized: "Resume it to reach it with ssh.", bundle: .module)
                : String(localized: "Start it to reach it with ssh.", bundle: .module)
        }
        return switch entry.system {
        case .macOS:
            String(
                localized:
                    "macOS needs Remote Login, in System Settings > General > Sharing in the machine, and, where its IPSW or this Mac was older than macOS 27, the guest agent from My Shared Files.",
                bundle: .module)
        case .windows:
            String(localized: "Windows needs OpenSSH Server, which OSMates does not install.", bundle: .module)
        case .freeBSD:
            String(
                localized: "FreeBSD has no OSMates guest agent: use ssh with the address in the machine’s console log.",
                bundle: .module)
        case .linux, nil: nil
        }
    }

    // What installs a guest agent that never answered: Windows from its OSMATES disc (ADR-0117), macOS from My Shared
    // Files, an imported Linux machine or one installed by hand from its OSMATES disc (ADR-0147 point 3, ADR-0204),
    // another Linux machine from its seed (ADR-0090). The command, where there is one, is for root in the guest.
    public static func agentInstall(_ system: GuestOperatingSystem, imported: Bool) -> (
        explanation: String, command: String?
    ) {
        switch (system, imported) {
        case (.windows, _):
            (
                String(
                    localized: "Sign in to Windows, open the OSMATES drive and run Install OSMates.", bundle: .module),
                nil
            )
        case (.macOS, _):
            (
                String(
                    localized: "Sign in to macOS, open My Shared Files and run OSMates Agent.pkg.", bundle: .module),
                nil
            )
        case (.linux, true):
            (
                String(localized: "It is not installed. Run this as root in the machine:", bundle: .module),
                AgentDisc.linuxInstallCommand
            )
        case (.linux, false):
            (
                String(
                    localized:
                        "It has never answered: the image may lack cloud-init, or systemd and OpenRC. Run this as root in the machine:",
                    bundle: .module),
                CloudInitSeed.manualInstallCommand
            )
        case (.freeBSD, _):
            (
                String(
                    localized:
                        "FreeBSD machines run without OSMates’ guest agent: reach them with ssh, their screen and their keyboard.",
                    bundle: .module),
                nil
            )
        }
    }

    // A guest agent that answered says which it is; one that is updating, has a problem or never connected says so.
    public static func agent(_ agent: GuestAgentStatus, in words: Wording = .app) -> String {
        if agent.guest != nil, let identity = agent.identity {
            return identity.description
        }
        if case .updating(let version) = agent.update {
            return String(localized: "Updating to \(version)", bundle: .module)
        }
        if agent.identity != nil, let problem = agent.problem {
            return problem.description(in: words)
        }
        return String(localized: "Not Connected", bundle: .module)
    }

    // Where the machine came from, for the Info inspector.
    public static func origin(_ entry: LibraryEntry) -> String? {
        if !entry.isInLibrary {
            return String(
                localized: "Runs from a spec file. Start it again from its file or its window.", bundle: .module)
        }
        if entry.isAgentSandbox {
            return String(
                localized:
                    "Deleted when it stops. It shares no folders, clipboard or dragged files with this Mac, and its network access is never open.",
                bundle: .module)
        }
        if entry.isTemporary {
            return String(localized: "Deleted when it stops.", bundle: .module)
        }
        if entry.isTemplate {
            return String(
                localized:
                    "Never starts or changes. A machine made from it shares its disk until either writes, and keeps its own when the template goes.",
                bundle: .module)
        }
        return nil
    }

    // The lifetime row's title: a sandbox's preset, a temporary machine, a template, or one from a spec file.
    public static func lifetime(_ entry: LibraryEntry) -> String {
        guard entry.isInLibrary else { return LibraryWords.notInLibrary }
        if entry.isTemplate { return String(localized: "Template", bundle: .module) }
        return entry.isAgentSandbox ? LibraryWords.agentSandbox : LibraryWords.temporary
    }

    public static func clonedFrom(_ origin: MachineOrigin) -> String {
        guard let snapshot = origin.snapshot else { return "“\(origin.name)”" }
        return String(localized: "“\(origin.name)”, snapshot “\(snapshot)”", bundle: .module)
    }

    // The snapshots' count in words for a row's second line.
    public static func snapshots(_ count: Int) -> String {
        String(localized: "\(count) snapshots", bundle: .module)
    }

    // A disk's size beside what it takes on this Mac, as Finder's Get Info says both.
    public static func disk(size: UInt64, allocated: UInt64?) -> String {
        guard let allocated else { return Formats.size(size) }
        return String(
            localized: "\(Formats.size(size)), \(Formats.fileSize(allocated)) on this Mac", bundle: .module)
    }

    // What a macOS guest lacked, which its set-up left as provisioning set it (ADR-0125).
    public static func notSet(_ notSet: MacOSLocale.NotSet, names: [String: String]) -> String {
        var parts: [String] = []
        if let zone = notSet.timeZone {
            parts.append(String(localized: "time zone \(zone)", bundle: .module))
        }
        if let code = notSet.systemLanguage {
            parts.append(String(localized: "login window language \(CreatorWords.language(code))", bundle: .module))
        }
        parts += notSet.keyboardLayouts.map { String(localized: "keyboard \(names[$0] ?? $0)", bundle: .module) }
        return String(
            localized: "The machine lacked \(parts.formatted(.list(type: .and))), so its set-up left them.",
            bundle: .module)
    }

    public static func interruption(_ interruption: CreationInterruption) -> String {
        switch interruption {
        case .installationFileNeeded(let name):
            String(
                localized: "OSMates stopped while it read “\(name)”. Resume, and choose the file again.",
                bundle: .module)
        case .installerStopped:
            String(
                localized: "The installation stopped, as when the Mac restarts. Resume starts it over.",
                bundle: .module)
        case .setUpStopped:
            String(
                localized: "The set-up stopped, as when the Mac restarts. Resume starts it again.", bundle: .module)
        case .failed(let explanation):
            explanation.shown.description
        }
    }
}
