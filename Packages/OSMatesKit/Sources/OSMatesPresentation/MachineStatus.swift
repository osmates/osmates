import Foundation
import OSMatesApplication
import OSMatesDomain

// What a machine does now: one phase and what qualifies it, the overlays in the order a status line names them. Every
// surface words them alike; failed is Failed in each (ADR-0047).
public struct MachineStatus: Hashable, Sendable {
    public enum Phase: Hashable, Sendable {
        case creating(CreationProgress)
        case creationStopped
        case waitingToStart
        case starting, running
        // With why: the person's pause, the Mac's sleep, or a hold of the host (ADR-0046, ADR-0109).
        case paused(PauseReason?)
        case stopping, stopped, failed, suspended
        // Its volume, which is not attached (ADR-0159).
        case offline(volume: String?)
        // A roaming machine whose disks are here while the machine isn't (ADR-0260 point 23).
        case away(RoamingPlace)
    }

    public enum Overlay: Hashable, Sendable {
        // A worker of another build, until it is suspended or quit (ADR-0093 point 14).
        case otherBuild(String)
        case installationPaused
        case savingMemory
        // Windows' update screen during a shutdown, which a forced stop can break (ADR-0060).
        case installingUpdates(percent: Int?)
        // A person asked the guest to shut down, and it runs on.
        case shuttingDown
        case didNotShutDown
        case takingSnapshot
        case installingDrivers
        case basicDisplay
        // A run started in macOS Recovery (ADR-0237).
        case recovery
        // A run without the 4 KiB pages its Linux guest's 3D driver needs for Vulkan on the Mac's GPU (ADR-0193).
        case vulkanOffUntilRestart
        case network(GuestNetwork)
        // osmatesd deletes it once it stops (ADR-0286).
        case temporary
        case agent(name: String, isPaused: Bool)
        case recorded
        case microphone
        // A roaming machine on this Mac.
        case roamsHere
    }

    public var phase: Phase
    public var overlays: [Overlay]

    public init(_ condition: MachineCondition) {
        phase =
            switch condition.phase {
            case .creating(let step): .creating(CreationProgress(step))
            case .creationInterrupted: .creationStopped
            case .waitingToStart: .waitingToStart
            case .starting: .starting
            case .running: .running
            case .paused: .paused(condition.pauseReason)
            case .stopping: .stopping
            case .stopped: .stopped
            case .failed: .failed
            case .suspended: .suspended
            case .offline: .offline(volume: condition.volume)
            }
        if let place = condition.roaming, place.isAway, condition.phase == .stopped {
            phase = .away(place)
        }
        overlays = Self.overlays(of: condition)
    }

    // What a status line of a running machine shows in place of Running while a person's Shut Down is open.
    public var openShutDown: Overlay? {
        guard phase == .running else { return nil }
        return overlays.first { overlay in
            switch overlay {
            case .installingUpdates, .shuttingDown, .didNotShutDown: true
            default: false
            }
        }
    }

    private static func overlays(of condition: MachineCondition) -> [Overlay] {
        let phase = condition.phase
        let runs = phase == .running || phase == .paused
        var overlays: [Overlay] = []
        if let version = condition.otherBuild, runs {
            overlays.append(.otherBuild(version))
        }
        if phase.isCreation, condition.isInstallationPaused {
            overlays.append(.installationPaused)
        }
        let shutsDown = phase == .stopping || (phase == .running && condition.isShutDownRequested)
        if shutsDown, condition.isSuspending {
            overlays.append(.savingMemory)
        }
        if shutsDown, let wait = condition.shutdownWait, wait.work == .installingUpdates {
            overlays.append(.installingUpdates(percent: wait.percent))
        }
        if phase == .running {
            let activity: [(Bool, Overlay)] = [
                (condition.isShutDownRequested, .shuttingDown), (condition.isShutDownUnanswered, .didNotShutDown),
                (condition.isSnapshotPending, .takingSnapshot), (condition.isInstallingDrivers, .installingDrivers),
                (condition.showsBasicDisplay, .basicDisplay), (condition.isInRecovery, .recovery),
                (condition.isVulkanOffUntilRestart, .vulkanOffUntilRestart),
            ]
            overlays += activity.filter(\.0).map(\.1)
        }
        if runs, let network = condition.network, network.warns || network == .off {
            overlays.append(.network(network))
        }
        if runs, condition.origin == .temporary {
            overlays.append(.temporary)
        }
        if let agent = condition.agent {
            overlays.append(.agent(name: agent.name, isPaused: agent.isPaused))
            if condition.isRecorded {
                overlays.append(.recorded)
            }
        }
        if condition.usesMicrophone {
            overlays.append(.microphone)
        }
        if condition.roaming == .here {
            overlays.append(.roamsHere)
        }
        return overlays
    }
}
