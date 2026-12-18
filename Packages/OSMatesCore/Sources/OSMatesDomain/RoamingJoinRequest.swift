import CryptoKit
import Foundation

// A new Mac's request to join a store, `requests/<deviceID>.json` (ADR-0260 point 7): a JWS, ES256, in the Flattened
// JSON Serialization, signed by the key it carries, whose protected header names it by `kid` and `jwk`. Its payload
// holds the format, the store's ID, the Mac's device ID, its keys' kind, its public keys, the roster it read, and
// `name`, a JWE in the General JSON Serialization sealed with HPKE-7-KE to that roster's Macs, whose plaintext holds
// the store's ID, the device ID and the Mac's name.
public struct RoamingJoinRequest: Sendable {
    public static let format = 1

    struct Payload: Codable {
        var format: Int
        var store: String
        var device: String
        var keyKind: DeviceKeys.Kind
        var agreementKey: JWK
        var signingKey: JWK
        var roster: UInt64
        var name: JWE.Serialized
    }

    struct Name: Codable {
        var store: String
        var device: String
        var name: String
    }

    public let bytes: Data
    public let store: String
    public let mac: RoamingMac
    public let roster: UInt64
    let sealedName: JWE

    public static func make(_ keys: DeviceKeys, name: String, roster: Roster) throws -> RoamingJoinRequest {
        let mac = RoamingMac(keys, approvedBy: nil)
        let sealed = try JWE.encrypt(
            JOSE.encode(Name(store: roster.store, device: mac.device, name: name)),
            to: roster.macs.map { ($0.kid, try $0.agreementKey.agreementKey()) }, header: JOSEHeader())
        let payload = Payload(
            format: format, store: roster.store, device: mac.device, keyKind: mac.keyKind,
            agreementKey: mac.agreementKey, signingKey: mac.signingKey, roster: roster.number, name: sealed.serialized)
        let jws = try JWS.sign(
            JOSE.encode(payload), header: JOSEHeader(kid: mac.signerKID, jwk: mac.signingKey), with: keys.signingKey)
        return try RoamingJoinRequest(json: jws.encoded())
    }

    // Its signature verified with the key it carries: it proves the request holds that key, not who made it, which the
    // fingerprints the person compares do.
    public init(json: Data) throws(JOSE.Problem) {
        bytes = json
        let jws = try JWS(json: json)
        guard let kid = jws.header.kid, let jwk = jws.protectedHeader.jwk, jwk.thumbprint == kid else {
            throw .malformed("the request's protected header names its signer by kid and jwk")
        }
        let payload = try JOSE.decode(Payload.self, from: jws.payload(verifiedWith: jwk.signingKey()), "the request")
        guard payload.format == Self.format else { throw .unsupported("request format \(payload.format)") }
        guard RoamingIDs.isID(payload.store), RoamingIDs.isID(payload.device), payload.signingKey == jwk,
            payload.agreementKey.thumbprint != kid
        else { throw .mismatched("the request's store, device or keys") }
        _ = try payload.agreementKey.agreementKey()
        guard let nameJSON = try? JOSE.encode(payload.name) else { throw .malformed("the request's name") }
        sealedName = try JWE(json: nameJSON)
        store = payload.store
        mac = RoamingMac(
            device: payload.device, keyKind: payload.keyKind, agreementKey: payload.agreementKey,
            signingKey: payload.signingKey, approvedBy: nil)
        roster = payload.roster
    }

    // The Mac's name, opened by a Mac of the roster it was sealed to.
    public func name(kid: String, key: some JOSEAgreementKey) throws(JOSE.Problem) -> String {
        let opened = try JOSE.decode(Name.self, from: sealedName.plaintext(kid: kid, key: key), "the request's name")
        guard opened.store == store, opened.device == mac.device,
            (1...Roster.longestName).contains(opened.name.utf8.count)
        else { throw .mismatched("the name is another request's") }
        return opened.name
    }

    public var recipients: [String] {
        sealedName.kids
    }
}
