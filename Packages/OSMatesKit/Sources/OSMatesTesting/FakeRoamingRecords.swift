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
