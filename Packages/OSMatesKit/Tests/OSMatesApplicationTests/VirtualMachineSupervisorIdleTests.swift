import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What the supervisor counts as use, and what ends an agent's time limit (ADR-0289).
extension VirtualMachineSupervisorTests {
    private static let creator = "team:EXAMPLE123"

    private func agents(
        _ supervisor: VirtualMachineSupervisor, limit: Int? = 1, idle: Int? = nil
    ) async throws -> MachineConfiguration {
        var request = MachineRequest(
            name: "scratch", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.creator = Self.creator
        request.agentTerms = AgentMachineTerms(suspendsAfterIdle: idle, timeLimitHours: limit)
        return try await supervisor.createMachine(request)
    }

    private func configuration(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        try #require(await library.machine(id: machine.id))
    }

    private func isUnused(_ use: MachineUse) -> Bool {
        if case .unused = use { true } else { false }
    }

    @Test func whatTheWorkerSeesIsUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        #expect(isUnused(await supervisor.use(of: machine.id)))

        let uses = [
            WorkerUse(window: WindowUse(isOpen: true, isVisible: true)), WorkerUse(connections: 1),
            WorkerUse(runsProgram: true), WorkerUse(isRecording: true),
        ]
        for use in uses {
            control.useAnswer = use
            #expect(await supervisor.use(of: machine.id) == .inUse, "\(use)")
        }
        control.useAnswer = nil
        #expect(await supervisor.use(of: machine.id) == .inUse, "a worker that doesn't say")
        control.useAnswer = WorkerUse(window: WindowUse(isOpen: true))
        #expect(isUnused(await supervisor.use(of: machine.id)), "an agent's window nobody can see")
        #expect(try await configuration(machine).timeLimit != nil, "none of it is the person's")
    }

    @Test func anOpenWindowOfThePersonsMachineIsUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.useAnswer = WorkerUse(window: WindowUse(isOpen: true))
        #expect(await supervisor.use(of: machine.id) == .inUse)
        control.useAnswer = WorkerUse()
        #expect(isUnused(await supervisor.use(of: machine.id)))
    }

    @Test func aCallUnderWayIsUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        await supervisor.beginCall(to: machine.id)
        #expect(await supervisor.use(of: machine.id) == .inUse)
        await supervisor.endCall(to: machine.id)
        guard case .unused(let since?) = await supervisor.use(of: machine.id) else {
            Issue.record("the call's end is its last use")
            return
        }
        #expect(await supervisor.uses.last[machine.id] == since)
    }

    @Test func suspendsAnIdleMachineAndAnAgentsCallResumesIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor, limit: nil)
        #expect(machine.suspendsAfterIdle == IdleSuspend.agentMinutes)
        try await run(machine, in: supervisor)
        guard case .unused(let since) = await supervisor.use(of: machine.id) else {
            Issue.record("in use")
            return
        }

        let suspend = Task { try await supervisor.suspendIdle(machine.id, unusedSince: since) }
        try await eventually { control.suspendCount == 1 }
        #expect(await supervisor.isSuspendedIdle(machine.id), "a call waits for the suspend's end")
        await store.suspend(machine.id, Self.suspension)
        try await supervisor.report(
            WorkerReport(.suspended, worker: 7, suspension: Self.suspension), for: machine.id)
        launcher.exit(7)
        #expect(try await suspend.value)

        #expect(try await configuration(machine).idleSuspension == Self.suspension.savedAt)
        let events = try await supervisor.events(after: nil, of: "scratch", waiting: .zero).map(\.kind)
        #expect(events.contains(.idleSuspended(minutes: 30)))

        try await supervisor.wakeIfIdle(machine.id)
        #expect(launcher.launched == [machine.id, machine.id])
    }

    @Test func aMachineSuspendedByHandIsNotResumed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        await store.suspend(machine.id, Self.suspension)
        #expect(await !supervisor.isSuspendedIdle(machine.id))
        try await supervisor.wakeIfIdle(machine.id)
        #expect(launcher.launched.isEmpty)
    }

    @Test func aCallBeforeTheSuspendKeepsTheMachineOn() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        guard case .unused(let since) = await supervisor.use(of: machine.id) else { return }
        await supervisor.noteUse(of: machine.id)
        #expect(try await !supervisor.suspendIdle(machine.id, unusedSince: since))
        #expect(control.suspendCount == 0)
    }

    @Test func aRefusalLeavesTheMachineRunning() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        control.suspendRefusalAnswer = .noPlace
        guard case .unused(let since) = await supervisor.use(of: machine.id) else { return }
        await #expect(throws: ServiceError.cannotSuspend("scratch", reason: .suspend(.noPlace))) {
            try await supervisor.suspendIdle(machine.id, unusedSince: since)
        }
        #expect(control.suspendCount == 0 && control.stopCount == 0)
        #expect(isUnused(await supervisor.use(of: machine.id)), "nothing stays marked")
    }

    // MARK: - The time limit

    @Test func aRunCountsAsThePersonsUntilItsWorkerSaysOtherwise() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        #expect(try await configuration(machine).timeLimit?.runUnaccounted == true)

        try await supervisor.report(WorkerReport(.stopped, worker: 7, windowUsed: false), for: machine.id)
        #expect(try await configuration(machine).timeLimit == MachineTimeLimit(hours: 1))
    }

    @Test func aWorkerThatEndsWithoutAWordLeavesTheMachineKept() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        launcher.exit(7)
        _ = try await supervisor.virtualMachines()

        #expect(try await supervisor.reachTimeLimit(machine.id))
        #expect(try await configuration(machine).timeLimitDeletion == .never)
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id))
        #expect(await library.machine(id: machine.id) != nil)
    }

    @Test(arguments: [true, false]) func aClickInItsWindowEndsTheLimit(asItRuns: Bool) async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        if asItRuns {
            control.useAnswer = WorkerUse(window: WindowUse(wasUsed: true))
            _ = await supervisor.use(of: machine.id)
        } else {
            try await supervisor.report(WorkerReport(.stopped, worker: 7, windowUsed: true), for: machine.id)
        }
        #expect(try await configuration(machine).timeLimit == nil)
        #expect(try await !supervisor.reachTimeLimit(machine.id))
        #expect(try await !supervisor.stopAtTimeLimit(machine.id))
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id))
    }

    @Test func aPersonsRequestEndsTheLimitForGood() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        #expect(try await supervisor.reachTimeLimit(machine.id))
        await supervisor.personUses("scratch")
        #expect(try await configuration(machine).timeLimit == nil)

        // As a write of the file that began before the person's use would leave it.
        try await library.changeLimits(of: machine.id) {
            $0.timeLimit = MachineTimeLimit(hours: 1, reachedAt: .now)
        }
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id))
        _ = await supervisor.machinesToWatch()
        #expect(try await configuration(machine).timeLimit == nil)
    }

    @Test func deletesAMachinePastItsLimitThatNobodyUsed() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id), "its limit isn't over")
        #expect(try await supervisor.reachTimeLimit(machine.id))
        #expect(try await supervisor.stopAtTimeLimit(machine.id))
        #expect(try await supervisor.deleteAtTimeLimit(machine.id))
        #expect(await library.machine(id: machine.id) == nil)
        #expect(try await supervisor.events(after: nil, of: nil, waiting: .zero).last?.kind == .deleted)
    }

    @Test func neverDeletesAMachineThatRuns() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        try await library.changeLimits(of: machine.id) { $0.timeLimit = MachineTimeLimit(hours: 1, reachedAt: .now) }
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id))
        #expect(await library.machine(id: machine.id) != nil)
    }

    @Test func aSuspendedMachineIsOffAtItsLimit() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        await store.suspend(machine.id, Self.suspension)
        #expect(try await supervisor.reachTimeLimit(machine.id))
        #expect(try await supervisor.stopAtTimeLimit(machine.id))
        #expect(await store.suspensions[machine.id] != nil, "its memory is the person's to resume")
    }

    @Test func aGuestThatIgnoresTheStopIsTurnedOffAtItsLimit() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        #expect(try await supervisor.reachTimeLimit(machine.id))
        let stop = Task { try await supervisor.stopAtTimeLimit(machine.id) }
        try await eventually { control.powerOffCount == 1 }
        try await supervisor.report(WorkerReport(.stopped, worker: 7, windowUsed: false), for: machine.id)
        #expect(try await stop.value)
        #expect(try await configuration(machine).timeLimitDeletion == .afterADayOff)
    }

    @Test func theCloneOfALimitedMachineHasNoLimit() async throws {
        let supervisor = makeSupervisor()
        _ = try await agents(supervisor)
        let copy = try await supervisor.cloneMachine(CloneRequest(source: "scratch", name: "copy"))
        #expect(copy.timeLimit == nil && copy.suspendsAfterIdle == nil)
    }

    // MARK: - With the rest of the library

    @Test func aDuplicateOfAMachinePastItsLimitIsNeverStoppedOrDeleted() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        await store.suspend(machine.id, Self.suspension)
        try await library.changeLimits(of: machine.id) {
            $0.timeLimit = MachineTimeLimit(hours: 1, reachedAt: .now)
            $0.idleSuspension = Self.suspension.savedAt
        }
        let copy = try await supervisor.cloneMachine(CloneRequest(source: "scratch", name: "scratch copy"))

        let kept = try #require(await library.machine(id: copy.id))
        #expect(kept.creator == nil && kept.timeLimit == nil)
        #expect(kept.suspendsAfterIdle == nil && kept.idleSuspension == nil)
        #expect(await supervisor.machinesToWatch()?.map(\.id) == [machine.id])
        #expect(try await !supervisor.reachTimeLimit(copy.id))
        #expect(try await !supervisor.stopAtTimeLimit(copy.id))
        #expect(try await !supervisor.deleteAtTimeLimit(copy.id))
        #expect(await library.machine(id: copy.id) != nil)
    }

    @Test func keepingATemporaryMachineTakesItsLimitAway() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await library.changeLimits(of: machine.id) { $0.isEphemeral = true }
        #expect(try await supervisor.reachTimeLimit(machine.id))

        _ = try await supervisor.change(.keep, of: "scratch")

        let kept = try await configuration(machine)
        #expect(!kept.isEphemeral && kept.timeLimit == nil)
        #expect(try await !supervisor.stopAtTimeLimit(machine.id))
        #expect(try await !supervisor.deleteAtTimeLimit(machine.id))
        #expect(await library.machine(id: machine.id) != nil)
    }

    @Test func aLookAtItsPortsIsNoUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        let before = await supervisor.uses.last[machine.id]
        _ = try await supervisor.guest(.listeningPorts, in: machine.id)
        #expect(await supervisor.uses.last[machine.id] == before)
        _ = try await supervisor.guest(.sessionState, in: machine.id)
        #expect(await supervisor.uses.last[machine.id] != before)
    }

    // The app's Console window reads the log each second while it's open (ADR-0288).
    @Test func anOpenConsoleWindowIsNoUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await run(machine, in: supervisor)
        guard case .unused(let since) = await supervisor.use(of: machine.id) else {
            Issue.record("in use")
            return
        }
        for _ in 0..<3 {
            _ = try await supervisor.log(.console, of: machine.id.description, limit: ConsoleText.readLimit)
        }
        #expect(await supervisor.use(of: machine.id) == .unused(since: since))
        #expect(try await configuration(machine).timeLimit != nil)
        await store.suspend(machine.id, Self.suspension)
        _ = try await supervisor.log(.console, of: machine.id.description, limit: ConsoleText.readLimit)
        #expect(launcher.launched == [machine.id], "it starts nothing")
    }

    @Test func aForwardNobodyConnectsToIsNoUse() async throws {
        let supervisor = makeSupervisor()
        let machine = try await agents(supervisor)
        try await library.changeLimits(of: machine.id) {
            $0.forwards = [PortForward(hostPort: 18_080, guestPort: 80)]
        }
        try await run(machine, in: supervisor)
        #expect(isUnused(await supervisor.use(of: machine.id)))
        control.useAnswer = WorkerUse(connections: 1)
        #expect(await supervisor.use(of: machine.id) == .inUse)
        #expect(try await configuration(machine).timeLimit != nil, "a program of the Mac may have connected")
    }

    // A window the guest makes has the worker open the launcher too, which says nothing of a person.
    @Test(arguments: [true, false]) func onlyALauncherThePersonOpenedEndsTheLimit(byPerson: Bool) async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        try await library.changeLimits(of: machine.id) {
            $0.creator = Self.creator
            $0.timeLimit = MachineTimeLimit(hours: 1)
        }
        control.seamlessEndpointValue.withLock { $0 = SeamlessEndpoint("worker") }
        _ = try await supervisor.seamlessEndpoint(
            forLauncherOf: machine.id, app: "a", opening: byPerson ? .files(app: "a") : nil)
        #expect(try await (configuration(machine).timeLimit == nil) == byPerson)
        #expect(await supervisor.uses.byPerson.contains(machine.id) == byPerson)
    }

    @Test func aPersonsTagKeepsTheMachineTheyTagged() async throws {
        let supervisor = makeSupervisor()
        let tagged = try await agents(supervisor)
        var request = MachineRequest(
            name: "other", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.creator = Self.creator
        request.agentTerms = AgentMachineTerms(timeLimitHours: 1)
        let other = try await supervisor.createMachine(request)

        await supervisor.personUses(tagged.id.description)
        _ = try await supervisor.change(.tags(MachineTagEdit(adding: ["work"])), of: tagged.id.description)

        let kept = try await configuration(tagged)
        #expect(kept.timeLimit == nil && kept.tags == ["work"])
        #expect(try await configuration(other).timeLimit != nil, "nobody selected it")
    }

    @Test func aCreationThePersonResumesHasNoLimit() async throws {
        await images.setFailure(TestFailure())
        await #expect(throws: ServiceError.self) { _ = try await agents(makeSupervisor()) }
        await images.setFailure(nil)
        let restarted = makeSupervisor()
        await restarted.resume()

        await restarted.personUses("scratch")
        #expect(try await library.creation(named: "scratch")?.request.agentTerms?.timeLimitHours == nil)
        let machine = try await restarted.resumeCreation(named: "scratch")
        #expect(machine.timeLimit == nil && machine.suspendsAfterIdle == IdleSuspend.agentMinutes)
    }
}
