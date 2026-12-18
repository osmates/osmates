import Foundation
import OSMatesDomain

// A roaming machine's bundle as roaming changes it (ADR-0260 points 8 to 10 and 16): a checkpoint's snapshot, a new
// bundle that arrives parked, a received snapshot made its state, `roaming` and a park. Each runs in the machine's
// settings turn but the checkpoint, whose snapshot takes the machine's own turns.
extension VirtualMachineSupervisor {
    // A run, a revert or a disk growth leaves the bundle other than the checkpoint its index describes (point 18). An
    // osmatesd that roaming doesn't follow yet can't mark it, so it refuses.
    func noteRoamingRun(of machine: MachineConfiguration) async throws {
        guard machine.roaming != nil else { return }
        guard let roamingRuns else { throw ServiceError.roaming(.parked(machine: machine.name)) }
        try await roamingRuns.noteRun(of: machine)
    }

    func beginRoamingChange(_ id: VirtualMachineID) {
        roamingChanges[id, default: 0] += 1
    }

    func endRoamingChange(_ id: VirtualMachineID) {
        roamingChanges[id] = roamingChanges[id].flatMap { $0 > 1 ? $0 - 1 : nil }
    }

    // Running from before a start's gate until its record shows it.
    func isRoamingActive(_ id: VirtualMachineID) -> Bool {
        isActive(id) || roamingChanges[id] != nil
    }

    public func roamingState(of id: VirtualMachineID) async -> (running: Bool, suspended: Bool)? {
        guard let machine = await library.machine(id: id) else { return nil }
        let suspended = await isSuspended(machine)
        return (isRoamingActive(id), suspended)
    }

    // A running machine's disks are taken as a clone of it takes them (ADR-0033 point 2). The bundle may be parked
    // while `roam enable` sends its first checkpoint. `stopped` hears, with the run count read in the same step,
    // whether nothing runs or changes the disks as the snapshot is taken.
    func takeCheckpoint(of id: VirtualMachineID, sequence: UInt64, stopped: @Sendable (Bool) -> Void) async throws
        -> (machine: MachineConfiguration, snapshot: SnapshotRecord)
    {
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        try refuseWhileBusy(id, name: machine.name)
        if machine.isTemplate {
            throw ServiceError.machineIsTemplate(machine.name)
        }
        if !isActive(id) {
            try await refuseHeldElsewhere(machine)
        }
        try await library.checkRoom(.snapshot, for: machine)
        let suspended = await isSuspended(machine)
        try refuseWhileBusy(id, name: machine.name)
        stopped(!isRoamingActive(id) && !suspended)
        let snapshot = try await snapshot(
            of: machine, origin: .checkpoint(sequence: sequence), named: nil, includingMemory: false)
        return (machine, snapshot)
    }

    // Parked, with its settings and empty disks, after the checks a creation's identity and names get: an identifier a
    // machine or a creation holds, and a name or host name in use, are refused, and a Keychain item a delete left
    // under the identifier goes first (ADR-0260 point 8 step 4).
    func arriveParked(_ configuration: MachineConfiguration, _ create: @Sendable () async throws -> Void) async throws {
        let id = configuration.id
        let machine = try await library.machines().first { $0.id == id }
        let creation = try await library.creations().first { $0.id == id }
        if let holder = machine?.name ?? creation?.name {
            throw ServiceError.machineIdentifierInUse(machine: configuration.name, running: holder)
        }
        let names = MachineNames(name: configuration.name, hostName: configuration.hostName)
        try await library.reserve(names)
        do {
            try? library.secrets.removeSecret(for: id.description)
            try await create()
        } catch {
            await library.releaseNames(names)
            throw error
        }
        await library.releaseNames(names)
        await library.joinedLibrary(configuration)
        append(.created, for: id, name: configuration.name, configuration: configuration)
    }

    func updateRoaming(of id: VirtualMachineID, _ change: @Sendable (inout MachineConfiguration) -> Void) async throws
        -> MachineConfiguration
    {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        let changed = try await library.updating(machine, change)
        if changed != machine {
            append(.settingsChanged, for: id, name: changed.name)
        }
        return changed
    }

    func roamingKeys(of id: VirtualMachineID) async throws -> MachineKeys {
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        return try await library.roamingKeys(of: machine)
    }

    func sealRoamingKeys(_ keys: MachineKeys, of id: VirtualMachineID, to recipients: [KeyProtector.Recipient])
        async throws
    {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        try await library.sealRoamingKeys(keys, of: machine, to: recipients)
    }

    // Its TPM's state and key protector go, then `roaming` names no Mac; nothing starts it meanwhile, since the park
    // holds it.
    func parkRoaming(_ id: VirtualMachineID, roaming: MachineRoaming) async throws {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        try refuseWhileBusy(id, name: machine.name)
        guard !isRoamingActive(id), !(await isSuspended(machine)) else {
            throw ServiceError.invalidInput("Shut down \(machine.name) before parking it.")
        }
        // A stop between leaves a bundle that still names this Mac, whose park goes on from the store's pointer.
        try await library.parkRoaming(machine)
        let parked = try await library.updating(machine) { $0.roaming = roaming }
        append(.settingsChanged, for: id, name: parked.name)
    }

    // Committed, then made the parked bundle's state as a revert does, with a new VM Generation ID on the engine and the
    // settings that travel; saved first only when the bundle ran past its last checkpoint. The guest hears of no
    // revert: it goes on from where the other Mac left it (ADR-0260 point 8 steps 5 to 7).
    func receiveCheckpoint(
        _ id: VirtualMachineID, snapshot: SnapshotRecord, saveBefore: Bool, travelled: MachineConfiguration,
        commit: @Sendable () async throws -> Void
    ) async throws -> MachineConfiguration {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { throw ServiceError.unknownMachine(id) }
        try refuseWhileBusy(id, name: machine.name)
        guard !isActive(id), !(await isSuspended(machine)) else {
            throw ServiceError.invalidInput("Shut down \(machine.name) before moving the machine here.")
        }
        try await refuseHeldElsewhere(machine)
        if saveBefore {
            _ = try await self.snapshot(
                of: machine, origin: .beforeRevert(target: snapshot.name, undoing: nil), named: nil,
                includingMemory: false)
        }
        try await commit()
        reverting.insert(id)
        await library.beginRevert(to: snapshot)
        let reverted: MachineConfiguration
        do {
            reverted = try await library.revert(machine, to: snapshot)
        } catch {
            reverting.remove(id)
            await library.endRevert(to: snapshot)
            throw error
        }
        reverting.remove(id)
        await library.endRevert(to: snapshot)
        let received = reverted.receiving(travelled)
        let updated = try await library.updating(reverted) { $0 = received }
        await discardRenderCaches(of: id, deleted: false)
        forgetLayout(of: id)
        countLayout(of: updated)
        append(.snapshotsChanged, for: id, name: updated.name)
        append(.settingsChanged, for: id, name: updated.name)
        return updated
    }
}
