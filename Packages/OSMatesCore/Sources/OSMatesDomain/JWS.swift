import CryptoKit
import Foundation

// A JWS in the Flattened JSON Serialization, ES256 alone, its signature r || s (RFC 7515 sections 5 and 7.2.2, RFC 7518
// section 3.4). A key protector is one (ADR-0260 point 14).
public struct JWS: Hashable, Sendable {
    struct Serialized: Codable, Hashable, Sendable {
        var protected: String
        var header: JOSEHeader?
        var payload: String
        var signature: String
    }

    let serialized: Serialized
    public let protectedHeader: JOSEHeader
    // The protected header and the unprotected one; `alg` is the protected header's.
    public let header: JOSEHeader

    public static func sign(_ payload: Data, header: JOSEHeader, with key: some JOSESigningKey) throws -> JWS {
        var header = header
        header.alg = JOSE.es256
        let protected = Base64URL.encode(try JOSE.encode(header))
        let encodedPayload = Base64URL.encode(payload)
        let signature = try key.signature(for: Data((protected + "." + encodedPayload).utf8))
        return JWS(
            serialized: Serialized(
                protected: protected, payload: encodedPayload,
                signature: Base64URL.encode(signature.rawRepresentation)),
            header: header)
    }

    private init(serialized: Serialized, header: JOSEHeader) {
        self.serialized = serialized
        protectedHeader = header
        self.header = header
    }

    public init(json: Data) throws(JOSE.Problem) {
        serialized = try JOSE.decode(Serialized.self, from: json, "the JWS")
        let protected = try JOSE.decode(
            JOSEHeader.self, from: JOSE.bytes(serialized.protected, "protected"), "the JWS's protected header")
        guard protected.alg == JOSE.es256 else { throw .unsupported(protected.alg ?? "no alg") }
        protectedHeader = protected
        header = try JOSEHeader.union([protected, serialized.header])
    }

    public func encoded() throws -> Data {
        try JOSE.encode(serialized)
    }

    // The SHA-256 of what the signature covers, the protected header and the payload as signed: the same for every
    // serialization of one signed object.
    public var digest: String {
        SHA256.hash(data: Data((serialized.protected + "." + serialized.payload).utf8)).hexText
    }

    // The payload, once the signature verifies with `key`.
    public func payload(verifiedWith key: P256.Signing.PublicKey) throws(JOSE.Problem) -> Data {
        let signature = try JOSE.bytes(serialized.signature, "signature")
        guard let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature), signature.count == 64,
            key.isValidSignature(parsed, for: Data((serialized.protected + "." + serialized.payload).utf8))
        else { throw .badSignature }
        return try JOSE.bytes(serialized.payload, "payload")
    }
}

extension JWS {
    // A JWS in the General JSON Serialization: one payload with a signature of each signer, ES256 alone, each naming its
    // signer by `kid` (RFC 7515 section 7.2.1). A roster is one, so that a roster that names a new recovery recipient
    // carries that key's signature too (ADR-0260 point 7).
    public struct General: Hashable, Sendable {
        struct Signature: Codable, Hashable, Sendable {
            var protected: String
            var header: JOSEHeader?
            var signature: String
        }

        struct Serialized: Codable, Hashable, Sendable {
            var payload: String
            var signatures: [Signature]
        }

        let serialized: Serialized
        // Each signature's protected and unprotected header, in order.
        public let headers: [JOSEHeader]

        public static func sign(_ payload: Data, by signers: [any JOSESigningKey]) throws -> General {
            let encodedPayload = Base64URL.encode(payload)
            var signatures: [Signature] = []
            for signer in signers {
                let header = JOSEHeader(alg: JOSE.es256, kid: JWK(signer.publicKey).thumbprint)
                let protected = Base64URL.encode(try JOSE.encode(header))
                let signature = try signer.signature(for: Data((protected + "." + encodedPayload).utf8))
                signatures.append(
                    Signature(protected: protected, signature: Base64URL.encode(signature.rawRepresentation)))
            }
            return try General(json: JOSE.encode(Serialized(payload: encodedPayload, signatures: signatures)))
        }

        public init(json: Data) throws(JOSE.Problem) {
            serialized = try JOSE.decode(Serialized.self, from: json, "the JWS")
            guard !serialized.signatures.isEmpty else { throw .malformed("the JWS has no signature") }
            var headers: [JOSEHeader] = []
            for signature in serialized.signatures {
                let protected = try JOSE.decode(
                    JOSEHeader.self, from: JOSE.bytes(signature.protected, "protected"), "a signature's header")
                guard protected.alg == JOSE.es256 else { throw .unsupported(protected.alg ?? "no alg") }
                let header = try JOSEHeader.union([protected, signature.header])
                guard header.kid != nil else { throw .malformed("a signature names no kid") }
                headers.append(header)
            }
            let kids = headers.compactMap(\.kid)
            guard Set(kids).count == kids.count else { throw .malformed("two signatures have one kid") }
            self.headers = headers
            _ = try JOSE.bytes(serialized.payload, "payload")
        }

        public func encoded() throws -> Data {
            try JOSE.encode(serialized)
        }

        // The signers' `kid`s, in order.
        public var kids: [String] {
            headers.compactMap(\.kid)
        }

        // The SHA-256 of the payload as signed, which every signature covers: the same for every serialization of one
        // payload, whatever its signatures.
        public var digest: String {
            SHA256.hash(data: Data(serialized.payload.utf8)).hexText
        }

        // What it says before any signature is checked, to find the keys that should have signed it.
        public func unverifiedPayload() throws(JOSE.Problem) -> Data {
            try JOSE.bytes(serialized.payload, "payload")
        }

        public func verify(kid: String, with key: P256.Signing.PublicKey) throws(JOSE.Problem) {
            guard let index = headers.firstIndex(where: { $0.kid == kid }) else { throw .badSignature }
            let entry = serialized.signatures[index]
            let signature = try JOSE.bytes(entry.signature, "signature")
            guard let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature), signature.count == 64,
                key.isValidSignature(parsed, for: Data((entry.protected + "." + serialized.payload).utf8))
            else { throw .badSignature }
        }
    }
}
