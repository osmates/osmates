import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Each store's access key in memory, in place of the keychain, which no test touches.
public final class FakeRoamingCredentials: RoamingCredentialStore {
    private let credentials = Mutex<[String: RoamingCredential]>([:])

    public init() {}

    public var stores: [String] { credentials.withLock { $0.keys.sorted() } }

    public func credential(store: String) throws -> RoamingCredential? {
        credentials.withLock { $0[store] }
    }

    public func setCredential(_ credential: RoamingCredential, store: String) throws {
        credentials.withLock { $0[store] = credential }
    }

    public func removeCredential(store: String) throws {
        _ = credentials.withLock { $0.removeValue(forKey: store) }
    }
}

public final class FakeRoamingRecords: RoamingRecordStore {
    private let records = Mutex<[String: [RoamingStoreState]]>([:])

    public init() {}

    // Every device's, in one list.
    public var all: [RoamingStoreState] {
        records.withLock { $0.values.flatMap(\.self) }
    }

    public func stores(device: String) throws -> [RoamingStoreState] {
        records.withLock { $0[device] ?? [] }
    }

    public func save(_ stores: [RoamingStoreState], device: String) throws {
        records.withLock { $0[device] = stores }
    }
}

// Prefetched chunk objects in memory, by roamingID.
public final class FakeRoamingChunkCache: RoamingChunkCache {
    private let chunks = Mutex<[String: [ChunkID: Data]]>([:])
    private let available: Mutex<UInt64>

    public init(available: UInt64 = 1 << 40) {
        self.available = Mutex(available)
    }

    public func setAvailable(_ bytes: UInt64) {
        available.withLock { $0 = bytes }
    }

    public func objects(of roamingID: String) -> [ChunkID: Data] {
        chunks.withLock { $0[roamingID] ?? [:] }
    }

    // An object changed in place, as a disk that flips bits would.
    public func replace(_ id: ChunkID, of roamingID: String, with object: Data) {
        chunks.withLock { $0[roamingID, default: [:]][id] = object }
    }

    public func held(of roamingID: String) throws -> [ChunkID: Int] {
        chunks.withLock { ($0[roamingID] ?? [:]).mapValues(\.count) }
    }

    public func chunk(_ id: ChunkID, of roamingID: String, limit: Int) throws -> Data? {
        chunks.withLock { $0[roamingID]?[id] }.flatMap { $0.count <= limit ? $0 : nil }
    }

    public func keep(_ object: Data, as id: ChunkID, of roamingID: String) throws {
        chunks.withLock { $0[roamingID, default: [:]][id] = object }
    }

    public func discard(_ ids: Set<ChunkID>, of roamingID: String) throws {
        chunks.withLock { chunks in
            for id in ids {
                chunks[roamingID]?[id] = nil
            }
        }
    }

    public func discardAll(of roamingID: String) throws {
        _ = chunks.withLock { $0.removeValue(forKey: roamingID) }
    }

    public func volume() throws -> LibraryVolume {
        let bytes = available.withLock { $0 }
        return LibraryVolume(name: "Macintosh HD", available: bytes, free: bytes)
    }
}
