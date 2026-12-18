import CryptoKit
import Foundation

// A JWE in the JSON Serialization with its content in A256GCM (RFC 7516 section 7.2, RFC 7518 section 5.3): the General
// form, whose recipients each get the content key through HPKE-7-KE, draft-ietf-jose-hpke-encrypt-22's Key Encryption,
// or the Flattened form with `dir` (RFC 7518 section 4.5). Key protectors and the roster's names are the first,
// manifests the second (ADR-0260 points 7 and 14).
public struct JWE: Hashable, Sendable {
    struct Recipient: Codable, Hashable, Sendable {
        var header: JOSEHeader?
        var encryptedKey: String?

        enum CodingKeys: String, CodingKey {
            case header
            case encryptedKey = "encrypted_key"
        }
    }

    struct Serialized: Codable, Hashable, Sendable {
        var protected: String?
        var unprotected: JOSEHeader?
        var recipients: [Recipient]?
        var header: JOSEHeader?
        var encryptedKey: String?
        var aad: String?
        var iv: String?
        var ciphertext: String
        var tag: String?

        enum CodingKeys: String, CodingKey {
            case protected
            case unprotected
            case recipients
            case header
            case encryptedKey = "encrypted_key"
            case aad
            case iv
            case ciphertext
            case tag
        }
    }

    static let ciphersuite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static let keySize = 32

    let serialized: Serialized
    let recipients: [Recipient]
    public let protectedHeader: JOSEHeader
    // Each recipient's JOSE Header, in the recipients' order.
    let headers: [JOSEHeader]

    // The content key sealed with HPKE to each recipient's key, named by its `kid`.
    public static func encrypt(
        _ plaintext: Data, to recipients: [(kid: String, key: P256.KeyAgreement.PublicKey)], header: JOSEHeader
    ) throws -> JWE {
        guard !recipients.isEmpty, Set(recipients.map(\.kid)).count == recipients.count else {
            throw JOSE.Problem.malformed("a JWE's recipients are one or more keys, each with its own kid")
        }
        let key = SymmetricKey(size: .bits256)
        let contentKey = key.withUnsafeBytes { Data($0) }
        var sealed: [Recipient] = []
        for recipient in recipients {
            var sender = try HPKE.Sender(
                recipientKey: recipient.key, ciphersuite: ciphersuite, info: recipientStructure(JOSE.a256GCM))
            let encryptedKey = try sender.seal(contentKey)
            sealed.append(
                Recipient(
                    header: JOSEHeader(
                        alg: JOSE.hpke7KE, kid: recipient.kid, ek: Base64URL.encode(sender.encapsulatedKey)),
                    encryptedKey: Base64URL.encode(encryptedKey)))
        }
        return try JWE(plaintext, key: key, header: header, recipients: sealed, flattened: false)
    }

    public static func encrypt(_ plaintext: Data, directKey: SymmetricKey, header: JOSEHeader) throws -> JWE {
        guard directKey.bitCount == keySize * 8 else { throw JOSE.Problem.malformed("A256GCM takes a 256-bit key") }
        var header = header
        header.alg = JOSE.direct
        return try JWE(plaintext, key: directKey, header: header, recipients: [Recipient()], flattened: true)
    }

    private init(
        _ plaintext: Data, key: SymmetricKey, header: JOSEHeader, recipients: [Recipient], flattened: Bool
    ) throws {
        var header = header
        header.enc = JOSE.a256GCM
        let protected = Base64URL.encode(try JOSE.encode(header))
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Data(protected.utf8))
        serialized = Serialized(
            protected: protected, recipients: flattened ? nil : recipients,
            header: flattened ? recipients.first?.header : nil,
            encryptedKey: flattened ? recipients.first?.encryptedKey : nil, iv: Base64URL.encode(Data(box.nonce)),
            ciphertext: Base64URL.encode(box.ciphertext), tag: Base64URL.encode(box.tag))
        self.recipients = recipients
        protectedHeader = header
        var headers: [JOSEHeader] = []
        for recipient in recipients {
            headers.append(try JOSEHeader.union([header, recipient.header]))
        }
        self.headers = headers
    }

    public init(json: Data) throws(JOSE.Problem) {
        serialized = try JOSE.decode(Serialized.self, from: json, "the JWE")
        guard let protected = serialized.protected else { throw .malformed("the JWE has no protected header") }
        protectedHeader = try JOSE.decode(
            JOSEHeader.self, from: JOSE.bytes(protected, "protected"), "the JWE's protected header")
        guard protectedHeader.enc == JOSE.a256GCM else { throw .unsupported(protectedHeader.enc ?? "no enc") }
        if let recipients = serialized.recipients {
            guard !recipients.isEmpty, serialized.header == nil, serialized.encryptedKey == nil else {
                throw .malformed("the JWE is neither General nor Flattened")
            }
            self.recipients = recipients
        } else {
            recipients = [Recipient(header: serialized.header, encryptedKey: serialized.encryptedKey)]
        }
        var headers: [JOSEHeader] = []
        for recipient in recipients {
            let header = try JOSEHeader.union([protectedHeader, serialized.unprotected, recipient.header])
            try Self.check(header, recipient, of: recipients.count)
            headers.append(header)
        }
        let kids = headers.compactMap(\.kid)
        guard Set(kids).count == kids.count else { throw .malformed("two of the JWE's recipients have one kid") }
        self.headers = headers
        guard try JOSE.bytes(serialized.iv ?? "", "iv").count == 12,
            try JOSE.bytes(serialized.tag ?? "", "tag").count == 16
        else { throw .malformed("A256GCM takes a 96-bit iv and a 128-bit tag") }
        _ = try JOSE.bytes(serialized.ciphertext, "ciphertext")
        if let aad = serialized.aad {
            _ = try JOSE.bytes(aad, "aad")
        }
    }

    private static func check(_ header: JOSEHeader, _ recipient: Recipient, of count: Int) throws(JOSE.Problem) {
        switch header.alg {
        case JOSE.hpke7KE:
            guard header.kid != nil, try JOSE.bytes(header.ek ?? "", "ek").count == 65,
                try JOSE.bytes(recipient.encryptedKey ?? "", "encrypted_key").count == keySize + 16
            else { throw .malformed("an HPKE-7-KE recipient has a kid, a P-256 ek and an encrypted 256-bit key") }
        case JOSE.direct:
            guard count == 1, recipient.encryptedKey == nil else {
                throw .malformed("dir has one recipient and no encrypted key")
            }
        default:
            throw .unsupported(header.alg ?? "no alg")
        }
    }

    public func encoded() throws -> Data {
        try JOSE.encode(serialized)
    }

    // The recipients' `kid`s, in order; none for `dir`.
    public var kids: [String] {
        headers.compactMap(\.kid)
    }

    public func plaintext(kid: String, key: some JOSEAgreementKey) throws(JOSE.Problem) -> Data {
        guard let index = headers.firstIndex(where: { $0.alg == JOSE.hpke7KE && $0.kid == kid }) else {
            throw .notARecipient
        }
        let contentKey: Data
        do {
            var recipient = try HPKE.Recipient(
                privateKey: key, ciphersuite: Self.ciphersuite, info: Self.recipientStructure(JOSE.a256GCM),
                encapsulatedKey: JOSE.bytes(headers[index].ek ?? "", "ek"))
            contentKey = try recipient.open(JOSE.bytes(recipients[index].encryptedKey ?? "", "encrypted_key"))
        } catch {
            throw .undecryptable
        }
        guard contentKey.count == Self.keySize else { throw .undecryptable }
        return try content(key: SymmetricKey(data: contentKey))
    }

    public func plaintext(directKey: SymmetricKey) throws(JOSE.Problem) -> Data {
        guard headers.count == 1, headers[0].alg == JOSE.direct else { throw .unsupported("a key for dir") }
        return try content(key: directKey)
    }

    // RFC 7516 section 5.2 step 14: the protected header, then the JWE AAD after a period.
    private func content(key: SymmetricKey) throws(JOSE.Problem) -> Data {
        let aad = [serialized.protected, serialized.aad].compactMap(\.self).joined(separator: ".")
        guard
            let box = try? AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: JOSE.bytes(serialized.iv ?? "", "iv")),
                ciphertext: JOSE.bytes(serialized.ciphertext, "ciphertext"),
                tag: JOSE.bytes(serialized.tag ?? "", "tag")),
            let plaintext = try? AES.GCM.open(box, using: key, authenticating: Data(aad.utf8))
        else { throw .undecryptable }
        return plaintext
    }

    // draft-ietf-jose-hpke-encrypt-22 section 6.1, with no recipient_extra_info.
    static func recipientStructure(_ enc: String) -> Data {
        Data("JOSE-HPKE rcpt".utf8) + [0xFF] + Data(enc.utf8) + [0xFF]
    }
}
