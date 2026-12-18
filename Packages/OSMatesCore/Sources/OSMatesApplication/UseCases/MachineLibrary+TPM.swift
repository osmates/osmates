import CryptoKit
import Foundation
import OSMatesDomain

// Each machine with a TPM has a machine key, sealed in its bundle's key-protector.json to this Mac's device keys and
// to the recovery recipient that covers it, and osmatesd opens it for the machine's worker (ADR-0260 points 15 to 17).
extension MachineLibrary {
    // The seal of the TPM whose state `bundle`'s tpm folder holds, a library machine's or a creation's: the key its
    // protector holds, made with the protector at the first start. A version 2 machine's plain state is sealed after its
    // configuration says so, and a sealed state that went missing is never made anew.
    public func tpmSeal(of id: VirtualMachineID, name: String, in bundle: MachineBundle) async throws -> TPMSeal {
        let files = try await storing { try await store.tpmFiles(in: bundle) }
        if let current = await machine(id: id) {
            // Before any key protector is made, which would leave the snapshots' sealed states unopened.
            if current.sealedTPM == true, !files.hasPermanentState {
                throw ServiceError.tpmStateMissing(machine: name)
            }
            // Version 3 before the protector, so that an earlier release never reads a sealed state as damaged.
            if current.sealedTPM != files.hasPermanentState {
                _ = try await updating(current) { $0.sealedTPM = files.hasPermanentState }
            }
        }
        let seal: TPMSeal
        if let json = try await storing({ try await store.keyProtector(in: bundle) }) {
            seal = try openKeyProtector(json, of: id, name: name)
        } else {
            guard !files.hasSealedState else { throw ServiceError.tpmKeyUnavailable(machine: name) }
            seal = try await makeKeyProtector(of: id, name: name, in: bundle)
        }
        if files.plain > 0 {
            try await storing { try await store.sealPlainTPMState(in: bundle, with: seal) }
            offerRecoveryKey(.firstSealing)
        }
        return seal
    }

    // A library machine's bundle, or a creation's staging bundle, whose tpm folder is the spec's; otherwise a spec
    // file's TPM folder alone, which holds its key protector, whatever its name (ADR-0260 point 16).
    public nonisolated func tpmBundle(of id: VirtualMachineID, state: URL) -> MachineBundle {
        [store.bundle(for: id), store.stagingBundle(for: id)].first {
            $0.tpmState.standardizedFileURL.path == state.standardizedFileURL.path
        } ?? MachineBundle(tpmFolder: state)
    }

    // A stopped machine's TPM is let start on this Mac (ADR-0260 point 16). The recovery key that covers it adds this
    // Mac to its key protector, whose key must open the state it seals, or opens the one a new TPM replaced, whose
    // snapshots' states are sealed again with the current key. A new TPM keeps a key this Mac opens and makes another
    // where it can't, keeping the old protector for the recovery key; the machine's state and saved memory go.
    public func authorize(_ machine: MachineConfiguration, with authorization: TPMAuthorization, recoveryKey: Data?)
        async throws
    {
        guard machine.hasTPM, machine.templateSince == nil else {
            throw ServiceError.invalidInput("\(machine.name) has no TPM.")
        }
        // A roaming machine's keys come from its store, sealed to its Mac at each move (ADR-0260 points 10 and 16).
        if let roaming = machine.roaming {
            guard roaming.mac == (try deviceKeys().deviceID.hexText) else {
                throw ServiceError.roaming(.parked(machine: machine.name))
            }
            throw ServiceError.invalidInput(
                "\(machine.name) roams: its TPM's keys come from its store, not from a recovery key or a new TPM.")
        }
        let bundle = store.bundle(for: machine.id)
        let json = try await storing { try await store.keyProtector(in: bundle) }
        switch authorization {
        case .recoveryKey:
            guard let recoveryKey, let key = RecoveryKey(recoveryKey) else {
                throw ServiceError.invalidInput("A recovery key is 32 bytes.")
            }
            if let keys = recoveredKeys(json, of: machine.id, with: key) {
                if let state = try await storing({ try await store.permanentTPMState(in: bundle) }) {
                    let seal = TPMSeal(keys.newest, machine: machine.id)
                    guard (try? TPMStateFile.opened(state, named: TPMStateFile.permanentName, with: seal)) != nil else {
                        throw ServiceError.recoveryKeyRefused(machine: machine.name)
                    }
                }
                let recovery = try recoveryRecipient() ?? RecoveryRecipient(key)
                let resealed = try sealKeyProtector(keys, of: machine.id, recovery: recovery)
                try await storing { try await store.writeKeyProtector(resealed, in: bundle) }
            } else if let current = try json.flatMap({ try openedKeys($0, of: machine.id) }),
                let old = recoveredKeys(
                    try await storing({ try await store.replacedKeyProtector(in: bundle) }), of: machine.id, with: key)
            {
                _ = try await storing {
                    try await store.resealTPMState(
                        in: bundle, from: TPMSeal(old.newest, machine: machine.id),
                        to: TPMSeal(current.newest, machine: machine.id))
                }
                try await storing { try await store.removeReplacedKeyProtector(in: bundle) }
            } else {
                throw ServiceError.recoveryKeyRefused(machine: machine.name)
            }
        case .newTPM:
            if try json.flatMap({ try openedKeys($0, of: machine.id) }) == nil {
                if let json {
                    try await storing { try await store.keepReplacedKeyProtector(json, in: bundle) }
                }
                let fresh = try sealKeyProtector(MachineKeys.make(), of: machine.id, recovery: try recoveryRecipient())
                try await storing { try await store.writeKeyProtector(fresh, in: bundle) }
            }
            try await storing { try await store.removeTPMState(in: bundle, everything: false) }
            try await storing { try await store.discardSuspension(of: machine.id) }
            _ = try await updating(machine) { $0.sealedTPM = false }
        }
    }

    // `recovery-key create`: this Mac's own recovery recipient, which every local key protector this Mac opens is
    // sealed to again, in place of the one it had, a creation's in its staging bundle included (ADR-0260 point 15). A
    // roaming machine's is its store's. Once the keychain keeps it, nothing throws: the caller shows the key, which some
    // machines are sealed to, and names the machines that keep the one they had.
    public func setRecoveryRecipient(_ recipient: RecoveryRecipient) async throws -> RecoveryKeyResealing {
        guard (try? recipient.agreementKey.agreementKey()) != nil, (try? recipient.signingKey.signingKey()) != nil
        else { throw ServiceError.invalidInput("That recovery key's public halves are not P-256 keys.") }
        let covered = try await coveredByRecovery()
        try mapStorageErrors { try deviceKeyStore.setRecoveryRecipient(recipient) }
        recoveryKeyMade.withLock { $0 = true }
        settings.setRecoveryKeyOffer(nil, made: settings.madeRecoveryKeyOffers.union(RecoveryKeyOffer.allCases))
        settings.setStoreRecoveryOffer(nil)
        return await reseal(covered, to: recipient)
    }

    // A store's recovery recipient, which this Mac's keychain names already, in place of the one each local key
    // protector of a machine that doesn't roam has.
    public func resealToStoreRecovery(_ recipient: RecoveryRecipient) async throws -> RecoveryKeyResealing {
        await reseal(try await coveredByRecovery(), to: recipient)
    }

    private typealias Covered = (id: VirtualMachineID, name: String, bundle: MachineBundle)

    private func coveredByRecovery() async throws -> [Covered] {
        try await machines().filter { $0.hasTPM && $0.roaming == nil }.map {
            ($0.id, $0.name, store.bundle(for: $0.id))
        }
            + creations().map { ($0.id, $0.name, store.stagingBundle(for: $0.id)) }
    }

    private func reseal(_ covered: [Covered], to recipient: RecoveryRecipient) async -> RecoveryKeyResealing {
        var resealing = RecoveryKeyResealing(resealed: 0, notResealed: [])
        for (id, name, bundle) in covered {
            do {
                if try await reseal(id, name: name, in: bundle, to: recipient) {
                    resealing.resealed += 1
                }
            } catch {
                log("\(name)'s key protector keeps the recovery key it had: \(error)")
                resealing.notResealed.append(name)
            }
        }
        return resealing
    }

    // False where there is no key protector yet: a first start seals one to the recipient.
    private func reseal(_ id: VirtualMachineID, name: String, in bundle: MachineBundle, to recipient: RecoveryRecipient)
        async throws -> Bool
    {
        guard let json = try await storing({ try await store.keyProtector(in: bundle) }) else { return false }
        guard let keys = try openedKeys(json, of: id) else { throw ServiceError.tpmKeyUnavailable(machine: name) }
        let resealed = try sealKeyProtector(keys, of: id, recovery: recipient)
        try await storing { try await store.writeKeyProtector(resealed, in: bundle) }
        return true
    }

    // A copy of the source's TPM, its state as it is now or as `files` keep it, for its clone, sealed with the clone's
    // own new key; nil when the clone gets a new TPM at its first start, as a template's clone always does (ADR-0260
    // point 17). `hasState` is whether a state comes with it, which a start then never makes anew.
    func tpmCopy(
        of source: MachineConfiguration, files: SnapshotFiles?, to clone: VirtualMachineID, choice: TPMChoice?,
        as name: String
    ) async throws -> (copy: TPMCopy, hasState: Bool)? {
        guard source.hasTPM, source.templateSince == nil else { return nil }
        switch choice {
        case nil: throw ServiceError.tpmChoiceRequired(machine: source.name, clone: name)
        case .replace: return nil
        case .copy: break
        }
        let bundle = store.bundle(for: source.id)
        let state = files.map { MachineBundle(tpmFolder: $0.tpmState) } ?? bundle
        let hasState = try await storing { try await store.tpmFiles(in: state) }.hasPermanentState
        if files == nil, source.sealedTPM == true, !hasState {
            throw ServiceError.tpmStateMissing(machine: source.name)
        }
        let sourceSeal = try await storing { try await store.keyProtector(in: bundle) }.map {
            try openKeyProtector($0, of: source.id, name: source.name)
        }
        let keys = MachineKeys.make()
        let copy = TPMCopy(
            source: sourceSeal, clone: TPMSeal(keys.newest, machine: clone),
            keyProtector: try sealKeyProtector(keys, of: clone, recovery: try recoveryRecipient()))
        return (copy, hasState)
    }

    // A template never starts, so it keeps no TPM: a machine made from it, or the template made a machine again, gets a
    // new one at its first start (ADR-0260 point 17).
    func dropTPM(of template: MachineConfiguration) async throws -> MachineConfiguration {
        guard template.hasTPM else { return template }
        try await storing { try await store.removeTPMState(in: store.bundle(for: template.id), everything: true) }
        return template.sealedTPM == nil ? template : try await updating(template) { $0.sealedTPM = nil }
    }

    // Templates made before this build still hold their TPM.
    public func dropTPMOfTemplates() async {
        guard let templates = try? await machines().filter({ $0.templateSince != nil && $0.hasTPM }) else { return }
        for template in templates {
            do {
                _ = try await dropTPM(of: template)
            } catch {
                log("The TPM of template \(template.name) stays: \(error)")
            }
        }
    }

    // MARK: - Offers of the recovery key

    public nonisolated var recoveryKeyOffer: RecoveryKeyOffer? { settings.recoveryKeyOffer }

    public nonisolated var recoveryKeyStatus: RecoveryKeyStatus {
        RecoveryKeyStatus(
            made: hasRecoveryKey(), offer: settings.recoveryKeyOffer, storeOffer: settings.storeRecoveryOffer)
    }

    // Read once and then kept, since only `recovery-key create` sets it; nil while the keychain doesn't answer.
    private nonisolated func hasRecoveryKey() -> Bool? {
        if let known = recoveryKeyMade.withLock({ $0 }) { return known }
        let made: Bool
        do {
            made = try deviceKeyStore.recoveryRecipient() != nil
        } catch {
            return nil
        }
        return recoveryKeyMade.withLock { known in
            known = known ?? made
            return known
        }
    }

    func offerRecoveryKey(_ occasion: RecoveryKeyOffer) {
        let made = settings.madeRecoveryKeyOffers
        guard !made.contains(occasion), hasRecoveryKey() == false else { return }
        settings.setRecoveryKeyOffer(occasion, made: made.union([occasion]))
    }

    public func dismissRecoveryKeyOffer() {
        settings.setRecoveryKeyOffer(nil, made: settings.madeRecoveryKeyOffers)
    }

    // MARK: - Key protectors

    // This Mac's own, or else the store's it took for its machines that don't roam (ADR-0260 point 15).
    func recoveryRecipient() throws -> RecoveryRecipient? {
        try mapStorageErrors {
            try deviceKeyStore.recoveryRecipient() ?? deviceKeyStore.storeRecoveryRecipient()?.recipient
        }
    }

    func deviceKeys() throws -> DeviceKeys {
        try mapStorageErrors { try deviceKeyStore.deviceKeys() }
    }

    // Signed by this Mac, sealed to it, to the recovery recipient and to `others`, a roaming machine's Macs.
    func sealKeyProtector(
        _ keys: MachineKeys, of id: VirtualMachineID, recovery: RecoveryRecipient?,
        others: [KeyProtector.Recipient] = []
    ) throws -> Data {
        let device = try deviceKeys()
        return try mapStorageErrors {
            var recipients = [device.recipient] + (try recovery.map { [try $0.recipient()] } ?? [])
            for other in others where !recipients.contains(where: { $0.kid == other.kid }) {
                recipients.append(other)
            }
            return try KeyProtector.seal(keys, machine: id, to: recipients, signedBy: device.signingKey).encoded()
        }
    }

    // One this Mac or its recovery recipient signed for this machine, with this Mac among its recipients.
    func openedKeys(_ json: Data, of id: VirtualMachineID) throws -> MachineKeys? {
        let device = try deviceKeys()
        let signers = [device.signerKID, try recoveryRecipient()?.signerKID].compactMap(\.self)
        guard let protector = try? KeyProtector(json: json), protector.machine == id,
            signers.contains(protector.signer)
        else { return nil }
        return try? protector.keys(kid: device.recipient.kid, key: device.agreementKey)
    }

    // Any signer: the Mac that signed it may be gone, so the recovery key and the state it opens are the checks.
    private func recoveredKeys(_ json: Data?, of id: VirtualMachineID, with key: RecoveryKey) -> MachineKeys? {
        guard let json, let protector = try? KeyProtector(json: json), protector.machine == id else { return nil }
        return try? protector.keys(kid: RecoveryRecipient(key).kid, key: key.agreementKey)
    }

    // Only where the bundle has none: a start that raced this one made the one its worker holds. A recipient that
    // `recovery-key create` set meanwhile found no protector here to seal again, so this one is sealed to it again.
    private func makeKeyProtector(of id: VirtualMachineID, name: String, in bundle: MachineBundle) async throws
        -> TPMSeal
    {
        let keys = MachineKeys.make()
        let recovery = try recoveryRecipient()
        let json = try sealKeyProtector(keys, of: id, recovery: recovery)
        guard try await storing({ try await store.createKeyProtector(json, in: bundle) }) else {
            guard let made = try await storing({ try await store.keyProtector(in: bundle) }) else {
                throw ServiceError.tpmKeyUnavailable(machine: name)
            }
            return try openKeyProtector(made, of: id, name: name)
        }
        if let now = try recoveryRecipient(), now != recovery {
            let resealed = try sealKeyProtector(keys, of: id, recovery: now)
            try await storing { try await store.writeKeyProtector(resealed, in: bundle) }
        }
        return TPMSeal(keys.newest, machine: id)
    }

    private func openKeyProtector(_ json: Data, of id: VirtualMachineID, name: String) throws -> TPMSeal {
        guard let keys = try openedKeys(json, of: id) else { throw ServiceError.tpmKeyUnavailable(machine: name) }
        return TPMSeal(keys.newest, machine: id)
    }
}
