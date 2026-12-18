import Foundation
import OSMatesDomain
import Synchronization

// The library's machines as roaming sees them (ADR-0260 points 8 to 10, 13 and 16 to 18): through the supervisor, which
// changes a bundle in the machine's turn, and the bundle's files. A bundle without the mark of a run is still the
// checkpoint its index describes: the mark goes only once the index of a checkpoint of the stopped machine, or of one
// received, is written, unless a run, a revert or a disk growth came between.
public struct LibraryRoamingBundles: RoamingBundles {
    private let supervisor: VirtualMachineSupervisor
    private let files: any RoamingBundleFiles
    // What this build's libtpms writes, which a checkpoint of a machine with a TPM names.
    private let libtpmsProfile: String?
    private let runs = Runs()

    // The runs noted of each machine, and their count when the checkpoint whose index may clear its mark began; lost
    // with osmatesd, which leaves the mark.
    private final class Runs: Sendable {
        private let state = Mutex<(noted: [VirtualMachineID: Int], due: [VirtualMachineID: Int])>(([:], [:]))

        func due(_ machine: VirtualMachineID, _ isDue: Bool) {
            state.withLock { $0.due[machine] = isDue ? $0.noted[machine, default: 0] : nil }
        }

        func note(_ machine: VirtualMachineID) {
            state.withLock { $0.noted[machine, default: 0] += 1 }
        }

        func take(_ machine: VirtualMachineID) -> Int? {
            state.withLock { $0.due.removeValue(forKey: machine) }
        }

        func noted(_ machine: VirtualMachineID) -> Int {
            state.withLock { $0.noted[machine, default: 0] }
        }
    }

    public init(supervisor: VirtualMachineSupervisor, files: any RoamingBundleFiles, libtpmsProfile: String?) {
        self.supervisor = supervisor
        self.files = files
        self.libtpmsProfile = libtpmsProfile
    }

    private var library: MachineLibrary { supervisor.library }

    public func machine(named name: String) async throws -> RoamingBundle {
        try await bundle(library.machine(named: name))
    }

    public func machine(roamingID: String) async -> RoamingBundle? {
        guard let machine = try? await library.machines().first(where: { $0.roaming?.roamingID == roamingID }) else {
            return nil
        }
        return await bundle(machine)
    }

    private func bundle(_ machine: MachineConfiguration) async -> RoamingBundle {
        let state = await supervisor.roamingState(of: machine.id)
        return RoamingBundle(
            configuration: machine, isRunning: state?.running ?? false, isSuspended: state?.suspended ?? false,
            ranSinceIndex: await files.hasRun(machine.id))
    }

    public func setRoaming(_ roaming: MachineRoaming?, of machine: VirtualMachineID) async throws {
        _ = try await supervisor.updateRoaming(of: machine) { $0.roaming = roaming }
    }

    public func machineKeys(of machine: VirtualMachineID) async throws -> MachineKeys {
        try await supervisor.roamingKeys(of: machine)
    }

    public func sealKeys(_ keys: MachineKeys, of machine: VirtualMachineID, to recipients: [KeyProtector.Recipient])
        async throws
    {
        try await supervisor.sealRoamingKeys(keys, of: machine, to: recipients)
    }

    // A TPM's state travels sealed, never as an earlier build left it plain.
    public func checkpoint(_ machine: VirtualMachineID, sequence: UInt64) async throws -> any RoamingCheckpointFiles {
        let runs = runs
        let (configuration, snapshot) = try await supervisor.takeCheckpoint(of: machine, sequence: sequence) {
            runs.due(machine, $0)
        }
        let opened = try await files.open(snapshot.id, of: machine)
        var small = opened.files
        if let state = small[RoamingFileName.tpmState], TPMStateFile.version(of: state) != 2 {
            await opened.close()
            throw ServiceError.invalidInput(
                "\(configuration.name)'s TPM state isn't sealed yet: start it and shut it down once, then try again.")
        }
        do {
            small[RoamingFileName.configuration] = try configuration.forImage().encoded()
        } catch {
            await opened.close()
            throw ServiceError.storageFailed(String(describing: error))
        }
        return Checkpoint(
            opened: opened, files: small, hardware: snapshot.hardware,
            libtpmsProfile: configuration.hasTPM ? libtpmsProfile : nil)
    }

    private struct Checkpoint: RoamingCheckpointFiles {
        let opened: any OpenedRoamingSnapshot
        let files: [String: Data]
        let hardware: MachineHardware
        let libtpmsProfile: String?

        var disks: [RoamingDiskSize] { opened.disks }

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            try await opened.read(disk: disk, at: offset, length: length)
        }

        func close() async {
            await opened.close()
        }
    }

    // A new bundle arrives parked, under the name given or the manifest's, a Windows machine's with `sealedTPM` from the
    // start; one the library has gets `sealedTPM` before its state arrives, so a stop between never gives it a new
    // TPM (point 16).
    public func receive(_ arrival: RoamingArrival, into machine: VirtualMachineID?) async throws
        -> any RoamingReception
    {
        let disks = arrival.manifest.disks.map { RoamingDiskSize(name: $0.name, size: $0.size) }
        let configuration: MachineConfiguration
        let created = machine == nil
        if let machine {
            guard let found = await library.machine(id: machine) else { throw ServiceError.unknownMachine(machine) }
            configuration =
                found.hasTPM ? try await supervisor.updateRoaming(of: machine) { $0.sealedTPM = true } : found
        } else {
            var arrived = arrival.configuration
            if let name = arrival.name {
                let names = try await library.names(name, hostName: nil, system: arrived.operatingSystem)
                arrived.name = names.name
                arrived.hostName = names.hostName
            }
            arrived.roaming = arrival.roaming
            arrived.sealedTPM = arrived.hasTPM ? true : nil
            let made = arrived
            try await supervisor.arriveParked(made) {
                try await files.createBundle(made, disks: disks, volume: arrival.volume)
            }
            configuration = made
        }
        let snapshot = try await library.newSnapshot(
            named: nil, origin: .received(sequence: arrival.manifest.sequence), hardware: arrival.manifest.hardware,
            includingMemory: false)
        let reception = Reception(
            supervisor: supervisor, files: files, runs: runs, machine: configuration.id, name: configuration.name,
            created: created, snapshot: snapshot, staged: nil, travelled: arrival.configuration)
        do {
            var staged = reception
            staged.staged = try await files.stage(snapshot.id, of: configuration.id, disks: disks)
            return staged
        } catch {
            await reception.discard()
            throw error
        }
    }

    // A bundle it made goes with it when it is discarded, so that no empty parked machine stays behind.
    private struct Reception: RoamingReception {
        let supervisor: VirtualMachineSupervisor
        let files: any RoamingBundleFiles
        let runs: Runs
        let machine: VirtualMachineID
        let name: String
        let created: Bool
        let snapshot: SnapshotRecord
        var staged: (any StagedRoamingSnapshot)?
        let travelled: MachineConfiguration

        private var received: any StagedRoamingSnapshot {
            get throws {
                guard let staged else { throw ServiceError.invalidInput("\(name)'s checkpoint isn't staged.") }
                return staged
            }
        }

        func seed(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            try await received.read(disk: disk, at: offset, length: length)
        }

        func write(_ data: Data, disk: String, at offset: UInt64) async throws {
            try await received.write(data, disk: disk, at: offset)
        }

        func zero(disk: String, at offset: UInt64, length: Int) async throws {
            try await received.zero(disk: disk, at: offset, length: length)
        }

        func setFile(_ name: String, _ data: Data) async throws {
            try await received.setFile(name, data)
        }

        func commit(sequence: UInt64, saveBefore: Bool) async throws {
            try await received.synchronize()
            let library = supervisor.library
            let (snapshot, machine) = (snapshot, machine)
            _ = try await supervisor.receiveCheckpoint(
                machine, snapshot: snapshot, saveBefore: saveBefore, travelled: travelled
            ) {
                guard let configuration = await library.machine(id: machine) else {
                    throw ServiceError.unknownMachine(machine)
                }
                try await library.commitSnapshot(snapshot, of: configuration)
            }
            runs.due(machine, true)
        }

        func discard() async {
            guard let configuration = await supervisor.library.machine(id: machine) else { return }
            if created {
                try? await supervisor.deleteMachine(named: configuration.name)
            } else {
                await supervisor.library.discardStagedSnapshot(snapshot, of: configuration)
            }
        }
    }

    public func park(_ machine: VirtualMachineID, roaming: MachineRoaming) async throws {
        try await supervisor.parkRoaming(machine, roaming: roaming)
    }

    public func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
        try await files.index(of: machine)
    }

    public func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        try await files.setIndex(index, of: machine)
        guard index != nil, let due = runs.take(machine), due == runs.noted(machine) else { return }
        try await files.setRun(false, of: machine)
        // A run noted while the mark went keeps it.
        if runs.noted(machine) != due {
            try await files.setRun(true, of: machine)
        }
    }

    public func noteRun(_ machine: VirtualMachineID) async throws {
        runs.note(machine)
        try await files.setRun(true, of: machine)
    }

    public func resealToStoreRecovery(_ recipient: RecoveryRecipient) async throws -> RecoveryKeyResealing {
        try await library.resealToStoreRecovery(recipient)
    }
}
