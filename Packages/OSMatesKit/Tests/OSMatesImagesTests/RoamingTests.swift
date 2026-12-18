import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// Stores and their Macs, each Mac's osmatesd over the S3 client and a bucket in the test process: the write probe, a
// store's making, joining and approving, races between Macs, and rosters that someone with the store's credential
// deleted, replaced or forged (ADR-0260 points 2 to 7, 14 and 15).
@Suite(.timeLimit(.minutes(1))) struct RoamingTests {
    static let prefix = "osmates"

    // One Mac: its keys, records, credentials, trail, library and clock. A machine library of its own takes the place
    // of the bundles in memory.
    final class Mac: Sendable {
        let keys: FakeDeviceKeyStore
        let records = FakeRoamingRecords()
        let credentials = FakeRoamingCredentials()
        let audit = FakeAuditRecorder()
        let library = FakeRoamingBundles()
        let chunks = FakeRoamingChunkCache()
        let clock = ManualClock()
        let awake = FakeIdleSleepPrevention()
        let settings: FakeRoamingSettings
        let edition: FakeEditionSource
        let roaming: Roaming

        init(
            _ name: String, edition: Entitlement = .pro(), build: String = "1.0.0", version: String = "1.0.0",
            keptCheckpoints: Int = 7, keys: FakeDeviceKeyStore = FakeDeviceKeyStore(),
            bundles: (any RoamingBundles)? = nil
        ) {
            self.keys = keys
            self.edition = FakeEditionSource(edition)
            settings = FakeRoamingSettings(keptCheckpoints: keptCheckpoints)
            roaming = Roaming(
                deviceKeys: keys, host: FakeHostIdentity(computerName: name), records: records,
                credentials: credentials,
                connector: S3RoamingStores(configuration: FakeS3.configuration, backoff: .zero),
                editions: Editions.over(self.edition), build: build, version: version, audit: audit,
                bundles: bundles ?? library, chunkCache: chunks,
                settings: settings, clock: RoamingClock(clock), awake: awake, libtpmsProfiles: ["default-v1"],
                chunkSize: RoamingMachineTests.chunk)
        }

        var device: DeviceKeys {
            get throws { try keys.deviceKeys() }
        }

        var securityEvents: [RoamingSecurityEvent.Kind] {
            audit.notes.compactMap { if case .roamingSecurity(let event) = $0 { event.kind } else { nil } }
        }

        func add(_ fake: FakeS3, recoveryKey: Data? = nil, name: String = "home") async throws -> RoamingStoreAdded {
            let location = try RoamingStoreLocation(
                endpoint: fake.endpoint, region: "us-east-1", bucket: fake.bucket, prefix: RoamingTests.prefix,
                pathStyle: true)
            let reply = try await roaming.roaming(
                .addStore(
                    RoamingStoreAddition(name: name, location: location, accessKeyID: "AKIDEXAMPLE"), secret: "secret",
                    recoveryKey: recoveryKey))
            guard case .storeAdded(let added) = reply else { throw Unexpected(reply) }
            return added
        }

        func devices(_ store: String = "home") async throws -> RoamingDevices {
            let reply = try await roaming.roaming(.devices(store: store))
            guard case .devices(let devices) = reply, let only = devices.first else { throw Unexpected(reply) }
            return only
        }

        // With the fingerprint `other` shows, unless the test gives what the person typed.
        func approve(_ other: Mac, fingerprint: String? = nil) async throws -> RoamingRosterChange {
            let confirmed = try fingerprint ?? RoamingMac(other.device, approvedBy: nil).fingerprint().hex
            let reply = try await roaming.roaming(
                .approve(device: other.device.deviceID.hexText, store: "home", fingerprint: confirmed))
            guard case .rosterChanged(let change) = reply else { throw Unexpected(reply) }
            return change
        }

        func remove(_ other: Mac) async throws -> RoamingRosterChange {
            let reply = try await roaming.roaming(.removeDevice(device: other.device.deviceID.hexText, store: "home"))
            guard case .rosterChanged(let change) = reply else { throw Unexpected(reply) }
            return change
        }

        func join(recoveryKey: Data? = nil) async throws -> RoamingJoin {
            let reply = try await roaming.roaming(.join(store: "home", recoveryKey: recoveryKey))
            guard case .join(let join) = reply else { throw Unexpected(reply) }
            return join
        }
    }

    struct Unexpected: Error {
        let reply: RoamingReply
        init(_ reply: RoamingReply) { self.reply = reply }
    }

    static func key(_ relative: String) -> String {
        prefix + "/" + relative
    }

    // The same JSON with other whitespace and member order, as a store, or someone with its credential, may give it.
    static func reserialized(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: [.prettyPrinted])
    }

    // A store made by `first`, with its recovery key.
    static func made(_ fake: FakeS3, by first: Mac) async throws -> Data {
        let secret = RecoveryKey.makeSecret()
        guard case .needsRecoveryKey = try await first.add(fake) else { throw Unexpected(.done) }
        guard case .created = try await first.add(fake, recoveryKey: secret) else { throw Unexpected(.done) }
        return secret
    }

    // `second` in the store, approved by `first`.
    static func joined(_ second: Mac, _ fake: FakeS3, approvedBy first: Mac) async throws {
        _ = try await second.add(fake)
        _ = try await second.join()
        _ = try await first.approve(second)
        _ = try await second.devices()
    }

    static func chain(_ fake: FakeS3) throws -> RosterChain {
        var rosters: [Data] = []
        while let data = fake.object(at: key(RoamingObjectKey.roster(UInt64(rosters.count + 1)))) {
            rosters.append(data)
        }
        return try RosterChain(bytes: rosters)
    }

    // A key protector of a machine of the store, sealed for the store's newest roster by `mac`.
    static func protector(_ fake: FakeS3, by mac: Mac, epoch: UInt64 = 1) throws -> (roamingID: String, key: Data) {
        let roster = try chain(fake).newest
        let roamingID = RoamingIDs.make()
        let key = MachineKey.make()
        let sealed = try RoamingKeyProtector.seal(
            key, roamingID: roamingID, epoch: epoch, began: roster.number, for: roster,
            signedBy: RoamingSigner(mac.device))
        fake.put(sealed.bytes, at: Self.key(RoamingObjectKey.keyProtector(roamingID, epoch: epoch)))
        return (roamingID, key)
    }

    // MARK: - The probe and the store

    @Test func makesAStoreOnlyWithARecoveryKeyThePersonSaw() async throws {
        let fake = FakeS3()
        let mac = Mac("Studio")
        guard case .needsRecoveryKey(let summary) = try await mac.add(fake) else { throw Unexpected(.done) }
        #expect(summary.tier.kind == .probeOnly && !summary.joined)
        #expect(mac.records.all.isEmpty && mac.credentials.stores.isEmpty)
        #expect(fake.keys.isEmpty, "the probe leaves nothing")
        let secret = RecoveryKey.makeSecret()
        guard case .created(let created) = try await mac.add(fake, recoveryKey: secret) else {
            throw Unexpected(.done)
        }
        #expect(created.joined && created.roster == 1)
        #expect(fake.keys == [Self.key("rosters/1.json"), Self.key("store.json")])
        let chain = try Self.chain(fake)
        #expect(created.fingerprint == chain.fingerprint)
        #expect(chain.newest.recovery == RecoveryRecipient(try #require(RecoveryKey(secret))))
        #expect(chain.newest.macs.map(\.device) == [try mac.device.deviceID.hexText])
        #expect(mac.credentials.stores == ["home"])
        let writes = fake.requests.filter { $0.method == "PUT" && !$0.path.contains("/probe/") }
        #expect(writes.allSatisfy { $0.headers["if-none-match"] == "*" })
    }

    @Test func aStoreThatIgnoresConditionsIsRefusedAndKeptNowhere() async throws {
        let fake = FakeS3()
        fake.takeConditions(.ignored)
        let mac = Mac("Studio")
        await #expect(
            throws: ServiceError.roaming(
                .storeLacksConditionalWrites(
                    store: "home", reason: "a second create of one key landed"))
        ) {
            try await mac.add(fake)
        }
        #expect(fake.keys.isEmpty && mac.credentials.stores.isEmpty)
    }

    @Test func aStoreThatDoesntImplementTheHeaderIsRefused() async throws {
        let fake = FakeS3()
        fake.takeConditions(.refused(501))
        let error = await #expect(throws: ServiceError.self) { try await Mac("Studio").add(fake) }
        guard case .roaming(.storeLacksConditionalWrites(_, let reason))? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(reason.contains("501"))
    }

    @Test func aPublicBucketIsRefused() async throws {
        let fake = FakeS3()
        fake.makePublic()
        await #expect(throws: ServiceError.roaming(.storeIsPublic(store: "home"))) { try await Mac("Studio").add(fake) }
        #expect(fake.keys.isEmpty)
    }

    // The refusal is by the provider's host, so the test names it; FakeS3's session keeps every request in the process.
    @Test func anEndpointThatIgnoresConditionsIsRefusedBeforeAnyRequest() async throws {
        let mac = Mac("Studio")
        let location = try RoamingStoreLocation(
            endpoint: try #require(URL(string: "https://nyc3.digitaloceanspaces.com")), region: "nyc3", bucket: "b")
        await #expect(
            throws: ServiceError.roaming(
                .storeRefused(
                    store: "home", status: nil, code: "",
                    reason: "DigitalOcean Spaces doesn't check the conditions of a write"))
        ) {
            try await mac.roaming.roaming(
                .addStore(
                    RoamingStoreAddition(name: "home", location: location, accessKeyID: "AKID"), secret: "s",
                    recoveryKey: nil))
        }
    }

    @Test func addingAndJoiningNeedProButRemovingNever() async throws {
        let fake = FakeS3()
        let mac = Mac("Studio")
        _ = try await Self.made(fake, by: mac)
        mac.edition.set(.free(.account))
        await #expect(throws: ServiceError.self) { try await mac.add(FakeS3(), name: "other") }
        await #expect(throws: ServiceError.self) {
            try await mac.roaming.roaming(.approve(device: RoamingIDs.make(), store: "home", fingerprint: ""))
        }
        _ = try await mac.roaming.roaming(.removeStore("home"))
        #expect(mac.records.all.isEmpty && mac.credentials.stores.isEmpty)
    }

    // A conditional write answered with a status the client doesn't expect runs the probe again first.
    @Test func anUnexpectedAnswerToAConditionalWriteProbesTheStoreAgain() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        let request = Self.key(RoamingObjectKey.request(try second.device.deviceID.hexText))
        fake.failNext([.status(400)], method: "PUT", at: request)
        await #expect(throws: ServiceError.self) { try await second.join() }
        #expect(second.records.all.first?.needsProbe == true)
        let probes = fake.requests.count { $0.path.contains("/probe/") }
        _ = try await second.join()
        #expect(fake.requests.count { $0.path.contains("/probe/") } > probes)
        #expect(second.records.all.first?.needsProbe == false)
    }

    // MARK: - Joining

    @Test func aMacJoinsOnceAnotherApprovesItsRequest() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let protector = try Self.protector(fake, by: first)
        let second = Mac("Laptop")
        guard case .existing(let existing) = try await second.add(fake) else { throw Unexpected(.done) }
        let seenFirst = try await first.devices()
        #expect(!existing.joined && existing.fingerprint == seenFirst.fingerprint)
        guard case .requested(_, let thisMac, let storeFingerprint) = try await second.join() else {
            throw Unexpected(.done)
        }
        #expect(storeFingerprint == existing.fingerprint)
        #expect(thisMac.fingerprint.short.count == 19 && thisMac.name == "Laptop")
        await #expect(throws: ServiceError.roaming(.deviceNotApproved(store: "home"))) {
            try await second.approve(first)
        }
        let seen = try await first.devices()
        #expect(seen.requests == [thisMac])
        #expect(seen.macs.map(\.name) == ["Studio"])
        let change = try await first.approve(second, fingerprint: thisMac.fingerprint.short)
        #expect(change.roster == 2 && change.resealing == RecoveryKeyResealing(resealed: 1, notResealed: []))
        #expect(fake.object(at: Self.key(RoamingObjectKey.request(try second.device.deviceID.hexText))) == nil)
        let both = try await second.devices()
        #expect(both.macs.map(\.name) == ["Studio", "Laptop"] && both.requests.isEmpty)
        let approver = try first.device.deviceID.hexText
        #expect(both.macs.last?.approvedBy == approver)
        let resealed = try RoamingKeyProtector(
            json: #require(fake.object(at: Self.key(RoamingObjectKey.keyProtector(protector.roamingID, epoch: 1)))))
        #expect(resealed.roster == 2 && resealed.began == 1)
        let keys = try second.device
        #expect(try resealed.key(kid: keys.recipient.kid, key: keys.agreementKey) == protector.key)
    }

    @Test func aMacWithTheRecoveryKeyJoinsAlone() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        let secret = try await Self.made(fake, by: first)
        let protector = try Self.protector(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        await #expect(throws: ServiceError.roaming(.recoveryKeyInvalid(store: "home"))) {
            try await second.join(recoveryKey: RecoveryKey.makeSecret())
        }
        guard case .joined(let change) = try await second.join(recoveryKey: secret) else { throw Unexpected(.done) }
        #expect(change.roster == 2 && change.resealing.resealed == 1)
        let roster = try Self.chain(fake).newest
        #expect(roster.signers == [RecoveryRecipient(try #require(RecoveryKey(secret))).signerKID])
        #expect(roster.mac(try second.device.deviceID.hexText)?.approvedBy == nil)
        let sealed = try RoamingKeyProtector(
            json: #require(fake.object(at: Self.key(RoamingObjectKey.keyProtector(protector.roamingID, epoch: 1)))))
        let signer = try second.device.deviceID.hexText
        #expect(sealed.signer == signer)
        #expect(try await first.devices().macs.map(\.name) == ["Studio", "Laptop"])
    }

    @Test func aNewRecoveryKeySignsTheRosterAndReachesEveryKeyProtector() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let protector = try Self.protector(fake, by: first)
        let replacing = RecoveryKey.makeSecret()
        let reply = try await first.roaming.roaming(.replaceRecoveryKey(store: "home", recoveryKey: replacing))
        guard case .rosterChanged(let change) = reply else { throw Unexpected(reply) }
        #expect(change.resealing.resealed == 1)
        let recovery = try #require(RecoveryKey(replacing))
        let roster = try Self.chain(fake).newest
        #expect(roster.recovery == RecoveryRecipient(recovery))
        #expect(Set(roster.signers) == [try first.device.signerKID, RecoveryRecipient(recovery).signerKID])
        let sealed = try RoamingKeyProtector(
            json: #require(fake.object(at: Self.key(RoamingObjectKey.keyProtector(protector.roamingID, epoch: 1)))))
        #expect(try sealed.key(kid: RecoveryRecipient(recovery).kid, key: recovery.agreementKey) == protector.key)
    }

    // MARK: - A Mac with no recovery key of its own

    @Test func aMacWithNoKeyOfItsOwnTakesTheKeyItMadeItsStoreWith() async throws {
        let fake = FakeS3()
        let mac = Mac("Studio")

        let secret = try await Self.made(fake, by: mac)

        let recipient = RecoveryRecipient(try #require(RecoveryKey(secret)))
        #expect(try mac.keys.storeRecoveryRecipient() == StoreRecoveryRecipient(store: "home", recipient: recipient))
        #expect(mac.library.storeRecoveries == [recipient] && mac.settings.storeRecoveryOffer == nil)
    }

    @Test func aMacWithItsOwnKeyKeepsIt() async throws {
        let fake = FakeS3()
        let mac = Mac("Studio")
        try mac.keys.setRecoveryRecipient(RecoveryRecipient(try #require(RecoveryKey(RecoveryKey.makeSecret()))))

        _ = try await Self.made(fake, by: mac)

        #expect(try mac.keys.storeRecoveryRecipient() == nil && mac.library.storeRecoveries.isEmpty)
        await #expect(throws: ServiceError.self) { try await mac.roaming.roaming(.useRecoveryKey(store: "home")) }
    }

    @Test func aMacTakesTheKeyItJoinedWith() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        let secret = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)

        _ = try await second.join(recoveryKey: secret)

        let recipient = RecoveryRecipient(try #require(RecoveryKey(secret)))
        #expect(try second.keys.storeRecoveryRecipient()?.recipient == recipient)
        #expect(second.settings.storeRecoveryOffer == nil)
    }

    // Another Mac's choice waits for the person, the Mac that chose it takes it at once.
    @Test func aKeyAnotherMacChoseWaitsForThePerson() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        let second = Mac("Laptop")
        let secret = try await Self.made(fake, by: first)

        try await Self.joined(second, fake, approvedBy: first)

        #expect(second.settings.storeRecoveryOffer == StoreRecoveryOffer(store: "home", roster: 2))
        #expect(try second.keys.storeRecoveryRecipient() == nil && second.library.storeRecoveries.isEmpty)

        let reply = try await second.roaming.roaming(.useRecoveryKey(store: "home"))

        guard case .rosterChanged(let change) = reply else { throw Unexpected(reply) }
        let recipient = RecoveryRecipient(try #require(RecoveryKey(secret)))
        #expect(change.roster == 2)
        #expect(try second.keys.storeRecoveryRecipient()?.recipient == recipient)
        #expect(second.library.storeRecoveries == [recipient] && second.settings.storeRecoveryOffer == nil)

        let replacing = RecoveryKey.makeSecret()
        _ = try await first.roaming.roaming(.replaceRecoveryKey(store: "home", recoveryKey: replacing))
        _ = try await second.devices()

        let replaced = RecoveryRecipient(try #require(RecoveryKey(replacing)))
        #expect(first.library.storeRecoveries.last == replaced && first.settings.storeRecoveryOffer == nil)
        #expect(second.settings.storeRecoveryOffer == StoreRecoveryOffer(store: "home", roster: 3))
        #expect(try second.keys.storeRecoveryRecipient()?.recipient == recipient)
    }

    // MARK: - Races

    // Two Macs that approve at once: the second finds roster 2 taken, reads it, and signs roster 3 from it.
    @Test func twoApprovalsAtOnceBothLand() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        let third = Mac("Mini")
        let fourth = Mac("Air")
        for mac in [third, fourth] {
            _ = try await mac.add(fake)
            _ = try await mac.join()
        }
        async let one = first.approve(third)
        async let two = second.approve(fourth)
        let rosters = try await [one.roster, two.roster].sorted()
        #expect(rosters == [3, 4])
        let newest = try Self.chain(fake).newest
        #expect(newest.macs.count == 4)
    }

    // 409 on every attempt leaves the create unresolved; the next change finds nothing landed and makes it.
    @Test func aRosterCreateThatConflictsOnEveryAttemptLeavesTheChangeUnresolved() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        fake.failNext(Array(repeating: .status(409), count: 4), method: "PUT", at: Self.key("rosters/2.json"))
        await #expect(
            throws: ServiceError.roaming(
                .storeUnavailable(store: "home", reason: "writes to one object kept conflicting"))
        ) {
            try await first.approve(second)
        }
        #expect(fake.object(at: Self.key("rosters/2.json")) == nil)
        #expect(try await first.approve(second).roster == 2)
    }

    // A create whose answer was lost finds its own bytes when it is sent again, whether the store applied it at once
    // or just before the second attempt.
    @Test(arguments: [FakeS3.Failure.lostAnswer(committed: true), .lostAnswerCommittingLater])
    func aRosterWhoseAnswerWasLostIsFoundByItsBytes(_ failure: FakeS3.Failure) async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        fake.failNext([failure], method: "PUT", at: Self.key("rosters/2.json"))
        #expect(try await first.approve(second).roster == 2)
        let chain = try Self.chain(fake)
        #expect(chain.newest.number == 2 && chain.newest.macs.count == 2)
    }

    // 412 and 404 to a key protector's If-Match: it is read again and sealed again, or found gone.
    @Test func aKeyProtectorThatChangedOrWentDuringItsResealIsReadAgain() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let changed = try Self.protector(fake, by: first)
        let gone = try Self.protector(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        let changedKey = Self.key(RoamingObjectKey.keyProtector(changed.roamingID, epoch: 1))
        let goneKey = Self.key(RoamingObjectKey.keyProtector(gone.roamingID, epoch: 1))
        let replacement = MachineKey.make()
        let other = try RoamingKeyProtector.seal(
            replacement, roamingID: changed.roamingID, epoch: 1, began: 1, for: Self.chain(fake).newest,
            signedBy: RoamingSigner(first.device))
        fake.interfere(before: "PUT", at: changedKey, .put(other.bytes))
        fake.interfere(before: "PUT", at: goneKey, .delete)
        let change = try await first.approve(second)
        #expect(change.resealing == RecoveryKeyResealing(resealed: 1, notResealed: []))
        #expect(fake.object(at: goneKey) == nil)
        let resealed = try RoamingKeyProtector(json: #require(fake.object(at: changedKey)))
        let keys = try second.device
        let opened = try resealed.key(kid: keys.recipient.kid, key: keys.agreementKey)
        #expect(resealed.roster == 2 && opened == replacement)
        let puts = fake.requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/keys/1.json") }
        #expect(puts.allSatisfy { $0.headers["if-match"] != nil })
    }

    // MARK: - Rosters someone else changed

    @Test func aDeletedNewestRosterIsARollbackThatAChangePutsBack() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        let rosterTwo = try #require(fake.object(at: Self.key("rosters/2.json")))
        fake.delete(at: Self.key("rosters/2.json"))
        let listed = try await second.devices()
        #expect(listed.problem == ServiceError.roaming(.rosterRollback(store: "home", held: 2)).explanation)
        #expect(listed.roster == 2)
        #expect(second.securityEvents == [.rosterRollback])
        let third = Mac("Mini")
        _ = try await third.add(fake)
        _ = try await third.join()
        let change = try await second.approve(third)
        #expect(change.roster == 3)
        #expect(fake.object(at: Self.key("rosters/2.json")) == rosterTwo)
        #expect(second.securityEvents.suffix(2) == [.rosterRollback, .rostersRestored])
    }

    @Test func aForgedRosterIsReportedThenDeletedByTheNextChange() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let outsider = try Roster.sign(
            Roster.Content(
                store: try Self.chain(fake).newest.store, number: 2, previous: try Self.chain(fake).newest.sha256,
                recovery: RecoveryRecipient(try #require(RecoveryKey(RecoveryKey.makeSecret()))), macs: [], names: [:]),
            by: [P256.Signing.PrivateKey()])
        fake.put(outsider.bytes, at: Self.key("rosters/2.json"))
        let listed = try await first.devices()
        #expect(listed.problem?.description.contains("Roster 2 of home") == true)
        #expect(first.securityEvents == [.rosterUnverified])
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        let change = try await first.approve(second)
        #expect(change.roster == 2)
        #expect(try Self.chain(fake).newest.mac(try second.device.deviceID.hexText) != nil)
        #expect(first.securityEvents.contains(.rosterDeleted))
    }

    @Test func aRollbackIsRecordedOnceHoweverOftenTheMacsAreListed() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        let rosterTwo = try #require(fake.object(at: Self.key("rosters/2.json")))
        fake.delete(at: Self.key("rosters/2.json"))
        for _ in 1...3 {
            _ = try await second.devices()
        }
        #expect(second.securityEvents == [.rosterRollback])
        fake.put(rosterTwo, at: Self.key("rosters/2.json"))
        #expect(try await second.devices().problem == nil)
        fake.delete(at: Self.key("rosters/2.json"))
        _ = try await second.devices()
        #expect(second.securityEvents == [.rosterRollback, .rosterRollback], "a rollback after the store came back")
    }

    @Test func aStoreThatCantBeReadIsListedAsThisMacVerifiedIt() async throws {
        let home = FakeS3()
        let work = FakeS3(bucket: "work")
        let mac = Mac("Studio")
        _ = try await Self.made(home, by: mac)
        guard case .needsRecoveryKey = try await mac.add(work, name: "work") else { throw Unexpected(.done) }
        guard case .created = try await mac.add(work, recoveryKey: RecoveryKey.makeSecret(), name: "work") else {
            throw Unexpected(.done)
        }
        work.failNext(Array(repeating: .status(503), count: 4))
        let reply = try await mac.roaming.roaming(.devices(store: nil))
        guard case .devices(let listed) = reply else { throw Unexpected(reply) }
        #expect(listed.map(\.store) == ["home", "work"])
        #expect(listed[0].problem == nil && listed[0].macs.count == 1)
        #expect(listed[1].macs.map(\.name) == ["Studio"] && listed[1].roster == 1)
        #expect(listed[1].problem?.kind == .temporary)
    }

    // Roster 2 of a later format, signed by `key`: roster 1's successor with `format` 2 and `changes` on top.
    static func newerRoster(_ fake: FakeS3, by key: any JOSESigningKey, _ changes: [String: Any] = [:]) throws -> Data {
        let newest = try chain(fake).newest
        let current = try Roster.sign(
            Roster.Content(
                store: newest.store, number: 2, previous: newest.sha256, recovery: newest.recovery, macs: newest.macs,
                names: [:]),
            by: [P256.Signing.PrivateKey()])
        let unverified = try JWS.General(json: current.bytes).unverifiedPayload()
        var payload = try #require(JSONSerialization.jsonObject(with: unverified) as? [String: Any])
        payload["format"] = 2
        payload.merge(changes) { $1 }
        return try JWS.General.sign(JSONSerialization.data(withJSONObject: payload), by: [key]).encoded()
    }

    // A later format that no Mac of the store signed is anyone's: unverified, and gone at the next change.
    @Test func aRosterOfANewerFormatThatNoMacSignedIsDeletedByTheNextChange() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        fake.put(try Self.newerRoster(fake, by: P256.Signing.PrivateKey()), at: Self.key("rosters/2.json"))
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()

        #expect(try await first.devices().problem?.description.contains("Roster 2 of home") == true)
        #expect(first.securityEvents == [.rosterUnverified])
        #expect(try await first.approve(second).roster == 2)
        #expect(first.securityEvents.contains(.rosterDeleted))
    }

    // A newer build's roster, which a Mac of the store signed, stays, and changes wait for an update; its payload is
    // read for its format before anything else.
    @Test func aRosterOfANewerFormatThatAMacSignedStaysAndStopsEveryChange() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let newer = try Self.newerRoster(fake, by: first.device.signingKey, ["macs": "kept another way"])
        fake.put(newer, at: Self.key("rosters/2.json"))
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()

        await #expect(throws: ServiceError.roaming(.rosterTooNew(store: "home", number: 2))) {
            try await first.approve(second)
        }
        #expect(fake.object(at: Self.key("rosters/2.json")) == newer && first.securityEvents.isEmpty)
    }

    // Rosters serialized again, their payloads and signatures as they were, are the ones each Mac verified: no fork, no
    // event, and one fingerprint for the store (ADR-0260 point 7).
    @Test func aRosterSerializedAgainIsTheRosterEachMacVerified() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        for number: UInt64 in [1, 2] {
            let key = Self.key(RoamingObjectKey.roster(number))
            fake.put(try Self.reserialized(#require(fake.object(at: key))), at: key)
        }
        let third = Mac("Mini")
        guard case .existing(let existing) = try await third.add(fake) else { throw Unexpected(.done) }
        _ = try await third.join()

        #expect(try await second.devices().problem == nil)
        #expect(try await first.approve(third).roster == 3)
        #expect(existing.fingerprint == (try await first.devices().fingerprint))
        #expect(first.securityEvents.isEmpty && second.securityEvents.isEmpty)
    }

    // Roster 2 deleted and another put in its place that a Mac of roster 1 signed: a fork, which no Mac resolves alone.
    @Test func aReplacedRosterIsAForkThatStopsEveryChange() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        let one = try RosterChain(bytes: [try #require(fake.object(at: Self.key("rosters/1.json")))]).newest
        let fork = try Roster.sign(
            Roster.Content(
                store: one.store, number: 2, previous: one.sha256, recovery: one.recovery, macs: one.macs, names: [:]),
            by: [try first.device.signingKey])
        fake.put(fork.bytes, at: Self.key("rosters/2.json"))
        let listed = try await second.devices()
        #expect(listed.problem == ServiceError.roaming(.rosterReplaced(store: "home", number: 2)).explanation)
        #expect(second.securityEvents == [.rosterReplaced])
        let third = Mac("Mini")
        _ = try await third.add(fake)
        await #expect(throws: ServiceError.roaming(.rosterReplaced(store: "home", number: 2))) {
            try await second.approve(third)
        }
        #expect(fake.object(at: Self.key("rosters/2.json")) == fork.bytes, "nothing after it is deleted")
    }

    // MARK: - Approving

    // A request replaced between the listing the person read and the approve names other keys under the same device
    // ID: the approve refuses it, and no roster names them (ADR-0260 point 7).
    @Test func anApproveRefusesARequestReplacedSinceThePersonSawIt() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        let shown = try #require(try await first.devices().requests.first?.fingerprint)
        let device = try second.device.deviceID
        let forged = try RoamingJoinRequest.make(
            DeviceKeys(
                deviceID: device, kind: .software, agreementKey: P256.KeyAgreement.PrivateKey(),
                signingKey: P256.Signing.PrivateKey()),
            name: "Laptop", roster: Self.chain(fake).newest)
        fake.put(forged.bytes, at: Self.key(RoamingObjectKey.request(device.hexText)))

        await #expect(throws: ServiceError.self) { try await first.approve(second, fingerprint: shown.short) }

        #expect(try Self.chain(fake).newest.number == 1)
        #expect(fake.object(at: Self.key(RoamingObjectKey.request(device.hexText))) == forged.bytes)
    }

    // An approve whose roster landed but whose reseal didn't end reseals when it runs again (ADR-0260 point 7).
    @Test func anApproveRunAgainAfterItsRosterLandedReseals() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let protector = try Self.protector(fake, by: first)
        let second = Mac("Laptop")
        _ = try await second.add(fake)
        _ = try await second.join()
        let key = Self.key(RoamingObjectKey.keyProtector(protector.roamingID, epoch: 1))
        fake.failNext(Array(repeating: .status(503), count: 4), method: "PUT", at: key)
        await #expect(throws: ServiceError.self) { try await first.approve(second) }
        #expect(try Self.chain(fake).newest.number == 2)

        let again = try await first.approve(second)

        #expect(again.roster == 2 && again.resealing == RecoveryKeyResealing(resealed: 1, notResealed: []))
        let keys = try second.device
        let resealed = try RoamingKeyProtector(json: #require(fake.object(at: key)))
        #expect(try resealed.key(kid: keys.recipient.kid, key: keys.agreementKey) == protector.key)
    }

    // A name longer than a roster keeps is cut by its UTF-8 bytes, on a character's edge, and reaches the roster.
    @Test func aLongMacNameIsCutToWhatARosterKeeps() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let second = Mac(String(repeating: family, count: 40))
        try await Self.joined(second, fake, approvedBy: first)

        #expect(try await first.devices().macs.last?.name == String(repeating: family, count: 5))
    }

    // MARK: - Removing a Mac

    @Test func aRemovedMacChangesNothingAndItsKeyProtectorsStayAsTheRemovalRecordsThem() async throws {
        let fake = FakeS3()
        let first = Mac("Studio")
        _ = try await Self.made(fake, by: first)
        let second = Mac("Laptop")
        try await Self.joined(second, fake, approvedBy: first)
        let signed = try Self.protector(fake, by: second)
        let change = try await first.remove(second)
        #expect(change.roster == 3)
        let chain = try Self.chain(fake)
        let removal = try #require(chain.newest.removed)
        let removed = try second.device.deviceID.hexText
        #expect(removal.device == removed)
        let sealed = try RoamingKeyProtector(
            json: #require(fake.object(at: Self.key(RoamingObjectKey.keyProtector(signed.roamingID, epoch: 1)))))
        #expect(
            removal.machines == [RoamingRemoval.Machine(roamingID: signed.roamingID, keyProtectors: [sealed.sha256])])
        try sealed.accept(in: chain, at: signed.roamingID, epoch: 1)
        let late = try RoamingKeyProtector.seal(
            MachineKey.make(), roamingID: signed.roamingID, epoch: 2, began: 2, for: try #require(chain.roster(2)),
            signedBy: RoamingSigner(try second.device))
        #expect(throws: JOSE.Problem.badSignature) { try late.accept(in: chain, at: signed.roamingID, epoch: 2) }
        let third = Mac("Mini")
        _ = try await third.add(fake)
        _ = try await third.join()
        await #expect(throws: ServiceError.roaming(.deviceNotApproved(store: "home"))) {
            try await second.approve(third)
        }
        #expect(try await second.devices().macs.map(\.name) == [nil])
    }
}
