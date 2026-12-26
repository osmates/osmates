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
}
