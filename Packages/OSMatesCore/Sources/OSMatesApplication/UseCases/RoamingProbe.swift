import CryptoKit
import Foundation
import OSMatesDomain

// The write probe of ADR-0260 point 4, under `probe/<uuid>/` with the store's own bucket, prefix, addressing,
// credential and client. A store that fails it is not used until it passes; nothing falls back to the last writer.
struct RoamingProbe {
    static let races = 8

    let store: any RoamingStore
    let name: String

    func run() async throws {
        let base = RoamingObjectKey.probe + UUID().uuidString.lowercased() + "/"
        do {
            try await steps(base)
        } catch {
            try? await clean(base)
            throw error
        }
        try await clean(base)
    }

    private func steps(_ base: String) async throws {
        let a = base + "a"
        let first = Self.body()
        guard case .created = try await conditional({ try await store.create(a, first) }) else {
            throw lacks("a create of a new key found an object there")
        }
        guard case .exists = try await conditional({ try await store.create(a, Self.body()) }) else {
            throw lacks("a second create of one key landed")
        }
        guard let read = try await store.get(a, limit: RoamingObjectKey.smallObjectLimit), read.data == first else {
            throw lacks("a read after a create didn't return its bytes")
        }
        let wrong = "\"" + Self.body().hexText + "\""
        guard case .preconditionFailed = try await replace(a, Self.body(), ifMatch: wrong) else {
            throw lacks("a write with another object's ETag in If-Match landed")
        }
        let second = Self.body()
        guard case .replaced(let etag) = try await replace(a, second, ifMatch: read.etag), etag != read.etag else {
            throw lacks("a write with the object's ETag in If-Match didn't land with a new ETag")
        }
        guard case .preconditionFailed = try await replace(a, Self.body(), ifMatch: read.etag) else {
            throw lacks("a second write with the same If-Match landed")
        }
        guard try await store.get(a, limit: RoamingObjectKey.smallObjectLimit)?.data == second else {
            throw lacks("a read after a write returned other bytes")
        }
        switch try await replace(base + "c", Self.body(), ifMatch: read.etag) {
        case .missing, .preconditionFailed: break
        case .replaced: throw lacks("a write with If-Match landed where nothing was")
        }
        let b = base + "b"
        let created = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<Self.races {
                group.addTask {
                    do {
                        if case .created = try await conditional({ try await store.create(b, Self.body()) }) {
                            return true
                        }
                        return false
                    } catch ServiceError.roaming(.storeUnavailable) {
                        return false
                    }
                }
            }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        guard created == 1 else { throw lacks("\(created) of \(Self.races) creates of one key at once landed") }
        if try await store.isPublic(a) {
            throw ServiceError.roaming(.storeIsPublic(store: name))
        }
    }

    private func replace(_ key: String, _ data: Data, ifMatch etag: String) async throws -> RoamingReplace {
        try await conditional { try await store.replace(key, data, ifMatch: etag) }
    }

    // A 400 or a 501 to a conditional header refuses the store.
    private func conditional<T>(_ write: () async throws -> T) async throws -> T {
        do {
            return try await write()
        } catch ServiceError.roaming(.storeRefused(_, let status?, let code, _)) where status == 400 || status == 501 {
            throw lacks("it answered \(status)" + (code.isEmpty ? "" : " \(code)") + " to a conditional write")
        }
    }

    private func clean(_ base: String) async throws {
        for key in ["a", "b", "c"] {
            try await store.delete(base + key)
        }
    }

    private func lacks(_ reason: String) -> ServiceError {
        .roaming(.storeLacksConditionalWrites(store: name, reason: reason))
    }

    private static func body() -> Data {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }
}
