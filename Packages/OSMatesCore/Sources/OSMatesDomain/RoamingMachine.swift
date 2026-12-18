import Foundation

// config.json's `roaming` (ADR-0260 point 16): the store as this Mac names it, the machine's `roamingID`, and the device
// ID of the machine's Mac. It names this Mac only once `roam enable` or a move here ends, and none while the bundle is
// parked here.
public struct MachineRoaming: Codable, Hashable, Sendable {
    public var store: String
    public var roamingID: String
    public var mac: String?

    public init(store: String, roamingID: String, mac: String?) {
        self.store = store
        self.roamingID = roamingID
        self.mac = mac
    }

    // Parked on a Mac it doesn't name, or on one whose device ID can't be read.
    public func isParked(on device: String?) -> Bool {
        mac == nil || mac != device
    }
}

// Each disk's chunk IDs as the last checkpoint this Mac sent or received has them, kept in the bundle beside the disks
// it describes (ADR-0260 point 18). Chunk IDs are an epoch's, and an index another Mac made, as a copy's from a backup
// brings, describes no disk here.
public struct RoamingIndex: Codable, Hashable, Sendable {
    public var device: String
    public var epoch: UInt64
    public var sequence: UInt64
    public var manifest: String
    public var chunkSize: Int
    public var disks: [RoamingManifest.Disk]

    public init(
        device: String, epoch: UInt64, sequence: UInt64, manifest: String, chunkSize: Int,
        disks: [RoamingManifest.Disk]
    ) {
        self.device = device
        self.epoch = epoch
        self.sequence = sequence
        self.manifest = manifest
        self.chunkSize = chunkSize
        self.disks = disks
    }

    public func disk(_ name: String) -> RoamingManifest.Disk? {
        disks.first { $0.name == name }
    }
}

// What a Mac keeps of each machine of a store, outside any bundle (ADR-0260 point 6): the newest pointer it read and
// accepted or wrote and saw answered, the newest manifest's sequence that such a pointer named or a move took, and each
// write it sent that no read has settled.
public struct RoamingMachineState: Codable, Hashable, Sendable {
    public struct Pointer: Codable, Hashable, Sendable {
        public var sequence: UInt64
        public var sha256: String
        public var etag: String
        public var mac: String?
        public var manifest: String
        public var checkpointAt: Date
        // This Mac wrote it.
        public var written: Bool

        public init(
            sequence: UInt64, sha256: String, etag: String, mac: String?, manifest: String, checkpointAt: Date,
            written: Bool
        ) {
            self.sequence = sequence
            self.sha256 = sha256
            self.etag = etag
            self.mac = mac
            self.manifest = manifest
            self.checkpointAt = checkpointAt
            self.written = written
        }
    }

    // A conditional write whose answer never came: sent again, with the same condition and body, while the pointer's
    // ETag is still the condition.
    // `ifMatch` is nil for the create of `roam enable`, which writes only where nothing is.
    public struct Unresolved: Codable, Hashable, Sendable {
        public var writeID: String
        public var ifMatch: String?
        public var body: Data
        public var kind: RoamingPointerWrite.Kind

        public init(writeID: String, ifMatch: String?, body: Data, kind: RoamingPointerWrite.Kind) {
            self.writeID = writeID
            self.ifMatch = ifMatch
            self.body = body
            self.kind = kind
        }
    }

    public var roamingID: String
    public var pointer: Pointer?
    // The highest sequence this Mac saw in a pointer, which the answer to a rollback goes above.
    public var highest: UInt64
    public var manifestSequence: UInt64
    public var unresolved: [Unresolved]
    // A move whose pointer names this Mac and whose state hasn't arrived: its manifest.
    public var moving: String?
    // A `roam enable` of this Mac's that hasn't ended, whose bundle waits parked: only this Mac enables it again or
    // disables it.
    public var enabling: Bool
    // After a rollback was answered, the next checkpoint heads every object its manifest names (ADR-0260 point 6).
    public var verifiesObjects: Bool
    // When this Mac's last write that carried `forcedFrom` settled, which a relaunch within two minutes still re-checks
    // after (ADR-0260 point 9 step 6).
    public var forcedWrite: Date?

    public init(
        roamingID: String, pointer: Pointer? = nil, highest: UInt64 = 0, manifestSequence: UInt64 = 0,
        unresolved: [Unresolved] = [], moving: String? = nil, enabling: Bool = false, verifiesObjects: Bool = false,
        forcedWrite: Date? = nil
    ) {
        self.roamingID = roamingID
        self.pointer = pointer
        self.highest = highest
        self.manifestSequence = manifestSequence
        self.unresolved = unresolved
        self.moving = moving
        self.enabling = enabling
        self.verifiesObjects = verifiesObjects
        self.forcedWrite = forcedWrite
    }
}

// A roaming machine as `roam status` shows it (ADR-0260 point 22).
public struct RoamingMachineStatus: Codable, Hashable, Sendable {
    public enum Place: String, Codable, Hashable, Sendable, CaseIterable {
        // This Mac is the machine's Mac.
        case thisMac
        case anotherMac
        // Parked in the store: any Mac of it may move it.
        case parked
        // This Mac's copy, which a forced move took the machine from: it starts no more as the roaming machine.
        case fork
        // A move to this Mac whose state hasn't arrived.
        case moving
        // The store holds no pointer for it.
        case missing
    }

    public var store: String
    public var roamingID: String
    // Its name in this Mac's library, nil when the library doesn't have it.
    public var machine: String?
    public var place: Place
    // The device ID of the Mac the pointer names, and its name where this Mac can open the roster's names.
    public var mac: String?
    public var macName: String?
    public var sequence: UInt64?
    public var checkpointAt: Date?
    // The bytes a prefetch holds here for the next move here, nil when it holds none.
    public var prefetched: UInt64?
    public var problem: Explanation?

    public init(
        store: String, roamingID: String, machine: String?, place: Place, mac: String? = nil, macName: String? = nil,
        sequence: UInt64? = nil, checkpointAt: Date? = nil, prefetched: UInt64? = nil, problem: Explanation? = nil
    ) {
        self.store = store
        self.roamingID = roamingID
        self.machine = machine
        self.place = place
        self.mac = mac
        self.macName = macName
        self.sequence = sequence
        self.checkpointAt = checkpointAt
        self.prefetched = prefetched
        self.problem = problem
    }

    public var line: String {
        let name = machine ?? roamingID
        let other = macName ?? mac ?? "another Mac"
        let checkpoint = sequence.map { ", checkpoint \($0)" } ?? ""
        let placed =
            switch place {
            case .thisMac: "\(name): on this Mac\(checkpoint), in \(store)."
            case .anotherMac: "\(name): on \(other)\(checkpoint), in \(store)."
            case .parked: "\(name): parked\(checkpoint), in \(store)."
            case .fork: "\(name): a fork here, as \(other) took the machine\(checkpoint), in \(store)."
            case .moving: "\(name): moving here\(checkpoint), from \(store)."
            case .missing: "\(name): no pointer in \(store)."
            }
        let ahead = prefetched.map {
            " \(ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .binary)) prefetched."
        }
        return placed + (ahead ?? "")
    }
}
