import CryptoKit
import Foundation
import OSMatesDomain

// A roaming machine's pointer and the objects it names (ADR-0260 points 6 and 14): each write fenced by the ETag of the
// pointer this Mac last wrote or read, an unanswered write kept until a read settles it, and a pointer or a manifest
// older than this Mac saw refused.
extension Roaming {
    struct MachineContext {
        var session: Session
        var record: RoamingMachineState
        // The machine as the person names it.
        let name: String

        var store: String { session.state.name }
        var roamingID: String { record.roamingID }
        var me: String { session.keys.deviceID.hexText }
        var pointerKey: String { RoamingObjectKey.pointer(roamingID) }
        var signer: RoamingSigner { RoamingSigner(session.keys) }
    }

    enum PointerRead {
        case missing
        case unverified(etag: String, reason: String)
        case accepted(RoamingPointer, SignedRoamingPointer, etag: String)
        // Below the newest this Mac kept, or at its sequence with other bytes.
        case rolledBack(RoamingPointer, SignedRoamingPointer, etag: String)
    }

    enum PointerWrite {
        case landed
        case lost(PointerRead)
    }

    static let largestManifest = 64 << 20

    // MARK: - Records

    // A roster that doesn't verify or went missing leaves a machine to go on under the chain this Mac verified, which
    // a listing reports and the next change puts right; a newer build's roster or a fork stops it.
    func context(_ store: String, roamingID: String, name: String) async throws -> MachineContext {
        var session = try await open(store)
        switch try await refresh(&session, forChange: false) {
        case .rosterUnverified?, .rosterRollback?, nil: break
        case let problem?: throw ServiceError.roaming(problem)
        }
        _ = try session.member()
        return MachineContext(
            session: session, record: session.state.machine(roamingID) ?? RoamingMachineState(roamingID: roamingID),
            name: name)
    }

    // A machine's record, written alone, so that a session's copy of the store never overwrites it.
    func keep(_ context: MachineContext) throws {
        var recorded = try stores()
        guard let index = recorded.firstIndex(where: { $0.name == context.store }) else {
            throw ServiceError.roaming(.unknownStore(context.store))
        }
        recorded[index].machines.removeAll { $0.roamingID == context.roamingID }
        recorded[index].machines.append(context.record)
        try records.save(recorded, device: keys().deviceID.hexText)
    }

    func forget(_ roamingID: String, in store: String) throws {
        var recorded = try stores()
        guard let index = recorded.firstIndex(where: { $0.name == store }) else { return }
        recorded[index].machines.removeAll { $0.roamingID == roamingID }
        try records.save(recorded, device: keys().deviceID.hexText)
    }

    // MARK: - The pointer

    // The pointer as the store has it, after this Mac's unanswered write is settled: one that carries its writeID is
    // this Mac's, one whose ETag is still its condition gets the same request again, and any other means it can't
    // commit. `settling` false only looks.
    func readPointer(_ context: inout MachineContext, settling: Bool = true) async throws -> PointerRead {
        for _ in 1...Self.attempts {
            let found = try await context.session.store.get(
                context.pointerKey, limit: RoamingObjectKey.smallObjectLimit)
            let read = try pointerRead(found, in: context)
            if settling, let pending = context.record.unresolved.first {
                if case .accepted(let pointer, let signed, let etag) = read, pointer.writeID == pending.writeID {
                    try landed(pointer, signed, etag: etag, kind: pending.kind, in: &context)
                    return read
                }
                if found?.etag == pending.ifMatch {
                    if let etag = try await resend(pending, in: &context) {
                        let signed = try SignedRoamingPointer(json: pending.body)
                        let pointer = try verified(signed, in: context)
                        try landed(pointer, signed, etag: etag, kind: pending.kind, in: &context)
                        return .accepted(pointer, signed, etag: etag)
                    }
                    continue
                }
                context.record.unresolved.removeFirst()
                try keep(context)
            }
            if case .accepted(let pointer, let signed, let etag) = read {
                context.record.highest = max(context.record.highest, pointer.sequence)
                if let kept = context.record.pointer,
                    pointer.sequence < kept.sequence
                        || (pointer.sequence == kept.sequence && signed.sha256 != kept.sha256)
                {
                    try keep(context)
                    note(
                        RoamingSecurityEvent(
                            store: context.store, kind: .pointerRollback,
                            roster: try context.session.chain().newest.number,
                            reason: "sequence \(pointer.sequence) after \(kept.sequence)", roamingID: context.roamingID,
                            sequence: pointer.sequence),
                        once: "pointer \(context.roamingID) \(signed.sha256)", in: &context.session.state)
                    try save(context.session.state)
                    return .rolledBack(pointer, signed, etag: etag)
                }
                let written = context.record.pointer?.sha256 == signed.sha256 && context.record.pointer?.written == true
                context.record.pointer = Self.kept(pointer, signed, etag: etag, written: written)
                try keep(context)
            }
            return read
        }
        throw ServiceError.roaming(
            .storeUnavailable(store: context.store, reason: "\(context.name)'s pointer kept changing"))
    }

    private func pointerRead(_ found: RoamingObject?, in context: MachineContext) throws -> PointerRead {
        guard let found else { return .missing }
        do {
            let signed = try SignedRoamingPointer(json: found.data)
            return .accepted(try verified(signed, in: context), signed, etag: found.etag)
        } catch let problem as JOSE.Problem {
            return .unverified(etag: found.etag, reason: Self.reason(problem))
        }
    }

    private func verified(_ signed: SignedRoamingPointer, in context: MachineContext) throws -> RoamingPointer {
        try signed.accept(in: context.session.chain(), roamingID: context.roamingID)
    }

    // The write sent again with its condition and body; nil when the condition failed meanwhile.
    private func resend(_ pending: RoamingMachineState.Unresolved, in context: inout MachineContext) async throws
        -> String?
    {
        do {
            if let ifMatch = pending.ifMatch {
                switch try await replace(context.pointerKey, pending.body, ifMatch: ifMatch, in: &context.session) {
                case .replaced(let etag): return etag
                case .preconditionFailed, .missing: return nil
                }
            }
            switch try await create(
                context.pointerKey, pending.body, in: context.session.store, state: &context.session.state)
            {
            case .created(let etag): return etag
            case .exists: return nil
            }
        } catch ServiceError.roaming(.storeUnavailable) {
            throw ServiceError.roaming(.writeUnresolved(store: context.store, machine: context.name))
        }
    }

    private static func kept(_ pointer: RoamingPointer, _ signed: SignedRoamingPointer, etag: String, written: Bool)
        -> RoamingMachineState.Pointer
    {
        RoamingMachineState.Pointer(
            sequence: pointer.sequence, sha256: signed.sha256, etag: etag, mac: pointer.mac,
            manifest: pointer.manifest, checkpointAt: pointer.checkpointAt, written: written)
    }

    private func landed(
        _ pointer: RoamingPointer, _ signed: SignedRoamingPointer, etag: String, kind: RoamingPointerWrite.Kind,
        in context: inout MachineContext
    ) throws {
        context.record.pointer = Self.kept(pointer, signed, etag: etag, written: true)
        context.record.highest = max(context.record.highest, pointer.sequence)
        context.record.unresolved = []
        let forced = pointer.mac == context.me && (kind == .forcedMove || pointer.forcedFrom != nil)
        if forced {
            context.record.forcedWrite = clock.date
        }
        try keep(context)
        if forced {
            forcedWrites[context.roamingID] = clock.now
        }
        audit?.note(
            .roamingPointer(
                RoamingPointerWrite(
                    store: context.store, roamingID: context.roamingID, machine: context.name, kind: kind,
                    sequence: pointer.sequence, manifest: pointer.manifest)))
    }

    // `ifMatch` is the ETag of the pointer this Mac last wrote or read, nil for the create of `roam enable`. Its
    // writeID is kept before the request leaves, and any answer but a 200, a 412 or a 404 leaves it unresolved until a
    // read settles it: a refusal too, since an attempt before it may have reached the store (ADR-0260 point 6).
    func writePointer(
        _ pointer: RoamingPointer, ifMatch: String?, kind: RoamingPointerWrite.Kind, in context: inout MachineContext
    ) async throws -> PointerWrite {
        let signed = try pointer.signed(by: context.signer)
        context.record.unresolved = [
            .init(writeID: pointer.writeID, ifMatch: ifMatch, body: signed.bytes, kind: kind)
        ]
        try keep(context)
        let etag: String?
        do {
            if let ifMatch {
                switch try await replace(context.pointerKey, signed.bytes, ifMatch: ifMatch, in: &context.session) {
                case .replaced(let answered): etag = answered
                case .preconditionFailed: etag = nil
                case .missing:
                    context.record.unresolved = []
                    try keep(context)
                    return .lost(.missing)
                }
            } else {
                switch try await create(
                    context.pointerKey, signed.bytes, in: context.session.store, state: &context.session.state)
                {
                case .created(let answered): etag = answered
                case .exists: etag = nil
                }
            }
        } catch ServiceError.roaming(.storeUnavailable) {
            throw ServiceError.roaming(.writeUnresolved(store: context.store, machine: context.name))
        }
        if let etag {
            try landed(pointer, signed, etag: etag, kind: kind, in: &context)
            return .landed
        }
        let read = try await readPointer(&context)
        if case .accepted(let found, _, _) = read, found.writeID == pointer.writeID {
            return .landed
        }
        return .lost(read)
    }

    // What a pointer that isn't this Mac's write says to a Mac that held the machine.
    func movedAway(_ read: PointerRead, in context: MachineContext) throws -> Never {
        switch read {
        case .missing:
            throw ServiceError.roaming(
                .storeDamaged(store: context.store, reason: "\(context.name)'s pointer is gone"))
        case .unverified(_, let reason):
            throw ServiceError.roaming(
                .objectUnverified(store: context.store, key: context.pointerKey, reason: reason))
        case .rolledBack(let pointer, _, _):
            throw ServiceError.roaming(
                .rollbackRefused(
                    store: context.store, machine: context.name, held: context.record.pointer?.sequence ?? 0,
                    found: pointer.sequence))
        case .accepted(let pointer, _, _):
            throw ServiceError.roaming(
                .movedAway(store: context.store, machine: context.name, to: pointer.mac.map { macName($0, context) }))
        }
    }

    func macName(_ device: String, _ context: MachineContext) -> String {
        let names = try? context.session.chain().newest.names(
            kid: context.session.keys.recipient.kid, key: context.session.keys.agreementKey)
        return names?[device] ?? device
    }

    // MARK: - Keys

    // Each epoch's key protector this Mac accepts and opens, newest first.
    func storeKeys(_ context: MachineContext) async throws -> [(
        epoch: UInt64, key: Data, protector: RoamingKeyProtector
    )] {
        let chain = try context.session.chain()
        var found: [(epoch: UInt64, key: Data, protector: RoamingKeyProtector)] = []
        for object in try await list(RoamingObjectKey.keyProtectors(context.roamingID), in: context.session) {
            guard let place = RoamingObjectKey.keyProtectorPlace(object.key), place.roamingID == context.roamingID,
                let read = try await read(object.key, in: context.session.store, name: context.store),
                let protector = try? RoamingKeyProtector(json: read.data),
                (try? protector.accept(in: chain, at: context.roamingID, epoch: place.epoch)) != nil,
                let key = try? protector.key(
                    kid: context.session.keys.recipient.kid, key: context.session.keys.agreementKey)
            else { continue }
            found.append((place.epoch, key, protector))
        }
        return found.sorted { $0.epoch > $1.epoch }
    }

    // An epoch's key protector, created once. One there that doesn't verify is replaced with If-Match, and read again
    // after any answer but a 200 (ADR-0260 point 14); one sealed for a roster this Mac hasn't read stays. The key the
    // store keeps for the epoch, `key` when this one landed.
    func putKeyProtector(_ protector: RoamingKeyProtector, key: Data, in context: inout MachineContext) async throws
        -> Data
    {
        let objectKey = RoamingObjectKey.keyProtector(context.roamingID, epoch: protector.epoch)
        if try await put(objectKey, protector.bytes, in: &context) { return key }
        for _ in 1...Self.attempts {
            guard let read = try await read(objectKey, in: context.session.store, name: context.store) else {
                if try await put(objectKey, protector.bytes, in: &context) { return key }
                continue
            }
            let chain = try context.session.chain()
            if let found = try? RoamingKeyProtector(json: read.data), found.roster > chain.newest.number {
                throw ServiceError.roaming(
                    .objectUnverified(
                        store: context.store, key: objectKey, reason: "it is sealed for a roster this Mac doesn't hold")
                )
            }
            if let found = try? RoamingKeyProtector(json: read.data),
                (try? found.accept(in: chain, at: context.roamingID, epoch: protector.epoch)) != nil
            {
                return try await storeKeyData(context, epoch: protector.epoch)
            }
            log("\(objectKey) doesn't verify: this Mac puts its own in its place")
            switch try await replace(objectKey, protector.bytes, ifMatch: read.etag, in: &context.session) {
            case .replaced: return key
            case .preconditionFailed, .missing: continue
            }
        }
        throw ServiceError.roaming(.storeUnavailable(store: context.store, reason: "\(objectKey) kept changing"))
    }

    func storeKey(_ context: MachineContext, epoch: UInt64) async throws -> MachineKey {
        guard let machineKey = MachineKey(try await storeKeyData(context, epoch: epoch)) else {
            throw ServiceError.tpmKeyUnavailable(machine: context.name)
        }
        return machineKey
    }

    func storeKeyData(_ context: MachineContext, epoch: UInt64) async throws -> Data {
        let key = RoamingObjectKey.keyProtector(context.roamingID, epoch: epoch)
        guard let read = try await read(key, in: context.session.store, name: context.store) else {
            throw ServiceError.roaming(.storeDamaged(store: context.store, reason: "\(key) is missing"))
        }
        let chain = try context.session.chain()
        let protector = try checked(context.store, key) { () throws(JOSE.Problem) in
            let protector = try RoamingKeyProtector(json: read.data)
            try protector.accept(in: chain, at: context.roamingID, epoch: epoch)
            return protector
        }
        guard
            let opened = try? protector.key(
                kid: context.session.keys.recipient.kid, key: context.session.keys.agreementKey)
        else { throw ServiceError.roaming(.notARecipient(store: context.store, key: key)) }
        return opened
    }

    // MARK: - Manifests and objects

    // Accepted when a Mac of the newest roster signed it, or a removed Mac whose removal names it or whose digest
    // `vouched` says an accepted pointer or manifest named.
    func manifest(_ digest: String, vouched: Bool, keys: [UInt64: MachineKey] = [:], in context: MachineContext)
        async throws -> RoamingManifest
    {
        try await signedManifest(digest, vouched: vouched, keys: keys, in: context).manifest
    }

    // The manifest and the device ID of the Mac that signed it.
    func signedManifest(_ digest: String, vouched: Bool, keys: [UInt64: MachineKey], in context: MachineContext)
        async throws -> (manifest: RoamingManifest, signer: String)
    {
        let key = RoamingObjectKey.manifest(context.roamingID, digest)
        guard let object = try await context.session.store.get(key, limit: Self.largestManifest) else {
            throw ServiceError.roaming(.storeDamaged(store: context.store, reason: "\(key) is missing"))
        }
        let sealed = try checked(context.store, key) { () throws(JOSE.Problem) in
            let sealed = try SealedManifest(object.data, digest: digest)
            guard sealed.roamingID == context.roamingID else { throw .mismatched("the manifest is another machine's") }
            return sealed
        }
        let machineKey: MachineKey
        if let known = keys[sealed.epoch] {
            machineKey = known
        } else {
            machineKey = try await storeKey(context, epoch: sealed.epoch)
        }
        let signer = try signingKey(of: sealed.signer, digest: digest, vouched: vouched, in: context)
        let manifest = try checked(context.store, key) { () throws(JOSE.Problem) in
            try sealed.opened(manifestKey: machineKey.manifestKey, signerKey: signer)
        }
        return (manifest, sealed.signer)
    }

    private func signingKey(of device: String, digest: String, vouched: Bool, in context: MachineContext) throws
        -> P256.Signing.PublicKey
    {
        let chain = try context.session.chain()
        let key = RoamingObjectKey.manifest(context.roamingID, digest)
        if let mac = chain.newest.mac(device) {
            return try checked(context.store, key) { () throws(JOSE.Problem) in try mac.signingKey.signingKey() }
        }
        for removed in chain.removed where removed.mac.device == device {
            let recorded = removed.machines.contains { $0.roamingID == context.roamingID && $0.manifest == digest }
            if vouched || recorded {
                return try checked(context.store, key) { () throws(JOSE.Problem) in
                    try removed.mac.signingKey.signingKey()
                }
            }
        }
        throw ServiceError.roaming(
            .objectUnverified(store: context.store, key: key, reason: "no Mac of the store signed it"))
    }

    // Each manifest of the machine this Mac accepts, with its digest and its signer.
    func manifests(in context: MachineContext) async throws -> [(
        digest: String, manifest: RoamingManifest, signer: String
    )] {
        var keys: [UInt64: MachineKey] = [:]
        for found in try await storeKeys(context) {
            keys[found.epoch] = MachineKey(found.key)
        }
        var found: [(digest: String, manifest: RoamingManifest, signer: String)] = []
        let prefix = RoamingObjectKey.manifests(context.roamingID)
        for object in try await list(prefix, in: context.session) {
            let digest = String(object.key.dropFirst(prefix.count))
            guard digest.isASCIIHex(count: 64, allowingUppercase: false),
                let opened = try? await signedManifest(digest, vouched: false, keys: keys, in: context)
            else { continue }
            found.append((digest, opened.manifest, opened.signer))
        }
        return found
    }

    func object(_ key: String, limit: Int, in context: MachineContext) async throws -> Data {
        guard let object = try await context.session.store.get(key, limit: limit) else {
            throw ServiceError.roaming(.storeDamaged(store: context.store, reason: "\(key) is missing"))
        }
        return object.data
    }

    // Created once; `exists` is fine, since an object's name is its digest.
    func put(_ key: String, _ data: Data, in context: inout MachineContext) async throws -> Bool {
        switch try await create(key, data, in: context.session.store, state: &context.session.state) {
        case .created: true
        case .exists: false
        }
    }

    // MARK: - Awake

    func holdAwake(_ machine: String) {
        awakeHolds += 1
        if awakeHolds == 1 {
            awake?.prevent(true, reason: "OSMates sends or receives \(machine.prefix(64))'s checkpoint")
        }
    }

    func releaseAwake() {
        awakeHolds -= 1
        if awakeHolds == 0 {
            awake?.prevent(false, reason: "")
        }
    }
}
