import CryptoKit
import Foundation

// A roaming machine's pointer, machines/<roamingID>/pointer.json (ADR-0260 point 6): a JWS, ES256, in the Flattened
// JSON Serialization, by the Mac that wrote it, whose `kid` is its signing key's thumbprint. It names the machine's Mac,
// the sequence that fences each write and the newest checkpoint's manifest.
public struct RoamingPointer: Codable, Hashable, Sendable {
    public static let format = 1

    // The Mac and the sequence a forced move, or the answer to a rollback, took the machine from.
    public struct Force: Codable, Hashable, Sendable {
        public var mac: String
        public var sequence: UInt64

        public init(mac: String, sequence: UInt64) {
            self.mac = mac
            self.sequence = sequence
        }
    }

    public var format: Int
    public var roamingID: String
    public var sequence: UInt64
    // The machine's Mac's device ID, or nil once parked, which the JSON holds as null.
    public var mac: String?
    // The digest of the newest checkpoint's manifest.
    public var manifest: String
    public var checkpointAt: Date
    // New for each write, so that a write whose answer was lost is known as this Mac's own.
    public var writeID: String
    public var forcedFrom: Force?

    public init(
        format: Int = Self.format, roamingID: String, sequence: UInt64, mac: String?, manifest: String,
        checkpointAt: Date, writeID: String = RoamingIDs.make(), forcedFrom: Force? = nil
    ) {
        self.format = format
        self.roamingID = roamingID
        self.sequence = sequence
        self.mac = mac
        self.manifest = manifest
        self.checkpointAt = checkpointAt
        self.writeID = writeID
        self.forcedFrom = forcedFrom
    }

    enum CodingKeys: String, CodingKey {
        case format
        case roamingID
        case sequence
        case mac
        case manifest
        case checkpointAt
        case writeID
        case forcedFrom
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(Int.self, forKey: .format)
        roamingID = try container.decode(String.self, forKey: .roamingID)
        sequence = try container.decode(UInt64.self, forKey: .sequence)
        mac = try container.decode(String?.self, forKey: .mac)
        manifest = try container.decode(String.self, forKey: .manifest)
        checkpointAt = try container.decode(Date.self, forKey: .checkpointAt)
        writeID = try container.decode(String.self, forKey: .writeID)
        forcedFrom = try container.decodeIfPresent(Force.self, forKey: .forcedFrom)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(roamingID, forKey: .roamingID)
        try container.encode(sequence, forKey: .sequence)
        try container.encode(mac, forKey: .mac)
        try container.encode(manifest, forKey: .manifest)
        try container.encode(checkpointAt, forKey: .checkpointAt)
        try container.encode(writeID, forKey: .writeID)
        try container.encodeIfPresent(forcedFrom, forKey: .forcedFrom)
    }

    // A pointer is a Mac's, never the recovery key's.
    public func signed(by signer: RoamingSigner) throws -> SignedRoamingPointer {
        guard signer.device != nil else { throw JOSE.Problem.malformed("a Mac signs a pointer") }
        let jws = try JWS.sign(
            JOSE.encode(self), header: JOSEHeader(kid: JWK(signer.key.publicKey).thumbprint), with: signer.key)
        return try SignedRoamingPointer(json: jws.encoded())
    }

    func check() throws(JOSE.Problem) {
        guard format == Self.format else { throw .unsupported("pointer format \(format)") }
        guard manifest.isASCIIHex(count: 64, allowingUppercase: false) else {
            throw .malformed("the pointer's manifest is not a SHA-256")
        }
        guard RoamingIDs.isID(roamingID), sequence >= 1, mac.map(RoamingIDs.isID) ?? true, RoamingIDs.isID(writeID),
            forcedFrom.map({ RoamingIDs.isID($0.mac) && $0.sequence < sequence }) ?? true
        else { throw .malformed("the pointer's machine, sequence, Mac, writeID or forcedFrom") }
    }
}

// A pointer's bytes as the store holds them, its signer named by `kid` and not yet verified.
public struct SignedRoamingPointer: Hashable, Sendable {
    public let bytes: Data
    public let signerKID: String
    let jws: JWS

    public init(json: Data) throws(JOSE.Problem) {
        bytes = json
        jws = try JWS(json: json)
        guard let kid = jws.header.kid else { throw .malformed("the pointer's protected header names no kid") }
        signerKID = kid
    }

    // The SHA-256 of what its signature covers, the same for every serialization of it.
    public var sha256: String {
        jws.digest
    }

    // Accepted when a Mac of the newest roster signed it and, when it names a Mac, that Mac; or a Mac a roster removed,
    // whose removal records it by its sequence and digest. Anything else is `objectUnverified`'s.
    public func accept(in chain: RosterChain, roamingID: String) throws(JOSE.Problem) -> RoamingPointer {
        if let mac = chain.newest.macs.first(where: { $0.signerKID == signerKID }) {
            let pointer = try opened(roamingID: roamingID, key: mac.signingKey.signingKey())
            guard pointer.mac == nil || pointer.mac == mac.device else {
                throw .mismatched("the pointer names a Mac other than the one that signed it")
            }
            return pointer
        }
        for removed in chain.removed where removed.mac.signerKID == signerKID {
            let pointer = try opened(roamingID: roamingID, key: removed.mac.signingKey.signingKey())
            let recorded = RoamingRemoval.Pointer(sequence: pointer.sequence, sha256: sha256)
            if removed.machines.contains(where: { $0.roamingID == roamingID && $0.pointer == recorded }) {
                return pointer
            }
        }
        throw .badSignature
    }

    private func opened(roamingID: String, key: P256.Signing.PublicKey) throws(JOSE.Problem) -> RoamingPointer {
        let pointer = try JOSE.decode(RoamingPointer.self, from: jws.payload(verifiedWith: key), "the pointer")
        try pointer.check()
        guard pointer.roamingID == roamingID else { throw .mismatched("the pointer is another machine's") }
        return pointer
    }
}
