import CryptoKit
import Foundation

// A roaming machine's key protector of one epoch, `machines/<roamingID>/keys/<epoch>.json` (ADR-0260 point 14): a
// JWS, ES256, in the Flattened JSON Serialization, signed by a Mac of the roster or its recovery key, whose protected
// header names the signer by `kid` and `jwk`. Its payload holds the format, the `roamingID`, the epoch, the roster it
// is sealed for, the roster its epoch began under, `signer`, the signing Mac's device ID or nil for the recovery key,
// the recipients' `kid`s, and `jwe`, a JWE in the General JSON Serialization sealed with HPKE-7-KE to that roster's
// Macs and recovery recipient. The JWE's protected header names the `roamingID` and the epoch, and its plaintext is a
// bundle's key protector's: the machine key of that one epoch.
public struct RoamingKeyProtector: Sendable {
    public static let format = 1

    struct Payload: Codable {
        var format: Int
        var roamingID: String
        var epoch: UInt64
        var roster: UInt64
        var began: UInt64
        var signer: String?
        var recipients: [String]
        var jwe: JWE.Serialized
    }

    public let bytes: Data
    // The SHA-256 of what its signature covers, the same for every serialization of it.
    public let sha256: String
    public let roamingID: String
    public let epoch: UInt64
    public let roster: UInt64
    public let began: UInt64
    public let signer: String?
    // The signing key's `kid`, which `accept` checks against the chain.
    public let signerKID: String
    public let recipients: [String]
    let jwe: JWE

    // Sealed to `roster`'s Macs and recovery recipient, and signed by `keys` or by the recovery key.
    public static func seal(
        _ key: Data, roamingID: String, epoch: UInt64, began: UInt64, for roster: Roster,
        signedBy signer: RoamingSigner
    ) throws -> RoamingKeyProtector {
        guard key.count == MachineKey.size else { throw JOSE.Problem.malformed("a machine key is 256 bits") }
        let plaintext = KeyProtector.Plaintext(keys: [.init(epoch: epoch, key: Base64URL.encode(key))])
        let recipients =
            try roster.macs.map { ($0.kid, try $0.agreementKey.agreementKey()) }
            + [(roster.recovery.kid, try roster.recovery.agreementKey.agreementKey())]
        let jwe = try JWE.encrypt(
            JOSE.encode(plaintext), to: recipients, header: JOSEHeader(roamingID: roamingID, epoch: epoch))
        let payload = Payload(
            format: format, roamingID: roamingID, epoch: epoch, roster: roster.number, began: began,
            signer: signer.device, recipients: recipients.map(\.0), jwe: jwe.serialized)
        let jwk = JWK(signer.key.publicKey)
        let jws = try JWS.sign(
            JOSE.encode(payload), header: JOSEHeader(kid: jwk.thumbprint, jwk: jwk), with: signer.key)
        return try RoamingKeyProtector(json: jws.encoded())
    }

    // Its signature verified with the key its protected header names: whether that key may sign it is `accept`'s.
    public init(json: Data) throws(JOSE.Problem) {
        bytes = json
        let jws = try JWS(json: json)
        sha256 = jws.digest
        guard let kid = jws.header.kid, let jwk = jws.protectedHeader.jwk, jwk.thumbprint == kid else {
            throw .malformed("the key protector's protected header names its signer by kid and jwk")
        }
        let payload = try JOSE.decode(
            Payload.self, from: jws.payload(verifiedWith: jwk.signingKey()), "the key protector")
        guard payload.format == Self.format else { throw .unsupported("key protector format \(payload.format)") }
        guard RoamingIDs.isID(payload.roamingID), payload.epoch >= MachineKeys.firstEpoch,
            payload.began >= 1, payload.began <= payload.roster, payload.signer.map(RoamingIDs.isID) ?? true
        else { throw .malformed("the key protector's machine, epoch, rosters or signer") }
        guard let json = try? JOSE.encode(payload.jwe) else { throw .malformed("the payload's jwe") }
        jwe = try JWE(json: json)
        guard jwe.protectedHeader.roamingID == payload.roamingID, jwe.protectedHeader.epoch == payload.epoch else {
            throw .mismatched("the JWE names another machine or epoch")
        }
        guard !payload.recipients.isEmpty, Set(payload.recipients).count == payload.recipients.count,
            Set(payload.recipients) == Set(jwe.kids)
        else { throw .mismatched("the payload's recipients are not the JWE's") }
        roamingID = payload.roamingID
        epoch = payload.epoch
        roster = payload.roster
        began = payload.began
        signer = payload.signer
        signerKID = kid
        recipients = payload.recipients
    }

    // Whether a Mac opens or adopts it: sealed for a roster of the chain, to exactly that roster's Macs and recovery
    // recipient, at the place it is kept, and signed by a Mac or the recovery key of the newest roster or by a removed
    // Mac whose removal records it.
    public func accept(in chain: RosterChain, at roamingID: String, epoch: UInt64) throws(JOSE.Problem) {
        guard self.roamingID == roamingID, self.epoch == epoch else {
            throw .mismatched("the key protector is another machine's or epoch's")
        }
        guard let sealedFor = chain.roster(roster), began <= roster else {
            throw .mismatched("the key protector is sealed for a roster this Mac doesn't hold")
        }
        guard Set(recipients) == sealedFor.recipients else {
            throw .mismatched("the key protector's recipients are not roster \(roster)'s")
        }
        let newest = chain.newest
        if let device = signer {
            if newest.mac(device)?.signerKID == signerKID { return }
            let digest = sha256
            let recorded = chain.removed.contains { removed in
                removed.mac.device == device && removed.mac.signerKID == signerKID
                    && removed.machines.contains { $0.roamingID == roamingID && $0.keyProtectors.contains(digest) }
            }
            guard recorded else { throw .badSignature }
        } else {
            guard newest.recovery.signerKID == signerKID else { throw .badSignature }
        }
    }

    // The machine key of its epoch, 256 bits.
    public func key(kid: String, key: some JOSEAgreementKey) throws(JOSE.Problem) -> Data {
        guard recipients.contains(kid) else { throw .notARecipient }
        let plaintext = try JOSE.decode(
            KeyProtector.Plaintext.self, from: jwe.plaintext(kid: kid, key: key), "the machine's key")
        guard plaintext.keys.count == 1, let only = plaintext.keys.first, only.epoch == epoch else {
            throw .malformed("the key protector holds its own epoch's key")
        }
        let machineKey = try JOSE.bytes(only.key, "key")
        guard machineKey.count == MachineKey.size else { throw .malformed("a machine key is 256 bits") }
        return machineKey
    }
}

// Who signs what a Mac writes to a store: its device keys, or the store's recovery key.
public struct RoamingSigner: Sendable {
    public let device: String?
    public let key: any JOSESigningKey

    public init(_ keys: DeviceKeys) {
        device = keys.deviceID.hexText
        key = keys.signingKey
    }

    public init(_ recovery: RecoveryKey) {
        device = nil
        key = recovery.signingKey
    }
}
