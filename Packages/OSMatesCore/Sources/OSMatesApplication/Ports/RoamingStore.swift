import Foundation
import OSMatesDomain

// One store, its keys relative to the prefix the person picked (ADR-0260 point 2). Each call fails with
// `ServiceError.roaming`: a refusal is `storeRefused`, and a failed connection or a 409, 429 or 5xx at the last attempt
// is `storeUnavailable`, which leaves a write unresolved.
public protocol RoamingStore: Sendable {
    // Nil when nothing is there; a larger object than `limit` is `storeDamaged`.
    func get(_ key: String, limit: Int) async throws -> RoamingObject?
    func head(_ key: String) async throws -> String?
    // If-None-Match: *.
    func create(_ key: String, _ data: Data) async throws -> RoamingCreate
    func replace(_ key: String, _ data: Data, ifMatch etag: String) async throws -> RoamingReplace
    func delete(_ key: String) async throws
    func list(_ prefix: String) async throws -> [RoamingListedObject]
    // The unsigned GET of the write probe's step 10.
    func isPublic(_ key: String) async throws -> Bool
}

public struct RoamingObject: Hashable, Sendable {
    public var data: Data
    public var etag: String

    public init(data: Data, etag: String) {
        self.data = data
        self.etag = etag
    }
}

public enum RoamingCreate: Hashable, Sendable {
    case created(etag: String)
    case exists
}

public enum RoamingReplace: Hashable, Sendable {
    case replaced(etag: String)
    case preconditionFailed
    // S3's 404 to If-Match: no object, also when a delete removed it meanwhile.
    case missing
}

public struct RoamingListedObject: Hashable, Sendable {
    public var key: String
    public var etag: String
    public var size: UInt64

    public init(key: String, etag: String, size: UInt64) {
        self.key = key
        self.etag = etag
        self.size = size
    }
}

public protocol RoamingStoreConnector: Sendable {
    // `name` is the store as the person named it, which its errors carry.
    func store(at location: RoamingStoreLocation, name: String, credential: RoamingCredential) throws
        -> any RoamingStore
}

// Each store's access key on this Mac (ADR-0260 point 5).
public protocol RoamingCredentialStore: Sendable {
    func credential(store: String) throws -> RoamingCredential?
    func setCredential(_ credential: RoamingCredential, store: String) throws
    func removeCredential(store: String) throws
}

// What osmatesd keeps of its stores, under this Mac's device ID (ADR-0260 point 6).
public protocol RoamingRecordStore: Sendable {
    func stores(device: String) throws -> [RoamingStoreState]
    func save(_ stores: [RoamingStoreState], device: String) throws
}

// The chunk objects a prefetch read for a machine's next move here, sealed as the store keeps them, by roamingID
// (ADR-0260 point 8). The move opens each as it opens the store's.
public protocol RoamingChunkCache: Sendable {
    // Each chunk held and its object's size.
    func held(of roamingID: String) throws -> [ChunkID: Int]
    // nil where it is gone or larger than `limit`.
    func chunk(_ id: ChunkID, of roamingID: String, limit: Int) throws -> Data?
    func keep(_ object: Data, as id: ChunkID, of roamingID: String) throws
    func discard(_ ids: Set<ChunkID>, of roamingID: String) throws
    func discardAll(of roamingID: String) throws
    func volume() throws -> LibraryVolume
}

// The person's requests about stores and their Macs, which osmatesd serves (ADR-0260 point 22).
public protocol RoamingService: Sendable {
    func roaming(_ request: RoamingRequest) async throws -> RoamingReply
}

// "Checkpoint when the machine shuts down", on by default, and how many checkpoints the store keeps (ADR-0260 points 9
// and 25).
public protocol RoamingSettings: Sendable {
    var checkpointsAtShutdown: Bool { get }
    func setCheckpointsAtShutdown(_ on: Bool)
    var keptCheckpoints: Int { get }
    // A store's recovery recipient that waits for the person, which osmatesd's status carries (ADR-0260 point 15).
    var storeRecoveryOffer: StoreRecoveryOffer? { get }
    func setStoreRecoveryOffer(_ offer: StoreRecoveryOffer?)
}

// Time since roaming started, on a clock that counts a sleep as mach_continuous_time does, which history's windows and
// a forced move's wait are counted on (ADR-0260 points 9 and 25).
public struct RoamingClock: Sendable {
    private let elapsed: @Sendable () -> Duration
    private let sleeper: @Sendable (Duration) async throws -> Void
    private let wall: @Sendable () -> Date

    public init<C: Clock<Duration>>(_ clock: C, date: @escaping @Sendable () -> Date = { .now }) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleeper = { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) }
        wall = date
    }

    public var now: Duration { elapsed() }

    // The Mac's clock, for what outlives osmatesd.
    public var date: Date { wall() }

    public func sleep(until deadline: Duration) async throws {
        try await sleeper(deadline)
    }
}
