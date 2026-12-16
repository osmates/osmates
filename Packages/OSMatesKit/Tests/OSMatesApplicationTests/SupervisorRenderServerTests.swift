import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// osmatesd starts a machine's render server, for its worker alone and no longer than it (ADR-0254).
@Suite(.timeLimit(.minutes(1))) struct SupervisorRenderServerTests {
    let launcher = FakeWorkerLauncher()
    let renderServers = FakeRenderServerLauncher()

    func running(
        _ servers: FakeRenderServerLauncher?
    ) async throws -> (supervisor: VirtualMachineSupervisor, machine: VirtualMachineID, worker: Int32) {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: FakeMachineStore()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: []), processIdentifier: 100,
            version: "1.0", renderServers: servers)
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        let worker = launcher.nextWorker
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: FakeMachineControl())
        return (supervisor, machine.id, worker)
    }

    @Test func endsTheServerOnceItsWorkerExited() async throws {
        let (supervisor, machine, worker) = try await running(renderServers)
        let server = try await supervisor.startRenderServer(worker: worker, for: machine).identifier
        #expect(renderServers.sockets.count == 1 && renderServers.ended.isEmpty)
        launcher.exit(worker)
        #expect(await renderServers.untilEnded(1))
        #expect(renderServers.ended == [server])
    }

    @Test func startsNoneForAnyoneElse() async throws {
        let (supervisor, machine, worker) = try await running(renderServers)
        await #expect(throws: ServiceError.unknownMachine(machine)) {
            try await supervisor.startRenderServer(worker: worker + 1, for: machine)
        }
        let other = VirtualMachineID()
        await #expect(throws: ServiceError.unknownMachine(other)) {
            try await supervisor.startRenderServer(worker: worker, for: other)
        }
        #expect(renderServers.sockets.isEmpty)
    }

    @Test func startsTheMachinesOwn() async throws {
        let (supervisor, machine, worker) = try await running(renderServers)
        _ = try await supervisor.startRenderServer(worker: worker, for: machine)
        #expect(renderServers.launchedFor == [machine])
    }

    // A slot keeps a machine's caches (ADR-0255): a revert makes them another state's, and a delete no one's.
    @Test func discardsTheCachesOfARevertedOrDeletedMachine() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: FakeMachineStore()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: []), processIdentifier: 100,
            version: "1.0", renderServers: renderServers)
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false, force: false)
        #expect(renderServers.discarded.isEmpty)
        _ = try await supervisor.revert("dev", to: "clean")
        #expect(renderServers.discarded.map(\.machine) == [machine.id])
        #expect(renderServers.discarded.map(\.deleted) == [false])
        try await supervisor.deleteMachine(named: "dev")
        #expect(renderServers.discarded.map(\.machine) == [machine.id, machine.id])
        #expect(renderServers.discarded.map(\.deleted) == [false, true])
    }

    @Test func refusesWithoutALauncher() async throws {
        let (supervisor, machine, worker) = try await running(nil)
        await #expect(throws: ServiceError.self) {
            try await supervisor.startRenderServer(worker: worker, for: machine)
        }
    }
}
