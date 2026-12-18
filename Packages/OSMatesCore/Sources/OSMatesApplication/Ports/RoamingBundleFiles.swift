import Foundation
import OSMatesDomain

// A roaming machine's files in its bundle (ADR-0260 points 8, 13 and 18): a checkpoint's snapshot read while it is
// sent, a received one written in place in `snapshots/.<uuid>.creating`, the index of the last checkpoint and the mark
// of a run since it.
public protocol RoamingBundleFiles: Sendable {
    // The snapshot's disks and the small files that travel, by logical name: its own and the bundle's machine
    // identifier.
    func open(_ snapshot: UUID, of machine: VirtualMachineID) async throws -> any OpenedRoamingSnapshot
    // A staged snapshot whose disks are clones of the bundle's, cut or grown to the sizes given, or empty where the
    // bundle has none.
    func stage(_ snapshot: UUID, of machine: VirtualMachineID, disks: [RoamingDiskSize]) async throws
        -> any StagedRoamingSnapshot
    // A new bundle with its settings and empty disks, in the library on `volume`, the startup volume's when nil.
    func createBundle(_ configuration: MachineConfiguration, disks: [RoamingDiskSize], volume: String?) async throws
    func index(of machine: VirtualMachineID) async throws -> RoamingIndex?
    func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws
    // Whether the machine started since its run was last cleared.
    func hasRun(_ machine: VirtualMachineID) async -> Bool
    func setRun(_ ran: Bool, of machine: VirtualMachineID) async throws
}

public protocol OpenedRoamingSnapshot: Sendable {
    var disks: [RoamingDiskSize] { get }
    var files: [String: Data] { get }
    // nil where the disk holds a hole or zeros.
    func read(disk: String, at offset: UInt64, length: Int) async throws -> Data?
    func close() async
}

public protocol StagedRoamingSnapshot: Sendable {
    // nil past the disk's end or where it holds a hole.
    func read(disk: String, at offset: UInt64, length: Int) async throws -> Data?
    func write(_ data: Data, disk: String, at offset: UInt64) async throws
    func zero(disk: String, at offset: UInt64, length: Int) async throws
    func setFile(_ name: String, _ data: Data) async throws
    // Its disks on permanent storage, before the snapshot is committed.
    func synchronize() async throws
}
