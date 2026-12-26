import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// What an agent asks of the machine it makes, and how its calls find an idle or an expired one (ADR-0289).
@Suite(.timeLimit(.minutes(1))) struct AgentGateIdleTests {
    let world = AgentWorld()

    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
        networkPath: .direct, discController: false)

    // One that may use the machines it makes (ADR-0282).
    private func maker() async throws -> AgentSession {
        let session = try await world.session()
        try await world.grant(.newMachines)
        return session
    }

    private func suspendedIdle(_ session: AgentSession) async throws -> MachineConfiguration {
        let made = try await world.made(by: session)
        await world.store.suspend(made.id, Self.suspension)
        var machine = try #require(await world.library.machine(id: made.id))
        machine.idleSuspension = Self.suspension.savedAt
        try await world.store.update(machine)
        return machine
    }

    @Test func anAgentsCloneSuspendsWhenIdleAndTakesItsLimit() async throws {
        let source = try await world.machine()
        try await world.allowUse()
        let session = try await maker()
        let gate = world.gate(session)

        let plain = try await gate.cloneMachine(CloneRequest(source: source.name, name: "plain"))
        #expect(plain.suspendsAfterIdle == IdleSuspend.agentMinutes && plain.timeLimit == nil)
        let limited = try await gate.cloneMachine(
            CloneRequest(
                source: source.name, name: "limited",
                agentTerms: AgentMachineTerms(suspendsAfterIdle: 0, timeLimitHours: 24)))
        #expect(limited.suspendsAfterIdle == nil && limited.timeLimit == MachineTimeLimit(hours: 24))
        await #expect(throws: ServiceError.self) {
            _ = try await gate.cloneMachine(
                CloneRequest(source: source.name, name: "x", agentTerms: AgentMachineTerms(timeLimitHours: 9999)))
        }
    }

    // It can't lift its own limit or keep a machine on for good.
    @Test func anAgentChangesNeitherSettingLater() async throws {
        let session = try await maker()
        let made = try await world.made(by: session)
        for change in [
            MachineSettingChange.suspendsAfterIdle(nil), .endTimeLimit, .keep, .tags(MachineTagEdit(adding: ["work"])),
        ] {
            await #expect(throws: ServiceError.self) {
                _ = try await world.gate(session).change(change, of: made.name)
            }
        }
    }

    @Test func aCallResumesAMachineSuspendedWhileIdle() async throws {
        let session = try await maker()
        let machine = try await suspendedIdle(session)
        let gate = world.gate(session)
        let call = Task { try await gate.waitForGuestAgent(of: machine.id, upTo: .seconds(1)) }
        try await eventually { world.launcher.launched == [machine.id] }
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        _ = try await call.value
    }

    @Test func aReadDoesNotResumeIt() async throws {
        let session = try await maker()
        let machine = try await suspendedIdle(session)
        let gate = world.gate(session)
        #expect(try await gate.info(of: machine.name).status.state == .suspended)
        _ = try await gate.events(after: nil, of: machine.name, waiting: .zero)
        _ = try await gate.thumbnail(of: machine.id)
        _ = try await gate.log(.console, of: machine.name, limit: 1024)
        _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [])
        await #expect(throws: ServiceError.self) { _ = try await gate.guest(.listeningPorts, in: machine.id) }
        #expect(world.launcher.launched.isEmpty)
        #expect(await world.supervisor.isSuspendedIdle(machine.id))
    }

    // The person's own suspend stays, and says how it resumes (ADR-0064).
    @Test func aCallDoesNotResumeAMachineSuspendedByHand() async throws {
        let session = try await maker()
        let made = try await world.made(by: session)
        await world.store.suspend(made.id, Self.suspension)
        await #expect(throws: ServiceError.machineSuspended("made")) {
            try await world.gate(session).perform([.press(Keystroke(.a))], on: made.id)
        }
        #expect(world.launcher.launched.isEmpty)
    }

    @Test func aMachinePastItsLimitIsThePersonsToStart() async throws {
        let session = try await maker()
        let made = try await world.made(by: session)
        var machine = try #require(await world.library.machine(id: made.id))
        machine.timeLimit = MachineTimeLimit(hours: 1, reachedAt: .now)
        try await world.store.update(machine)
        let gate = world.gate(session)

        await #expect(throws: ServiceError.self) { _ = try await gate.startMachine(named: made.name) }
        await #expect(throws: ServiceError.self) { _ = try await gate.screenshot(of: made.id) }
        await #expect(throws: ServiceError.self) { _ = try await gate.revert(made.name, to: "x") }
        #expect(world.launcher.launched.isEmpty)
        #expect(try await gate.info(of: made.name).configuration?.timeLimit?.reachedAt != nil)

        await world.supervisor.personUses(made.name)
        _ = try await gate.startMachine(named: made.name)
        #expect(world.launcher.launched == [made.id])
    }
}
