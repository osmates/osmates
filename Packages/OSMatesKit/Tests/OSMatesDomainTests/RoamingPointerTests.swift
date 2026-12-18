import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// A roaming machine's pointer, signed by the Mac that wrote it, and the chain that accepts it (ADR-0260 points 6 and 7).
@Suite struct RoamingPointerTests {
    static let roamingID = RosterTests.roamingID
    static let manifest = String(repeating: "ef", count: 32)

    static func pointer(mac: String?, forcedFrom: RoamingPointer.Force? = nil) -> RoamingPointer {
        RoamingPointer(
            roamingID: roamingID, sequence: 9, mac: mac, manifest: manifest,
            checkpointAt: Date(timeIntervalSince1970: 1_800_000_000), writeID: "00112233445566778899aabbccddeeff",
            forcedFrom: forcedFrom)
    }

    // Two Macs, `a` and `b`, in roster 2.
    static func chain() throws -> (chain: RosterChain, a: DeviceKeys, b: DeviceKeys, recovery: RecoveryKey) {
        let a = RosterTests.keys()
        let b = RosterTests.keys()
        let recovery = try RosterTests.recovery()
        let first = try RosterTests.first(a, recovery)
        var chain = try RosterChain(first: first)
        try chain.append(
            RosterTests.next(first, names: [:], by: [a.signingKey]) {
                $0.macs.append(RoamingMac(b, approvedBy: a.deviceID.hexText))
            })
        return (chain, a, b, recovery)
    }

    static func payload(_ signed: SignedRoamingPointer, _ keys: DeviceKeys) throws -> [String: Any] {
        let payload = try signed.jws.payload(verifiedWith: keys.signingKey.publicKey)
        return try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    }

    // Another serialization leaves what was signed as it was, so its digest too (ADR-0260 point 6).
    @Test func aPointerSerializedAgainKeepsItsDigest() throws {
        let (chain, a, _, _) = try Self.chain()
        let pointer = try Self.pointer(mac: a.deviceID.hexText).signed(by: RoamingSigner(a))
        let again = try SignedRoamingPointer(json: RosterTests.reserialized(pointer.bytes))
        #expect(again.bytes != pointer.bytes && again.sha256 == pointer.sha256)
        #expect(try again.accept(in: chain, roamingID: Self.roamingID) == Self.pointer(mac: a.deviceID.hexText))
        let other = try Self.pointer(mac: nil).signed(by: RoamingSigner(a))
        #expect(other.sha256 != pointer.sha256)
    }

    @Test func aPointerRoundTripsThroughItsJWS() throws {
        let (chain, a, b, _) = try Self.chain()
        let me = a.deviceID.hexText
        for pointer in [
            Self.pointer(mac: me), Self.pointer(mac: nil),
            Self.pointer(mac: me, forcedFrom: .init(mac: b.deviceID.hexText, sequence: 8)),
        ] {
            let signed = try pointer.signed(by: RoamingSigner(a))
            #expect(signed.signerKID == JWK(a.signingKey.publicKey).thumbprint)
            #expect(
                try SignedRoamingPointer(json: signed.bytes).accept(in: chain, roamingID: Self.roamingID) == pointer)
            let jws = try RosterTests.object(signed.bytes)
            let covered = try "\(#require(jws["protected"] as? String)).\(#require(jws["payload"] as? String))"
            #expect(signed.sha256 == SHA256.hash(data: Data(covered.utf8)).hexText)
        }
    }

    @Test func aParkedPointerSaysSoAndAnUnforcedOneSaysNothing() throws {
        let (_, a, b, _) = try Self.chain()
        let parked = try Self.payload(Self.pointer(mac: nil).signed(by: RoamingSigner(a)), a)
        #expect(parked["mac"] is NSNull)
        #expect(parked["forcedFrom"] == nil)
        #expect(Set(parked.keys) == ["format", "roamingID", "sequence", "mac", "manifest", "checkpointAt", "writeID"])
        let from = b.deviceID.hexText
        let forced = try Self.payload(
            Self.pointer(mac: a.deviceID.hexText, forcedFrom: .init(mac: from, sequence: 8)).signed(
                by: RoamingSigner(a)),
            a)
        #expect(forced["forcedFrom"] as? [String: AnyHashable] == ["mac": from, "sequence": 8])
        #expect(forced["checkpointAt"] as? Int == 1_800_000_000)
    }

    @Test func onlyThePointersMacOrAnyMacParkingItSigns() throws {
        let (chain, a, b, recovery) = try Self.chain()
        let named = try Self.pointer(mac: a.deviceID.hexText).signed(by: RoamingSigner(b))
        #expect(throws: JOSE.Problem.mismatched("the pointer names a Mac other than the one that signed it")) {
            try named.accept(in: chain, roamingID: Self.roamingID)
        }
        let parked = try Self.pointer(mac: nil).signed(by: RoamingSigner(b))
        #expect(throws: Never.self) { try parked.accept(in: chain, roamingID: Self.roamingID) }
        #expect(throws: JOSE.Problem.badSignature) {
            try Self.pointer(mac: nil).signed(by: RoamingSigner(RosterTests.keys())).accept(
                in: chain, roamingID: Self.roamingID)
        }
        #expect(throws: JOSE.Problem.malformed("a Mac signs a pointer")) {
            try Self.pointer(mac: nil).signed(by: RoamingSigner(recovery))
        }
        #expect(throws: JOSE.Problem.mismatched("the pointer is another machine's")) {
            try parked.accept(in: chain, roamingID: RoamingIDs.make())
        }
    }

    @Test func aRemovedMacsPointerIsAcceptedAsItsRemovalRecordsIt() throws {
        let (chain, a, b, _) = try Self.chain()
        let signed = try Self.pointer(mac: b.deviceID.hexText).signed(by: RoamingSigner(b))
        let other = try Self.pointer(mac: nil).signed(by: RoamingSigner(b))
        var removed = chain
        try removed.append(
            RosterTests.next(chain.newest, names: [:], by: [a.signingKey]) {
                $0.macs.removeAll { $0.device == b.deviceID.hexText }
                $0.removed = RoamingRemoval(
                    device: b.deviceID.hexText,
                    machines: [
                        .init(
                            roamingID: Self.roamingID, pointer: .init(sequence: 9, sha256: signed.sha256),
                            manifest: Self.manifest)
                    ])
            })

        #expect(try signed.accept(in: removed, roamingID: Self.roamingID).sequence == 9)
        #expect(throws: JOSE.Problem.badSignature) { try other.accept(in: removed, roamingID: Self.roamingID) }
    }

    @Test func aPointerOfAnotherFormatOrManifestNameIsRefused() throws {
        let (chain, a, _, _) = try Self.chain()
        var later = Self.pointer(mac: nil)
        later.format = 2
        #expect(throws: JOSE.Problem.unsupported("pointer format 2")) {
            try later.signed(by: RoamingSigner(a)).accept(in: chain, roamingID: Self.roamingID)
        }
        var name = Self.pointer(mac: nil)
        name.manifest = "manifests/" + Self.manifest
        #expect(throws: JOSE.Problem.malformed("the pointer's manifest is not a SHA-256")) {
            try name.signed(by: RoamingSigner(a)).accept(in: chain, roamingID: Self.roamingID)
        }
        var forced = Self.pointer(mac: nil, forcedFrom: .init(mac: a.deviceID.hexText, sequence: 9))
        forced.mac = nil
        #expect(throws: JOSE.Problem.malformed("the pointer's machine, sequence, Mac, writeID or forcedFrom")) {
            try forced.signed(by: RoamingSigner(a)).accept(in: chain, roamingID: Self.roamingID)
        }
        let json = Data(
            #"{"checkpointAt":1,"format":1,"manifest":"\#(Self.manifest)","roamingID":"\#(Self.roamingID)","sequence":1,"writeID":"00112233445566778899aabbccddeeff"}"#
                .utf8)
        let jws = try JWS.sign(
            json, header: JOSEHeader(kid: JWK(a.signingKey.publicKey).thumbprint), with: a.signingKey)
        #expect(throws: JOSE.Problem.malformed("the pointer is not what it should hold")) {
            try SignedRoamingPointer(json: jws.encoded()).accept(in: chain, roamingID: Self.roamingID)
        }
    }
}
