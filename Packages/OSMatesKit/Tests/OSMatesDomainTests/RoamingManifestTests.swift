import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// A manifest signed by the Mac that checkpointed it, then encrypted with the epoch's manifestKey (ADR-0260 point 14).
@Suite struct RoamingManifestTests {
    static let keys = RosterTests.keys()
    static let signer = RoamingSigner(keys)
    static let device = keys.deviceID.hexText
    static let roamingID = RosterTests.roamingID
    static let manifestKey = SymmetricKey(size: .bits256)

    static func manifest(epoch: UInt64 = 2) -> RoamingManifest {
        let chunkSize = RoamingManifest.chunkSize
        let ids = (0..<3).map { ChunkID(bytes: Data(repeating: UInt8($0 + 1), count: 32)) }
        return RoamingManifest(
            roamingID: roamingID, epoch: epoch, sequence: 41, previous: String(repeating: "ab", count: 32),
            chunkSize: chunkSize,
            disks: [
                .init(name: "disk.img", size: UInt64(2 * chunkSize + 1), chunks: [ids[0], .zero, ids[1]]),
                .init(name: "disk-2.img", size: UInt64(chunkSize), chunks: [ids[2]]),
                .init(name: "disk-3.img", size: 0, chunks: []),
            ],
            files: [.init(name: "nvram.bin", digest: String(repeating: "cd", count: 32))], oldestReader: "1.4.0",
            libtpmsProfile: "default-v1",
            hardware: MachineHardware(
                cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: DisplaySpec(width: 1920, height: 1200)),
            madeAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    static var signingKey: P256.Signing.PublicKey { signer.key.publicKey }

    @Test func aSealedManifestOpensAsItWasWithItsHeaderInTheClear() throws {
        let manifest = Self.manifest()
        let (digest, object) = try manifest.sealed(by: Self.signer, manifestKey: Self.manifestKey)
        #expect(digest == SHA256.hash(data: object).hexText)
        let sealed = try SealedManifest(object, digest: digest)
        #expect(sealed.roamingID == Self.roamingID && sealed.epoch == 2 && sealed.signer == Self.device)
        #expect(try sealed.opened(manifestKey: Self.manifestKey, signerKey: Self.signingKey) == manifest)
        let members = try #require(JSONSerialization.jsonObject(with: object) as? [String: String])
        #expect(Set(members.keys) == ["protected", "iv", "ciphertext", "tag"])
        let protected = try #require(members["protected"])
        let header = try #require(Base64URL.decode(protected))
        #expect(
            String(decoding: header, as: UTF8.self)
                == #"{"alg":"dir","enc":"A256GCM","epoch":2,"format":1,"roamingID":"\#(Self.roamingID)","signer":"\#(Self.device)"}"#
        )
    }

    @Test func theRecoveryKeySignsNoManifest() throws {
        let recovery = try RosterTests.recovery()
        #expect(throws: JOSE.Problem.malformed("a Mac signs a manifest")) {
            try Self.manifest().sealed(by: RoamingSigner(recovery), manifestKey: Self.manifestKey)
        }
    }

    @Test func theChunkIDsAreOneBinaryList() throws {
        let manifest = Self.manifest()
        let json = try JOSE.encode(manifest)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let disks = try #require(object["disks"] as? [[String: Any]])
        let chunks = try #require(disks[0]["chunks"] as? String)
        let list = try #require(Base64URL.decode(chunks))
        #expect(list == Data(manifest.disks[0].chunks.map(\.bytes).joined()))
        #expect(disks[2]["chunks"] as? String == "")
        #expect(object["madeAt"] as? Int == 1_800_000_000)
        #expect(try JOSE.decode(RoamingManifest.self, from: json, "the manifest") == manifest)
        #expect(manifest.chunkIDs.count == 3)
        let cut = String(decoding: json, as: UTF8.self)
            .replacingOccurrences(of: Base64URL.encode(list), with: Base64URL.encode(list.dropLast()))
        #expect(throws: JOSE.Problem.malformed("the manifest is not what it should hold")) {
            try JOSE.decode(RoamingManifest.self, from: Data(cut.utf8), "the manifest")
        }
    }

    @Test func aManifestOpensOnlyWithItsNameItsKeyAndItsSignersKey() throws {
        let (digest, object) = try Self.manifest().sealed(by: Self.signer, manifestKey: Self.manifestKey)
        #expect(throws: JOSE.Problem.mismatched("the manifest doesn't have the digest that names it")) {
            try SealedManifest(object, digest: String(repeating: "0", count: 64))
        }
        let sealed = try SealedManifest(object, digest: digest)
        #expect(throws: JOSE.Problem.undecryptable) {
            try sealed.opened(manifestKey: SymmetricKey(size: .bits256), signerKey: Self.signingKey)
        }
        #expect(throws: JOSE.Problem.mismatched("the manifest's JWS is another Mac's")) {
            try sealed.opened(manifestKey: Self.manifestKey, signerKey: P256.Signing.PrivateKey().publicKey)
        }
    }

    @Test func aClearHeaderThatDiffersFromTheSignedManifestIsRefused() throws {
        let manifest = Self.manifest()
        func sealed(_ jws: JWS, _ header: JOSEHeader) throws -> SealedManifest {
            let object = try JWE.encrypt(jws.encoded(), directKey: Self.manifestKey, header: header).encoded()
            return try SealedManifest(object, digest: SHA256.hash(data: object).hexText)
        }
        let kid = JWK(Self.signer.key.publicKey).thumbprint
        let jws = try JWS.sign(JOSE.encode(manifest), header: JOSEHeader(kid: kid), with: Self.signer.key)
        let other = RoamingIDs.make()
        for header in [
            JOSEHeader(format: 1, roamingID: other, epoch: 2, signer: Self.device),
            JOSEHeader(format: 1, roamingID: Self.roamingID, epoch: 3, signer: Self.device),
        ] {
            #expect(
                throws: JOSE.Problem.mismatched(
                    "the signed manifest names another format, machine or epoch than its header")
            ) {
                try sealed(jws, header).opened(manifestKey: Self.manifestKey, signerKey: Self.signingKey)
            }
        }
        #expect(throws: JOSE.Problem.unsupported("manifest format 2")) {
            try sealed(jws, JOSEHeader(format: 2, roamingID: Self.roamingID, epoch: 2, signer: Self.device))
        }
        #expect(
            throws: JOSE.Problem.malformed(
                "a manifest's protected header names its format, roamingID, epoch and signer")
        ) {
            try sealed(jws, JOSEHeader(format: 1, roamingID: Self.roamingID, epoch: 2))
        }
        #expect(throws: JOSE.Problem.malformed("a manifest's roamingID or signer is not an ID")) {
            try sealed(jws, JOSEHeader(format: 1, roamingID: Self.roamingID, epoch: 2, signer: "mac-a"))
        }
    }

    @Test func aSignedManifestWhoseChunksOrDigestsDontAddUpIsRefused() throws {
        var short = Self.manifest()
        short.disks[0].chunks.removeLast()
        var extra = Self.manifest()
        extra.disks[2].chunks = [.zero]
        var digest = Self.manifest()
        digest.files[0].digest = String(repeating: "CD", count: 32)
        var size = Self.manifest()
        size.chunkSize = 3 << 20
        var name = Self.manifest()
        name.disks[1].name = "disk-1.img"
        var file = Self.manifest()
        file.files[0].name = "screen.png"
        let cases = [
            (short, "disk.img's chunks don't cover its size"), (extra, "disk-3.img's chunks don't cover its size"),
            (digest, "\(digest.files[0].digest) is not a SHA-256"), (size, "the manifest's chunk size 3145728"),
            (name, "the manifest's disks"), (file, "the manifest's files"),
        ]
        for (manifest, message) in cases {
            let (digest, object) = try manifest.sealed(by: Self.signer, manifestKey: Self.manifestKey)
            #expect(throws: JOSE.Problem.malformed(message)) {
                try SealedManifest(object, digest: digest).opened(
                    manifestKey: Self.manifestKey, signerKey: Self.signingKey)
            }
        }
    }
}
