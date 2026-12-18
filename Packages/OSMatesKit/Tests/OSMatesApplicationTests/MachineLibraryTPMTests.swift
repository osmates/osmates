import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Each machine's TPM key in its key protector, this Mac's custody of it, the recovery key and clones (ADR-0260 points
// 15 to 17).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryTPMTests {
    let store = FakeMachineStore()
    let settings = FakeLibrarySettings()
    let deviceKeys = FakeDeviceKeyStore()
    let library: MachineLibrary

    init() {
        library = .fake(store: store, settings: settings, deviceKeys: deviceKeys)
    }

    func windows(_ name: String = "win", sealed: Bool = false) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "ana"))
        if sealed {
            machine.sealedTPM = true
        }
        try await store.update(machine)
        return machine
    }

    func seal(of machine: MachineConfiguration) async throws -> TPMSeal {
        try await library.tpmSeal(of: machine.id, name: machine.name, in: store.bundle(for: machine.id))
    }

    func protector(of machine: MachineConfiguration) async throws -> KeyProtector {
        try KeyProtector(json: #require(await store.keyProtector(in: store.bundle(for: machine.id))))
    }

    func recoveryKey() throws -> (secret: Data, recipient: RecoveryRecipient) {
        let secret = RecoveryKey.makeSecret()
        return (secret, RecoveryRecipient(try #require(RecoveryKey(secret))))
    }

    func key(_ seal: TPMSeal) -> Data {
        seal.key.withUnsafeBytes { Data($0) }
    }

    @Test func theFirstStartMakesTheKeyAndSealsItToThisMac() async throws {
        let machine = try await windows()

        let first = try await seal(of: machine)
        let again = try await seal(of: machine)

        #expect(key(first) == key(again) && first.machine == machine.id)
        let protector = try await protector(of: machine)
        let device = try deviceKeys.deviceKeys()
        #expect(protector.machine == machine.id && protector.signer == device.signerKID)
        #expect(protector.recipients == [device.recipient.kid], "no recovery key yet")
        let saved = try #require(await library.machine(id: machine.id))
        #expect(saved.sealedTPM == false && saved.version == 3, "an earlier release never reads what it seals")
    }

    // A spec file's TPM folder may have any name, and holds its own key protector.
    @Test func aSpecFilesTPMIsItsFolderAndALibraryMachinesItsBundle() async throws {
        let machine = try await windows()
        let bundle = store.bundle(for: machine.id)
        let state = URL(filePath: "/vms/win/state", directoryHint: .isDirectory)

        #expect(library.tpmBundle(of: machine.id, state: bundle.tpmState) == bundle)
        #expect(library.tpmBundle(of: machine.id, state: state) == MachineBundle(tpmFolder: state))
        #expect(MachineBundle(tpmFolder: state).keyProtector.path == "/vms/win/state/key-protector.json")
    }

    // Two starts at once: the second to write opens the first's, whose key the running worker holds.
    @Test func aStartThatRacesAnotherKeepsTheKeyProtectorThatLandedFirst() async throws {
        let machine = try await windows()
        let bundle = store.bundle(for: machine.id)
        let first = try await seal(of: machine)
        let landed = try #require(await store.keyProtector(in: bundle))
        await store.setKeyProtector(nil, in: bundle)
        await store.setRacingKeyProtector(landed)

        #expect(try await key(seal(of: machine)) == key(first))
        #expect(try await store.keyProtector(in: bundle) == landed)
    }

    // `recovery-key create` found no key protector to seal again while this one was written.
    @Test func aKeyProtectorMadeWhileARecoveryKeyIsMadeIsSealedToIt() async throws {
        let machine = try await windows()
        let (_, recipient) = try recoveryKey()
        let keys = deviceKeys
        await store.whileKeyProtectorIsCreated { try? keys.setRecoveryRecipient(recipient) }

        _ = try await seal(of: machine)

        #expect(try await protector(of: machine).recipients.contains(recipient.kid))
    }

    // The configuration says so first: a crash between the two leaves a machine that an earlier release skips.
    @Test func anEarlierBuildsStateIsSealedAtItsFirstStart() async throws {
        let machine = try await windows()
        let bundle = store.bundle(for: machine.id)
        await store.setTPMState(TPMFiles(hasPermanentState: true, plain: 2), in: bundle)

        let seal = try await seal(of: machine)

        #expect(await store.sealings[bundle.url]?.map(key) == [key(seal)])
        let saved = try #require(await library.machine(id: machine.id))
        #expect(saved.sealedTPM == true && saved.version == 3)
        #expect(settings.recoveryKeyOffer == .firstSealing)
    }

    // The run after the first sealed save marks it.
    @Test func aSealedStateThatWentMissingIsNeverMadeAnew() async throws {
        let machine = try await windows()
        _ = try await seal(of: machine)
        await store.setTPMState(
            TPMFiles(hasPermanentState: true, hasSealedState: true), in: store.bundle(for: machine.id))
        _ = try await seal(of: machine)
        #expect(try #require(await library.machine(id: machine.id)).sealedTPM == true)
        await store.setTPMState(nil, in: store.bundle(for: machine.id))

        await #expect(throws: ServiceError.tpmStateMissing(machine: "win")) { try await seal(of: machine) }
    }

    // A new key would leave the snapshots' sealed states unopened.
    @Test func aMissingStateMakesNoNewKey() async throws {
        var machine = try await windows()
        machine.sealedTPM = true
        try await store.update(machine)

        await #expect(throws: ServiceError.tpmStateMissing(machine: "win")) { try await seal(of: machine) }
        #expect(try await store.keyProtector(in: store.bundle(for: machine.id)) == nil)
    }

    @Test func aSealedStateWithoutItsKeyProtectorDoesNotStart() async throws {
        let machine = try await windows()
        await store.setTPMState(
            TPMFiles(hasPermanentState: true, hasSealedState: true), in: store.bundle(for: machine.id))

        await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) { try await seal(of: machine) }
        #expect(try await store.keyProtector(in: store.bundle(for: machine.id)) == nil)
    }

    // A backup restored on another Mac finds none of this one's keys.
    @Test func anotherMacsKeyProtectorDoesNotOpen() async throws {
        let machine = try await windows()
        _ = try await seal(of: machine)
        deviceKeys.forgetKeys()

        await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) { try await seal(of: machine) }
    }

    @Test func aProtectorForAnotherMachineDoesNotOpen() async throws {
        let machine = try await windows()
        let other = try await windows("other")
        _ = try await seal(of: other)
        await store.setKeyProtector(
            try await store.keyProtector(in: store.bundle(for: other.id)), in: store.bundle(for: machine.id))

        await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) { try await seal(of: machine) }
    }

    @Test func theRecoveryKeyLetsAnotherMacStartIt() async throws {
        let (secret, recipient) = try recoveryKey()
        _ = try await library.setRecoveryRecipient(recipient)
        let machine = try await windows()
        let seal = try await seal(of: machine)
        let bundle = store.bundle(for: machine.id)
        await store.setPermanentTPMState(
            try TPMStateFile.sealed(Data("state".utf8), named: TPMStateFile.permanentName, with: seal), in: bundle)
        deviceKeys.forgetKeys()

        await #expect(throws: ServiceError.recoveryKeyRefused(machine: "win")) {
            try await library.authorize(machine, with: .recoveryKey, recoveryKey: RecoveryKey.makeSecret())
        }
        try await library.authorize(machine, with: .recoveryKey, recoveryKey: secret)

        #expect(try await key(self.seal(of: machine)) == key(seal))
        let protector = try await protector(of: machine)
        #expect(protector.signer == (try deviceKeys.deviceKeys().signerKID))
        #expect(Set(protector.recipients) == [try deviceKeys.deviceKeys().recipient.kid, recipient.kid])
    }

    // Its key must open the state the protector stands beside.
    @Test func aRecoveryKeyWhoseKeyDoesNotOpenTheStateIsRefused() async throws {
        let (secret, recipient) = try recoveryKey()
        _ = try await library.setRecoveryRecipient(recipient)
        let machine = try await windows()
        _ = try await seal(of: machine)
        let other = TPMSeal(key: SymmetricKey(size: .bits256), machine: machine.id)
        await store.setPermanentTPMState(
            try TPMStateFile.sealed(Data("state".utf8), named: TPMStateFile.permanentName, with: other),
            in: store.bundle(for: machine.id))

        await #expect(throws: ServiceError.recoveryKeyRefused(machine: "win")) {
            try await library.authorize(machine, with: .recoveryKey, recoveryKey: secret)
        }
    }

    @Test func aNewTPMDropsTheStateAndMakesAKeyThisMacOpens() async throws {
        let machine = try await windows()
        let bundle = store.bundle(for: machine.id)
        _ = try await seal(of: machine)
        await store.setTPMState(TPMFiles(hasPermanentState: true, hasSealedState: true), in: bundle)
        _ = try await seal(of: machine)
        deviceKeys.forgetKeys()

        try await library.authorize(
            try #require(await library.machine(id: machine.id)), with: .newTPM, recoveryKey: nil)

        #expect(await store.tpmRemovals.map(\.everything) == [false])
        #expect(try #require(await library.machine(id: machine.id)).sealedTPM == false)
        #expect(try await protector(of: machine).signer == (try deviceKeys.deviceKeys().signerKID))
        #expect(await store.replacedKeyProtectors[bundle.url] != nil, "kept for its recovery key")
        _ = try await seal(of: machine)
    }

    // A recovery key found after a new TPM opens the key protector it replaced, whose keys sealed the snapshots.
    @Test func aRecoveryKeyFoundAfterANewTPMSealsTheSnapshotsAgain() async throws {
        let (secret, recipient) = try recoveryKey()
        _ = try await library.setRecoveryRecipient(recipient)
        let machine = try await windows()
        let bundle = store.bundle(for: machine.id)
        let old = try await seal(of: machine)
        await store.setTPMState(TPMFiles(hasPermanentState: true, hasSealedState: true), in: bundle)
        let replaced = try #require(await store.keyProtector(in: bundle))
        let elsewhere = MachineLibrary.fake(store: store, deviceKeys: FakeDeviceKeyStore())
        try await elsewhere.authorize(
            try #require(await elsewhere.machine(id: machine.id)), with: .newTPM, recoveryKey: nil)
        #expect(await store.replacedKeyProtectors[bundle.url] == replaced)
        let current = try await elsewhere.tpmSeal(of: machine.id, name: machine.name, in: bundle)

        try await elsewhere.authorize(
            try #require(await elsewhere.machine(id: machine.id)), with: .recoveryKey, recoveryKey: secret)

        let resealing = try #require(await store.resealings[bundle.url]?.first)
        #expect(key(resealing.old) == key(old) && key(resealing.new) == key(current))
        #expect(await store.replacedKeyProtectors[bundle.url] == nil)
        await #expect(throws: ServiceError.recoveryKeyRefused(machine: "win")) {
            try await elsewhere.authorize(machine, with: .recoveryKey, recoveryKey: secret)
        }
    }

    @Test func aNewRecoveryKeyCoversEveryKeyProtectorThisMacOpens() async throws {
        let first = try await windows("first")
        let second = try await windows("second")
        let foreign = try await windows("foreign")
        for machine in [first, second, foreign] {
            _ = try await seal(of: machine)
        }
        let other = FakeDeviceKeyStore()
        let elsewhere = MachineLibrary.fake(store: store, deviceKeys: other)
        await store.setKeyProtector(nil, in: store.bundle(for: foreign.id))
        _ = try await elsewhere.tpmSeal(of: foreign.id, name: foreign.name, in: store.bundle(for: foreign.id))
        let (_, recipient) = try recoveryKey()

        let resealing = try await library.setRecoveryRecipient(recipient)

        #expect(resealing == RecoveryKeyResealing(resealed: 2, notResealed: ["foreign"]))
        for machine in [first, second] {
            #expect(try await protector(of: machine).recipients.contains(recipient.kid))
        }
        #expect(try deviceKeys.recoveryRecipient() == recipient)
    }

    @Test func aNewRecoveryKeyCoversACreationsKeyProtector() async throws {
        let creation = MachineCreation(request: MachineRequest(template: .windowsImport, name: "win"))
        await store.record(creation)
        let staging = store.stagingBundle(for: creation.id)
        _ = try await library.tpmSeal(of: creation.id, name: creation.name, in: staging)
        let (_, recipient) = try recoveryKey()

        let resealing = try await library.setRecoveryRecipient(recipient)

        #expect(resealing == RecoveryKeyResealing(resealed: 1, notResealed: []))
        let protector = try KeyProtector(json: #require(await store.keyProtector(in: staging)))
        #expect(protector.recipients.contains(recipient.kid))
    }

    // The key is kept and shown, so a key protector that fails is named, not an error that hides the key.
    @Test func aKeyProtectorThatCantBeWrittenIsNamedAndTheOthersAreSealed() async throws {
        let first = try await windows("first")
        let stuck = try await windows("stuck")
        for machine in [first, stuck] {
            _ = try await seal(of: machine)
        }
        await store.setUnwritable(store.bundle(for: stuck.id))
        let (_, recipient) = try recoveryKey()

        let resealing = try await library.setRecoveryRecipient(recipient)

        #expect(resealing == RecoveryKeyResealing(resealed: 1, notResealed: ["stuck"]))
        #expect(try await protector(of: first).recipients.contains(recipient.kid))
        #expect(try await !protector(of: stuck).recipients.contains(recipient.kid))
        #expect(library.recoveryKeyStatus.made == true)
    }

    // With no key of its own, this Mac seals to the store's it took, and its own replaces it once made.
    @Test func aMacWithNoKeyOfItsOwnSealsToItsStoresKey() async throws {
        let sealed = try await windows("sealed")
        _ = try await seal(of: sealed)
        let (_, storeRecipient) = try recoveryKey()
        try deviceKeys.setStoreRecoveryRecipient(StoreRecoveryRecipient(store: "home", recipient: storeRecipient))
        settings.setStoreRecoveryOffer(StoreRecoveryOffer(store: "home", roster: 3))

        let resealing = try await library.resealToStoreRecovery(storeRecipient)
        let later = try await windows("later")
        _ = try await seal(of: later)

        #expect(resealing == RecoveryKeyResealing(resealed: 1, notResealed: []))
        for machine in [sealed, later] {
            #expect(try await protector(of: machine).recipients.contains(storeRecipient.kid))
        }
        #expect(library.recoveryKeyStatus.storeOffer == StoreRecoveryOffer(store: "home", roster: 3))
        #expect(library.recoveryKeyStatus.made == false, "the store's key isn't this Mac's own")

        let (_, own) = try recoveryKey()
        _ = try await library.setRecoveryRecipient(own)

        let recipients = try await protector(of: sealed).recipients
        #expect(recipients.contains(own.kid) && !recipients.contains(storeRecipient.kid))
        #expect(library.recoveryKeyStatus.storeOffer == nil)
    }

    @Test func aRecoveryKeyTheKeychainRefusesChangesNothing() async throws {
        let machine = try await windows()
        _ = try await seal(of: machine)
        let (_, recipient) = try recoveryKey()
        deviceKeys.fail(with: ServiceError.invalidInput("The keychain is locked."))

        await #expect(throws: (any Error).self) { try await library.setRecoveryRecipient(recipient) }

        #expect(library.recoveryKeyStatus.made == nil, "unknown while the keychain doesn't answer")
        deviceKeys.fail(with: nil)
        #expect(try await protector(of: machine).recipients == [try deviceKeys.deviceKeys().recipient.kid])
        #expect(library.recoveryKeyStatus == RecoveryKeyStatus(made: false))
        #expect(settings.madeRecoveryKeyOffers.isEmpty)
    }

    @Test func aCloneOfAMachineWithATPMNamesItsChoice() async throws {
        let source = try await windows()
        let sourceSeal = try await seal(of: source)

        await #expect(throws: ServiceError.tpmChoiceRequired(machine: "win", clone: "nochoice")) {
            try await library.clone(source, files: nil, snapshot: nil, as: "nochoice", isEphemeral: false, owner: nil)
        }
        let copy = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, tpm: .copy)
        let replaced = try await library.clone(
            source, files: nil, snapshot: nil, as: "replaced", isEphemeral: false, owner: nil, tpm: .replace)

        let copied = try #require(await store.tpmCopies[copy.id])
        #expect(copied.source.map(key) == key(sourceSeal) && copied.clone.machine == copy.id)
        #expect(key(copied.clone) != key(sourceSeal), "its own key")
        #expect(try await key(seal(of: copy)) == key(copied.clone))
        #expect(await store.tpmCopies[replaced.id] == nil)
        #expect(copy.sealedTPM == false && copy.version == 3, "a key protector and no state")
        #expect(replaced.sealedTPM == nil && replaced.version == 2)
    }

    @Test func vmAuthorizeRefusesARoamingMachine() async throws {
        var machine = try await windows()
        let me = try deviceKeys.deviceKeys().deviceID.hexText
        for mac in [nil, RoamingIDs.make()] {
            machine.roaming = MachineRoaming(store: "home", roamingID: RoamingIDs.make(), mac: mac)
            await #expect(throws: ServiceError.roaming(.parked(machine: "win"))) {
                try await library.authorize(machine, with: .newTPM, recoveryKey: nil)
            }
        }
        machine.roaming?.mac = me
        await #expect(throws: ServiceError.self) {
            try await library.authorize(machine, with: .newTPM, recoveryKey: nil)
        }
        #expect(await store.keyProtectors.isEmpty, "no key protector made")
    }

    @Test func aRoamingMachinesCloneDoesntRoam() async throws {
        var source = try await windows()
        source.roaming = MachineRoaming(store: "home", roamingID: RoamingIDs.make(), mac: RoamingIDs.make())
        try await store.update(source)
        _ = try await seal(of: source)

        let copy = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, tpm: .copy)
        let replaced = try await library.clone(
            source, files: nil, snapshot: nil, as: "replaced", isEphemeral: false, owner: nil, tpm: .replace)

        #expect(copy.roaming == nil && copy.version == 3, "a key protector and no state")
        #expect(replaced.roaming == nil && replaced.version == 2)
    }

    // A copied state is never made anew, and an earlier release never reads it.
    @Test func aCopiedStateIsSealedFromTheStart() async throws {
        let source = try await windows()
        _ = try await seal(of: source)
        await store.setTPMState(
            TPMFiles(hasPermanentState: true, hasSealedState: true), in: store.bundle(for: source.id))

        let copy = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, tpm: .copy)

        #expect(copy.sealedTPM == true && copy.version == 3)
    }

    @Test func aCopyOfASealedSourceWithoutItsStateIsRefused() async throws {
        let source = try await windows(sealed: true)

        await #expect(throws: ServiceError.tpmStateMissing(machine: "win")) {
            try await library.clone(
                source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, tpm: .copy)
        }
    }

    @Test func aTemplateKeepsNoTPM() async throws {
        let machine = try await windows(sealed: true)

        let template = try await library.makeTemplate(machine)

        #expect(template.sealedTPM == nil && template.version == 2)
        #expect(await store.tpmRemovals.map(\.everything) == [true])
        let clone = try await library.clone(
            template, files: nil, snapshot: nil, as: "fromtemplate", isEphemeral: false, owner: nil)
        #expect(await store.tpmCopies[clone.id] == nil)
    }

    @Test func theRecoveryKeyIsOfferedOnceEachUntilOneIsMade() async throws {
        let machine = try await windows()
        await store.setTPMState(TPMFiles(hasPermanentState: true, plain: 1), in: store.bundle(for: machine.id))
        _ = try await seal(of: machine)
        #expect(library.recoveryKeyOffer == .firstSealing)

        await library.dismissRecoveryKeyOffer()
        let other = try await windows("other")
        await store.setTPMState(TPMFiles(hasPermanentState: true, plain: 1), in: store.bundle(for: other.id))
        _ = try await seal(of: other)

        #expect(library.recoveryKeyOffer == nil)
        _ = try await library.setRecoveryRecipient(try recoveryKey().recipient)
        #expect(settings.madeRecoveryKeyOffers == Set(RecoveryKeyOffer.allCases))
    }
}
