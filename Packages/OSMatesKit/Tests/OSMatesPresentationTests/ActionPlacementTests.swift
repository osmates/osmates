import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// Each surface shows the engine's actions in its own order: menus and toolbars disable what is off, the context menu,
// the menu bar extra and the state page hide it, so no surface offers what another refuses (ADR-0047, ADR-0111).
@Suite struct ActionPlacementTests {
    typealias M = MachineScenario
    static let driving = M(state: .running, canSuspend: true, agent: .driving)

    func actions(_ machine: MachineScenario, _ placement: ActionPlacement, library: Bool = true) throws
        -> [[MachineAction]]
    {
        let condition = library ? try #require(machine.libraryCondition) : machine.windowCondition
        return MachineActions(condition).items(in: placement).map { $0.map(\.action) }
    }

    func enabled(_ machine: MachineScenario, _ placement: ActionPlacement, library: Bool = true) throws
        -> [MachineAction]
    {
        let condition = library ? try #require(machine.libraryCondition) : machine.windowCondition
        return MachineActions(condition).items(in: placement).joined().filter(\.isEnabled).map(\.action)
    }

    @Test(arguments: MachineActionsParityTests.gates.map(\.machine), ActionPlacement.allCases)
    func noSurfaceOffersWhatTheEngineRefuses(_ machine: MachineScenario, _ placement: ActionPlacement) {
        for condition in [machine.libraryCondition, machine.windowCondition].compactMap({ $0 }) {
            let actions = MachineActions(condition)
            let hides = placement.groups.joined().allSatisfy { $0.hidesWhenOff }
            for item in actions.items(in: placement).joined() {
                #expect(item.isEnabled == actions.allows(item.action), "\(item.action)")
                #expect(item.isEnabled || !hides, "\(item.action) is hidden while off")
                for alternate in item.alternates {
                    #expect(alternate.isEnabled == actions.allows(alternate.action))
                }
            }
        }
    }

    @Test func menusDisableAndTheContextMenuAndTheExtraHide() {
        for placement in [ActionPlacement.machineMenu, .machineWindowMenu, .machineWindowToolbar, .dockMenu] {
            #expect(placement.groups.joined().allSatisfy { !$0.hidesWhenOff }, "\(placement)")
        }
        for placement in [ActionPlacement.libraryContextMenu, .menuBarExtra, .stoppedPage] {
            #expect(placement.groups.joined().allSatisfy { $0.hidesWhenOff }, "\(placement)")
        }
    }

    // Export Disk… is the app's Machine menu's, beside Compact Disk; the window's menus are for a machine that runs.
    @Test func onlyTheMachineMenuExportsADisk() throws {
        for placement in ActionPlacement.allCases {
            #expect(
                placement.groups.joined().contains { $0.choice == .action(.exportDisk) } == (placement == .machineMenu),
                "\(placement)")
        }
        #expect(try enabled(M(state: .stopped), .machineMenu).contains(.exportDisk))
        #expect(try !enabled(M(state: .suspended), .machineMenu).contains(.exportDisk))
    }

    // Pause, Suspend, Take Control, Resume Agent and End Agent Session are in every menu.
    @Test func everyMenuHasTheMachinesQuickActions() throws {
        for placement in [ActionPlacement.libraryContextMenu, .machineMenu, .menuBarExtra, .machineWindowMenu] {
            let shown = try enabled(Self.driving, placement)
            for action in [MachineAction.pause, .suspend, .takeControl, .endAgentSession] {
                #expect(shown.contains(action), "\(placement) \(action)")
            }
        }
        let paused = M(state: .running, agent: .paused)
        for placement in [ActionPlacement.libraryContextMenu, .machineMenu, .menuBarExtra, .machineWindowMenu] {
            #expect(try enabled(paused, placement).contains(.resumeAgent), "\(placement)")
        }
    }

    @Test func theContextMenu() throws {
        #expect(
            try actions(Self.driving, .libraryContextMenu) == [
                [.pause, .suspend, .shutDown, .restart, .forceStop], [.showWindow, .openTerminal, .openVSCode],
                [.takeControl, .endAgentSession], [.takeSnapshot, .openSettings],
                [.rename, .duplicate, .tags, .showInFinder],
            ])
        // Move to… is for a shut-down machine only (ADR-0159); Rename… for every library machine (ADR-0235).
        #expect(
            try actions(M(state: .stopped), .libraryContextMenu) == [
                [.start, .startWithoutSaving], [.takeSnapshot, .openSettings],
                [.rename, .duplicate, .tags, .showInFinder, .moveToVolume], [.makeTemplate],
                [.delete],
            ])
        #expect(
            try actions(M(state: .stopped, isTemplate: true), .libraryContextMenu) == [
                [.rename, .tags], [.newFromTemplate, .removeTemplate], [.delete],
            ])
        #expect(
            try actions(M(state: .suspended), .libraryContextMenu) == [
                [.resume], [.takeSnapshot, .openSettings], [.rename, .duplicate, .tags, .showInFinder], [.delete],
            ])
        #expect(
            try actions(M(state: .starting, waitsInLine: true), .libraryContextMenu) == [
                [.cancelStart], [.openSettings], [.rename, .tags, .showInFinder],
            ])
        let entry = try creationEntry(.interrupted(.installerStopped))
        #expect(
            MachineActions(entry.condition).items(in: .libraryContextMenu).map { $0.map(\.action) } == [
                [.resumeCreation], [.delete],
            ])
        // Update macOS… of a running macOS machine, beside Take Snapshot… (ADR-0133).
        let mac = try actions(M(state: .running, system: .macOS), .libraryContextMenu)
        #expect(mac.contains([.takeSnapshot, .updateMacOS, .openSettings]), "\(mac)")
        #expect(!(try actions(M(state: .stopped, system: .macOS), .libraryContextMenu).joined().contains(.updateMacOS)))
    }

    // Keep This Machine is where a temporary machine is found, and its window (ADR-0286).
    @Test func aTemporaryMachineIsKeptFromEveryMenu() throws {
        let copy = M(state: .running, origin: MachineActionsParityTests.temporary)
        for placement in [ActionPlacement.libraryContextMenu, .machineMenu, .machineWindowMenu] {
            #expect(try enabled(copy, placement).contains(.keep), "\(placement)")
            #expect(try !enabled(M(state: .running), placement).contains(.keep), "\(placement)")
        }
        #expect(try enabled(copy, .machineWindowMenu, library: false).contains(.keep))
    }

    @Test func theAppsMachineMenuDisablesWhatIsOff() throws {
        let menu = try actions(M(state: .stopped), .machineMenu)
        #expect(
            menu == [
                [.start, .startWithoutSaving, .pause, .suspend, .shutDown, .restart, .forceStop],
                [.showWindow, .openTerminal, .openVSCode],
                [.takeControl, .endAgentSession, .undoAgentSession],
                [.takeSnapshot, .updateMacOS, .insertDisc, .ejectDisc, .compactDisk, .exportDisk],
                [.checkpoint, .park, .moveHere],
                [.makeTemplate, .newFromTemplate, .keep],
                [.openSettings, .isolate, .showConsole, .showActivity, .showRecordings, .askAgent],
                [.rename, .duplicate, .tags, .showInFinder, .moveToVolume],
                [.delete],
            ])
        #expect(
            try actions(M(state: .stopped, isTemplate: true), .machineMenu)[5]
                == [.removeTemplate, .newFromTemplate, .keep])
        #expect(try actions(M(state: .suspended), .machineMenu).first?.first == .resume)
        #expect(try actions(M(state: .paused, pause: .person), .machineMenu).first?.first == .resume)
        #expect(try actions(M(state: .running, agent: .paused), .machineMenu)[2].first == .resumeAgent)
    }

    // Start's Option alternate in the menus: Start with Basic Display for a Windows machine on the engine (ADR-0114),
    // Start in Recovery for a macOS machine (ADR-0237). The context menu hides one that is off, as it hides the rest.
    @Test(arguments: [(GuestOperatingSystem.windows, MachineAction.startWithBasicDisplay), (.macOS, .startInRecovery)])
    func startsOptionAlternateInTheMenus(_ system: GuestOperatingSystem, _ alternate: MachineAction) throws {
        let library = MachineActions(try #require(M(state: .stopped, system: system).libraryCondition))
        for placement in [ActionPlacement.machineMenu, .libraryContextMenu] {
            let start = try #require(library.items(in: placement).first?.first)
            #expect(start.action == .start && start.alternates.map(\.action) == [alternate], "\(placement)")
            #expect(start.alternates.allSatisfy { $0.isEnabled }, "\(placement)")
        }
        let window = MachineActions(M(state: .stopped, system: system).windowCondition)
        #expect(window.items(in: .machineWindowMenu).first?.first?.alternates.map(\.action) == [alternate])
        let running = MachineActions(M(state: .running, system: system).windowCondition)
        let pause = try #require(running.items(in: .machineWindowMenu).first?.first)
        #expect(pause.action == .pause && pause.alternates.isEmpty)
        for placement in [
            ActionPlacement.libraryToolbar, .dockMenu, .machineWindowToolbar, .menuBarExtra, .stoppedPage,
        ] {
            #expect(library.items(in: placement).joined().allSatisfy { $0.alternates.isEmpty }, "\(placement)")
        }
        let suspended = MachineActions(try #require(M(state: .suspended, system: system).libraryCondition))
        let resume = try #require(suspended.items(in: .machineMenu).first?.first)
        #expect(resume.action == .resume && resume.alternates.map(\.isEnabled) == [false])
        #expect(suspended.items(in: .libraryContextMenu).first?.first?.alternates.isEmpty == true)
        let linux = MachineActions(try #require(M(state: .stopped).libraryCondition))
        #expect(linux.items(in: .machineMenu).joined().allSatisfy { $0.alternates.isEmpty })
    }

    // ADR-0111: Open, and Open in Terminal where ssh reaches the machine, as in every menu; Take Control or
    // Resume Agent; End Agent Session; Pause or Resume; Suspend; Cancel Start; Shut Down where the guest is asked.
    @Test func theMenuBarExtra() throws {
        #expect(
            try actions(Self.driving, .menuBarExtra) == [
                [.showWindow, .openTerminal], [.takeControl, .endAgentSession, .pause, .suspend, .shutDown],
            ])
        #expect(
            try actions(M(state: .running, hasDisplay: false), .menuBarExtra) == [
                [.openTerminal], [.pause, .shutDown],
            ])
        #expect(
            try actions(M(state: .running, origin: .specFile), .menuBarExtra) == [[.showWindow], [.pause, .shutDown]])
        #expect(
            try actions(M(state: .running, origin: .specFile, hasDisplay: false), .menuBarExtra) == [
                [.pause, .shutDown]
            ])
        #expect(try actions(M(state: .paused, pause: MachineActionsParityTests.full), .menuBarExtra) == [[.showWindow]])
    }

    // What runs a machine is on its page, so the toolbar keeps its settings alone (ADR-0257).
    @Test func theLibraryToolbar() throws {
        for state in [VirtualMachineState.running, .stopped, .suspended] {
            #expect(try actions(M(state: state), .libraryToolbar) == [[.openSettings]], "\(state)")
        }
    }

    // The next step comes last: Start, Resume, Show Window or Open in Terminal.
    @Test func theOverviewsHeading() throws {
        #expect(try actions(M(state: .running), .overviewHeading) == [[.shutDown, .showWindow]])
        #expect(try actions(Self.driving, .overviewHeading) == [[.shutDown, .showWindow]])
        #expect(try actions(M(state: .running, hasDisplay: false), .overviewHeading) == [[.shutDown, .openTerminal]])
        #expect(try actions(M(state: .stopped), .overviewHeading).last?.last == .start)
        #expect(try actions(M(state: .suspended), .overviewHeading).last?.last == .resume)
        #expect(try actions(M(state: .paused, pause: .person), .overviewHeading).last?.last == .resume)
        let held = M(state: .paused, pause: MachineActionsParityTests.full)
        #expect(try actions(held, .overviewHeading) == [[.forceStop, .showWindow]])
        #expect(try actions(M(state: .starting, waitsInLine: true), .overviewHeading).first?.first == .cancelStart)
    }

    // The window's one button: Start, Pause or Resume.
    @Test func theWindowsPrimaryAction() throws {
        let primary: [(MachineScenario, MachineAction, Bool)] = [
            (M(state: .stopped), .start, true), (M(state: .failed), .start, true),
            (M(state: .suspended), .resume, true),
            (M(state: .paused, pause: .person), .resume, true), (M(state: .running), .pause, true),
            (M(state: .starting), .pause, false), (M(state: .stopping), .pause, false),
            (M(state: .paused, pause: MachineActionsParityTests.full), .resume, false),
        ]
        for (machine, action, isEnabled) in primary {
            for placement in [ActionPlacement.machineWindowToolbar, .dockMenu, .machineWindowMenu] {
                let item = try #require(MachineActions(machine.windowCondition).items(in: placement).first?.first)
                #expect(item.action == action && item.isEnabled == isEnabled, "\(machine.state) \(placement)")
            }
        }
    }

    @Test func theStateOfAMachineThatDoesNotRun() throws {
        #expect(try actions(M(state: .stopped), .stoppedPage, library: false) == [[.start]])
        #expect(try actions(M(state: .failed), .stoppedPage, library: false) == [[.start]])
        #expect(try actions(M(state: .suspended), .stoppedPage, library: false) == [[.resume]])
        #expect(try actions(M(state: .paused, pause: .person), .stoppedPage, library: false) == [[.resume]])
        #expect(
            try actions(M(state: .paused, pause: MachineActionsParityTests.full), .stoppedPage, library: false).isEmpty)
        #expect(try actions(M(state: .stopped, origin: .specFile), .stoppedPage, library: false) == [[.start]])
        let clone = M(state: .stopped, origin: MachineActionsParityTests.temporary)
        #expect(try actions(clone, .stoppedPage, library: false).isEmpty)
    }

    // The view shows the Agent section while a lease or its snapshot remains, and Connect and Discs always.
    @Test func theOverviewShowsEachSectionsActions() throws {
        #expect(
            try actions(M(state: .running), .overview) == [
                [.showActivity], [.openTerminal, .openVSCode], [.insertDisc, .ejectDisc],
            ])
        #expect(
            try actions(M(state: .stopped, agent: .paused), .overview) == [
                [.resumeAgent, .endAgentSession, .showActivity], [.openTerminal, .openVSCode], [.compactDisk],
                [.insertDisc, .ejectDisc], [.delete],
            ])
        #expect(
            try actions(M(state: .starting, waitsInLine: true), .overview) == [
                [.showActivity], [.openTerminal, .openVSCode], [.insertDisc, .ejectDisc],
            ])
    }
}
