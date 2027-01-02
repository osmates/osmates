import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Scripted machines, what uses them, and what the idle watch did with each, in order.
public final class FakeIdleWatchTarget: IdleWatchTarget, Sendable {
    public enum Action: Hashable, Sendable {
        case suspend(VirtualMachineID)
        case stop(VirtualMachineID)
        case delete(VirtualMachineID)
    }

    public struct Machine: Sendable {
        public var configuration: MachineConfiguration
        public var state: VirtualMachineState
        public var use: MachineUse
        public var suspendFailure: ServiceError?
        public var stopFailure: ServiceError?
        // A person's use meanwhile, which each last check sees.
        public var isPersons = false
    }

    private struct State {
        var machines: [VirtualMachineID: Machine] = [:]
        var order: [VirtualMachineID] = []
        var isUnreadable = false
        var actions: [Action] = []
        var announced: [(VirtualMachineID, VirtualMachineEvent.Kind)] = []
        var timeLeft: [VirtualMachineID: Duration] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public func add(
        _ configuration: MachineConfiguration, state machineState: VirtualMachineState = .running,
        use: MachineUse = .unused(since: nil)
    ) {
        state.withLock {
            $0.machines[configuration.id] = Machine(configuration: configuration, state: machineState, use: use)
            $0.order.append(configuration.id)
        }
    }

    public func change(_ id: VirtualMachineID, _ change: @Sendable (inout Machine) -> Void) {
        state.withLock { state in
            guard var machine = state.machines[id] else { return }
            change(&machine)
            state.machines[id] = machine
        }
    }

    public func failReads(_ fails: Bool) {
        state.withLock { $0.isUnreadable = fails }
    }

    public var actions: [Action] { state.withLock { $0.actions } }
    public var timeLeft: [VirtualMachineID: Duration] { state.withLock { $0.timeLeft } }

    public func announced(of id: VirtualMachineID) -> [VirtualMachineEvent.Kind] {
        state.withLock { $0.announced.filter { $0.0 == id }.map(\.1) }
    }

    public func machine(_ id: VirtualMachineID) -> Machine? {
        state.withLock { $0.machines[id] }
    }

    public func machines() async -> [MachineConfiguration]? {
        state.withLock { state in
            state.isUnreadable ? nil : state.order.compactMap { state.machines[$0]?.configuration }
        }
    }

    public func state(of id: VirtualMachineID) async -> VirtualMachineState? {
        state.withLock { $0.machines[id]?.state }
    }

    public func use(of machine: MachineConfiguration) async -> MachineUse {
        state.withLock { $0.machines[machine.id]?.use ?? .inUse }
    }

    public func suspendIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        try state.withLock { state in
            guard let machine = state.machines[id], machine.use == .unused(since: since) else { return false }
            state.actions.append(.suspend(id))
            if let failure = machine.suspendFailure { throw failure }
            state.machines[id]?.state = .suspended
            return true
        }
    }

    public func stopIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        try state.withLock { state in
            guard let machine = state.machines[id], machine.use == .unused(since: since) else { return false }
            state.actions.append(.stop(id))
            if let failure = machine.stopFailure { throw failure }
            state.machines[id] = nil
            state.order.removeAll { $0 == id }
            return true
        }
    }

    public func reachTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        state.withLock { state in
            guard let machine = state.machines[id], !machine.isPersons else { return false }
            if machine.configuration.timeLimit?.reachedAt == nil {
                state.machines[id]?.configuration.timeLimit?.reachedAt = Date(timeIntervalSince1970: 2_000_000_000)
            }
            return true
        }
    }

    public func stopAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        try state.withLock { state in
            guard let machine = state.machines[id], !machine.isPersons else { return false }
            guard !machine.state.isFinal else { return true }
            state.actions.append(.stop(id))
            if let failure = machine.stopFailure { throw failure }
            state.machines[id]?.state = .stopped
            return true
        }
    }

    public func deleteAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        state.withLock { state in
            guard let machine = state.machines[id], !machine.isPersons else { return false }
            state.actions.append(.delete(id))
            state.machines[id] = nil
            state.order.removeAll { $0 == id }
            return true
        }
    }

    public func show(timeLeft: [VirtualMachineID: Duration]) async {
        state.withLock { $0.timeLeft = timeLeft }
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async {
        state.withLock { $0.announced.append((machine.id, kind)) }
    }
}

// The counts in memory, as an earlier osmatesd left them.
public final class FakeTimeLimitStore: TimeLimitStore, Sendable {
    private let state: Mutex<(counts: TimeLimitCounts, saves: Int, fails: Bool)>

    public init(_ counts: TimeLimitCounts = TimeLimitCounts()) {
        state = Mutex((counts, 0, false))
    }

    public var counts: TimeLimitCounts { state.withLock { $0.counts } }
    public var saves: Int { state.withLock { $0.saves } }

    public func failLoads(_ fails: Bool) {
        state.withLock { $0.fails = fails }
    }

    public func load() throws -> TimeLimitCounts {
        try state.withLock { state in
            if state.fails { throw TestFailure(description: "unreadable") }
            return state.counts
        }
    }

    public func save(_ counts: TimeLimitCounts) throws {
        state.withLock { state in
            state.counts = counts
            state.saves += 1
        }
    }
}
