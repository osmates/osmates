import Foundation
import OSMatesDomain

// A roaming machine's history job (ADR-0260 point 25): on the machine's Mac, after a checkpoint that succeeded, the
// objects that none of the newest checkpoints names leave the store, each batch after a read of the pointer that shows
// this Mac's last write, and each DELETE within a minute of that read's request.
extension Roaming {
    struct History {
        let id: UUID
        let task: Task<Void, Never>
        var ending = false
    }

    static let historyBatch = 100
    static let historyWindow = Duration.seconds(60)
    static let deleteTimeout = Duration.seconds(30)
    static let keptCheckpoints = 7

    func startHistory(store: String, roamingID: String, machine: String) {
        guard histories[roamingID] == nil else { return }
        let id = UUID()
        let task = Task { await self.runHistory(id, store: store, roamingID: roamingID, machine: machine) }
        histories[roamingID] = History(id: id, task: task)
    }

    // Returns once each running job ended.
    public func historiesEnded() async {
        for history in histories.values {
            await history.task.value
        }
    }

    // Ends a running job, which doesn't resume, once its last DELETE has an answer or timed out.
    func endHistory(_ roamingID: String) async {
        guard let history = histories[roamingID] else { return }
        histories[roamingID]?.ending = true
        await history.task.value
        if histories[roamingID]?.id == history.id {
            histories[roamingID] = nil
        }
    }

    private func isEnding(_ id: UUID, _ roamingID: String) -> Bool {
        histories[roamingID]?.id != id || histories[roamingID]?.ending == true
    }

    private func runHistory(_ id: UUID, store: String, roamingID: String, machine: String) async {
        holdAwake(machine)
        defer {
            releaseAwake()
            if histories[roamingID]?.id == id, histories[roamingID]?.ending == false {
                histories[roamingID] = nil
            }
        }
        guard let context = try? await context(store, roamingID: roamingID, name: machine),
            let kept = context.record.pointer, kept.written, kept.mac == context.me,
            var doomed = try? await unnamed(from: kept.manifest, in: context)
        else { return }
        while !doomed.isEmpty, !isEnding(id, roamingID) {
            let window = clock.now + Self.historyWindow
            guard
                let found = try? await context.session.store.get(
                    context.pointerKey, limit: RoamingObjectKey.smallObjectLimit),
                (try? SignedRoamingPointer(json: found.data))?.sha256 == kept.sha256
            else { return }
            var sent = 0
            while sent < Self.historyBatch, let key = doomed.first, !isEnding(id, roamingID) {
                let now = clock.now
                guard now < window else { break }
                await Self.delete(key, in: context.session.store, until: min(now + Self.deleteTimeout, window), clock)
                doomed.removeFirst()
                sent += 1
            }
        }
    }

    // The objects that none of the kept checkpoints names, manifests first. Every epoch's key protector stays until
    // `roam disable`: a parked copy's snapshots are sealed with the epochs they were taken in (ADR-0260 point 10).
    private func unnamed(from newest: String, in context: MachineContext) async throws -> [String] {
        var keys: [UInt64: MachineKey] = [:]
        for found in try await storeKeys(context) {
            keys[found.epoch] = MachineKey(found.key)
        }
        guard !keys.isEmpty else { return [] }
        let kept = settings?.keptCheckpoints ?? Self.keptCheckpoints
        var manifests: [String] = []
        var chunks = Set<String>()
        var files = Set<String>()
        var next: String? = newest
        while let digest = next, manifests.count < kept {
            let manifest = try await manifest(digest, vouched: true, keys: keys, in: context)
            manifests.append(digest)
            chunks.formUnion(manifest.chunkIDs.map { RoamingObjectKey.chunk(context.roamingID, $0) })
            files.formUnion(manifest.files.map { RoamingObjectKey.file(context.roamingID, $0.digest) })
            next = manifest.previous
        }
        let named = Set(manifests.map { RoamingObjectKey.manifest(context.roamingID, $0) }).union(chunks).union(files)
        let machine = RoamingObjectKey.machine(context.roamingID)
        var doomed: [String] = []
        for folder in ["manifests/", "files/", "chunks/"] {
            doomed += try await list(machine + folder, in: context.session).map(\.key).filter { !named.contains($0) }
        }
        return doomed
    }

    // An answer or the deadline, whichever comes first; a DELETE that timed out may still land before the window ends.
    private static func delete(
        _ key: String, in store: any RoamingStore, until deadline: Duration, _ clock: RoamingClock
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await store.delete(key) }
            group.addTask { try? await clock.sleep(until: deadline) }
            await group.next()
            group.cancelAll()
        }
    }
}
