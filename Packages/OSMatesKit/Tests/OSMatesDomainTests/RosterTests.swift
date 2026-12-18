import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// A store's rosters, requests to join and key protectors, their formats pinned, and the chain a Mac follows from roster
// 1 on (ADR-0260 points 7 and 14).
@Suite struct RosterTests {
    static let store = "00112233445566778899aabbccddeeff"
    static let roamingID = "8899aabbccddeeff0011223344556677"

    static func keys() -> DeviceKeys {
        DeviceKeys(
            deviceID: DeviceKeys.makeDeviceID(), kind: .software, agreementKey: P256.KeyAgreement.PrivateKey(),
            signingKey: P256.Signing.PrivateKey())
    }

    static func recovery() throws -> RecoveryKey {
        try #require(RecoveryKey(RecoveryKey.makeSecret()))
    }

    static func object(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // The same JSON with other whitespace and member order, as a store, or someone with its credential, may give it.
    static func reserialized(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: [.prettyPrinted])
    }

    static func decoded(_ text: Any?) throws -> [String: Any] {
        let text = try #require(text as? String)
        return try object(#require(Base64URL.decode(text)))
    }

    static func first(_ mac: DeviceKeys, _ recovery: RecoveryKey) throws -> Roster {
        try Roster.sign(
            Roster.Content(
                store: store, number: 1, previous: nil, recovery: RecoveryRecipient(recovery),
                macs: [RoamingMac(mac, approvedBy: nil)], names: [mac.deviceID.hexText: "Studio"]),
            by: [recovery.signingKey])
    }

    // `next` of `roster`: its store, number and digest, with `change` applied.
    static func next(
        _ roster: Roster, names: [String: String], by signers: [any JOSESigningKey],
        _ change: (inout Roster.Content) -> Void = { _ in }
    ) throws -> Roster {
        var content = Roster.Content(
            store: roster.store, number: roster.number + 1, previous: roster.sha256, recovery: roster.recovery,
            macs: roster.macs, names: names)
        change(&content)
        return try Roster.sign(content, by: signers)
    }

    // MARK: - Formats

    @Test func aRosterIsAGeneralJWSOverItsStoreNumberMacsAndSealedNames() throws {
        let mac = Self.keys()
        let recovery = try Self.recovery()
        let roster = try Self.first(mac, recovery)
        let jws = try Self.object(roster.bytes)
        #expect(Set(jws.keys) == ["payload", "signatures"])
        let signatures = try #require(jws["signatures"] as? [[String: Any]])
        #expect(signatures.count == 1 && Set(signatures[0].keys) == ["protected", "signature"])
        let header = try Self.decoded(signatures[0]["protected"])
        #expect(Set(header.keys) == ["alg", "kid"])
        #expect(
            header["alg"] as? String == "ES256" && header["kid"] as? String == RecoveryRecipient(recovery).signerKID)
        let payload = try Self.decoded(jws["payload"])
        #expect(Set(payload.keys) == ["format", "store", "number", "recovery", "macs", "names"])
        #expect(payload["format"] as? Int == 1 && payload["store"] as? String == Self.store)
        #expect(payload["number"] as? Int == 1)
        #expect(Set(try #require(payload["recovery"] as? [String: Any]).keys) == ["agreementKey", "signingKey"])
        let macs = try #require(payload["macs"] as? [[String: Any]])
        #expect(macs.count == 1 && Set(macs[0].keys) == ["device", "keyKind", "agreementKey", "signingKey"])
        #expect(macs[0]["device"] as? String == mac.deviceID.hexText && macs[0]["keyKind"] as? String == "software")
        let names = try #require(payload["names"] as? [String: Any])
        #expect(Set(names.keys) == ["protected", "recipients", "iv", "ciphertext", "tag"])
        let recipients = try #require(names["recipients"] as? [[String: Any]]).compactMap {
            ($0["header"] as? [String: Any])?["kid"] as? String
        }
        #expect(Set(recipients) == [mac.recipient.kid, RecoveryRecipient(recovery).kid])
        #expect(!String(decoding: roster.bytes, as: UTF8.self).contains("Studio"))
    }

    @Test func aRosterThatAddsAndRemovesMacsNamesItsApproverPreviousAndRemoval() throws {
        let first = Self.keys()
        let second = Self.keys()
        let recovery = try Self.recovery()
        let one = try Self.first(first, recovery)
        let two = try Self.next(one, names: [:], by: [first.signingKey]) {
            $0.macs.append(RoamingMac(second, approvedBy: first.deviceID.hexText))
        }
        let three = try Self.next(two, names: [:], by: [first.signingKey]) {
            $0.macs.removeAll { $0.device == second.deviceID.hexText }
            $0.removed = RoamingRemoval(
                device: second.deviceID.hexText,
                machines: [
                    RoamingRemoval.Machine(
                        roamingID: Self.roamingID,
                        pointer: .init(sequence: 4, sha256: String(repeating: "a", count: 64)),
                        manifest: String(repeating: "b", count: 64), keyProtectors: [String(repeating: "c", count: 64)])
                ])
        }
        let payload = try Self.decoded(Self.object(three.bytes)["payload"])
        #expect(Set(payload.keys) == ["format", "store", "number", "previous", "recovery", "macs", "names", "removed"])
        #expect(payload["previous"] as? String == two.sha256)
        let removed = try #require(payload["removed"] as? [String: Any])
        #expect(Set(removed.keys) == ["device", "machines"])
        let machine = try #require((removed["machines"] as? [[String: Any]])?.first)
        #expect(Set(machine.keys) == ["roamingID", "pointer", "manifest", "keyProtectors"])
        #expect(Set(try #require(machine["pointer"] as? [String: Any]).keys) == ["sequence", "sha256"])
        let added = try #require((Self.decoded(Self.object(two.bytes)["payload"])["macs"] as? [[String: Any]])?.last)
        #expect(added["approvedBy"] as? String == first.deviceID.hexText)
        var chain = try RosterChain(first: one)
        try chain.append(two)
        try chain.append(three)
        #expect(chain.removed.map(\.mac.device) == [second.deviceID.hexText])
        #expect(chain.fingerprint.hex == one.sha256)
    }

    @Test func aJoinRequestIsSignedByTheKeyItCarriesAndSealsItsNameToTheRostersMacs() throws {
        let member = Self.keys()
        let joining = Self.keys()
        let roster = try Self.first(member, Self.recovery())
        let request = try RoamingJoinRequest.make(joining, name: "Laptop", roster: roster)
        let jws = try Self.object(request.bytes)
        #expect(Set(jws.keys) == ["protected", "payload", "signature"])
        let header = try Self.decoded(jws["protected"])
        #expect(Set(header.keys) == ["alg", "kid", "jwk"])
        #expect(header["kid"] as? String == JWK(joining.signingKey.publicKey).thumbprint)
        let payload = try Self.decoded(jws["payload"])
        #expect(
            Set(payload.keys) == [
                "format", "store", "device", "keyKind", "agreementKey", "signingKey", "roster", "name",
            ])
        #expect(payload["device"] as? String == joining.deviceID.hexText && payload["roster"] as? Int == 1)
        #expect(try request.name(kid: member.recipient.kid, key: member.agreementKey) == "Laptop")
        #expect(request.recipients == [member.recipient.kid])
        #expect(throws: JOSE.Problem.notARecipient) {
            try request.name(kid: joining.recipient.kid, key: joining.agreementKey)
        }
        #expect(!String(decoding: request.bytes, as: UTF8.self).contains("Laptop"))
    }

    // Its signature covers what it says; a request whose payload names another key than the one that signed is no
    // request.
    @Test func aJoinRequestCantClaimAnotherMacsKeys() throws {
        let roster = try Self.first(Self.keys(), Self.recovery())
        let request = try RoamingJoinRequest.make(Self.keys(), name: "Laptop", roster: roster)
        var jws = try Self.object(request.bytes)
        var payload = try Self.decoded(jws["payload"])
        payload["signingKey"] = try Self.object(JSONEncoder().encode(JWK(P256.Signing.PrivateKey().publicKey)))
        jws["payload"] = Base64URL.encode(try JSONSerialization.data(withJSONObject: payload))
        #expect(throws: JOSE.Problem.badSignature) {
            try RoamingJoinRequest(json: JSONSerialization.data(withJSONObject: jws))
        }
    }

    @Test func aStoresKeyProtectorNamesItsMachineEpochRostersAndSigner() throws {
        let mac = Self.keys()
        let recovery = try Self.recovery()
        let roster = try Self.first(mac, recovery)
        let key = MachineKey.make()
        let protector = try RoamingKeyProtector.seal(
            key, roamingID: Self.roamingID, epoch: 3, began: 1, for: roster, signedBy: RoamingSigner(mac))
        let jws = try Self.object(protector.bytes)
        let header = try Self.decoded(jws["protected"])
        #expect(Set(header.keys) == ["alg", "kid", "jwk"])
        let payload = try Self.decoded(jws["payload"])
        #expect(
            Set(payload.keys) == [
                "format", "roamingID", "epoch", "roster", "began", "signer", "recipients", "jwe",
            ])
        #expect(payload["signer"] as? String == mac.deviceID.hexText && payload["roster"] as? Int == 1)
        let jwe = try #require(payload["jwe"] as? [String: Any])
        let protected = try Self.decoded(jwe["protected"])
        #expect(Set(protected.keys) == ["enc", "roamingID", "epoch"])
        #expect(protected["roamingID"] as? String == Self.roamingID && protected["epoch"] as? Int == 3)
        let chain = try RosterChain(first: roster)
        try protector.accept(in: chain, at: Self.roamingID, epoch: 3)
        #expect(try protector.key(kid: mac.recipient.kid, key: mac.agreementKey) == key)
        #expect(try protector.key(kid: RecoveryRecipient(recovery).kid, key: recovery.agreementKey) == key)
        #expect(throws: JOSE.Problem.self) { try protector.accept(in: chain, at: Self.roamingID, epoch: 2) }
        let byRecovery = try RoamingKeyProtector.seal(
            key, roamingID: Self.roamingID, epoch: 3, began: 1, for: roster, signedBy: RoamingSigner(recovery))
        #expect(byRecovery.signer == nil)
        try byRecovery.accept(in: chain, at: Self.roamingID, epoch: 3)
    }

    // MARK: - The chain

    @Test func eachRosterIsSignedByAMacOrTheRecoveryKeyOfTheOneBefore() throws {
        let first = Self.keys()
        let recovery = try Self.recovery()
        let one = try Self.first(first, recovery)
        var chain = try RosterChain(first: one)
        let outsider = P256.Signing.PrivateKey()
        #expect(throws: JOSE.Problem.badSignature) {
            try chain.append(Self.next(one, names: [:], by: [outsider]))
        }
        #expect(throws: JOSE.Problem.badSignature) {
            try RosterChain(first: Self.first(first, Self.recovery()).resigned(by: outsider))
        }
        let byRecovery = try Self.next(one, names: [:], by: [recovery.signingKey]) {
            $0.macs.append(RoamingMac(Self.keys(), approvedBy: nil))
        }
        try chain.append(byRecovery)
        #expect(chain.newest.number == 2)
    }

    @Test func aRosterThatBreaksTheChainDoesntVerify() throws {
        let first = Self.keys()
        let second = Self.keys()
        let recovery = try Self.recovery()
        let one = try Self.first(first, recovery)
        let chain = try RosterChain(first: one)
        let signers: [any JOSESigningKey] = [first.signingKey]
        let unsigned = RecoveryRecipient(try Self.recovery())
        let cases: [(String, Roster)] = [
            (
                "another previous",
                try Roster.sign(
                    Roster.Content(
                        store: Self.store, number: 2, previous: String(repeating: "0", count: 64),
                        recovery: one.recovery, macs: one.macs, names: [:]), by: signers)
            ),
            (
                "another number",
                try Roster.sign(
                    Roster.Content(
                        store: Self.store, number: 3, previous: one.sha256, recovery: one.recovery, macs: one.macs,
                        names: [:]), by: signers)
            ),
            (
                "changed keys",
                try Self.next(one, names: [:], by: signers) {
                    $0.macs[0].agreementKey = JWK(P256.KeyAgreement.PrivateKey().publicKey)
                }
            ),
            ("a Mac gone unrecorded", try Self.next(one, names: [:], by: signers) { $0.macs = [] }),
            (
                "an approver that didn't sign",
                try Self.next(one, names: [:], by: [recovery.signingKey]) {
                    $0.macs.append(RoamingMac(second, approvedBy: first.deviceID.hexText))
                }
            ),
            (
                "a new recovery key that didn't sign",
                try Self.next(one, names: [:], by: signers) { $0.recovery = unsigned }
            ),
        ]
        for (name, roster) in cases {
            var copy = chain
            #expect(throws: JOSE.Problem.self, "\(name)") { try copy.append(roster) }
        }
        let replacing = try Self.recovery()
        var copy = chain
        try copy.append(
            Self.next(one, names: [:], by: [first.signingKey, replacing.signingKey]) {
                $0.recovery = RecoveryRecipient(replacing)
            })
    }

    @Test func eachRecipientOpensTheNamesAndNobodyElse() throws {
        let mac = Self.keys()
        let recovery = try Self.recovery()
        let roster = try Self.first(mac, recovery)
        let expected = [mac.deviceID.hexText: "Studio"]
        #expect(try roster.names(kid: mac.recipient.kid, key: mac.agreementKey) == expected)
        #expect(try roster.names(kid: RecoveryRecipient(recovery).kid, key: recovery.agreementKey) == expected)
        let outsider = Self.keys()
        #expect(throws: JOSE.Problem.notARecipient) {
            try roster.names(kid: outsider.recipient.kid, key: outsider.agreementKey)
        }
    }

    // From a removal on, a key protector the removed Mac signed is accepted only as its roster records it.
    @Test func aRemovedMacsKeyProtectorIsAcceptedOnlyAsItsRemovalRecordsIt() throws {
        let first = Self.keys()
        let second = Self.keys()
        let recovery = try Self.recovery()
        let one = try Self.first(first, recovery)
        let two = try Self.next(one, names: [:], by: [first.signingKey]) {
            $0.macs.append(RoamingMac(second, approvedBy: first.deviceID.hexText))
        }
        let recorded = try RoamingKeyProtector.seal(
            MachineKey.make(), roamingID: Self.roamingID, epoch: 1, began: 2, for: two,
            signedBy: RoamingSigner(second))
        let unrecorded = try RoamingKeyProtector.seal(
            MachineKey.make(), roamingID: Self.roamingID, epoch: 2, began: 2, for: two,
            signedBy: RoamingSigner(second))
        let three = try Self.next(two, names: [:], by: [first.signingKey]) {
            $0.macs.removeAll { $0.device == second.deviceID.hexText }
            $0.removed = RoamingRemoval(
                device: second.deviceID.hexText,
                machines: [RoamingRemoval.Machine(roamingID: Self.roamingID, keyProtectors: [recorded.sha256])])
        }
        var chain = try RosterChain(first: one)
        try chain.append(two)
        try recorded.accept(in: chain, at: Self.roamingID, epoch: 1)
        try unrecorded.accept(in: chain, at: Self.roamingID, epoch: 2)
        try chain.append(three)
        try recorded.accept(in: chain, at: Self.roamingID, epoch: 1)
        #expect(throws: JOSE.Problem.badSignature) { try unrecorded.accept(in: chain, at: Self.roamingID, epoch: 2) }
    }

    // MARK: - Digests and fingerprints

    // Another serialization leaves what was signed as it was, so its digest too (ADR-0260 points 6 and 7).
    @Test func aSignedObjectSerializedAgainKeepsItsDigest() throws {
        let mac = Self.keys()
        let one = try Self.first(mac, Self.recovery())
        let roster = try Roster(json: Self.reserialized(one.bytes))
        #expect(roster.bytes != one.bytes && roster.sha256 == one.sha256)
        #expect(try RosterChain(first: roster).fingerprint == RosterChain(first: one).fingerprint)
        let protector = try RoamingKeyProtector.seal(
            MachineKey.make(), roamingID: Self.roamingID, epoch: 1, began: 1, for: one, signedBy: RoamingSigner(mac))
        #expect(try RoamingKeyProtector(json: Self.reserialized(protector.bytes)).sha256 == protector.sha256)
        let other = try Self.next(one, names: [:], by: [mac.signingKey])
        #expect(other.sha256 != one.sha256)
    }

    // A request that names a Mac's device ID with other keys shows another fingerprint than that Mac does.
    @Test func aMacsFingerprintCoversItsDeviceID() throws {
        let mac = Self.keys()
        let claimed = DeviceKeys(
            deviceID: DeviceKeys.makeDeviceID(), kind: mac.kind, agreementKey: mac.agreementKey,
            signingKey: mac.signingKey)
        #expect(
            try RoamingMac(claimed, approvedBy: nil).fingerprint() != RoamingMac(mac, approvedBy: nil).fingerprint())
    }

    @Test func aFingerprintMatchesWhatThePersonConfirmed() throws {
        let fingerprint = try RoamingMac(Self.keys(), approvedBy: nil).fingerprint()
        let other = try RoamingMac(Self.keys(), approvedBy: nil).fingerprint()
        #expect(fingerprint.matches(fingerprint.hex) && fingerprint.matches(fingerprint.short))
        #expect(fingerprint.matches(fingerprint.short.lowercased().replacingOccurrences(of: " ", with: "")))
        #expect(!fingerprint.matches(String(fingerprint.hex.prefix(15))) && !fingerprint.matches(""))
        #expect(!fingerprint.matches(other.short))
    }

    // A later format counts as a newer build's only with a signature by a Mac or the recovery key of the roster before,
    // and is read for its format before anything else.
    @Test func aRosterOfALaterFormatIsANewerBuildsOnlyWhenTheChainSignedIt() throws {
        let mac = Self.keys()
        let one = try Self.first(mac, Self.recovery())
        var payload = try Self.decoded(Self.object(Self.next(one, names: [:], by: [mac.signingKey]).bytes)["payload"])
        payload["format"] = 2
        payload["macs"] = "kept another way"
        let later = try JSONSerialization.data(withJSONObject: payload)
        let signed = try JWS.General.sign(later, by: [mac.signingKey]).encoded()
        #expect(throws: JOSE.Problem.unsupported("roster format 2")) { try Roster(json: signed) }
        #expect(Roster.isNewerFormat(signed, after: one))
        #expect(
            !Roster.isNewerFormat(try JWS.General.sign(later, by: [P256.Signing.PrivateKey()]).encoded(), after: one))
        #expect(!Roster.isNewerFormat(one.bytes, after: one))
    }

    // MARK: - Stores

    @Test func aPrefixIsNamesBetweenSlashes() throws {
        let endpoint = try #require(URL(string: "https://s3.eu-west-3.amazonaws.com"))
        #expect(
            try RoamingStoreLocation(endpoint: endpoint, region: "eu-west-3", bucket: "b", prefix: "/a/b.c/").prefix
                == "a/b.c")
        for prefix in ["a//b", "a/../b", "./a", "a b", "a?b", String(repeating: "a", count: 257)] {
            #expect(throws: RoamingProblem.self, "\(prefix)") {
                try RoamingStoreLocation(endpoint: endpoint, region: "eu-west-3", bucket: "b", prefix: prefix)
            }
        }
        let location = try RoamingStoreLocation(endpoint: endpoint, region: "eu-west-3", bucket: "b", prefix: "osmates")
        #expect(location.key(RoamingObjectKey.roster(2)) == "osmates/rosters/2.json")
        let forged = try JSONSerialization.data(withJSONObject: [
            "endpoint": "https://s3.amazonaws.com", "region": "us-east-1", "bucket": "b", "prefix": "a/../b",
            "pathStyle": false,
        ])
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RoamingStoreLocation.self, from: forged) }
    }

    @Test func theEndpointsHostLabelsItsTierOrRefusesIt() throws {
        let documented: [(String, RoamingProvider)] = [
            ("s3.eu-west-3.amazonaws.com", .amazonS3), ("s3.dualstack.us-east-1.amazonaws.com", .amazonS3),
            ("0123abcd.r2.cloudflarestorage.com", .cloudflareR2),
            ("0123abcd.eu.r2.cloudflarestorage.com", .cloudflareR2),
            ("fly.storage.tigris.dev", .tigris), ("t3.storage.dev", .tigris), ("s3.fr-par.scw.cloud", .scaleway),
            ("s3.gra.io.cloud.ovh.net", .ovhcloud), ("x1y2.ch.idrivee2-3.com", .idriveE2),
        ]
        for (host, provider) in documented {
            let tier = RoamingTier(endpoint: try #require(URL(string: "https://\(host)")))
            #expect(tier == RoamingTier(kind: .documented, provider: provider), "\(host)")
        }
        for host in ["s3.us-west-004.backblazeb2.com", "s3.wasabisys.com", "minio.example.com", "localhost"] {
            #expect(RoamingTier(endpoint: try #require(URL(string: "https://\(host)"))).kind == .probeOnly, "\(host)")
        }
        for host in [
            "storage.googleapis.com", "nyc3.digitaloceanspaces.com",
            "mfzwi23gnjvgw.mrap.accesspoint.s3-global.amazonaws.com",
        ] {
            #expect(RoamingEndpoint(try #require(URL(string: "https://\(host)"))).refusal != nil, "\(host)")
        }
    }

    @Test func theStoresKeysReadBack() {
        #expect(RoamingObjectKey.rosterNumber("rosters/12.json") == 12)
        #expect(RoamingObjectKey.rosterNumber("rosters/012.json") == nil)
        let place = RoamingObjectKey.keyProtectorPlace(RoamingObjectKey.keyProtector(Self.roamingID, epoch: 4))
        #expect(place?.roamingID == Self.roamingID && place?.epoch == 4)
        #expect(RoamingObjectKey.keyProtectorPlace("machines/x/keys/1.json") == nil)
        #expect(RoamingIDs.isID(RoamingIDs.make()))
    }
}

extension Roster {
    // Its payload signed by `key` alone.
    fileprivate func resigned(by key: P256.Signing.PrivateKey) throws -> Roster {
        try Roster(json: JWS.General.sign(jws.unverifiedPayload(), by: [key]).encoded())
    }
}
