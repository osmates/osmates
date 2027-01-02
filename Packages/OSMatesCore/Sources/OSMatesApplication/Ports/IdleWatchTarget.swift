import Foundation
import OSMatesDomain

// The machines osmatesd suspends or stops while they're idle and turns off at an agent's time limit (ADR-0289,
// ADR-0304).
public protocol IdleWatchTarget: Sendable {
    // Those with any, without the limits a person's use ended; nil when the library can't be read.
    func machines() async -> [MachineConfiguration]?
    func state(of id: VirtualMachineID) async -> VirtualMachineState?
    // Jobs count as use too.
    func use(of machine: MachineConfiguration) async -> MachineUse
    // False when something used it since `since`. Memory that can't be saved throws, and the machine goes on.
    func suspendIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool
    // A sandbox, which is gone once it is off. False when something used it since `since`.
    func stopIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool
    // False when a person used the machine meanwhile.
    func reachTimeLimit(_ id: VirtualMachineID) async throws -> Bool
    // True once the machine is off.
    func stopAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool
    // Asks each rule again as the last step; false when one keeps the machine.
    func deleteAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool
    func show(timeLeft: [VirtualMachineID: Duration]) async
    func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async
}

// Where osmatesd keeps how long each limited machine has lived, across its own restarts and the Mac's.
public protocol TimeLimitStore: Sendable {
    // Empty when nothing was stored yet.
    func load() throws -> TimeLimitCounts
    func save(_ counts: TimeLimitCounts) throws
}
