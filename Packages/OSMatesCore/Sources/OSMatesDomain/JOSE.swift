import CryptoKit
import Foundation

// A P-256 signing key whose private half may be in the Secure Enclave, in the login keychain or derived from a recovery
// key (ADR-0260 point 15). CryptoKit's software and Secure Enclave keys already answer both.
public protocol JOSESigningKey: Sendable {
    var publicKey: P256.Signing.PublicKey { get }
    func signature<D: DataProtocol>(for data: D) throws -> P256.Signing.ECDSASignature
}

// A P-256 key agreement key that HPKE opens with, wherever its private half is (ADR-0260 points 14 and 15). From macOS
// 14 a Secure Enclave key is an HPKE recipient.
public protocol JOSEAgreementKey: HPKEDiffieHellmanPrivateKey, Sendable
where PublicKey == P256.KeyAgreement.PublicKey {}

extension P256.Signing.PrivateKey: JOSESigningKey {}
extension SecureEnclave.P256.Signing.PrivateKey: JOSESigningKey {}
extension P256.KeyAgreement.PrivateKey: JOSEAgreementKey {}
extension SecureEnclave.P256.KeyAgreement.PrivateKey: JOSEAgreementKey {}

// What the JWS and the JWE of ADR-0260 point 14 share: the problems, the JOSE Header and JSON that names no member twice.
public enum JOSE {
    public static let es256 = "ES256"
    public static let hpke7KE = "HPKE-7-KE"
    public static let a256GCM = "A256GCM"
    public static let direct = "dir"

    public enum Problem: Error, Hashable, Sendable {
        // Not JSON of the form, the members or the sizes this code reads.
        case malformed(String)
        // An algorithm, a critical extension or a compression this code doesn't take.
        case unsupported(String)
        case badSignature
        // No recipient has this key's `kid`.
        case notARecipient
        // The key doesn't open it, or it was changed.
        case undecryptable
        // It verifies, yet says other than its clear header, its name or the caller expects.
        case mismatched(String)
    }

    // RFC 7515 section 2: base64url with no padding.
    static func bytes(_ text: String, _ member: String) throws(Problem) -> Data {
        guard !text.contains("="), let data = Base64URL.decode(text) else {
            throw .malformed("\(member) is not base64url")
        }
        return data
    }

    // RFC 7515 section 5.2 and RFC 7516 section 5.2 have a parser refuse a JSON object that names a member twice, or
    // take the last; Foundation takes the first, so any object of `json` that does is refused.
    static func decode<T: Decodable>(_ type: T.Type, from json: Data, _ what: String) throws(Problem) -> T {
        let value: T
        do {
            value = try decoder.decode(type, from: json)
        } catch {
            throw .malformed("\(what) is not what it should hold")
        }
        guard namesEachMemberOnce(json) else { throw .malformed("\(what) names a member twice") }
        return value
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    // NumericDate, as JWTs write a time (RFC 7519 section 2).
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder.sorted()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    // Walks JSON that already parsed: each object's member names, unescaped, at any depth.
    static func namesEachMemberOnce(_ json: Data) -> Bool {
        let bytes = [UInt8](json)
        var scopes: [Set<String>?] = []
        var expectingName = false
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"):
                scopes.append([])
                expectingName = true
            case UInt8(ascii: "["):
                scopes.append(nil)
                expectingName = false
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard scopes.popLast() != nil else { return false }
                expectingName = false
            case UInt8(ascii: ","):
                expectingName = scopes.last.map { $0 != nil } ?? false
            case UInt8(ascii: "\""):
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < bytes.count else { return false }
                if expectingName, case .some(.some(var names)) = scopes.last {
                    guard let name = try? decoder.decode(String.self, from: Data(bytes[start...index])),
                        names.insert(name).inserted
                    else { return false }
                    scopes[scopes.count - 1] = names
                    expectingName = false
                }
            default:
                break
            }
            index += 1
        }
        return scopes.isEmpty
    }
}

// A P-256 public key as RFC 7518 section 6.2 writes it, which names its key by its RFC 7638 thumbprint.
public struct JWK: Codable, Hashable, Sendable {
    public var kty: String
    public var crv: String
    public var x: String
    public var y: String

    public init(_ key: P256.Signing.PublicKey) {
        self.init(raw: key.rawRepresentation)
    }

    public init(_ key: P256.KeyAgreement.PublicKey) {
        self.init(raw: key.rawRepresentation)
    }

    private init(raw: Data) {
        kty = "EC"
        crv = "P-256"
        x = Base64URL.encode(raw.prefix(32))
        y = Base64URL.encode(raw.suffix(32))
    }

    // The SHA-256 of the required members in lexicographic order, with no whitespace, in base64url.
    public var thumbprint: String {
        let members = #"{"crv":"\#(crv)","kty":"\#(kty)","x":"\#(x)","y":"\#(y)"}"#
        return Base64URL.encode(Data(SHA256.hash(data: Data(members.utf8))))
    }

    public func signingKey() throws(JOSE.Problem) -> P256.Signing.PublicKey {
        let point = try point()
        guard let key = try? P256.Signing.PublicKey(x963Representation: point) else {
            throw .malformed("the jwk is not a P-256 point")
        }
        return key
    }

    public func agreementKey() throws(JOSE.Problem) -> P256.KeyAgreement.PublicKey {
        let point = try point()
        guard let key = try? P256.KeyAgreement.PublicKey(x963Representation: point) else {
            throw .malformed("the jwk is not a P-256 point")
        }
        return key
    }

    // Uncompressed, as x963Representation checks that it is on the curve and rawRepresentation does not.
    private func point() throws(JOSE.Problem) -> Data {
        guard kty == "EC", crv == "P-256" else { throw .unsupported("\(kty) \(crv)") }
        let x = try JOSE.bytes(x, "x")
        let y = try JOSE.bytes(y, "y")
        guard x.count == 32, y.count == 32 else { throw .malformed("the jwk is not a P-256 point") }
        return Data([4]) + x + y
    }
}

// The Header Parameters these objects use: RFC 7515's and RFC 7516's, draft-ietf-jose-hpke-encrypt-22's `ek`, and the
// format, roaming machine, key epoch and signing Mac that a store's key protector and manifest name (ADR-0260 point
// 14). Others are ignored, as RFC 7515 section 4 has it, but for `crit` and `zip`, which this code can't honour.
public struct JOSEHeader: Codable, Hashable, Sendable {
    public var alg: String?
    public var enc: String?
    public var kid: String?
    // The signer's public key.
    public var jwk: JWK?
    // The HPKE encapsulated key, base64url.
    public var ek: String?
    public var crit: [String]?
    public var zip: String?
    public var format: Int?
    public var roamingID: String?
    public var epoch: UInt64?
    // The device ID of the Mac whose JWS a manifest's JWE holds.
    public var signer: String?

    public init(
        alg: String? = nil, enc: String? = nil, kid: String? = nil, jwk: JWK? = nil, ek: String? = nil,
        format: Int? = nil, roamingID: String? = nil, epoch: UInt64? = nil, signer: String? = nil
    ) {
        self.alg = alg
        self.enc = enc
        self.kid = kid
        self.jwk = jwk
        self.ek = ek
        self.format = format
        self.roamingID = roamingID
        self.epoch = epoch
        self.signer = signer
    }

    // The JOSE Header of a recipient or a signature: its parts may not name a parameter twice (RFC 7516 section 7.2.1).
    static func union(_ parts: [JOSEHeader?]) throws(JOSE.Problem) -> JOSEHeader {
        var union = JOSEHeader()
        for case let part? in parts {
            try union.take(\.alg, "alg", from: part)
            try union.take(\.enc, "enc", from: part)
            try union.take(\.kid, "kid", from: part)
            try union.take(\.jwk, "jwk", from: part)
            try union.take(\.ek, "ek", from: part)
            try union.take(\.crit, "crit", from: part)
            try union.take(\.zip, "zip", from: part)
            try union.take(\.format, "format", from: part)
            try union.take(\.roamingID, "roamingID", from: part)
            try union.take(\.epoch, "epoch", from: part)
            try union.take(\.signer, "signer", from: part)
        }
        guard union.crit == nil else { throw .unsupported("crit") }
        guard union.zip == nil else { throw .unsupported("zip") }
        return union
    }

    private mutating func take<Value>(
        _ parameter: WritableKeyPath<JOSEHeader, Value?>, _ name: String, from part: JOSEHeader
    ) throws(JOSE.Problem) {
        guard let value = part[keyPath: parameter] else { return }
        guard self[keyPath: parameter] == nil else { throw .malformed("the header names \(name) twice") }
        self[keyPath: parameter] = value
    }
}
