import CryptoKit
import Foundation

// A checkpoint's manifest (ADR-0260 point 13). Point 14 signs it with the checkpointing Mac's key, then encrypts that
// JWS with the epoch's manifestKey in a JWE with `dir`, as RFC 7519 section 11.2 advises, and names the object by the
// SHA-256 of its sealed bytes.
public struct RoamingManifest: Codable, Hashable, Sendable {
    public static let format = 1
    // The first release that reads this format, which a manifest names: raised only with the format.
    public static let oldestFormatReader = "0.8.0"
    // 4 MiB until measurement 2 decides; a manifest may name any power of two from 64 KiB to 4 MiB.
    public static let chunkSize = 4 << 20
    public static let chunkSizes = (16...22).map { 1 << $0 }

    public struct Disk: Codable, Hashable, Sendable {
        // disk.img, disk-2.img and on.
        public var name: String
        public var size: UInt64
        // In order, a chunk of zeros as the zero ID. JSON holds them end to end in one base64url string, a binary list
        // as Proxmox Backup Server's .fidx is.
        public var chunks: [ChunkID]

        public init(name: String, size: UInt64, chunks: [ChunkID]) {
            self.name = name
            self.size = size
            self.chunks = chunks
        }

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case chunks
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            size = try container.decode(UInt64.self, forKey: .size)
            let text = try container.decode(String.self, forKey: .chunks)
            guard let list = try? JOSE.bytes(text, "chunks"), list.count % ChunkID.size == 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .chunks, in: container, debugDescription: "not a list of chunk IDs")
            }
            chunks = stride(from: 0, to: list.count, by: ChunkID.size).map {
                ChunkID(bytes: list.subdata(in: $0..<$0 + ChunkID.size))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(size, forKey: .size)
            try container.encode(Base64URL.encode(Data(chunks.map(\.bytes).joined())), forKey: .chunks)
        }

        // disk.img, then disk-2.img and on.
        public static func isName(_ name: String) -> Bool {
            if name == "disk.img" { return true }
            guard name.hasPrefix("disk-"), name.hasSuffix(".img") else { return false }
            let number = name.dropFirst("disk-".count).dropLast(".img".count)
            return number.isASCIIDigits() && number.first != "0" && (Int(number) ?? 0) >= 2 && number.count <= 2
        }
    }

    public struct File: Codable, Hashable, Sendable {
        // Its logical name, which its object's associated data holds.
        public var name: String
        // The SHA-256 of its object, which names it under files/.
        public var digest: String

        public init(name: String, digest: String) {
            self.name = name
            self.digest = digest
        }
    }

    public var format: Int
    public var roamingID: String
    public var epoch: UInt64
    public var sequence: UInt64
    // The digest of the manifest before; nil for the machine's first.
    public var previous: String?
    public var chunkSize: Int
    public var disks: [Disk]
    public var files: [File]
    // The oldest OSMates version that reads it.
    public var oldestReader: String
    // libtpms's profile of the TPM's state; nil for a machine without a TPM.
    public var libtpmsProfile: String?
    public var hardware: MachineHardware
    public var madeAt: Date

    public init(
        format: Int = Self.format, roamingID: String, epoch: UInt64, sequence: UInt64, previous: String?,
        chunkSize: Int, disks: [Disk], files: [File], oldestReader: String, libtpmsProfile: String?,
        hardware: MachineHardware, madeAt: Date
    ) {
        self.format = format
        self.roamingID = roamingID
        self.epoch = epoch
        self.sequence = sequence
        self.previous = previous
        self.chunkSize = chunkSize
        self.disks = disks
        self.files = files
        self.oldestReader = oldestReader
        self.libtpmsProfile = libtpmsProfile
        self.hardware = hardware
        self.madeAt = madeAt
    }

    // Every object it names: its files by digest and its chunks but the zero chunk, which is never sent.
    public var chunkIDs: Set<ChunkID> {
        Set(disks.flatMap(\.chunks)).subtracting([.zero])
    }

    public func file(_ name: String) -> File? {
        files.first { $0.name == name }
    }

    // The object and the digest that names it, under manifests/ and in the pointer. A manifest is a Mac's, never the
    // recovery key's.
    public func sealed(by signer: RoamingSigner, manifestKey: SymmetricKey) throws -> (digest: String, object: Data) {
        guard let device = signer.device else { throw JOSE.Problem.malformed("a Mac signs a manifest") }
        let jws = try JWS.sign(
            JOSE.encode(self), header: JOSEHeader(kid: JWK(signer.key.publicKey).thumbprint), with: signer.key)
        let header = JOSEHeader(format: format, roamingID: roamingID, epoch: epoch, signer: device)
        let object = try JWE.encrypt(jws.encoded(), directKey: manifestKey, header: header).encoded()
        return (SHA256.hash(data: object).hexText, object)
    }

    func check() throws(JOSE.Problem) {
        guard Self.chunkSizes.contains(chunkSize) else { throw .malformed("the manifest's chunk size \(chunkSize)") }
        guard sequence >= 1, epoch >= MachineKeys.firstEpoch, !oldestReader.isEmpty else {
            throw .malformed("the manifest's sequence, epoch or oldest reader")
        }
        let size = UInt64(chunkSize)
        for disk in disks where disk.chunks.count != disk.size / size + (disk.size % size == 0 ? 0 : 1) {
            throw .malformed("\(disk.name)'s chunks don't cover its size")
        }
        let names = disks.map(\.name)
        guard names.allSatisfy(Disk.isName), Set(names).count == names.count else {
            throw .malformed("the manifest's disks")
        }
        let files = files.map(\.name)
        guard files.allSatisfy(RoamingFileName.all.contains), Set(files).count == files.count else {
            throw .malformed("the manifest's files")
        }
        for digest in [previous].compactMap(\.self) + self.files.map(\.digest)
        where !digest.isASCIIHex(count: 64, allowingUppercase: false) {
            throw .malformed("\(digest) is not a SHA-256")
        }
    }
}

// The logical names of the small files a checkpoint carries (ADR-0260 point 13), which their objects' associated data
// holds.
public enum RoamingFileName {
    // The settings as `forImage()` gives them, with the identifier, the MAC address, the name and the host name.
    public static let configuration = "config.json"
    public static let nvram = "nvram.bin"
    public static let clock = "clock"
    // The TPM's permanent state, version 2, sealed with the epoch's tpmKey (point 16).
    public static let tpmState = "tpm/permall"
    // A machine on the engine's firmware.
    public static let firmware = "firmware.fd"
    // A Linux machine on Virtualization.framework's `VZGenericMachineIdentifier` (point 19).
    public static let machineIdentifier = "machine-identifier.bin"

    public static let all: Set<String> = [configuration, nvram, clock, tpmState, firmware, machineIdentifier]
    // Each is at most this large once opened.
    public static let largest = 64 << 20
}

// A manifest's object as the store gave it, its digest checked and its clear header read: the epoch picks the key that
// opens it and the signer the key that verifies it (ADR-0260 point 14).
public struct SealedManifest: Hashable, Sendable {
    public let roamingID: String
    public let epoch: UInt64
    // The device ID of the Mac that signed it.
    public let signer: String
    let jwe: JWE

    public init(_ object: Data, digest: String) throws(JOSE.Problem) {
        guard SHA256.hash(data: object).hexText == digest else {
            throw .mismatched("the manifest doesn't have the digest that names it")
        }
        jwe = try JWE(json: object)
        let header = jwe.protectedHeader
        guard let format = header.format, let roamingID = header.roamingID, let epoch = header.epoch,
            let signer = header.signer, header.alg == JOSE.direct
        else { throw .malformed("a manifest's protected header names its format, roamingID, epoch and signer") }
        guard format == RoamingManifest.format else { throw .unsupported("manifest format \(format)") }
        guard RoamingIDs.isID(roamingID), RoamingIDs.isID(signer) else {
            throw .malformed("a manifest's roamingID or signer is not an ID")
        }
        self.roamingID = roamingID
        self.epoch = epoch
        self.signer = signer
    }

    public func opened(manifestKey: SymmetricKey, signerKey: P256.Signing.PublicKey) throws(JOSE.Problem)
        -> RoamingManifest
    {
        let jws = try JWS(json: jwe.plaintext(directKey: manifestKey))
        guard jws.header.kid == JWK(signerKey).thumbprint else {
            throw .mismatched("the manifest's JWS is another Mac's")
        }
        let manifest = try JOSE.decode(RoamingManifest.self, from: jws.payload(verifiedWith: signerKey), "the manifest")
        guard manifest.format == RoamingManifest.format, manifest.roamingID == roamingID, manifest.epoch == epoch else {
            throw .mismatched("the signed manifest names another format, machine or epoch than its header")
        }
        try manifest.check()
        return manifest
    }
}
