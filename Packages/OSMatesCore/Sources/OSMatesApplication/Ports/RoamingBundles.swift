import Foundation
import OSMatesDomain

// This Mac's library as a roaming machine's checkpoints and moves see it (ADR-0260 points 8 to 10 and 16 to 19). Each
// call is about a machine that isn't changing otherwise: roaming holds it meanwhile.
public protocol RoamingBundles: Sendable {
    func machine(named name: String) async throws -> RoamingBundle
    func machine(roamingID: String) async -> RoamingBundle?
    // Written last in a move or an enable, and first in a park.
    func setRoaming(_ roaming: MachineRoaming?, of machine: VirtualMachineID) async throws
    // The machine key of each epoch its local key protector holds; one is made where a machine without a TPM has none.
    func machineKeys(of machine: VirtualMachineID) async throws -> MachineKeys
    // The local key protector sealed again with `keys`, to this Mac and `recipients`, the store's Macs and recovery
    // recipient while it roams, or to this Mac's own recovery recipient when `recipients` is empty; the TPM's state, the
    // machine's and its snapshots', that an older epoch of `keys` sealed, sealed again with the newest epoch's tpmKey.
    func sealKeys(_ keys: MachineKeys, of machine: VirtualMachineID, to recipients: [KeyProtector.Recipient])
        async throws
    // A snapshot of origin `checkpoint`, taken as a clone of a running machine takes its disks, and opened.
    func checkpoint(_ machine: VirtualMachineID, sequence: UInt64) async throws -> any RoamingCheckpointFiles
    // A staged snapshot of the machine, a new bundle when `machine` is nil, whose disks are cloned from the seed.
    func receive(_ checkpoint: RoamingArrival, into machine: VirtualMachineID?) async throws -> any RoamingReception
    // The TPM's state and the local key protector deleted, and `roaming` naming no Mac; the disks and the index stay.
    func park(_ machine: VirtualMachineID, roaming: MachineRoaming) async throws
    func index(of machine: VirtualMachineID) async throws -> RoamingIndex?
    func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws
    // Before each run, after which its disks are no seed until they are hashed again.
    func noteRun(_ machine: VirtualMachineID) async throws
    // Each local key protector of a machine that doesn't roam, a creation's included, sealed again to a store's recovery
    // recipient, which the keychain names already.
    func resealToStoreRecovery(_ recipient: RecoveryRecipient) async throws -> RecoveryKeyResealing
}

// A machine of the library, as roaming needs it.
public struct RoamingBundle: Hashable, Sendable {
    public var configuration: MachineConfiguration
    public var isRunning: Bool
    public var isSuspended: Bool
    // It started since its index was written: its disks are no seed until they are hashed again.
    public var ranSinceIndex: Bool

    public init(configuration: MachineConfiguration, isRunning: Bool, isSuspended: Bool, ranSinceIndex: Bool) {
        self.configuration = configuration
        self.isRunning = isRunning
        self.isSuspended = isSuspended
        self.ranSinceIndex = ranSinceIndex
    }

    public var id: VirtualMachineID { configuration.id }
    public var name: String { configuration.name }
}

// A checkpoint's snapshot, open while it is sent.
public protocol RoamingCheckpointFiles: Sendable {
    var disks: [RoamingDiskSize] { get }
    // By logical name: the settings as `forImage()` gives them, and the small files the machine has. The TPM's state is
    // its version 2 file as the bundle seals it.
    var files: [String: Data] { get }
    var hardware: MachineHardware { get }
    var libtpmsProfile: String? { get }
    // nil where the disk holds a hole, which reads as zeros (SEEK_DATA).
    func read(disk: String, at offset: UInt64, length: Int) async throws -> Data?
    func close() async
}

public struct RoamingDiskSize: Hashable, Sendable {
    public var name: String
    public var size: UInt64

    public init(name: String, size: UInt64) {
        self.name = name
        self.size = size
    }
}

// What a move brings into the library: the manifest, the settings that travel, and the name and volume of a new bundle.
public struct RoamingArrival: Sendable {
    public var manifest: RoamingManifest
    public var configuration: MachineConfiguration
    public var name: String?
    public var volume: String?
    public var roaming: MachineRoaming

    public init(
        manifest: RoamingManifest, configuration: MachineConfiguration, name: String?, volume: String?,
        roaming: MachineRoaming
    ) {
        self.manifest = manifest
        self.configuration = configuration
        self.name = name
        self.volume = volume
        self.roaming = roaming
    }
}

// A received checkpoint being written into a staged snapshot, `snapshots/.<uuid>.creating`.
public protocol RoamingReception: Sendable {
    var machine: VirtualMachineID { get }
    // The seed's bytes, read to hash a disk this Mac's index doesn't describe; nil past its end or where it is a hole.
    func seed(disk: String, at offset: UInt64, length: Int) async throws -> Data?
    func write(_ data: Data, disk: String, at offset: UInt64) async throws
    func zero(disk: String, at offset: UInt64, length: Int) async throws
    func setFile(_ name: String, _ data: Data) async throws
    // Committed as a snapshot of origin `received` and made the machine's state as a revert does, with the settings
    // that travel, a save before it when the bundle ran past its last checkpoint, and a new VM Generation ID on the
    // engine.
    func commit(sequence: UInt64, saveBefore: Bool) async throws
    func discard() async
}
