import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A library of machines in memory, as roaming sees it: each disk's bytes with its holes, the small files, the local
// key protector's keys and recipients, the index and the snapshots a checkpoint or a move takes.
public final class FakeRoamingBundles: RoamingBundles {
    public struct Disk: Hashable, Sendable {
        public var bytes: Data
        // Chunk-aligned offsets that read as a hole.
        public var holes: Set<UInt64>

        public init(bytes: Data, holes: Set<UInt64> = []) {
            self.bytes = bytes
            self.holes = holes
        }

        public var size: UInt64 { UInt64(bytes.count) }
    }

    public struct Machine: Sendable {
        public var configuration: MachineConfiguration
        public var disks: [String: Disk]
        public var files: [String: Data]
        public var keys: MachineKeys?
        // The `kid`s the local key protector is sealed to, this Mac and its recovery recipient left out.
        public var recipients: [String] = []
        // The epoch whose tpmKey seals the TPM's state.
        public var tpmEpoch: UInt64?
        public var index: RoamingIndex?
        public var isRunning = false
        public var isSuspended = false
        public var ranSinceIndex = false
        public var snapshots: [SnapshotOrigin] = []
        public var libtpmsProfile: String?
        public var savesBeforeReceive = 0
        public var generationIDs = 0

        public init(configuration: MachineConfiguration, disks: [String: Disk], files: [String: Data] = [:]) {
            self.configuration = configuration
            self.disks = disks
            self.files = files
        }
    }

    struct State {
        var machines: [VirtualMachineID: Machine] = [:]
        var openCheckpoints = 0
        var chunksWritten = 0
        var seedReads = 0
        var failReceiveAfterWrites: Int?
        var storeRecoveries: [RecoveryRecipient] = []
    }

    let state = Mutex(State())

    public init() {}

    public func add(_ machine: Machine) {
        state.withLock { $0.machines[machine.configuration.id] = machine }
    }

    public func machine(_ id: VirtualMachineID) -> Machine? {
        state.withLock { $0.machines[id] }
    }

    public func change(_ id: VirtualMachineID, _ body: (inout Machine) -> Void) {
        state.withLock { state in
            guard var machine = state.machines[id] else { return }
            body(&machine)
            state.machines[id] = machine
        }
    }

    public func remove(_ id: VirtualMachineID) {
        _ = state.withLock { $0.machines.removeValue(forKey: id) }
    }

    public var machines: [Machine] {
        state.withLock { Array($0.machines.values) }
    }

    public var openCheckpoints: Int { state.withLock { $0.openCheckpoints } }
    public var chunksWritten: Int { state.withLock { $0.chunksWritten } }
    public var seedReads: Int { state.withLock { $0.seedReads } }
    // Each store's recovery recipient the machines that don't roam were sealed to again.
    public var storeRecoveries: [RecoveryRecipient] { state.withLock { $0.storeRecoveries } }

    // A reception whose volume fills after this many chunk writes.
    public func failReceive(afterWrites count: Int?) {
        state.withLock { $0.failReceiveAfterWrites = count }
    }

    public func machine(named name: String) async throws -> RoamingBundle {
        guard let machine = state.withLock({ $0.machines.values.first { $0.configuration.name == name } }) else {
            throw ServiceError.noSuchMachine(name)
        }
        return Self.bundle(machine)
    }

    public func machine(roamingID: String) async -> RoamingBundle? {
        state.withLock { $0.machines.values.first { $0.configuration.roaming?.roamingID == roamingID } }.map(
            Self.bundle)
    }

    static func bundle(_ machine: Machine) -> RoamingBundle {
        RoamingBundle(
            configuration: machine.configuration, isRunning: machine.isRunning, isSuspended: machine.isSuspended,
            ranSinceIndex: machine.ranSinceIndex)
    }

    public func setRoaming(_ roaming: MachineRoaming?, of machine: VirtualMachineID) async throws {
        try changing(machine) { $0.configuration.roaming = roaming }
    }

    public func machineKeys(of machine: VirtualMachineID) async throws -> MachineKeys {
        try changing(machine) { machine in
            if let keys = machine.keys { return keys }
            let keys = MachineKeys.make()
            machine.keys = keys
            return keys
        }
    }

    public func sealKeys(_ keys: MachineKeys, of machine: VirtualMachineID, to recipients: [KeyProtector.Recipient])
        async throws
    {
        try changing(machine) { machine in
            machine.keys = keys
            machine.recipients = recipients.map(\.kid)
            if machine.files[RoamingFileName.tpmState] != nil {
                machine.tpmEpoch = keys.epochs.keys.max()
            }
        }
    }

    public func checkpoint(_ machine: VirtualMachineID, sequence: UInt64) async throws -> any RoamingCheckpointFiles {
        let taken = try changing(machine) { machine in
            machine.snapshots.append(.checkpoint(sequence: sequence))
            return machine
        }
        var settings = taken.configuration.forImage()
        settings.roaming = nil
        var files = taken.files
        files[RoamingFileName.configuration] = try settings.encoded()
        let configuration = taken.configuration
        return Checkpoint(
            owner: self,
            disks: taken.disks.keys.sorted().map { RoamingDiskSize(name: $0, size: taken.disks[$0]?.size ?? 0) },
            bytes: taken.disks, files: files,
            hardware: MachineHardware(
                cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                diskSize: configuration.diskSize, display: configuration.display),
            libtpmsProfile: taken.libtpmsProfile)
    }

    public func receive(_ checkpoint: RoamingArrival, into machine: VirtualMachineID?) async throws
        -> any RoamingReception
    {
        let seed = machine.flatMap { id in state.withLock { $0.machines[id] } }
        if let machine, seed == nil { throw ServiceError.unknownMachine(machine) }
        if seed == nil, state.withLock({ $0.machines[checkpoint.configuration.id] != nil }) {
            throw ServiceError.machineIdentifierInUse(machine: checkpoint.configuration.name, running: "")
        }
        return Reception(owner: self, arrival: checkpoint, seed: seed)
    }

    public func park(_ machine: VirtualMachineID, roaming: MachineRoaming) async throws {
        try changing(machine) { machine in
            machine.files[RoamingFileName.tpmState] = nil
            machine.keys = nil
            machine.recipients = []
            machine.tpmEpoch = nil
            machine.configuration.roaming = roaming
        }
    }

    public func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
        try changing(machine) { $0.index }
    }

    public func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        try changing(machine) { machine in
            machine.index = index
            machine.ranSinceIndex = false
        }
    }

    public func noteRun(_ machine: VirtualMachineID) async throws {
        try changing(machine) { $0.ranSinceIndex = true }
    }

    public func resealToStoreRecovery(_ recipient: RecoveryRecipient) async throws -> RecoveryKeyResealing {
        state.withLock { state in
            state.storeRecoveries.append(recipient)
            let local = state.machines.values.filter { $0.configuration.roaming == nil }
            return RecoveryKeyResealing(resealed: local.count, notResealed: [])
        }
    }

    func changing<T>(_ id: VirtualMachineID, _ body: (inout Machine) throws -> T) throws -> T {
        try state.withLock { state in
            guard var machine = state.machines[id] else { throw ServiceError.unknownMachine(id) }
            let result = try body(&machine)
            state.machines[id] = machine
            return result
        }
    }

    final class Checkpoint: RoamingCheckpointFiles {
        let owner: FakeRoamingBundles
        let disks: [RoamingDiskSize]
        let bytes: [String: Disk]
        let files: [String: Data]
        let hardware: MachineHardware
        let libtpmsProfile: String?
        private let closed = Mutex(false)

        init(
            owner: FakeRoamingBundles, disks: [RoamingDiskSize], bytes: [String: Disk], files: [String: Data],
            hardware: MachineHardware, libtpmsProfile: String?
        ) {
            self.owner = owner
            self.disks = disks
            self.bytes = bytes
            self.files = files
            self.hardware = hardware
            self.libtpmsProfile = libtpmsProfile
            owner.state.withLock { $0.openCheckpoints += 1 }
        }

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            guard let disk = bytes[disk] else { return nil }
            if disk.holes.contains(offset) { return nil }
            return Data(disk.bytes[Int(offset)..<Int(offset) + length])
        }

        func close() async {
            let first = closed.withLock { closed in
                defer { closed = true }
                return !closed
            }
            if first {
                owner.state.withLock { $0.openCheckpoints -= 1 }
            }
        }
    }

    final class Reception: RoamingReception {
        let owner: FakeRoamingBundles
        let arrival: RoamingArrival
        let seedMachine: Machine?
        private let staged: Mutex<(disks: [String: Disk], files: [String: Data])>

        init(owner: FakeRoamingBundles, arrival: RoamingArrival, seed: Machine?) {
            self.owner = owner
            self.arrival = arrival
            seedMachine = seed
            var disks: [String: Disk] = [:]
            for disk in arrival.manifest.disks {
                var staged = seed?.disks[disk.name] ?? Disk(bytes: Data())
                if staged.size < disk.size {
                    staged.bytes.append(Data(count: Int(disk.size - staged.size)))
                } else if staged.size > disk.size {
                    staged.bytes = staged.bytes.prefix(Int(disk.size))
                }
                disks[disk.name] = staged
            }
            staged = Mutex((disks, [:]))
        }

        var machine: VirtualMachineID { arrival.configuration.id }

        func seed(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            owner.state.withLock { $0.seedReads += 1 }
            guard let disk = seedMachine?.disks[disk], offset + UInt64(length) <= disk.size,
                !disk.holes.contains(offset)
            else { return nil }
            return Data(disk.bytes[Int(offset)..<Int(offset) + length])
        }

        func write(_ data: Data, disk: String, at offset: UInt64) async throws {
            let fails = owner.state.withLock { state in
                if let left = state.failReceiveAfterWrites {
                    if left == 0 { return true }
                    state.failReceiveAfterWrites = left - 1
                }
                state.chunksWritten += 1
                return false
            }
            if fails { throw CocoaError(.fileWriteOutOfSpace) }
            staged.withLock { staged in
                staged.disks[disk]?.bytes.replaceSubrange(Int(offset)..<Int(offset) + data.count, with: data)
                staged.disks[disk]?.holes.remove(offset)
            }
        }

        func zero(disk: String, at offset: UInt64, length: Int) async throws {
            staged.withLock { staged in
                staged.disks[disk]?.bytes.replaceSubrange(Int(offset)..<Int(offset) + length, with: Data(count: length))
                staged.disks[disk]?.holes.insert(offset)
            }
        }

        func setFile(_ name: String, _ data: Data) async throws {
            staged.withLock { $0.files[name] = data }
        }

        func commit(sequence: UInt64, saveBefore: Bool) async throws {
            let (disks, files) = staged.withLock { ($0.disks, $0.files) }
            owner.state.withLock { state in
                var machine = seedMachine ?? Machine(configuration: arrival.configuration, disks: [:])
                if let current = state.machines[arrival.configuration.id] {
                    machine = current
                }
                var configuration = arrival.configuration
                configuration.name = arrival.name ?? arrival.configuration.name
                configuration.roaming = arrival.roaming
                machine.configuration = configuration
                machine.disks = disks
                var kept = files
                kept[RoamingFileName.configuration] = nil
                machine.files = kept
                machine.snapshots.append(.received(sequence: sequence))
                if saveBefore { machine.savesBeforeReceive += 1 }
                machine.generationIDs += 1
                machine.libtpmsProfile = arrival.manifest.libtpmsProfile
                state.machines[configuration.id] = machine
            }
        }

        func discard() async {}
    }
}

public final class FakeRoamingSettings: RoamingSettings {
    private let state = Mutex((atShutdown: true, kept: 7, storeOffer: StoreRecoveryOffer?.none))

    public init(keptCheckpoints: Int = 7) {
        state.withLock { $0.kept = keptCheckpoints }
    }

    public var checkpointsAtShutdown: Bool { state.withLock { $0.atShutdown } }

    public func setCheckpointsAtShutdown(_ on: Bool) {
        state.withLock { $0.atShutdown = on }
    }

    public var keptCheckpoints: Int { state.withLock { $0.kept } }

    public var storeRecoveryOffer: StoreRecoveryOffer? { state.withLock { $0.storeOffer } }

    public func setStoreRecoveryOffer(_ offer: StoreRecoveryOffer?) {
        state.withLock { $0.storeOffer = offer }
    }
}
