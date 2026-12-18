import Compression
import CryptoKit
import Foundation

// A chunk's ID: HMAC-SHA256 of its plaintext with the epoch's chunkIDKey, so that equal chunks share an object whose
// name tells the provider nothing it could check a guess against (ADR-0260 point 14). A chunk of zeros, which is never
// sent, takes the zero ID (points 13 and 18).
public struct ChunkID: Hashable, Sendable, CustomStringConvertible {
    public static let size = 32
    public static let zero = ChunkID(bytes: Data(count: size))

    public let bytes: Data

    init(bytes: Data) {
        self.bytes = bytes
    }

    public init?(_ bytes: Data) {
        guard bytes.count == Self.size else { return nil }
        self.bytes = Data(bytes)
    }

    // As its object's key names it, chunks/<chunkID>.
    public init?(hex: String) {
        guard let bytes = Data(hex: hex, count: Self.size) else { return nil }
        self.bytes = bytes
    }

    public var description: String { bytes.hexText }
}

// A chunk's or a small file's object: a codec byte, then AES-GCM's nonce, ciphertext and tag, the codec last in the
// associated data (ADR-0260 point 14). LZ4 is COMPRESSION_LZ4_RAW, LZ4's own block format without the Compression
// framework's frame, which Apple suggests inside a container that has its own sizes and validation.
public enum SealedObject {
    public enum Codec: UInt8, Sendable {
        case raw = 0
        case lz4 = 1
    }

    public enum Problem: Error, Hashable, Sendable {
        // Too short, of a codec this build doesn't know, or not sealed with this key and associated data.
        case unopened
        // Sealed, yet its LZ4 doesn't decode.
        case damaged
        // Its plaintext is larger than the caller takes.
        case tooLarge
        // Its bytes don't have the digest that names them.
        case wrongDigest
        // Its plaintext doesn't have the ID that names it.
        case wrongChunk
    }

    static let nonceSize = 12
    static let tagSize = 16

    static func seal(_ plaintext: Data, key: SymmetricKey, fields: [Data]) throws -> Data {
        let compressed = lz4(plaintext)
        let codec: Codec = compressed == nil ? .raw : .lz4
        let box = try AES.GCM.seal(
            compressed ?? plaintext, using: key,
            authenticating: AssociatedData.joined(fields + [Data([codec.rawValue])]))
        return Data([codec.rawValue]) + box.nonce + box.ciphertext + box.tag
    }

    static func open(_ object: Data, key: SymmetricKey, fields: [Data], largest: Int) throws(Problem) -> Data {
        let object = Data(object)
        guard object.count >= 1 + nonceSize + tagSize, let codec = Codec(rawValue: object[0]),
            let nonce = try? AES.GCM.Nonce(data: object[1...nonceSize]),
            let box = try? AES.GCM.SealedBox(
                nonce: nonce, ciphertext: object[(1 + nonceSize)..<(object.count - tagSize)],
                tag: object.suffix(tagSize)),
            let opened = try? AES.GCM.open(
                box, using: key, authenticating: AssociatedData.joined(fields + [Data([codec.rawValue])]))
        else { throw .unopened }
        switch codec {
        case .raw:
            guard opened.count <= largest else { throw .tooLarge }
            return opened
        case .lz4:
            return try unlz4(opened, largest: largest)
        }
    }

    // nil when LZ4 doesn't make it smaller.
    static func lz4(_ data: Data) -> Data? {
        guard data.count > 1 else { return nil }
        var output = Data(count: data.count - 1)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                    let origin = source.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(
                    target, destination.count, origin, source.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        return written > 0 ? output.prefix(written) : nil
    }

    // One byte more than `largest`, so that a plaintext that fills it is one too large.
    static func unlz4(_ data: Data, largest: Int) throws(Problem) -> Data {
        var output = Data(count: largest + 1)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                guard let target = destination.bindMemory(to: UInt8.self).baseAddress,
                    let origin = source.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    target, destination.count, origin, source.count, nil, COMPRESSION_LZ4_RAW)
            }
        }
        guard written > 0 else { throw .damaged }
        guard written <= largest else { throw .tooLarge }
        return output.prefix(written)
    }
}

extension MachineKey {
    public func chunkID(of plaintext: Data) -> ChunkID {
        if plaintext.withUnsafeBytes({ $0.allSatisfy { $0 == 0 } }) { return .zero }
        return ChunkID(bytes: Data(HMAC<SHA256>.authenticationCode(for: plaintext, using: chunkIDKey)))
    }

    // Sealed with chunkKey, its associated data the roamingID, the chunk's ID and the codec.
    public func sealChunk(_ plaintext: Data, roamingID: String) throws -> (id: ChunkID, object: Data) {
        let id = chunkID(of: plaintext)
        return (id, try SealedObject.seal(plaintext, key: chunkKey, fields: [Data(roamingID.utf8), id.bytes]))
    }

    // `largest` is the manifest's chunk size.
    public func openChunk(
        _ object: Data, id: ChunkID, roamingID: String, largest: Int
    ) throws(SealedObject.Problem) -> Data {
        let plaintext = try SealedObject.open(
            object, key: chunkKey, fields: [Data(roamingID.utf8), id.bytes], largest: largest)
        guard chunkID(of: plaintext) == id else { throw .wrongChunk }
        return plaintext
    }

    // Sealed with fileKey, its associated data the roamingID, the file's logical name and the codec, and named by the
    // SHA-256 of the object, in lowercase hexadecimal, under files/.
    public func sealFile(
        _ plaintext: Data, named name: String, roamingID: String
    ) throws -> (digest: String, object: Data) {
        let object = try SealedObject.seal(plaintext, key: fileKey, fields: [Data(roamingID.utf8), Data(name.utf8)])
        return (SHA256.hash(data: object).hexText, object)
    }

    public func openFile(
        _ object: Data, digest: String, named name: String, roamingID: String, largest: Int
    ) throws(SealedObject.Problem) -> Data {
        guard SHA256.hash(data: object).hexText == digest else { throw .wrongDigest }
        return try SealedObject.open(
            object, key: fileKey, fields: [Data(roamingID.utf8), Data(name.utf8)], largest: largest)
    }
}
