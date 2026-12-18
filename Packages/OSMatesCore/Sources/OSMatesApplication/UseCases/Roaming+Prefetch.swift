import Foundation
import OSMatesDomain

// Step 1 of a move here (ADR-0260 point 8): the chunks of a checkpoint that this Mac's copy lacks, read before the
// pointer names this Mac and kept sealed as the store keeps them. It writes nothing to the store, so it runs also while
// another Mac has the machine. The cache keeps one checkpoint's chunks for each machine, and a move opens each one as it
// opens the store's.
extension Roaming {
    // The checkpoint the pointer names, which a move here takes unless another checkpoint lands first.
    func prefetch(_ name: String, progress: @escaping FileTransfers.Progress) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .add)
        guard chunkCache != nil else { throw Self.noMachines }
        var (context, bundle) = try await find(name)
        if bundle?.configuration.roaming?.mac == context.me {
            return try await status(of: context, bundle: bundle)
        }
        holdAwake(context.name)
        defer { releaseAwake() }
        switch try await readPointer(&context, settling: false) {
        case .missing:
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: "\(context.name) has no pointer in the store"))
        case .unverified(_, let reason):
            throw ServiceError.roaming(.objectUnverified(store: context.store, key: context.pointerKey, reason: reason))
        case .rolledBack(let found, _, _):
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: context.record.pointer?.sequence ?? 0,
                    found: found.sequence))
        case .accepted(let pointer, _, _):
            try await prefetch(
                try await manifest(pointer.manifest, vouched: true, in: context), bundle: bundle, in: context, progress)
        }
        return try await status(of: context, bundle: bundle)
    }

    // Each chunk of the manifest that the bundle's index doesn't hold at its place, or every one for a machine the
    // library lacks. An index of another Mac, epoch or chunk size names no chunk of this manifest: the move hashes
    // that bundle's disks instead, so nothing is prefetched for it. Chunks the cache holds of an older checkpoint go.
    func prefetch(
        _ manifest: RoamingManifest, bundle: RoamingBundle?, in context: MachineContext,
        _ progress: @escaping FileTransfers.Progress
    ) async throws {
        guard let cache = chunkCache else { return }
        var index: RoamingIndex?
        if let bundle {
            index = try await library.index(of: bundle.id)
            guard let found = index, found.device == context.me, found.epoch == manifest.epoch,
                found.chunkSize == manifest.chunkSize
            else { return }
        }
        var wanted = Set<ChunkID>()
        for disk in manifest.disks {
            let known = index?.disk(disk.name)?.chunks ?? []
            for (position, id) in disk.chunks.enumerated() where id != .zero {
                if position < known.count, known[position] == id { continue }
                wanted.insert(id)
            }
        }
        let roamingID = context.roamingID
        let held = try cache.held(of: roamingID)
        try cache.discard(Set(held.keys).subtracting(wanted), of: roamingID)
        let missing = wanted.subtracting(held.keys).sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let limit = manifest.chunkSize + 64
        let volume = try cache.volume()
        let needed = UInt64(missing.count) * UInt64(limit)
        guard needed <= volume.available else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .prefetch)
        }
        for (done, id) in missing.enumerated() {
            try Task.checkCancellation()
            let object = try await object(RoamingObjectKey.chunk(roamingID, id), limit: limit, in: context)
            try cache.keep(object, as: id, of: roamingID)
            await progress(
                JobProgress(
                    fraction: Double(done + 1) / Double(missing.count),
                    message: "Prefetching \(host: context.name): \(done + 1) of \(missing.count) chunks"))
        }
    }

    // The bytes the cache holds for the machine, nil for none.
    func prefetched(_ roamingID: String) -> UInt64? {
        guard let held = try? chunkCache?.held(of: roamingID), !held.isEmpty else { return nil }
        return held.values.reduce(UInt64(0)) { $0 + UInt64($1) }
    }
}
