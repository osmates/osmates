import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct MachineStatusWordsTests {
    static let phases: [MachineStatus.Phase] = [
        .creating(CreationProgress(.downloading(received: 1, total: 2))), .creationStopped, .waitingToStart, .starting,
        .running, .paused(nil), .paused(.hostAsleep), .stopping, .stopped, .failed, .suspended,
    ]

    static let overlays: [MachineStatus.Overlay] = [
        .otherBuild("0.4.0"), .installationPaused, .savingMemory, .installingUpdates(percent: 40),
        .installingUpdates(percent: nil), .shuttingDown, .didNotShutDown, .takingSnapshot, .installingDrivers,
        .basicDisplay, .recovery, .vulkanOffUntilRestart, .network(.off), .network(.detached),
        .network(.restricted(mode: .blocked)),
        .network(.noAddress), .agent(name: "Claude Code", isPaused: false), .agent(name: "Claude Code", isPaused: true),
        .recorded, .microphone, .roamsHere, .temporary,
    ]

    @Test(arguments: phases)
    func everyPhaseHasAWordAndASymbolSFSymbolsHas(_ phase: MachineStatus.Phase) {
        #expect(!phase.title().isEmpty)
        #expect(
            NSImage(systemSymbolName: phase.symbolName, accessibilityDescription: nil) != nil, "\(phase.symbolName)")
    }

    @Test(arguments: overlays)
    func everyOverlayHasAWordAndASymbolSFSymbolsHas(_ overlay: MachineStatus.Overlay) {
        #expect(!overlay.title.isEmpty)
        #expect(NSImage(systemSymbolName: overlay.symbolName, accessibilityDescription: nil) != nil)
    }

    @Test func phasesUseOneWordEach() {
        let words = [
            MachineStatus.Phase.creationStopped, .waitingToStart, .starting, .running, .paused(nil), .stopping,
            .stopped, .failed, .suspended,
        ]
        .map { $0.title() }
        #expect(Set(words).count == words.count)
    }

    @Test func aCreationShowsItsStepAndHowFarItIs() {
        let download = MachineStatus.Phase.creating(CreationProgress(.downloading(received: 34, total: 100)))
        #expect(download.title().hasSuffix(" \(Formats.percent(0.34))"))
        let macOS = MachineStatus.Phase.creating(CreationProgress(.installingMacOS(fraction: 0.5)))
        #expect(macOS.title(system: .macOS).hasSuffix(" \(Formats.percent(0.5))"))
        let omarchy = MachineStatus.Phase.creating(CreationProgress(.installingLinux(installer: .omarchy)))
        #expect(omarchy.title(system: .linux).contains("Omarchy"))
    }

    @Test func aListedStateReadsTheEngine() {
        #expect(
            MachineStatus.Phase(MachineCondition.Phase(LibraryEntry.State.interrupted(.installerStopped)))
                == .creationStopped)
        #expect(MachineStatus.Phase(MachineCondition.Phase(VirtualMachineState.failed)) == .failed)
        #expect(MachineStatus.Phase(MachineCondition.Phase(VirtualMachineState.stopping)) == .stopping)
    }

    // The window said Shut Down for a machine that is off and Stopped for a failed one.
    @Test func theWindowSaysOffAndFailedAsTheLibraryDoes() {
        #expect(status(.stopped).windowSubtitle == MachineStatus.Phase.stopped.title())
        #expect(status(.failed).windowSubtitle == MachineStatus.Phase.failed.title())
        #expect(status(.running).windowSubtitle == nil)
    }

    // ADR-0193 point 7: a run whose Linux guest's 3D driver needs 4 KiB pages it does not have.
    @Test func theWindowSaysVulkanWaitsForARestart() {
        let report = MachineReport(state: .running, vulkanOffUntilRestart: true)
        #expect(
            MachineStatus(MachineCondition(report)).windowSubtitle == MachineStatus.Overlay.vulkanOffUntilRestart.title)
    }

    @Test func whatTheMachineIsBusyWithComesBeforeItsPhase() {
        typealias Overlay = MachineStatus.Overlay
        var condition = MachineCondition(phase: .running, isShutDownRequested: true, isSuspending: true)
        #expect(MachineStatus(condition).windowSubtitle == Overlay.savingMemory.title)
        condition.isSuspending = false
        condition.shutdownWait = ShutdownWait(work: .installingUpdates, percent: 40, since: .now)
        #expect(MachineStatus(condition).windowSubtitle == Overlay.installingUpdates(percent: 40).title)
        condition.shutdownWait = nil
        #expect(MachineStatus(condition).windowSubtitle == Overlay.shuttingDown.title)
        let snapshot = MachineCondition(phase: .running, isSnapshotPending: true, network: .off)
        #expect(MachineStatus(snapshot).windowSubtitle == Overlay.takingSnapshot.title)
        let offline = MachineStatus(MachineCondition(phase: .running, network: .off))
        #expect(offline.windowSubtitle == Overlay.network(.off).title)
        let agent = MachineCondition(
            phase: .running, agent: .init(name: "Codex", isPaused: false), usesMicrophone: true)
        #expect(MachineStatus(agent).windowSubtitle == nil)
    }

    @Test func aPausedMachineSaysWhatHoldsIt() {
        #expect(status(.paused, reason: .hostAsleep).windowSubtitle != status(.paused, reason: .person).windowSubtitle)
        #expect(status(.paused, reason: .person).windowSubtitle == MachineStatus.Phase.paused(nil).title())
        let other = MachineCondition(phase: .paused, pauseReason: .hostAsleep, otherBuild: "0.4.0")
        #expect(MachineStatus(other).windowSubtitle?.contains("0.4.0") == true)
        #expect(MachineStatus.pausedDetail(.person) == nil && MachineStatus.pausedDetail(.hostAsleep) != nil)
    }

    @Test func voiceOverReadsTheOverlaysAfterThePhase() {
        let condition = MachineCondition(
            phase: .running, agent: .init(name: "Claude Code", isPaused: false), isRecorded: true)
        let details = MachineStatus(condition).details
        #expect(details.contains("Claude Code"))
        #expect(details.contains(MachineStatus.Overlay.recorded.title))
        #expect(MachineStatus(MachineCondition(phase: .stopped)).details.isEmpty)
    }

    private func status(_ phase: MachineCondition.Phase, reason: PauseReason? = nil) -> MachineStatus {
        MachineStatus(MachineCondition(phase: phase, pauseReason: reason))
    }
}
