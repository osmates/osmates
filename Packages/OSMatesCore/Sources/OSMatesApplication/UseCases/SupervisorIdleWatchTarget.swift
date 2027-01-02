import Foundation
import OSMatesDomain

public struct SupervisorIdleWatchTarget: IdleWatchTarget {
    private let supervisor: VirtualMachineSupervisor
    // The names or identifiers of the machines running jobs are for.
    private let jobs: @Sendable () async -> Set<String>

    public init(supervisor: VirtualMachineSupervisor, jobs: @escaping @Sendable () async -> Set<String>) {
        self.supervisor = supervisor
        self.jobs = jobs
    }

    public func machines() async -> [MachineConfiguration]? {
        await supervisor.machinesToWatch()
    }

    public func state(of id: VirtualMachineID) async -> VirtualMachineState? {
        await supervisor.state(of: id)?.state
    }

    public func use(of machine: MachineConfiguration) async -> MachineUse {
        let use = await supervisor.use(of: machine.id)
        guard await jobs().isDisjoint(with: [machine.name, machine.id.description]) else { return .inUse }
        return use
    }

    public func suspendIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        try await supervisor.suspendIdle(id, unusedSince: since)
    }

    public func stopIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        try await supervisor.stopIdle(id, unusedSince: since)
    }

    public func reachTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        try await supervisor.reachTimeLimit(id)
    }

    public func stopAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        try await supervisor.stopAtTimeLimit(id)
    }

    public func deleteAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        try await supervisor.deleteAtTimeLimit(id)
    }

    public func show(timeLeft: [VirtualMachineID: Duration]) async {
        await supervisor.noteTimeLeft(timeLeft)
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async {
        await supervisor.announce(kind, for: machine)
    }
}
