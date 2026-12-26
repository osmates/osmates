import OSMatesApplication
import OSMatesDomain

extension MachineCondition {
    // The library's entry; `info`, the selected machine's, adds the session Undo Agent Session returns to.
    public init(_ entry: LibraryEntry, info: MachineInfo? = nil) {
        let phase = Phase(entry.state)
        let origin: Origin =
            if entry.isCreation {
                .installation
            } else if !entry.isInLibrary {
                .specFile
            } else if entry.isTemporary {
                .temporary
            } else if entry.isTemplate {
                .template
            } else {
                .library
            }
        self.init(
            phase: phase, pauseReason: entry.pauseReason, origin: origin, isListed: true,
            goesWithItsOwner: entry.configuration?.goesWithItsOwner == true, engine: entry.configuration?.engine,
            system: entry.system, hasDisplay: entry.hasDisplay,
            hasWorker: entry.worker != nil,
            agent: entry.control.map { Agent(name: $0.name, isPaused: $0.isPaused) },
            canUndoAgentSession: info?.sessionSnapshot != nil, canSuspendNow: entry.workerCanSuspend,
            hasDiscDrive: entry.configuration != nil, hasDisc: entry.disc != nil,
            isCompacting: entry.compaction != nil, isExporting: entry.export != nil, isMoving: entry.move != nil,
            isDuplicating: entry.isDuplicating,
            isInstallationPaused: entry.installationPause != nil, shutdownWait: entry.shutdownWait,
            isShutDownRequested: entry.shutDownRequest == .asked,
            isShutDownUnanswered: entry.shutDownRequest == .unanswered,
            network: entry.network, usesMicrophone: entry.microphone?.reachesGuest == true, volume: entry.volume,
            roaming: RoamingPlace(entry.configuration?.roaming, status: entry.configuration?.roamingStatus),
            isRoamJobRunning: entry.roam != nil)
    }

    // The machine's window: its worker's report, with what the window knows of it and a start it waits for. Without
    // traits, as for its status line, origin, engine and system stay unknown.
    public init(_ report: MachineReport, traits: MachineTraits? = nil, isStarting: Bool = false) {
        let origin: Origin? =
            switch traits?.origin {
            case .library(isEphemeral: false)?: .library
            case .library(isEphemeral: true)?: .temporary
            case .specFile?: .specFile
            case .installation?: .installation
            case nil: report.isTemporary ? .temporary : nil
            }
        self.init(
            phase: Phase(report.state), pauseReason: report.pauseReason, origin: origin,
            goesWithItsOwner: traits?.goesWithItsOwner == true, engine: traits?.engine, system: traits?.system,
            hasDisplay: report.display != nil, hasWorker: true,
            agent: report.control.map { Agent(name: $0.lease.holder.name, isPaused: $0.isPaused) },
            canUndoAgentSession: report.control?.canUndo ?? false, isRecorded: report.control?.recorded ?? false,
            canSuspendNow: report.canSuspend, suspendKeepsWindow: true, isSnapshotPending: report.isTakingSnapshot,
            hasDiscDrive: !(report.discDrives ?? []).isEmpty, hasDisc: report.discDrives?.first?.disc != nil,
            takesDiscsWhileRunning: report.takesDiscs, isChangingDisc: report.isChangingDisc,
            isStartInFlight: isStarting, shutdownWait: report.shutdownWait,
            isShutDownRequested: report.isShutDownRequested, isShutDownUnanswered: report.isShutDownUnanswered,
            isSuspending: report.isSuspending, isInstallingDrivers: report.isInstallingDrivers,
            showsBasicDisplay: report.showsBasicDisplay, isInRecovery: report.isInRecovery,
            isVulkanOffUntilRestart: report.vulkanOffUntilRestart, otherBuild: report.otherBuild,
            network: report.network, usesMicrophone: report.sound?.microphone.reachesGuest == true)
    }
}

extension MachineCondition.Phase {
    public init(_ state: LibraryEntry.State) {
        self =
            switch state {
            case .creating(let step, _): .creating(step)
            case .interrupted: .creationInterrupted
            case .waitingToStart: .waitingToStart
            case .starting: .starting
            case .running: .running
            case .paused: .paused
            case .stopping: .stopping
            case .stopped: .stopped
            case .failed: .failed
            case .suspended: .suspended
            case .offline: .offline
            }
    }
}
