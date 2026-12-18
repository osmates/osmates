import Foundation
import OSMatesDomain

// A roaming machine's local key protector and TPM state (ADR-0260 points 10, 12, 15 and 16): sealed to this Mac and the
// store's Macs and recovery recipient while it roams, its TPM state sealed with the newest epoch's key, both deleted by
// a park. A bundle whose `roaming` doesn't name this Mac is parked here.
extension MachineLibrary {
    // nil while the keychain doesn't answer, which leaves every roaming machine parked.
    public nonisolated func thisMac() -> String? {
        if let known = deviceID.withLock({ $0 }) { return known }
        guard let keys = try? deviceKeyStore.deviceKeys() else { return nil }
        let id = keys.deviceID.hexText
        deviceID.withLock { $0 = id }
        return id
    }

    public nonisolated func isParkedHere(_ machine: MachineConfiguration) -> Bool {
        machine.roaming?.isParked(on: thisMac()) ?? false
    }

    // The keys of each epoch its key protector holds; a machine with none gets one, unless a sealed state needs the one
    // that went.
    func roamingKeys(of machine: MachineConfiguration) async throws -> MachineKeys {
        let bundle = store.bundle(for: machine.id)
        if let json = try await storing({ try await store.keyProtector(in: bundle) }) {
            guard let keys = try openedKeys(json, of: machine.id) else {
                throw ServiceError.tpmKeyUnavailable(machine: machine.name)
            }
            return keys
        }
        guard !(try await storing { try await store.tpmFiles(in: bundle) }).hasSealedState else {
            throw ServiceError.tpmKeyUnavailable(machine: machine.name)
        }
        let keys = MachineKeys.make()
        let json = try sealKeyProtector(keys, of: machine.id, recovery: try recoveryRecipient())
        guard try await storing({ try await store.createKeyProtector(json, in: bundle) }) else {
            guard let made = try await storing({ try await store.keyProtector(in: bundle) }),
                let keys = try openedKeys(made, of: machine.id)
            else { throw ServiceError.tpmKeyUnavailable(machine: machine.name) }
            return keys
        }
        return keys
    }

    // Sealed to this Mac and `roaming`, the store's Macs and recovery recipient, or to this Mac's own recovery
    // recipient for a machine that no longer roams. The protector is written before the states are sealed again, so
    // that a stop between leaves states its keys open: each one an older epoch sealed, and each plain one, sealed
    // with the newest.
    func sealRoamingKeys(_ keys: MachineKeys, of machine: MachineConfiguration, to roaming: [KeyProtector.Recipient])
        async throws
    {
        let bundle = store.bundle(for: machine.id)
        // Version 3 before a state is sealed, as `tpmSeal(of:name:in:)` does at a start.
        if machine.hasTPM, machine.sealedTPM != true,
            try await storing({ try await store.tpmFiles(in: bundle) }).hasPermanentState
        {
            _ = try await updating(machine) { $0.sealedTPM = true }
        }
        let json = try sealKeyProtector(
            keys, of: machine.id, recovery: roaming.isEmpty ? try recoveryRecipient() : nil, others: roaming)
        try await storing { try await store.writeKeyProtector(json, in: bundle) }
        let newest = TPMSeal(keys.newest, machine: machine.id)
        let newestEpoch = keys.epochs.keys.max()
        for (epoch, data) in keys.epochs where epoch != newestEpoch {
            guard let key = MachineKey(data) else { continue }
            _ = try await storing {
                try await store.resealTPMState(in: bundle, from: TPMSeal(key, machine: machine.id), to: newest)
            }
        }
        try await storing { try await store.sealPlainTPMState(in: bundle, with: newest) }
    }

    // TCG's vTPM migration 4.2.7.1: the state the machine runs with and its key go; its snapshots' sealed states stay,
    // which the keys open again once the machine is back.
    func parkRoaming(_ machine: MachineConfiguration) async throws {
        let bundle = store.bundle(for: machine.id)
        try await storing { try await store.removeTPMState(in: bundle, everything: false) }
        try await storing { try await store.removeKeyProtectors(in: bundle) }
    }
}
