import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// JWE with HPKE-7-KE recipients, as a key protector holds the machine key (ADR-0260 point 14).
@Suite struct JWETests {
    // draft-ietf-jose-hpke-encrypt-22's scripts/jwe.js, which every vector of its appendix A encrypts.
    static let plaintext =
        "You can trust us to stick with you through thick and thin-to the bitter end. And you can trust us to keep any "
        + "secret of yours-closer than you keep it yourself. But you cannot trust us to let you face trouble alone, and "
        + "go off without a word. We are your friends, Frodo."

    struct Vector: Decodable {
        struct JWK: Decodable {
            var d: String
            var kid: String
        }

        var alg: String
        var jwk: JWK
        var flattened: [String: String]
    }

    static func vector(_ alg: String) throws -> Vector {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/jose-hpke-encrypt/jose-vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        return try #require(vectors.first { $0.alg == alg })
    }

    static func changed(_ jwe: JWE, _ change: (inout JWE.Serialized) -> Void) throws -> JWE {
        var serialized = jwe.serialized
        change(&serialized)
        return try JWE(json: JSONEncoder().encode(serialized))
    }

    @Test func theDraftsHPKE7KEVectorOpens() throws {
        let vector = try Self.vector("HPKE-7-KE")
        let jwe = try JWE(json: JSONSerialization.data(withJSONObject: vector.flattened))
        #expect(jwe.kids == [vector.jwk.kid])
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: #require(Base64URL.decode(vector.jwk.d)))
        #expect(try jwe.plaintext(kid: vector.jwk.kid, key: key) == Data(Self.plaintext.utf8))
        #expect(throws: JOSE.Problem.undecryptable) {
            try jwe.plaintext(kid: vector.jwk.kid, key: P256.KeyAgreement.PrivateKey())
        }
    }

    @Test func anotherHPKEAlgorithmIsRefused() throws {
        let vector = try Self.vector("HPKE-0-KE")
        #expect(throws: JOSE.Problem.unsupported("A128GCM")) {
            try JWE(json: JSONSerialization.data(withJSONObject: vector.flattened))
        }
    }

    @Test func theRecipientStructureIsTheDrafts() {
        #expect(JWE.recipientStructure("A128GCM").hexText == "4a4f53452d48504b452072637074ff4131323847434dff")
        #expect(JWE.recipientStructure("A256GCM").hexText == "4a4f53452d48504b452072637074ff4132353647434dff")
    }

    @Test func eachRecipientOpensTheSameContentKey() throws {
        let keys = (0..<3).map { _ in P256.KeyAgreement.PrivateKey() }
        let kids = ["mac-a", "mac-b", "recovery"]
        let jwe = try JWE.encrypt(
            Data("machine key".utf8), to: zip(kids, keys).map { ($0, $1.publicKey) },
            header: JOSEHeader())
        let parsed = try JWE(json: jwe.encoded())
        #expect(parsed.kids == kids)
        #expect(parsed.protectedHeader == JOSEHeader(enc: "A256GCM"))
        for (kid, key) in zip(kids, keys) {
            #expect(try parsed.plaintext(kid: kid, key: key) == Data("machine key".utf8))
        }
        let members = try #require(JSONSerialization.jsonObject(with: jwe.encoded()) as? [String: Any])
        #expect(Set(members.keys) == ["protected", "recipients", "iv", "ciphertext", "tag"])
        let recipient = try #require((members["recipients"] as? [[String: Any]])?.first)
        #expect(Set(recipient.keys) == ["header", "encrypted_key"])
        let header = try #require(recipient["header"] as? [String: String])
        #expect(Set(header.keys) == ["alg", "kid", "ek"])
        #expect(throws: JOSE.Problem.notARecipient) { try parsed.plaintext(kid: "mac-c", key: keys[0]) }
        #expect(throws: JOSE.Problem.undecryptable) { try parsed.plaintext(kid: "mac-a", key: keys[1]) }
    }

    @Test func aChangedJWEDoesNotOpen() throws {
        let keys = [P256.KeyAgreement.PrivateKey(), P256.KeyAgreement.PrivateKey()]
        let jwe = try JWE.encrypt(
            Data("machine key".utf8), to: [("mac-a", keys[0].publicKey), ("mac-b", keys[1].publicKey)],
            header: JOSEHeader())
        func flipped(_ text: String?) -> String? {
            guard var bytes = text.flatMap(Base64URL.decode) else { return text }
            bytes[bytes.count / 2] ^= 1
            return Base64URL.encode(bytes)
        }
        let recipients = try #require(jwe.serialized.recipients)
        var flippedKey = recipients
        flippedKey[0].encryptedKey = flipped(recipients[0].encryptedKey)
        var swappedKey = recipients
        swappedKey[0].encryptedKey = recipients[1].encryptedKey
        var otherEK = recipients
        otherEK[0].header?.ek = Base64URL.encode(P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
        let changes: [(inout JWE.Serialized) -> Void] = [
            { $0.ciphertext = flipped($0.ciphertext) ?? "" },
            { $0.tag = flipped($0.tag) },
            { $0.iv = flipped($0.iv) },
            { $0.protected = Base64URL.encode(Data(#"{"enc": "A256GCM"}"#.utf8)) },
            { $0.aad = Base64URL.encode(Data("more".utf8)) },
            { $0.recipients = flippedKey },
            { $0.recipients = swappedKey },
            { $0.recipients = otherEK },
        ]
        for change in changes {
            #expect(throws: JOSE.Problem.undecryptable) {
                try Self.changed(jwe, change).plaintext(kid: "mac-a", key: keys[0])
            }
        }
    }

    @Test func aJWEThatDoesntSayWhatItsKeysAreIsRefused() throws {
        let key = P256.KeyAgreement.PrivateKey()
        let jwe = try JWE.encrypt(Data("k".utf8), to: [("mac-a", key.publicKey)], header: JOSEHeader())
        #expect(throws: JOSE.Problem.unsupported("no enc")) {
            try Self.changed(jwe) {
                $0.protected = Base64URL.encode(Data("{}".utf8))
                $0.unprotected = JOSEHeader(enc: "A256GCM")
            }
        }
        var deflated = JOSEHeader()
        deflated.zip = "DEF"
        #expect(throws: JOSE.Problem.unsupported("zip")) {
            try Self.changed(jwe) { $0.unprotected = deflated }
        }
        #expect(throws: JOSE.Problem.unsupported("ECDH-ES")) {
            try Self.changed(jwe) { $0.recipients?[0].header?.alg = "ECDH-ES" }
        }
        #expect(throws: JOSE.Problem.malformed("the header names kid twice")) {
            try Self.changed(jwe) { $0.unprotected = JOSEHeader(kid: "mac-b") }
        }
        #expect(throws: JOSE.Problem.malformed("two of the JWE's recipients have one kid")) {
            try Self.changed(jwe) { $0.recipients = [$0.recipients?[0], $0.recipients?[0]].compactMap(\.self) }
        }
        #expect(
            throws: JOSE.Problem.malformed("an HPKE-7-KE recipient has a kid, a P-256 ek and an encrypted 256-bit key")
        ) {
            try Self.changed(jwe) { $0.recipients?[0].header?.kid = nil }
        }
        #expect(throws: JOSE.Problem.malformed("the JWE is neither General nor Flattened")) {
            try Self.changed(jwe) { $0.encryptedKey = $0.recipients?[0].encryptedKey }
        }
        #expect(throws: JOSE.Problem.malformed("a JWE's recipients are one or more keys, each with its own kid")) {
            try JWE.encrypt(Data(), to: [("mac-a", key.publicKey), ("mac-a", key.publicKey)], header: JOSEHeader())
        }
    }

    @Test func dirSealsWithTheKeyAloneInTheFlattenedForm() throws {
        let key = SymmetricKey(size: .bits256)
        for plaintext in [Data(), Data("manifest".utf8)] {
            let jwe = try JWE.encrypt(
                plaintext, directKey: key, header: JOSEHeader(roamingID: "8899aabbccddeeff0011223344556677", epoch: 1))
            let parsed = try JWE(json: jwe.encoded())
            #expect(
                parsed.protectedHeader
                    == JOSEHeader(alg: "dir", enc: "A256GCM", roamingID: "8899aabbccddeeff0011223344556677", epoch: 1))
            #expect(parsed.kids.isEmpty)
            #expect(try parsed.plaintext(directKey: key) == plaintext)
            #expect(throws: JOSE.Problem.undecryptable) {
                try parsed.plaintext(directKey: SymmetricKey(size: .bits256))
            }
            #expect(throws: JOSE.Problem.notARecipient) {
                try parsed.plaintext(kid: "mac-a", key: P256.KeyAgreement.PrivateKey())
            }
            let members = try #require(JSONSerialization.jsonObject(with: jwe.encoded()) as? [String: String])
            #expect(Set(members.keys) == ["protected", "iv", "ciphertext", "tag"])
        }
        #expect(throws: JOSE.Problem.malformed("A256GCM takes a 256-bit key")) {
            try JWE.encrypt(Data(), directKey: SymmetricKey(size: .bits128), header: JOSEHeader())
        }
        let jwe = try JWE.encrypt(Data(), directKey: key, header: JOSEHeader())
        #expect(throws: JOSE.Problem.malformed("dir has one recipient and no encrypted key")) {
            try Self.changed(jwe) { $0.encryptedKey = "AAAA" }
        }
    }
}
