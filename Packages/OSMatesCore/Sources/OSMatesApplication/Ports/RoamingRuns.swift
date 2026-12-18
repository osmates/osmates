import Foundation
import OSMatesDomain

// What roaming says of a roaming machine on this Mac (ADR-0260 points 11, 12, 18 and 24).
public protocol RoamingRuns: Sendable {
    // Throws where this Mac doesn't start it now: a fork, a park or move under way, or a write of one unresolved.
    func allowStart(_ machine: MachineConfiguration) async throws
    // Before its run, after which its disks are no seed until hashed again.
    func noteRun(of machine: MachineConfiguration) async throws
    // Its pointer as this Mac last read it, without asking the store.
    func kept(_ machine: MachineConfiguration) async -> RoamingMachineStatus?
}
