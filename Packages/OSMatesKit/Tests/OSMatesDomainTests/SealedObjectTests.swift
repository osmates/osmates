import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// A machine's keys, its chunks and its small files (ADR-0260 point 14).
@Suite struct SealedObjectTests {
    static let roamingID = "6f1c0a528d7b4e359f0e2c4b7a1d3e58"
    static let key = MachineKey(Data((0..<32).map { UInt8($0) }))
    // Compresses, unlike random bytes.
    static let text = Data(String(repeating: "OSMates roams one machine between Macs. ", count: 200).utf8)

    static func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    // RFC 5869's HKDF and RFC 2104's HMAC, by Python's hmac and hashlib.
    @Test func theMachineKeysDerivedKeysAreFixedByTheirLabels() throws {
        let key = try #require(Self.key)
        let derived = [key.tpmKey, key.chunkIDKey, key.chunkKey, key.fileKey, key.manifestKey]
        #expect(
            derived.map { $0.withUnsafeBytes { Data($0).hexText } } == [
                "d49b70310143657d9868b8b68eef0f3bb46c5f8cb89798f316828cbb2c1a2066",
                "7f169cd8081168e5a3fb5ea22bf7a6a2519ee79aa57d863ed2d961b737b6dc6a",
                "982e9fa6a844e9b952459ed886f5bee763c5cc51e914205bb44ee4e5f0cec49a",
                "f9a2a10339628d300fedd1cb73d2f9198cad4240bf5b33e48ef7262e3329fb88",
                "b7f0c348d51ae15dc78ba5de9a92a07ec394ac9aae09aab3dbce758b4d1ec60e",
            ])
        #expect(
            key.chunkID(of: Data("hello".utf8)).description
                == "77c7975bfcdf9d73dd87552489db8492228489016326c0ebd7a364db37130659")
        #expect(MachineKey(Data(count: 31)) == nil)
        #expect(MachineKey(Data(count: 33)) == nil)
        #expect(MachineKey.make().count == 32)
        #expect(MachineKey.make() != MachineKey.make())
    }

    @Test func aChunksIDIsKeyedAndAChunkOfZerosHasTheZeroID() throws {
        let key = try #require(Self.key)
        let other = try #require(MachineKey(MachineKey.make()))
        #expect(key.chunkID(of: Self.text) == key.chunkID(of: Self.text))
        #expect(key.chunkID(of: Self.text) != other.chunkID(of: Self.text))
        #expect(key.chunkID(of: Data(count: 4 << 20)) == .zero)
        #expect(key.chunkID(of: Data()) == .zero)
        #expect(ChunkID.zero.description == String(repeating: "0", count: 64))
        let id = key.chunkID(of: Self.text)
        #expect(ChunkID(hex: id.description) == id)
        #expect(ChunkID(hex: id.description.uppercased()) == nil)
        #expect(ChunkID(id.bytes.prefix(31)) == nil)
    }

    // Apple's own LZ4 frame starts with bv41; the LZ4 block format has no header.
    @Test func lz4IsTheBlockFormat() throws {
        #expect(try SealedObject.unlz4(Data([0x50]) + Data("hello".utf8), largest: 5) == Data("hello".utf8))
        let compressed = try #require(SealedObject.lz4(Self.text))
        #expect(compressed.count < Self.text.count / 10)
        #expect(!compressed.starts(with: Data("bv4".utf8)))
        #expect(try SealedObject.unlz4(compressed, largest: Self.text.count) == Self.text)
        #expect(SealedObject.lz4(Self.random(4096)) == nil)
        #expect(SealedObject.lz4(Data([7])) == nil)
    }

    @Test func aChunkRoundTripsCompressedOrNot() throws {
        let key = try #require(Self.key)
        for (plaintext, codec) in [
            (Self.text, SealedObject.Codec.lz4), (Self.random(64 << 10), .raw), (Data([7]), .raw),
        ] {
            let (id, object) = try key.sealChunk(plaintext, roamingID: Self.roamingID)
            #expect(id == key.chunkID(of: plaintext))
            #expect(object.first == codec.rawValue)
            #expect(try key.openChunk(object, id: id, roamingID: Self.roamingID, largest: 4 << 20) == plaintext)
            let again = try key.sealChunk(plaintext, roamingID: Self.roamingID)
            #expect(again.id == id)
            #expect(again.object != object)
        }
    }

    @Test func aChangedChunkDoesNotOpen() throws {
        let key = try #require(Self.key)
        for plaintext in [Self.text, Self.random(1024)] {
            let (id, object) = try key.sealChunk(plaintext, roamingID: Self.roamingID)
            for index in [0, 1, 13, object.count / 2, object.count - 1] {
                var changed = object
                changed[index] ^= index == 0 ? 0x01 : 0x80
                #expect(throws: SealedObject.Problem.unopened) {
                    try key.openChunk(changed, id: id, roamingID: Self.roamingID, largest: 4 << 20)
                }
            }
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openChunk(object.dropLast(), id: id, roamingID: Self.roamingID, largest: 4 << 20)
            }
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openChunk(object.prefix(28), id: id, roamingID: Self.roamingID, largest: 4 << 20)
            }
            var otherCodec = object
            otherCodec[0] = 2
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openChunk(otherCodec, id: id, roamingID: Self.roamingID, largest: 4 << 20)
            }
        }
    }

    @Test func aChunkOpensWithItsOwnKeyAndAssociatedDataAlone() throws {
        let key = try #require(Self.key)
        let (id, object) = try key.sealChunk(Self.text, roamingID: Self.roamingID)
        let other = try #require(MachineKey(MachineKey.make()))
        #expect(throws: SealedObject.Problem.unopened) {
            try other.openChunk(object, id: id, roamingID: Self.roamingID, largest: 4 << 20)
        }
        #expect(throws: SealedObject.Problem.unopened) {
            try key.openChunk(object, id: id, roamingID: "another machine", largest: 4 << 20)
        }
        #expect(throws: SealedObject.Problem.unopened) {
            try key.openChunk(
                object, id: key.chunkID(of: Data("other".utf8)), roamingID: Self.roamingID, largest: 4 << 20)
        }
        // A file's key and associated data don't open a chunk, nor a chunk's a file.
        let file = try key.sealFile(Self.text, named: id.description, roamingID: Self.roamingID)
        #expect(throws: SealedObject.Problem.unopened) {
            try key.openChunk(file.object, id: id, roamingID: Self.roamingID, largest: 4 << 20)
        }
    }

    @Test func aChunkWhosePlaintextIsNotItsIDIsRefused() throws {
        let key = try #require(Self.key)
        let id = key.chunkID(of: Data("claimed".utf8))
        let object = try SealedObject.seal(
            Data("actual".utf8), key: key.chunkKey, fields: [Data(Self.roamingID.utf8), id.bytes])
        #expect(throws: SealedObject.Problem.wrongChunk) {
            try key.openChunk(object, id: id, roamingID: Self.roamingID, largest: 4 << 20)
        }
    }

    @Test func aPlaintextLargerThanTheCallerTakesIsRefused() throws {
        let key = try #require(Self.key)
        for plaintext in [Self.text, Self.random(1024)] {
            let (id, object) = try key.sealChunk(plaintext, roamingID: Self.roamingID)
            #expect(throws: SealedObject.Problem.tooLarge) {
                try key.openChunk(object, id: id, roamingID: Self.roamingID, largest: plaintext.count - 1)
            }
            #expect(try key.openChunk(object, id: id, roamingID: Self.roamingID, largest: plaintext.count) == plaintext)
        }
    }

    @Test func sealedLZ4ThatDoesNotDecodeIsDamaged() throws {
        let key = try #require(Self.key)
        let fields = [Data(Self.roamingID.utf8), Data("nvram.bin".utf8)]
        let box = try AES.GCM.seal(
            Data([0x0F, 0xFF, 0xFF]), using: key.fileKey,
            authenticating: AssociatedData.joined(fields + [Data([SealedObject.Codec.lz4.rawValue])]))
        let object = Data([SealedObject.Codec.lz4.rawValue]) + box.nonce + box.ciphertext + box.tag
        #expect(throws: SealedObject.Problem.damaged) {
            try key.openFile(
                object, digest: SHA256.hash(data: object).hexText, named: "nvram.bin", roamingID: Self.roamingID,
                largest: 1 << 20)
        }
    }

    @Test func aSmallFileIsNamedByTheDigestOfItsObject() throws {
        let key = try #require(Self.key)
        for plaintext in [Data(), Data([0]), Self.text, Self.random(300)] {
            let (digest, object) = try key.sealFile(plaintext, named: "nvram.bin", roamingID: Self.roamingID)
            #expect(digest == SHA256.hash(data: object).hexText)
            #expect(digest.isASCIIHex(count: 64, allowingUppercase: false))
            #expect(
                try key.openFile(
                    object, digest: digest, named: "nvram.bin", roamingID: Self.roamingID, largest: 1 << 20)
                    == plaintext)
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openFile(object, digest: digest, named: "tpm", roamingID: Self.roamingID, largest: 1 << 20)
            }
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openFile(object, digest: digest, named: "nvram.bin", roamingID: "another", largest: 1 << 20)
            }
            var changed = object
            changed[changed.count - 1] ^= 1
            #expect(throws: SealedObject.Problem.wrongDigest) {
                try key.openFile(
                    changed, digest: digest, named: "nvram.bin", roamingID: Self.roamingID, largest: 1 << 20)
            }
            #expect(throws: SealedObject.Problem.unopened) {
                try key.openFile(
                    changed, digest: SHA256.hash(data: changed).hexText, named: "nvram.bin", roamingID: Self.roamingID,
                    largest: 1 << 20)
            }
        }
    }

    @Test func aZeroLengthObjectIsItsCodecNonceAndTagAlone() throws {
        let key = try #require(Self.key)
        let (id, chunk) = try key.sealChunk(Data(), roamingID: Self.roamingID)
        #expect(id == .zero)
        #expect(chunk.count == 1 + 12 + 16)
        #expect(chunk.first == SealedObject.Codec.raw.rawValue)
        #expect(try key.openChunk(chunk, id: id, roamingID: Self.roamingID, largest: 0) == Data())
        let file = try key.sealFile(Data(), named: "", roamingID: Self.roamingID)
        #expect(file.object.count == 1 + 12 + 16)
        #expect(
            try key.openFile(file.object, digest: file.digest, named: "", roamingID: Self.roamingID, largest: 0)
                == Data())
    }
}
