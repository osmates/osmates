import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A library of machines in memory, as roaming sees it: each disk's bytes with its holes, the small files, the local
// key protector's keys and recipients, the snapshots a checkpoint or a move takes, and the index, its mark and the
// disks' stamps as the library keeps them. A run noted with a chunk size marks the chunks the disks change, as the
// engine's worker does, and leaves its marks as it stops cleanly.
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
        // The disks as they were last synced.
        public var synced: [String: Disk]
        public var files: [String: Data]
        public var keys: MachineKeys?
        // The `kid`s the local key protector is sealed to, this Mac and its recovery recipient left out.
        public var recipients: [String] = []
        // The epoch whose tpmKey seals the TPM's state.
        public var tpmEpoch: UInt64?
        public var index: RoamingIndex?
        // The disks' file, which every change of their bytes replaces with a new one.
        public var stamp: UInt64 = 0
        public var isRunning = false
        public var isSuspended = false
        public var ranSinceIndex = false
        public var snapshots: [SnapshotOrigin] = []
        // Each snapshot's identifier, in the same order.
        public var snapshotIDs: [UUID] = []
        public var libtpmsProfile: String?
        public var savesBeforeReceive = 0
        public var generationIDs = 0
        // The marks of the run under way, and those the last run left at its stop. False misses every change.
        public var marks: DiskChanges?
        public var changes: DiskChanges?
        public var marksChanges = true

        public init(configuration: MachineConfiguration, disks: [String: Disk], files: [String: Data] = [:]) {
            self.configuration = configuration
            self.disks = disks
            synced = disks
            self.files = files
        }
    }

    struct State {
        var machines: [VirtualMachineID: Machine] = [:]
        var lastStamp: UInt64 = 0
        var openCheckpoints = 0
        var diskReads = 0
        var unread = 0
        var narrowed = 0
        var chunksWritten = 0
        var seedReads = 0
        var failReceiveAfterWrites: Int?
        var failsPark = false
        var storeRecoveries: [RecoveryRecipient] = []
        var lookup: (@Sendable () -> Void)?
        var events: [(VirtualMachineID, VirtualMachineEvent.Kind)] = []

        mutating func keep(_ changed: Machine) {
            var machine = changed
            if let was = machines[machine.configuration.id] {
                if was.disks != machine.disks {
                    lastStamp += 1
                    machine.stamp = lastStamp
                    if machine.marksChanges {
                        machine.marks = machine.marks.map { Self.mark($0, from: was.disks, to: machine.disks) }
                    }
                }
                if was.isRunning, !machine.isRunning, var marks = machine.marks {
                    let stamps = Self.stamps(of: machine)
                    for index in marks.disks.indices {
                        marks.disks[index].stamp = stamps.first { $0.name == marks.disks[index].name }
                    }
                    machine.changes = marks
                    machine.marks = nil
                }
            }
            machines[machine.configuration.id] = machine
        }

        // Each chunk whose bytes or hole changed.
        static func mark(_ marks: DiskChanges, from was: [String: Disk], to now: [String: Disk]) -> DiskChanges {
            var marks = marks
            let size = marks.chunkSize
            for index in marks.disks.indices {
                let name = marks.disks[index].name
                let (old, new) = (was[name] ?? Disk(bytes: Data()), now[name] ?? Disk(bytes: Data()))
                for offset in stride(from: 0, to: max(old.bytes.count, new.bytes.count), by: size) {
                    let range = offset..<offset + size
                    let differs =
                        old.bytes[clamped(range, old.bytes)] != new.bytes[clamped(range, new.bytes)]
                        || old.holes.contains(UInt64(offset)) != new.holes.contains(UInt64(offset))
                    if differs {
                        marks.disks[index].marks.mark(UInt64(offset)..<UInt64(offset + size), chunkSize: size)
                    }
                }
            }
            return marks
        }

        private static func clamped(_ range: Range<Int>, _ bytes: Data) -> Range<Int> {
            min(range.lowerBound, bytes.count)..<min(range.upperBound, bytes.count)
        }

        func stamps(of id: VirtualMachineID) -> [RoamingDiskStamp]? {
            machines[id].map(Self.stamps)
        }

        static func stamps(of machine: Machine) -> [RoamingDiskStamp] {
            machine.disks.keys.sorted().map { name in
                RoamingDiskStamp(
                    name: name, size: machine.disks[name]?.size ?? 0, file: machine.stamp, modified: 0, changed: 0,
                    generation: 1)
            }
        }
    }

    final class Shared: Sendable {
        private let state = Mutex(State())

        func withLock<T: Sendable>(_ body: (inout State) throws -> T) rethrows -> T {
            try state.withLock { try body(&$0) }
        }

        func changing<T: Sendable>(_ id: VirtualMachineID, _ body: (inout Machine) throws -> T) throws -> T {
            try withLock { state in
                guard var machine = state.machines[id] else { throw ServiceError.unknownMachine(id) }
                let result = try body(&machine)
                state.keep(machine)
                return result
            }
        }
    }

    private struct IndexFiles: RoamingIndexFiles {
        let state: Shared

        func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
            try state.changing(machine) { $0.index }
        }

        func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
            try state.changing(machine) { machine in
                machine.index = index
                if index == nil { machine.changes = nil }
            }
        }

        func hasRun(_ machine: VirtualMachineID) async -> Bool {
            state.withLock { $0.machines[machine]?.ranSinceIndex ?? false }
        }

        func setRun(_ ran: Bool, of machine: VirtualMachineID) async throws {
            try state.changing(machine) { $0.ranSinceIndex = ran }
        }

        func synchronizeDisks(of machine: VirtualMachineID) async throws {
            try state.changing(machine) { $0.synced = $0.disks }
        }

        func stamps(of machine: VirtualMachineID) async -> [RoamingDiskStamp]? {
            state.withLock { $0.stamps(of: machine) }
        }

        func changes(of machine: VirtualMachineID) async -> DiskChanges? {
            state.withLock { $0.machines[machine]?.changes }
        }

        func removeChanges(of machine: VirtualMachineID) async throws {
            try state.changing(machine) { $0.changes = nil }
        }
    }

    let state = Shared()
    let indexes: RoamingIndexes

    public init() {
        indexes = RoamingIndexes(files: IndexFiles(state: state))
    }

    public func add(_ machine: Machine) {
        state.withLock { $0.machines[machine.configuration.id] = machine }
    }

    public func machine(_ id: VirtualMachineID) -> Machine? {
        state.withLock { $0.machines[id] }
    }

    // A change of the disks' bytes gives them a new stamp; one set here stands.
    public func change(_ id: VirtualMachineID, _ body: (inout Machine) -> Void) {
        state.withLock { state in
            guard var machine = state.machines[id] else { return }
            let stamp = machine.stamp
            body(&machine)
            let set = machine.stamp != stamp
            state.keep(machine)
            if set { state.machines[id]?.stamp = machine.stamp }
        }
    }

    // The end of a run; one turned off by force leaves no marks.
    public func stop(_ id: VirtualMachineID, cleanly: Bool) {
        change(id) { machine in
            if !cleanly { machine.marks = nil }
            machine.isRunning = false
        }
    }

    // A change of the disks that the run's marks miss.
    public func changeUnmarked(_ id: VirtualMachineID, _ body: (inout Machine) -> Void) {
        change(id) { machine in
            machine.marksChanges = false
            body(&machine)
        }
        change(id) { $0.marksChanges = true }
    }

    public func remove(_ id: VirtualMachineID) {
        _ = state.withLock { $0.machines.removeValue(forKey: id) }
    }

    public var machines: [Machine] {
        state.withLock { Array($0.machines.values) }
    }

    public var openCheckpoints: Int { state.withLock { $0.openCheckpoints } }
    // Reads of a checkpoint's disks, and the checkpoints that took their index's chunks and read none.
    public var diskReads: Int { state.withLock { $0.diskReads } }
    public var unreadCheckpoints: Int { state.withLock { $0.unread } }
    // The checkpoints the engine's marks narrowed, which read some of the disks' chunks and not all.
    public var narrowedCheckpoints: Int { state.withLock { $0.narrowed } }
    public var chunksWritten: Int { state.withLock { $0.chunksWritten } }
    public var seedReads: Int { state.withLock { $0.seedReads } }
    // Each store's recovery recipient the machines that don't roam were sealed to again.
    public var storeRecoveries: [RecoveryRecipient] { state.withLock { $0.storeRecoveries } }
    public var events: [(VirtualMachineID, VirtualMachineEvent.Kind)] { state.withLock { $0.events } }

    // A reception whose volume fills after this many chunk writes.
    public func failReceive(afterWrites count: Int?) {
        state.withLock { $0.failReceiveAfterWrites = count }
    }

    // The next park stops once its pointer is written.
    public func failPark() {
        state.withLock { $0.failsPark = true }
    }

    public func machine(named name: String) async throws -> RoamingBundle {
        guard let machine = state.withLock({ $0.machines.values.first { $0.configuration.name == name } }) else {
            throw ServiceError.noSuchMachine(name)
        }
        return Self.bundle(machine)
    }

    // Run once, before the next look for a roaming machine's bundle: what another request does meanwhile.
    public func beforeLookup(run: @escaping @Sendable () -> Void) {
        state.withLock { $0.lookup = run }
    }

    public func machine(roamingID: String) async -> RoamingBundle? {
        state.withLock { state in
            defer { state.lookup = nil }
            return state.lookup
        }?()
        return state.withLock { $0.machines.values.first { $0.configuration.roaming?.roamingID == roamingID } }.map(
            Self.bundle)
    }

    public func machines(roamingThrough store: String) async -> [RoamingBundle] {
        state.withLock { $0.machines.values.filter { $0.configuration.roaming?.store == store } }.map(Self.bundle)
    }

    static func bundle(_ machine: Machine) -> RoamingBundle {
        RoamingBundle(
            configuration: machine.configuration, isRunning: machine.isRunning, isSuspended: machine.isSuspended)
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
        let snapshot = UUID()
        let taken = try changing(machine) { machine in
            machine.snapshots.append(.checkpoint(sequence: sequence))
            machine.snapshotIDs.append(snapshot)
            return machine
        }
        indexes.noteCheckpoint(of: machine, isExact: !taken.isRunning && !taken.isSuspended)
        let stamps = state.withLock { $0.stamps(of: machine) }
        let unchanged = await indexes.noteSnapshot(of: machine, stamps: stamps)
        let changes =
            taken.isRunning ? taken.marks : await indexes.changes(standingFor: machine, stamps: stamps)
        var settings = taken.configuration.forCheckpoint()
        settings.roaming = nil
        var files = taken.files
        files[RoamingFileName.configuration] = try settings.encoded()
        let configuration = taken.configuration
        return Checkpoint(
            owner: self, machine: machine, snapshot: snapshot,
            disks: taken.disks.keys.sorted().map { RoamingDiskSize(name: $0, size: taken.disks[$0]?.size ?? 0) },
            bytes: taken.disks, files: files,
            hardware: MachineHardware(
                cpuCount: configuration.cpuCount, memorySize: configuration.memorySize,
                diskSize: configuration.diskSize, display: configuration.display),
            libtpmsProfile: taken.libtpmsProfile, unchanged: unchanged, changes: changes)
    }

    public func receive(_ checkpoint: RoamingArrival, into machine: VirtualMachineID?) async throws
        -> any RoamingReception
    {
        let seed = machine.flatMap { id in state.withLock { $0.machines[id] } }
        if let machine, seed == nil { throw ServiceError.unknownMachine(machine) }
        if seed == nil, state.withLock({ $0.machines[checkpoint.configuration.id] != nil }) {
            throw ServiceError.machineIdentifierInUse(machine: checkpoint.configuration.name, running: "")
        }
        if seed == nil {
            var made = Machine(configuration: checkpoint.configuration, disks: [:])
            made.configuration.name = checkpoint.name ?? checkpoint.configuration.name
            made.configuration.roaming = checkpoint.roaming
            add(made)
        }
        var seedIndex: RoamingIndex?
        if let id = seed?.configuration.id {
            seedIndex = await indexes.index(standingFor: id, stamps: state.withLock { $0.stamps(of: id) })
        }
        return Reception(owner: self, arrival: checkpoint, seed: seed, seedIndex: seedIndex)
    }

    public func park(_ machine: VirtualMachineID, roaming: MachineRoaming) async throws {
        let fails = state.withLock { state in
            defer { state.failsPark = false }
            return state.failsPark
        }
        if fails { throw ServiceError.storageFailed("osmatesd stopped") }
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
        try await indexes.setIndex(index, of: machine)
    }

    // A run that marks the chunks it changes as the engine does, when `chunkSize` is given.
    public func noteRun(_ machine: VirtualMachineID, marking chunkSize: Int?) async throws -> DiskChanges? {
        guard let chunkSize else {
            try await indexes.noteChange(of: machine)
            return nil
        }
        let changes = try await indexes.noteStart(of: machine, chunkSize: chunkSize)
        try changing(machine) { $0.marks = changes }
        return changes
    }

    public func noteRun(_ machine: VirtualMachineID) async throws {
        _ = try await noteRun(machine, marking: nil)
    }

    public func resealToStoreRecovery(_ used: StoreRecoveryRecipient) async throws -> RecoveryKeyResealing {
        state.withLock { state in
            state.storeRecoveries.append(used.recipient)
            let local = state.machines.values.filter { $0.configuration.roaming == nil }
            return RecoveryKeyResealing(resealed: local.count, notResealed: [])
        }
    }

    public func note(_ event: VirtualMachineEvent.Kind, of machine: VirtualMachineID) async {
        state.withLock { $0.events.append((machine, event)) }
    }

    func changing<T: Sendable>(_ id: VirtualMachineID, _ body: (inout Machine) throws -> T) throws -> T {
        try state.changing(id, body)
    }

    public func discardCheckpoint(_ snapshot: UUID, of machine: VirtualMachineID) async {
        _ = try? changing(machine) { machine in
            guard let index = machine.snapshotIDs.firstIndex(of: snapshot),
                case .checkpoint = machine.snapshots[index]
            else { return }
            machine.snapshots.remove(at: index)
            machine.snapshotIDs.remove(at: index)
        }
    }

    final class Checkpoint: RoamingCheckpointFiles {
        let owner: FakeRoamingBundles
        let machine: VirtualMachineID
        let snapshot: UUID
        let disks: [RoamingDiskSize]
        let bytes: [String: Disk]
        let files: [String: Data]
        let hardware: MachineHardware
        let libtpmsProfile: String?
        let unchanged: RoamingIndex?
        let changes: DiskChanges?
        private let closed = Mutex((closed: false, reads: 0))

        init(
            owner: FakeRoamingBundles, machine: VirtualMachineID, snapshot: UUID, disks: [RoamingDiskSize],
            bytes: [String: Disk], files: [String: Data], hardware: MachineHardware, libtpmsProfile: String?,
            unchanged: RoamingIndex?, changes: DiskChanges?
        ) {
            self.owner = owner
            self.machine = machine
            self.snapshot = snapshot
            self.disks = disks
            self.bytes = bytes
            self.files = files
            self.hardware = hardware
            self.libtpmsProfile = libtpmsProfile
            self.unchanged = unchanged
            self.changes = changes
            owner.state.withLock { $0.openCheckpoints += 1 }
        }

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            owner.state.withLock { $0.diskReads += 1 }
            closed.withLock { $0.reads += 1 }
            guard let disk = bytes[disk] else { return nil }
            if disk.holes.contains(offset) { return nil }
            return Data(disk.bytes[Int(offset)..<Int(offset) + length])
        }

        func close() async {
            let (first, reads) = closed.withLock { closed in
                defer { closed.closed = true }
                return (!closed.closed, closed.reads)
            }
            if first {
                let unread = unchanged != nil && reads == 0
                let chunks = changes.map { changes in
                    disks.reduce(0) { $0 + ChunkMarks.count(size: $1.size, chunkSize: changes.chunkSize) }
                }
                let narrowed = unchanged == nil && chunks.map { reads < $0 } == true
                owner.state.withLock { state in
                    state.openCheckpoints -= 1
                    if unread { state.unread += 1 }
                    if narrowed { state.narrowed += 1 }
                }
            }
        }

        func discard() async {
            await close()
            await owner.discardCheckpoint(snapshot, of: machine)
        }
    }

    final class Reception: RoamingReception {
        let owner: FakeRoamingBundles
        let arrival: RoamingArrival
        let seedMachine: Machine?
        let seedIndex: RoamingIndex?
        private let staged: Mutex<(disks: [String: Disk], files: [String: Data])>

        init(owner: FakeRoamingBundles, arrival: RoamingArrival, seed: Machine?, seedIndex: RoamingIndex?) {
            self.owner = owner
            self.arrival = arrival
            seedMachine = seed
            self.seedIndex = seedIndex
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
            try await owner.indexes.replaceDisks(of: machine) {
                try owner.changing(machine) { machine in
                    var configuration = arrival.configuration
                    configuration.name = arrival.name ?? arrival.configuration.name
                    configuration.roaming = arrival.roaming
                    machine.configuration = configuration
                    machine.disks = disks
                    var kept = files
                    kept[RoamingFileName.configuration] = nil
                    machine.files = kept
                    machine.snapshots.append(.received(sequence: sequence))
                    machine.snapshotIDs.append(UUID())
                    if saveBefore { machine.savesBeforeReceive += 1 }
                    machine.generationIDs += 1
                    machine.libtpmsProfile = arrival.manifest.libtpmsProfile
                }
            }
        }

        // A bundle it made goes with it.
        func discard() async {
            if seedMachine == nil { owner.remove(machine) }
        }
    }
}

public final class FakeRoamingSettings: RoamingSettings {
    private let state = Mutex((atShutdown: true, kept: 7, storeOffer: KeptStoreRecoveryOffer?.none))
    // Counted before the answer goes back, so a test knows a shutdown was looked at.
    public let shutdownReads = CountWatch()

    public init(keptCheckpoints: Int = 7) {
        state.withLock { $0.kept = keptCheckpoints }
    }

    public var checkpointsAtShutdown: Bool {
        defer { shutdownReads.add() }
        return state.withLock { $0.atShutdown }
    }

    public func setCheckpointsAtShutdown(_ on: Bool) {
        state.withLock { $0.atShutdown = on }
    }

    public var keptCheckpoints: Int { state.withLock { $0.kept } }

    public var storeRecoveryOffer: KeptStoreRecoveryOffer? { state.withLock { $0.storeOffer } }

    public func setStoreRecoveryOffer(_ offer: KeptStoreRecoveryOffer?) {
        state.withLock { $0.storeOffer = offer }
    }
}
