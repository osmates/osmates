import CryptoKit
import Foundation
import OSMatesDomain

// A roaming machine's checkpoints and moves (ADR-0260 points 8 to 13, 15, 18 and 19): `roam enable`, a checkpoint, a
// park, a move here, forced or not, `roam status` and `roam disable`.
extension Roaming {
    func serveMachines(_ request: RoamingRequest, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingReply
    {
        switch request {
        case .enable(let machine, let store): .machine(try await enable(machine, store: store, progress: progress))
        case .checkpoint(let machine): .machine(try await checkpoint(machine, progress: progress))
        case .park(let machine): .machine(try await park(machine, progress: progress))
        case .moveHere(let machine, let name, let volume, let force):
            .machine(try await moveHere(machine, name: name, volume: volume, force: force, progress: progress))
        case .prefetch(let machine): .machine(try await prefetch(machine, progress: progress))
        case .status(let machine): .machines(try await status(machine))
        case .disable(let machine): .machine(try await disable(machine))
        case .setCheckpointAtShutdown(let on): try setCheckpointAtShutdown(on)
        case .addStore, .testStore, .removeStore, .devices, .approve, .removeDevice, .join, .replaceRecoveryKey,
            .useRecoveryKey:
            try await serve(request)
        }
    }

    private func setCheckpointAtShutdown(_ on: Bool) throws -> RoamingReply {
        guard let settings else { throw Self.noMachines }
        settings.setCheckpointsAtShutdown(on)
        return .done
    }

    static let noMachines = ServiceError.invalidInput("This osmatesd moves no machines.")

    var library: any RoamingBundles {
        get throws {
            guard let bundles else { throw Self.noMachines }
            return bundles
        }
    }

    // MARK: - Enable

    // The first checkpoint, then the pointer, with this Mac as the machine's Mac. On the machine's Mac, a pointer the
    // store lost is created again one above the highest sequence this Mac kept (ADR-0260 point 6).
    private func enable(_ name: String, store: String, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingMachineStatus
    {
        try await editions.require(.machineRoaming, .add)
        let library = try library
        let bundle = try await library.machine(named: name)
        let machine = bundle.configuration
        guard machine.operatingSystem == .windows || machine.operatingSystem == .linux else {
            throw ServiceError.invalidInput("Only Windows and Linux machines move between Macs.")
        }
        guard !machine.isTemplate, !machine.isEphemeral else {
            throw ServiceError.invalidInput("\(machine.name) is a template or a throwaway machine, which don't roam.")
        }
        let roamingID = machine.roaming?.roamingID ?? RoamingIDs.make()
        var context = try await context(store, roamingID: roamingID, name: machine.name)
        let me = context.me
        if let roaming = machine.roaming {
            guard roaming.store == store else {
                throw ServiceError.invalidInput("\(machine.name) roams through \(roaming.store) already.")
            }
            await endHistory(roamingID)
            let read = try await readPointer(&context)
            switch read {
            case .accepted(let pointer, _, _) where pointer.mac == me && context.record.pointer?.written == true:
                if roaming.mac != me {
                    try await library.setRoaming(.init(store: store, roamingID: roamingID, mac: me), of: bundle.id)
                }
                try ended(&context)
                return try await status(of: context, bundle: try await library.machine(named: name))
            // Only the machine's Mac, or the one whose enable didn't end: a copy of the bundle stays parked.
            case .missing where roaming.mac == me || context.record.enabling:
                break
            case .missing:
                throw ServiceError.roaming(.parked(machine: machine.name))
            case .accepted where roaming.mac == nil:
                throw ServiceError.roaming(.parked(machine: machine.name))
            default:
                try movedAway(read, in: context)
            }
        } else {
            context.record.enabling = true
            try keep(context)
            try await library.setRoaming(.init(store: store, roamingID: roamingID, mac: nil), of: bundle.id)
        }
        let local = try await library.machineKeys(of: bundle.id)
        let epoch = local.epochs.keys.max() ?? MachineKeys.firstEpoch
        guard let keyData = local.epochs[epoch], let machineKey = MachineKey(keyData) else {
            throw ServiceError.tpmKeyUnavailable(machine: machine.name)
        }
        let chain = try context.session.chain()
        let protector = try RoamingKeyProtector.seal(
            keyData, roamingID: roamingID, epoch: epoch, began: chain.newest.number, for: chain.newest,
            signedBy: context.signer)
        guard try await putKeyProtector(protector, key: keyData, in: &context) == keyData else {
            throw ServiceError.roaming(
                .storeDamaged(store: store, reason: "\(machine.name)'s key in the store isn't this Mac's"))
        }
        try await library.sealKeys(local, of: bundle.id, to: try recipients(chain.newest))
        let sequence = context.record.highest + 1
        holdAwake(machine.name)
        defer { releaseAwake() }
        let sent = try await send(
            bundle, epoch: (epoch, machineKey), sequence: sequence, previous: context.record.pointer?.manifest,
            in: &context, progress: progress)
        let pointer = RoamingPointer(
            roamingID: roamingID, sequence: sequence, mac: me, manifest: sent.digest, checkpointAt: sent.manifest.madeAt
        )
        try await closing(sent) {
            if case .lost(let read) = try await writePointer(pointer, ifMatch: nil, kind: .enable, in: &context) {
                try movedAway(read, in: context)
            }
        }
        try await finish(sent, sequence: sequence, bundle: bundle, in: &context)
        try await library.setRoaming(.init(store: store, roamingID: roamingID, mac: me), of: bundle.id)
        try ended(&context)
        startHistory(store: store, roamingID: roamingID, machine: machine.name)
        return try await status(of: context, bundle: try await library.machine(named: name))
    }

    private func ended(_ context: inout MachineContext) throws {
        guard context.record.enabling else { return }
        context.record.enabling = false
        try keep(context)
    }

    // MARK: - Checkpoint

    private func checkpoint(_ name: String, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingMachineStatus
    {
        try await editions.require(.machineRoaming, .keep)
        let bundle = try await library.machine(named: name)
        var context = try await machinesMac(bundle)
        try await checkpoint(bundle, in: &context, progress: progress)
        startHistory(store: context.store, roamingID: context.roamingID, machine: bundle.name)
        return try await status(of: context, bundle: bundle)
    }

    // The machine's context on its Mac: the bundle names this Mac, and so does the pointer, read again, which this Mac
    // last wrote; a rolled-back one is answered first. A running history job ends before anything else.
    func machinesMac(_ bundle: RoamingBundle) async throws -> MachineContext {
        guard let roaming = bundle.configuration.roaming else {
            throw ServiceError.invalidInput("\(bundle.name) doesn't roam.")
        }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        guard roaming.mac == context.me else { throw ServiceError.roaming(.parked(machine: bundle.name)) }
        await endHistory(roaming.roamingID)
        let read = try await readPointer(&context)
        switch read {
        case .accepted(let pointer, _, _) where pointer.mac == context.me && context.record.pointer?.written == true:
            return context
        case .rolledBack(let pointer, _, let etag):
            try await answerRollback(pointer, etag: etag, in: &context)
            return context
        default:
            try movedAway(read, in: context)
        }
    }

    // The machine's Mac writes its own pointer again, one above the highest sequence it saw, and its next checkpoint
    // heads every object its manifest names (ADR-0260 point 6). A copy whose newest pointer is another Mac's, or one
    // it didn't write, is a fork, which answers nothing.
    private func answerRollback(_ rolled: RoamingPointer, etag: String, in context: inout MachineContext) async throws {
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
        guard kept.mac == context.me, kept.written else {
            throw ServiceError.roaming(
                .movedAway(store: context.store, machine: context.name, to: kept.mac.map { macName($0, context) }))
        }
        let answer = RoamingPointer(
            roamingID: context.roamingID, sequence: context.record.highest + 1, mac: context.me,
            manifest: kept.manifest, checkpointAt: kept.checkpointAt,
            forcedFrom: RoamingPointer.Force(mac: rolled.mac ?? context.me, sequence: rolled.sequence))
        guard case .landed = try await writePointer(answer, ifMatch: etag, kind: .rollbackAnswer, in: &context) else {
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: kept.sequence, found: rolled.sequence))
        }
        context.record.verifiesObjects = true
        try keep(context)
        note(
            RoamingSecurityEvent(
                store: context.store, kind: .rollbackAnswered, roster: try context.session.chain().newest.number,
                reason: "pointer \(rolled.sequence) replaced", roamingID: context.roamingID, sequence: answer.sequence),
            in: &context.session.state)
        try save(context.session.state)
    }

    // ADR-0260 point 9's steps, on the machine's Mac.
    func checkpoint(
        _ bundle: RoamingBundle, in context: inout MachineContext, progress: @escaping FileTransfers.Progress
    )
        async throws
    {
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: context.name)) }
        holdAwake(context.name)
        defer { releaseAwake() }
        let epoch = try await currentEpoch(bundle, in: &context)
        let sequence = max(kept.sequence, context.record.highest) + 1
        let sent = try await send(
            bundle, epoch: epoch, sequence: sequence, previous: kept.manifest, in: &context, progress: progress)
        let pointer = RoamingPointer(
            roamingID: context.roamingID, sequence: sequence, mac: context.me, manifest: sent.digest,
            checkpointAt: sent.manifest.madeAt)
        try await closing(sent) {
            if case .lost(let read) = try await writePointer(
                pointer, ifMatch: kept.etag, kind: .checkpoint, in: &context)
            {
                try movedAway(read, in: context)
            }
            try await recheck(sent, key: epoch.1, in: &context)
        }
        try await finish(sent, sequence: sequence, bundle: bundle, in: &context)
    }

    private func closing(_ sent: Sent, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await sent.files.close()
            throw error
        }
    }

    // The newest epoch this Mac accepts, or the next one when a roster since it began removed a Mac or named another
    // recovery recipient, with the local key protector and the TPM's state sealed again to it (ADR-0260 point 15).
    private func currentEpoch(_ bundle: RoamingBundle, in context: inout MachineContext) async throws -> (
        UInt64, MachineKey
    ) {
        let local = try await library.machineKeys(of: bundle.id)
        guard let current = try await storeKeys(context).first, let currentKey = MachineKey(current.key) else {
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: "\(context.name) has no key this Mac opens"))
        }
        let chain = try context.session.chain()
        let changed = chain.rosters.contains { roster in
            guard roster.number > current.protector.began, let before = chain.roster(roster.number - 1) else {
                return false
            }
            return roster.removed != nil || roster.recovery != before.recovery
        }
        guard changed else {
            if local.epochs[current.epoch] != current.key {
                try await seal(local, adding: (current.epoch, current.key), bundle: bundle, chain: chain)
            }
            return (current.epoch, currentKey)
        }
        let next = current.epoch + 1
        let made = MachineKey.make()
        let protector = try RoamingKeyProtector.seal(
            made, roamingID: context.roamingID, epoch: next, began: chain.newest.number, for: chain.newest,
            signedBy: context.signer)
        let key = try await putKeyProtector(protector, key: made, in: &context)
        guard let nextKey = MachineKey(key) else { throw ServiceError.tpmKeyUnavailable(machine: context.name) }
        try await seal(local, adding: (next, key), bundle: bundle, chain: chain)
        return (next, nextKey)
    }

    private func seal(
        _ local: MachineKeys, adding epoch: (UInt64, Data), bundle: RoamingBundle, chain: RosterChain
    ) async throws {
        var epochs = local.epochs
        epochs[epoch.0] = epoch.1
        guard let keys = MachineKeys(epochs) else { throw ServiceError.tpmKeyUnavailable(machine: bundle.name) }
        try await library.sealKeys(keys, of: bundle.id, to: try recipients(chain.newest))
    }

    // The roster's Macs and its recovery recipient, which covers the store's machines (ADR-0260 point 15).
    func recipients(_ roster: Roster) throws -> [KeyProtector.Recipient] {
        try roster.macs.map { KeyProtector.Recipient(try $0.agreementKey.agreementKey()) } + [
            try roster.recovery.recipient()
        ]
    }

    struct Sent {
        let digest: String
        let manifest: RoamingManifest
        let files: any RoamingCheckpointFiles
        // What step 3 or 4 found existing that the last manifest doesn't name, and where to read it again.
        let existing: [String: Source]
        let began: Duration
    }

    enum Source {
        case chunk(disk: String, offset: UInt64, length: Int)
        case file(Data)
    }

    // Steps 1 to 4: the snapshot, the chunks the last manifest doesn't name, the small files and the manifest, each
    // created once. A disk is read whole and hashed, its holes and chunks of zeros taking the zero ID (point 18). After
    // a rollback was answered each object is headed first and created again where it is gone.
    private func send(
        _ bundle: RoamingBundle, epoch: (UInt64, MachineKey), sequence: UInt64, previous: String?,
        in context: inout MachineContext, progress: @escaping FileTransfers.Progress
    ) async throws -> Sent {
        let library = try library
        let verifying = context.record.verifiesObjects
        let last = verifying ? [] : try await lastChunks(bundle, epoch: epoch, previous: previous, in: context)
        await progress(JobProgress(fraction: 0, message: "Taking \(host: context.name)'s checkpoint"))
        let files = try await library.checkpoint(bundle.id, sequence: sequence)
        do {
            let began = clock.now
            let roamingID = context.roamingID
            let total = files.disks.reduce(UInt64(0)) { $0 + $1.size }
            var done: UInt64 = 0
            var sent = Set<ChunkID>()
            var existing: [String: Source] = [:]
            var disks: [RoamingManifest.Disk] = []
            for disk in files.disks {
                var chunks: [ChunkID] = []
                for offset in stride(from: UInt64(0), to: disk.size, by: chunkSize) {
                    try Task.checkCancellation()
                    let length = Int(min(UInt64(chunkSize), disk.size - offset))
                    let data = try await files.read(disk: disk.name, at: offset, length: length)
                    let id = data.map(epoch.1.chunkID) ?? .zero
                    if let data, id != .zero, !last.contains(id), sent.insert(id).inserted {
                        let key = RoamingObjectKey.chunk(context.roamingID, id)
                        if try await !create(
                            key, verifying: verifying, in: &context,
                            { try epoch.1.sealChunk(data, roamingID: roamingID).object })
                        {
                            existing[key] = .chunk(disk: disk.name, offset: offset, length: length)
                        }
                    }
                    chunks.append(id)
                    done += UInt64(length)
                    await progress(
                        JobProgress(
                            fraction: Double(done) / Double(max(total, 1)),
                            message:
                                "Sending \(host: context.name): \(host: Self.bytes(done)) of \(host: Self.bytes(total))"
                        ))
                }
                disks.append(RoamingManifest.Disk(name: disk.name, size: disk.size, chunks: chunks))
            }
            var named: [RoamingManifest.File] = []
            for (name, data) in files.files.sorted(by: { $0.key < $1.key }) {
                let sealed = try epoch.1.sealFile(data, named: name, roamingID: context.roamingID)
                let key = RoamingObjectKey.file(context.roamingID, sealed.digest)
                if try await !create(key, verifying: verifying, in: &context, { sealed.object }) {
                    existing[key] = .file(sealed.object)
                }
                named.append(RoamingManifest.File(name: name, digest: sealed.digest))
            }
            let manifest = RoamingManifest(
                roamingID: context.roamingID, epoch: epoch.0, sequence: sequence, previous: previous,
                chunkSize: chunkSize, disks: disks, files: named, oldestReader: RoamingManifest.oldestFormatReader,
                libtpmsProfile: files.libtpmsProfile, hardware: files.hardware, madeAt: Self.wholeSeconds(.now))
            let sealed = try manifest.sealed(by: context.signer, manifestKey: epoch.1.manifestKey)
            _ = try await put(RoamingObjectKey.manifest(context.roamingID, sealed.digest), sealed.object, in: &context)
            return Sent(digest: sealed.digest, manifest: manifest, files: files, existing: existing, began: began)
        } catch {
            await files.close()
            throw error
        }
    }

    // The chunks of the last checkpoint, from this Mac's index when it describes it, else from its manifest.
    private func lastChunks(
        _ bundle: RoamingBundle, epoch: (UInt64, MachineKey), previous: String?, in context: MachineContext
    ) async throws -> Set<ChunkID> {
        guard let previous else { return [] }
        if let index = try await library.index(of: bundle.id), index.manifest == previous, index.epoch == epoch.0,
            index.device == context.me
        {
            return Set(index.disks.flatMap(\.chunks))
        }
        guard let manifest = try? await manifest(previous, vouched: true, keys: [epoch.0: epoch.1], in: context),
            manifest.epoch == epoch.0
        else { return [] }
        return manifest.chunkIDs
    }

    // Created, or found existing; `verifying` heads it first so that an object that is there isn't sent again.
    private func create(
        _ key: String, verifying: Bool, in context: inout MachineContext, _ object: () throws -> Data
    ) async throws -> Bool {
        if verifying, try await context.session.store.head(key) != nil { return false }
        return try await put(key, try object(), in: &context)
    }

    // Step 6: when this checkpoint began within two minutes of this Mac's forced write, each object it found existing
    // is headed two minutes after that write, since the Mac that lost the machine may delete it until then, and
    // created again from the snapshot when it is gone.
    private func recheck(_ sent: Sent, key: MachineKey, in context: inout MachineContext) async throws {
        guard let forced = forcedWrite(context), sent.began < forced + Self.forcedWindow, !sent.existing.isEmpty
        else { return }
        try await clock.sleep(until: forced + Self.forcedWindow)
        for (objectKey, source) in sent.existing.sorted(by: { $0.key < $1.key }) {
            guard try await context.session.store.head(objectKey) == nil else { continue }
            switch source {
            case .file(let object):
                _ = try await put(objectKey, object, in: &context)
            case .chunk(let disk, let offset, let length):
                let data = try await sent.files.read(disk: disk, at: offset, length: length) ?? Data(count: length)
                _ = try await put(objectKey, try key.sealChunk(data, roamingID: context.roamingID).object, in: &context)
            }
        }
    }

    static let forcedWindow = Duration.seconds(120)

    // On this osmatesd's clock; one an earlier osmatesd wrote is counted back from the Mac's clock, a clock that went
    // back counting the whole window.
    private func forcedWrite(_ context: MachineContext) -> Duration? {
        if let forced = forcedWrites[context.roamingID] { return forced }
        guard let written = context.record.forcedWrite else { return nil }
        let since = max(clock.date.timeIntervalSince(written), 0)
        guard since < Self.forcedWindow / .seconds(1) else { return nil }
        return clock.now - .seconds(since)
    }

    private func finish(_ sent: Sent, sequence: UInt64, bundle: RoamingBundle, in context: inout MachineContext)
        async throws
    {
        await sent.files.close()
        try await library.setIndex(
            RoamingIndex(
                device: context.me, epoch: sent.manifest.epoch, sequence: sequence, manifest: sent.digest,
                chunkSize: sent.manifest.chunkSize, disks: sent.manifest.disks),
            of: bundle.id)
        context.record.manifestSequence = max(context.record.manifestSequence, sequence)
        context.record.verifiesObjects = false
        try keep(context)
    }

    // MARK: - Park

    // A last checkpoint, then the pointer names no Mac; the TPM's state and the local key protector go, and the disks
    // and the index stay as the seed (ADR-0260 point 10). A park that stopped goes on from what the store has.
    private func park(_ name: String, progress: @escaping FileTransfers.Progress) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .remove)
        let library = try library
        guard let roaming = try await library.machine(named: name).configuration.roaming else {
            throw ServiceError.invalidInput("\(name) doesn't roam.")
        }
        holding.insert(roaming.roamingID)
        defer { holding.remove(roaming.roamingID) }
        // Read once held: a start that passed its gate before runs from then on (ADR-0260 point 12).
        let bundle = try await library.machine(named: name)
        guard !bundle.isRunning, !bundle.isSuspended else {
            throw ServiceError.invalidInput("Shut down \(bundle.name) before parking it.")
        }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        guard roaming.mac == context.me else { throw ServiceError.roaming(.parked(machine: bundle.name)) }
        await endHistory(roaming.roamingID)
        let parkedHere = MachineRoaming(store: roaming.store, roamingID: roaming.roamingID, mac: nil)
        let read = try await readPointer(&context)
        switch read {
        case .accepted(let pointer, _, _) where pointer.mac == nil && context.record.pointer?.written == true:
            try await library.park(bundle.id, roaming: parkedHere)
            return try await status(of: context, bundle: try await library.machine(named: name))
        case .accepted(let pointer, _, _) where pointer.mac == context.me && context.record.pointer?.written == true:
            break
        case .rolledBack(let pointer, _, let etag):
            try await answerRollback(pointer, etag: etag, in: &context)
        default:
            try movedAway(read, in: context)
        }
        try await checkpoint(bundle, in: &context, progress: progress)
        guard let kept = context.record.pointer else { throw ServiceError.roaming(.parked(machine: bundle.name)) }
        let parked = RoamingPointer(
            roamingID: context.roamingID, sequence: kept.sequence + 1, mac: nil, manifest: kept.manifest,
            checkpointAt: kept.checkpointAt)
        if case .lost(let read) = try await writePointer(parked, ifMatch: kept.etag, kind: .park, in: &context) {
            try movedAway(read, in: context)
        }
        try await library.park(bundle.id, roaming: parkedHere)
        return try await status(of: context, bundle: try await library.machine(named: name))
    }

    // MARK: - Move here

    // ADR-0260 points 8 and 11. `force` replaces a pointer that names another Mac only while it names the Mac and the
    // sequence the person was shown.
    private func moveHere(
        _ machine: String, name: String?, volume: String?, force: RoamingPointer.Force?,
        progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .add)
        var (context, found) = try await find(machine)
        holding.insert(context.roamingID)
        defer { holding.remove(context.roamingID) }
        // Read once held, as a park does.
        var bundle: RoamingBundle?
        if found != nil {
            bundle = try await library.machine(roamingID: context.roamingID)
        }
        if let bundle, bundle.isRunning || bundle.isSuspended {
            throw ServiceError.invalidInput("Shut down \(bundle.name) before moving the machine here.")
        }
        await endHistory(context.roamingID)
        holdAwake(context.name)
        defer { releaseAwake() }
        let read = try await readPointer(&context)
        if let moving = context.record.moving {
            guard case .accepted(let pointer, _, _) = read, pointer.mac == context.me, pointer.manifest == moving else {
                context.record.moving = nil
                try keep(context)
                try movedAway(read, in: context)
            }
            return try await arrive(
                (moving, true), vetted: nil, bundle: bundle, name: name, volume: volume, in: &context, progress)
        }
        switch read {
        case .missing:
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: "\(context.name) has no pointer in the store"))
        case .rolledBack(let found, _, _):
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: context.record.pointer?.sequence ?? 0,
                    found: found.sequence))
        case .unverified(let etag, let reason):
            guard force != nil else {
                throw ServiceError.roaming(
                    .objectUnverified(store: context.store, key: context.pointerKey, reason: reason))
            }
            let newest = try await newestAccepted(in: context)
            let vetted = try await vet((newest, false), bundle: bundle, in: context)
            try await prefetchFirst(vetted.manifest, bundle: bundle, in: context, progress)
            try await parkFork(bundle, in: context)
            try await take(
                newest, sequence: context.record.highest + 1, forcedFrom: nil, kind: .forcedMove, etag: etag,
                in: &context)
            noteForced("the pointer didn't verify", in: &context)
            return try await arrive(
                (newest, false), vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        case .accepted(let pointer, _, let etag):
            if pointer.mac == context.me {
                if bundle?.configuration.roaming?.mac == context.me {
                    return try await status(of: context, bundle: bundle)
                }
                context.record.moving = pointer.manifest
                try keep(context)
                return try await arrive(
                    (pointer.manifest, true), vetted: nil, bundle: bundle, name: name, volume: volume, in: &context,
                    progress)
            }
            if let mac = pointer.mac, force?.mac != mac || force?.sequence != pointer.sequence {
                throw ServiceError.roaming(
                    .onAnotherMac(
                        store: context.store, machine: context.name, mac: mac, name: macName(mac, context),
                        since: pointer.checkpointAt, sequence: pointer.sequence))
            }
            var target = (digest: pointer.manifest, vouched: true)
            if let unlanded = try await rollbackCheck(pointer, in: &context) {
                target = (unlanded, false)
            }
            let vetted = try await vet(target, bundle: bundle, in: context)
            try await prefetchFirst(vetted.manifest, bundle: bundle, in: context, progress)
            try await parkFork(bundle, in: context)
            let forcedFrom = pointer.mac.map { RoamingPointer.Force(mac: $0, sequence: pointer.sequence) }
            try await take(
                target.digest, sequence: max(pointer.sequence, context.record.highest) + 1, forcedFrom: forcedFrom,
                kind: forcedFrom == nil ? .moveHere : .forcedMove, etag: etag, in: &context)
            if let forcedFrom {
                noteForced("taken from \(forcedFrom.mac) at \(forcedFrom.sequence)", in: &context)
            }
            return try await arrive(
                target, vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        }
    }

    // What the store refuses stops the move before the pointer names this Mac. Short of room, or with a cache that
    // fails, the move reads the chunks from the store as it writes them.
    private func prefetchFirst(
        _ manifest: RoamingManifest, bundle: RoamingBundle?, in context: MachineContext,
        _ progress: @escaping FileTransfers.Progress
    ) async throws {
        do {
            try await prefetch(manifest, bundle: bundle, in: context, progress)
        } catch ServiceError.insufficientSpace {
            log("\(context.roamingID) moves without a prefetch: its volume is short of room")
        } catch let error as ServiceError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("\(context.roamingID) moves without a prefetch: \(error)")
        }
    }

    // A fork's bundle names this Mac: parked before the pointer names this Mac, nothing starts or checkpoints its old
    // disks until the move ends (ADR-0260 point 8 step 4).
    private func parkFork(_ bundle: RoamingBundle?, in context: MachineContext) async throws {
        guard let bundle, let roaming = bundle.configuration.roaming, roaming.mac == context.me else { return }
        try await library.setRoaming(
            MachineRoaming(store: roaming.store, roamingID: roaming.roamingID, mac: nil), of: bundle.id)
    }

    struct Vetted {
        let manifest: RoamingManifest
        let keyData: Data
        let key: MachineKey
        let configuration: MachineConfiguration
    }

    // A checkpoint this Mac can't take, read before the pointer names this Mac and again before its state arrives.
    private func vet(_ target: (digest: String, vouched: Bool), bundle: RoamingBundle?, in context: MachineContext)
        async throws -> Vetted
    {
        let manifest = try await manifest(target.digest, vouched: target.vouched, in: context)
        guard manifest.sequence >= context.record.manifestSequence else {
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: context.record.manifestSequence,
                    found: manifest.sequence))
        }
        if manifest.oldestReader.compare(version, options: .numeric) == .orderedDescending
            || manifest.libtpmsProfile.map({ !libtpmsProfiles.contains($0) }) == true
        {
            throw ServiceError.roaming(
                .manifestTooNew(store: context.store, machine: context.name, oldestReader: manifest.oldestReader))
        }
        let keyData = try await storeKeyData(context, epoch: manifest.epoch)
        guard let key = MachineKey(keyData) else { throw ServiceError.tpmKeyUnavailable(machine: context.name) }
        guard let settingsFile = manifest.file(RoamingFileName.configuration) else {
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: "the checkpoint carries no settings"))
        }
        let configuration = try await settings(settingsFile, key: key, in: context)
        guard configuration.id == bundle?.id ?? configuration.id else {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, settingsFile.digest),
                    reason: "its settings are another machine's"))
        }
        return Vetted(manifest: manifest, keyData: keyData, key: key, configuration: configuration)
    }

    private func noteForced(_ reason: String, in context: inout MachineContext) {
        let roster = (try? context.session.chain().newest.number) ?? 0
        note(
            RoamingSecurityEvent(
                store: context.store, kind: .forcedMove, roster: roster, reason: reason, roamingID: context.roamingID,
                sequence: context.record.pointer?.sequence),
            in: &context.session.state)
        try? save(context.session.state)
    }

    // Step 2: the pointer names this Mac, and the move is kept until its state arrives.
    private func take(
        _ manifest: String, sequence: UInt64, forcedFrom: RoamingPointer.Force?, kind: RoamingPointerWrite.Kind,
        etag: String, in context: inout MachineContext
    ) async throws {
        let taken = RoamingPointer(
            roamingID: context.roamingID, sequence: sequence, mac: context.me, manifest: manifest,
            checkpointAt: Self.wholeSeconds(.now), forcedFrom: forcedFrom)
        context.record.moving = manifest
        try keep(context)
        do {
            if case .lost(let read) = try await writePointer(taken, ifMatch: etag, kind: kind, in: &context) {
                if case .accepted(let pointer, _, _) = read, let mac = pointer.mac, mac != context.me {
                    throw ServiceError.roaming(
                        .onAnotherMac(
                            store: context.store, machine: context.name, mac: mac, name: macName(mac, context),
                            since: pointer.checkpointAt, sequence: pointer.sequence))
                }
                try movedAway(read, in: context)
            }
        } catch ServiceError.roaming(.writeUnresolved(let store, let machine)) {
            throw ServiceError.roaming(.writeUnresolved(store: store, machine: machine))
        } catch {
            context.record.moving = nil
            try keep(context)
            throw error
        }
    }

    // Before a move, `manifests/` holds none this Mac accepts above the pointer's sequence, but for the checkpoint of
    // the Mac the pointer names whose pointer write didn't land, one above it, which the move takes instead.
    private func rollbackCheck(_ pointer: RoamingPointer, in context: inout MachineContext) async throws -> String? {
        var unlanded: String?
        for found in try await manifests(in: context) where found.manifest.sequence > pointer.sequence {
            if found.manifest.sequence == pointer.sequence + 1, let mac = pointer.mac, found.signer == mac {
                unlanded = found.digest
                continue
            }
            note(
                RoamingSecurityEvent(
                    store: context.store, kind: .pointerRollback, roster: try context.session.chain().newest.number,
                    reason: "manifest \(found.manifest.sequence) above pointer \(pointer.sequence)",
                    roamingID: context.roamingID, sequence: pointer.sequence),
                once: "manifest \(context.roamingID) \(found.digest)", in: &context.session.state)
            try save(context.session.state)
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: found.manifest.sequence,
                    found: pointer.sequence))
        }
        return unlanded
    }

    private func newestAccepted(in context: MachineContext) async throws -> String {
        guard let newest = try await manifests(in: context).max(by: { $0.manifest.sequence < $1.manifest.sequence })
        else { throw ServiceError.roaming(.storeDamaged(store: context.store, reason: "it holds no checkpoint")) }
        return newest.digest
    }

    // Steps 3 to 8, after the pointer names this Mac. A refusal or a cancel parks the pointer again; a store that
    // can't be reached leaves the move to go on when it is asked again.
    private func arrive(
        _ target: (digest: String, vouched: Bool), vetted: Vetted?, bundle: RoamingBundle?, name: String?,
        volume: String?, in context: inout MachineContext, _ progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        do {
            return try await receive(
                target, vetted: vetted, bundle: bundle, name: name, volume: volume, in: &context, progress)
        } catch {
            guard Self.refuses(error) else { throw error }
            let undo = context
            await Task { await self.parkAgain(undo) }.value
            throw error
        }
    }

    // A store out of reach leaves the move to go on; anything else, a full volume or a local write among them, ends it.
    private static func refuses(_ error: any Error) -> Bool {
        switch error {
        case ServiceError.roaming(.storeUnavailable), ServiceError.roaming(.writeUnresolved): false
        default: true
        }
    }

    // Unstructured, so that a cancelled move still parks its pointer.
    private func parkAgain(_ context: MachineContext) async {
        var context = context
        guard let kept = context.record.pointer, kept.mac == context.me, kept.written else { return }
        let parked = RoamingPointer(
            roamingID: context.roamingID, sequence: kept.sequence + 1, mac: nil, manifest: kept.manifest,
            checkpointAt: kept.checkpointAt)
        guard case .landed? = try? await writePointer(parked, ifMatch: kept.etag, kind: .park, in: &context) else {
            return
        }
        context.record.moving = nil
        try? keep(context)
    }

    private func receive(
        _ target: (digest: String, vouched: Bool), vetted given: Vetted?, bundle: RoamingBundle?, name: String?,
        volume: String?, in context: inout MachineContext, _ progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        let library = try library
        let vetted: Vetted
        if let given {
            vetted = given
        } else {
            vetted = try await vet(target, bundle: bundle, in: context)
        }
        let (manifest, keyData, key, configuration) = (
            vetted.manifest, vetted.keyData, vetted.key, vetted.configuration
        )
        var index: RoamingIndex?
        if let bundle {
            index = try await library.index(of: bundle.id)
        }
        let trusted =
            bundle.map { !$0.ranSinceIndex } == true && index?.device == context.me && index?.epoch == manifest.epoch
            && index?.chunkSize == manifest.chunkSize
        await progress(JobProgress(fraction: 0, message: "Receiving \(host: context.name)"))
        let reception = try await library.receive(
            RoamingArrival(
                manifest: manifest, configuration: configuration, name: name, volume: volume,
                roaming: MachineRoaming(store: context.store, roamingID: context.roamingID, mac: nil)),
            into: bundle?.id)
        do {
            let total = manifest.disks.reduce(UInt64(0)) { $0 + $1.size }
            var done: UInt64 = 0
            for disk in manifest.disks {
                let known = trusted ? index?.disk(disk.name) : nil
                for (position, id) in disk.chunks.enumerated() {
                    try Task.checkCancellation()
                    let offset = UInt64(position) * UInt64(manifest.chunkSize)
                    let length = Int(min(UInt64(manifest.chunkSize), disk.size - offset))
                    done += UInt64(length)
                    let place = (disk: disk.name, offset: offset, length: length)
                    if try await !has(id, at: position, known: known, in: reception, place, key) {
                        try await write(id, to: reception, place, key, manifest, context)
                    }
                    await progress(
                        JobProgress(
                            fraction: Double(done) / Double(max(total, 1)),
                            message:
                                "Receiving \(host: context.name): \(host: Self.bytes(done)) of \(host: Self.bytes(total))"
                        ))
                }
            }
            for file in manifest.files {
                try await reception.setFile(file.name, try await openFile(file, key: key, in: context))
            }
            try await reception.commit(sequence: manifest.sequence, saveBefore: bundle?.ranSinceIndex ?? false)
        } catch {
            await reception.discard()
            throw error
        }
        let machine = reception.machine
        do {
            var epochs = try await storeKeys(context).reduce(into: [UInt64: Data]()) { $0[$1.epoch] = $1.key }
            epochs[manifest.epoch] = keyData
            guard let keys = MachineKeys(epochs) else { throw ServiceError.tpmKeyUnavailable(machine: context.name) }
            try await library.sealKeys(keys, of: machine, to: try recipients(context.session.chain().newest))
            try await library.setIndex(
                RoamingIndex(
                    device: context.me, epoch: manifest.epoch, sequence: manifest.sequence, manifest: target.digest,
                    chunkSize: manifest.chunkSize, disks: manifest.disks),
                of: machine)
            try await library.setRoaming(
                MachineRoaming(store: context.store, roamingID: context.roamingID, mac: context.me), of: machine)
        } catch {
            // The state that arrived is the machine's newest: a park of the pointer follows, so it goes from here too.
            if Self.refuses(error) {
                try? await library.park(
                    machine, roaming: MachineRoaming(store: context.store, roamingID: context.roamingID, mac: nil))
            }
            throw error
        }
        try? chunkCache?.discardAll(of: context.roamingID)
        context.record.moving = nil
        context.record.manifestSequence = max(context.record.manifestSequence, manifest.sequence)
        try keep(context)
        guard let arrived = await library.machine(roamingID: context.roamingID) else {
            throw ServiceError.invalidInput("\(context.name) didn't join this Mac's library.")
        }
        return try await status(of: context, bundle: arrived)
    }

    typealias Place = (disk: String, offset: UInt64, length: Int)

    // Whether the staged disk holds the chunk already: by this Mac's index when it describes the seed, else by hashing
    // the seed (point 18).
    private func has(
        _ id: ChunkID, at position: Int, known: RoamingManifest.Disk?, in reception: any RoamingReception,
        _ place: Place, _ key: MachineKey
    ) async throws -> Bool {
        if let known {
            return position < known.chunks.count && known.chunks[position] == id
        }
        let seed = try await reception.seed(disk: place.disk, at: place.offset, length: place.length)
        return (seed.map(key.chunkID) ?? .zero) == id
    }

    private func write(
        _ id: ChunkID, to reception: any RoamingReception, _ place: Place, _ key: MachineKey,
        _ manifest: RoamingManifest, _ context: MachineContext
    ) async throws {
        guard id != .zero else {
            try await reception.zero(disk: place.disk, at: place.offset, length: place.length)
            return
        }
        let objectKey = RoamingObjectKey.chunk(context.roamingID, id)
        let limit = manifest.chunkSize + 64
        // A prefetched object that doesn't open is read again from the store.
        if let prefetched = try? chunkCache?.chunk(id, of: context.roamingID, limit: limit),
            let data = try? key.openChunk(
                prefetched, id: id, roamingID: context.roamingID, largest: manifest.chunkSize),
            data.count == place.length
        {
            try await reception.write(data, disk: place.disk, at: place.offset)
            return
        }
        let object = try await object(objectKey, limit: limit, in: context)
        let data = try opened(context, objectKey) { () throws(SealedObject.Problem) in
            try key.openChunk(object, id: id, roamingID: context.roamingID, largest: manifest.chunkSize)
        }
        guard data.count == place.length else {
            throw ServiceError.roaming(
                .objectUnverified(store: context.store, key: objectKey, reason: "it isn't the chunk's size"))
        }
        try await reception.write(data, disk: place.disk, at: place.offset)
    }

    private func settings(_ file: RoamingManifest.File, key: MachineKey, in context: MachineContext) async throws
        -> MachineConfiguration
    {
        let data = try await openFile(file, key: key, in: context)
        let configuration: MachineConfiguration
        do {
            configuration = try MachineConfiguration.decode(data)
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, file.digest),
                    reason: "its settings don't read"))
        }
        // As a pulled template's are (ADR-0186).
        do {
            try configuration.validate()
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(
                    store: context.store, key: RoamingObjectKey.file(context.roamingID, file.digest),
                    reason: "its settings aren't valid"))
        }
        return configuration
    }

    func openFile(_ file: RoamingManifest.File, key: MachineKey, in context: MachineContext) async throws -> Data {
        let objectKey = RoamingObjectKey.file(context.roamingID, file.digest)
        let object = try await object(objectKey, limit: RoamingFileName.largest + 64, in: context)
        return try opened(context, objectKey) { () throws(SealedObject.Problem) in
            try key.openFile(
                object, digest: file.digest, named: file.name, roamingID: context.roamingID,
                largest: RoamingFileName.largest)
        }
    }

    private func opened<T>(_ context: MachineContext, _ key: String, _ body: () throws(SealedObject.Problem) -> T)
        throws -> T
    {
        do {
            return try body()
        } catch {
            throw ServiceError.roaming(
                .objectUnverified(store: context.store, key: key, reason: "it doesn't open as this machine's"))
        }
    }

    // A machine by the name this Mac's library gives a roaming machine, by its roamingID in one of this Mac's stores,
    // or by the name its newest checkpoint gives it.
    func find(_ machine: String) async throws -> (MachineContext, RoamingBundle?) {
        let library = try library
        if let bundle = try? await library.machine(named: machine), let roaming = bundle.configuration.roaming {
            return (try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name), bundle)
        }
        for state in try stores() where state.store != nil {
            if RoamingIDs.isID(machine) {
                let bundle = await library.machine(roamingID: machine)
                let context = try await context(state.name, roamingID: machine, name: bundle?.name ?? machine)
                if try await context.session.store.head(context.pointerKey) != nil {
                    return (context, bundle)
                }
                continue
            }
            for listed in try await listed(in: state.name) where listed.storedName == machine {
                let bundle = await library.machine(roamingID: listed.status.roamingID)
                return (try await context(state.name, roamingID: listed.status.roamingID, name: machine), bundle)
            }
        }
        throw ServiceError.invalidInput("No store of this Mac holds a machine named \(machine).")
    }

    // MARK: - Status

    private func status(_ machine: String?) async throws -> [RoamingMachineStatus] {
        var all: [RoamingMachineStatus] = []
        let me = try keys()
        for state in try stores() where state.store != nil {
            do {
                all += try await listed(in: state.name).map(\.status)
            } catch let error as ServiceError {
                for record in state.machines {
                    let bundle = await bundles?.machine(roamingID: record.roamingID)
                    all.append(
                        RoamingMachineStatus(
                            store: state.name, roamingID: record.roamingID, machine: bundle?.name,
                            place: Self.place(record.pointer?.mac, bundle: bundle, record: record, me: me),
                            mac: record.pointer?.mac, sequence: record.pointer?.sequence,
                            checkpointAt: record.pointer?.checkpointAt, problem: error.explanation))
                }
            }
        }
        guard let machine else { return all }
        let named = all.filter { $0.machine == machine || $0.roamingID == machine }
        guard !named.isEmpty else { throw ServiceError.invalidInput("No store of this Mac holds \(machine).") }
        return named
    }

    struct Listed {
        var status: RoamingMachineStatus
        // The name its newest checkpoint gives it, read only for a machine the library doesn't have.
        var storedName: String?
    }

    // Each machine with a pointer in the store, read without settling anything.
    private func listed(in store: String) async throws -> [Listed] {
        var session = try await open(store)
        _ = try await refresh(&session, forChange: false)
        var found: [Listed] = []
        let ids = Set(
            try await list(RoamingObjectKey.machines, in: session).compactMap { RoamingObjectKey.pointerOwner($0.key) })
        for roamingID in ids.sorted() {
            let bundle = await bundles?.machine(roamingID: roamingID)
            var context = MachineContext(
                session: session, record: session.state.machine(roamingID) ?? RoamingMachineState(roamingID: roamingID),
                name: bundle?.name ?? roamingID)
            var storedName: String?
            if bundle == nil, case .accepted(let pointer, _, _) = try await readPointer(&context, settling: false) {
                storedName = try? await storedMachineName(pointer.manifest, in: context)
            }
            let status = try await status(of: context, bundle: bundle, reading: true)
            found.append(Listed(status: status, storedName: storedName))
        }
        return found
    }

    private func storedMachineName(_ digest: String, in context: MachineContext) async throws -> String? {
        let manifest = try await manifest(digest, vouched: true, in: context)
        guard let file = manifest.file(RoamingFileName.configuration) else { return nil }
        return try await settings(file, key: try await storeKey(context, epoch: manifest.epoch), in: context).name
    }

    func status(of context: MachineContext, bundle: RoamingBundle?, reading: Bool = false) async throws
        -> RoamingMachineStatus
    {
        var context = context
        var problem: Explanation?
        if reading {
            do {
                switch try await readPointer(&context, settling: false) {
                case .missing:
                    return RoamingMachineStatus(
                        store: context.store, roamingID: context.roamingID, machine: bundle?.name, place: .missing)
                case .unverified(_, let reason):
                    problem =
                        ServiceError.roaming(
                            .objectUnverified(store: context.store, key: context.pointerKey, reason: reason)
                        ).explanation
                case .rolledBack(let pointer, _, _):
                    problem =
                        ServiceError.roaming(
                            .rollbackRefused(
                                store: context.store, machine: context.name,
                                held: context.record.pointer?.sequence ?? 0,
                                found: pointer.sequence)
                        ).explanation
                case .accepted: break
                }
            } catch let error as ServiceError {
                problem = error.explanation
            }
        }
        let kept = context.record.pointer
        return RoamingMachineStatus(
            store: context.store, roamingID: context.roamingID, machine: bundle?.name,
            place: Self.place(kept?.mac, bundle: bundle, record: context.record, me: context.session.keys),
            mac: kept?.mac, macName: kept?.mac.map { macName($0, context) }, sequence: kept?.sequence,
            checkpointAt: kept?.checkpointAt, prefetched: prefetched(context.roamingID), problem: problem)
    }

    static func place(_ mac: String?, bundle: RoamingBundle?, record: RoamingMachineState, me keys: DeviceKeys)
        -> RoamingMachineStatus.Place
    {
        let me = keys.deviceID.hexText
        if record.moving != nil { return .moving }
        guard record.pointer != nil else { return .missing }
        guard let mac else { return .parked }
        let bundleHere = bundle?.configuration.roaming?.mac == me
        if mac == me { return bundleHere ? .thisMac : .moving }
        return bundleHere ? .fork : .anotherMac
    }

    // MARK: - Disable

    // On the machine's Mac: its pointer and objects leave the store, and it stays here as a machine that doesn't roam.
    private func disable(_ name: String) async throws -> RoamingMachineStatus {
        try await editions.require(.machineRoaming, .remove)
        let library = try library
        let bundle = try await library.machine(named: name)
        guard let roaming = bundle.configuration.roaming else {
            throw ServiceError.invalidInput("\(name) doesn't roam.")
        }
        holding.insert(roaming.roamingID)
        defer { holding.remove(roaming.roamingID) }
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: bundle.name)
        guard roaming.mac == context.me || context.record.enabling else {
            throw ServiceError.roaming(.parked(machine: bundle.name))
        }
        await endHistory(roaming.roamingID)
        let read = try await readPointer(&context)
        switch read {
        case .missing:
            break
        case .accepted(let pointer, _, _) where pointer.mac == context.me && context.record.pointer?.written == true:
            try await context.session.store.delete(context.pointerKey)
            audit?.note(
                .roamingPointer(
                    RoamingPointerWrite(
                        store: context.store, roamingID: context.roamingID, machine: context.name, kind: .disable,
                        sequence: pointer.sequence, manifest: pointer.manifest)))
        default:
            try movedAway(read, in: context)
        }
        for object in try await list(RoamingObjectKey.machine(context.roamingID), in: context.session) {
            try await context.session.store.delete(object.key)
        }
        try await library.sealKeys(try await library.machineKeys(of: bundle.id), of: bundle.id, to: [])
        try await library.setIndex(nil, of: bundle.id)
        try await library.setRoaming(nil, of: bundle.id)
        try forget(context.roamingID, in: context.store)
        try? chunkCache?.discardAll(of: context.roamingID)
        return RoamingMachineStatus(
            store: context.store, roamingID: context.roamingID, machine: bundle.name, place: .missing)
    }

    // MARK: - Words

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .binary)
    }

    static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
