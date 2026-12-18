import CryptoKit
import Foundation

// A machine's key of one key epoch, 256 random bits, and the five keys HKDF-SHA256 derives from it, each with its own
// `info` (ADR-0260 point 14). The same key seals the TPM's state at rest (point 16).
public struct MachineKey: Sendable {
    public static let size = 32

    public let tpmKey: SymmetricKey
    public let chunkIDKey: SymmetricKey
    public let chunkKey: SymmetricKey
    public let fileKey: SymmetricKey
    public let manifestKey: SymmetricKey

    // nil unless `key` is 256 bits.
    public init?(_ key: Data) {
        guard key.count == Self.size else { return nil }
        let key = SymmetricKey(data: key)
        func derived(_ name: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("OSMates \(name)".utf8), outputByteCount: 32)
        }
        tpmKey = derived("tpmKey")
        chunkIDKey = derived("chunkIDKey")
        chunkKey = derived("chunkKey")
        fileKey = derived("fileKey")
        manifestKey = derived("manifestKey")
    }

    // A new key epoch's key.
    public static func make() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}
