import CryptoKit
import Foundation
import OSMatesDomain

// A Mac's stores, its place among their Macs and the machines that roam through them (ADR-0260 points 2 to 15 and 25):
// the write probe, the rosters, the requests to join, the key protectors that follow a roster, the pointer and each
// checkpoint, move and park. The store's requests run one at a time, and the machines' one at a time beside them, so
// that two changes of this Mac never race each other; a race with another Mac is the store's conditional writes'.
public actor Roaming: RoamingService {
    static let attempts = 5

    let deviceKeys: any DeviceKeyStore
    let host: any HostIdentity
    let records: any RoamingRecordStore
    let credentials: any RoamingCredentialStore
    let connector: any RoamingStoreConnector
    let editions: any EditionSource
    let build: String
    let version: String
    let audit: (any AuditRecorder)?
    let bundles: (any RoamingBundles)?
    let chunkCache: (any RoamingChunkCache)?
    let settings: (any RoamingSettings)?
    let clock: RoamingClock
    let awake: (any IdleSleepPrevention)?
    // The libtpms profiles this build's engine reads (ADR-0260 point 8).
    let libtpmsProfiles: Set<String>
    let chunkSize: Int
    private var tail: Task<Void, Never>?
    private var machineTail: Task<Void, Never>?
    private var cachedKeys: DeviceKeys?
    var histories: [String: History] = [:]
    // When this Mac's write of a pointer with `forcedFrom` landed, by roamingID (ADR-0260 point 9 step 6).
    var forcedWrites: [String: Duration] = [:]
    var awakeHolds = 0
    // The machines' requests queued or running, and the roamingIDs a park, a move or a disable holds, which no start
    // takes meanwhile.
    var machineWork = 0
    var holding: Set<String> = []
    // Each machine's queued or running requests, as the person named it.
    var machineRequests: [String: Int] = [:]
    let log: @Sendable (String) -> Void
    // The machines' state events, which a checkpoint at shutdown and the reads of a running machine's pointer follow
    // (ADR-0260 points 9 and 11).
    let stateEvents: AsyncStream<VirtualMachineEvent>
    let stateIncoming: AsyncStream<VirtualMachineEvent>.Continuation
    var runStates: [VirtualMachineID: VirtualMachineState] = [:]
    var runReads: [VirtualMachineID: Task<Void, Never>] = [:]

    // `build` names this OSMates build, whose probe runs again once it changes, and `version` is its version, which a
    // manifest's oldest reader is compared with.
    public init(
        deviceKeys: any DeviceKeyStore, host: any HostIdentity, records: any RoamingRecordStore,
        credentials: any RoamingCredentialStore, connector: any RoamingStoreConnector, editions: any EditionSource,
        build: String, version: String = "0", audit: (any AuditRecorder)? = nil, bundles: (any RoamingBundles)? = nil,
        chunkCache: (any RoamingChunkCache)? = nil, settings: (any RoamingSettings)? = nil,
        clock: RoamingClock = RoamingClock(ContinuousClock()),
        awake: (any IdleSleepPrevention)? = nil, libtpmsProfiles: Set<String> = [],
        chunkSize: Int = RoamingManifest.chunkSize, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.deviceKeys = deviceKeys
        self.host = host
        self.records = records
        self.credentials = credentials
        self.connector = connector
        self.editions = editions
        self.build = build
        self.version = version
        self.audit = audit
        self.bundles = bundles
        self.chunkCache = chunkCache
        self.settings = settings
        self.clock = clock
        self.awake = awake
        self.libtpmsProfiles = libtpmsProfiles
        self.chunkSize = chunkSize
        self.log = log
        (stateEvents, stateIncoming) = AsyncStream.makeStream(
            of: VirtualMachineEvent.self, bufferingPolicy: .bufferingNewest(2000))
    }

    public func roaming(_ request: RoamingRequest) async throws -> RoamingReply {
        try await roaming(request) { _ in }
    }

    // A long request reports its progress as a job's.
    public func roaming(_ request: RoamingRequest, progress: @escaping FileTransfers.Progress) async throws
        -> RoamingReply
    {
        guard request.machine != nil || request.isAboutMachines else {
            let previous = tail
            let task = Task { () async throws -> RoamingReply in
                await previous?.value
                return try await self.serve(request)
            }
            tail = Task { _ = await task.result }
            return try await task.value
        }
        let machine = request.machine
        if let machine {
            machineRequests[machine, default: 0] += 1
        }
        defer {
            if let machine {
                machineRequests[machine] = machineRequests[machine].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
        }
        return try await onMachineTail { try await self.serveMachines(request, progress: progress) }
    }

    // After the machines' requests before it, which count until they end.
    func onMachineTail<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let previous = machineTail
        machineWork += 1
        let task = Task { () async throws -> Value in
            await previous?.value
            try Task.checkCancellation()
            return try await body()
        }
        machineTail = Task {
            _ = await task.result
            self.endMachineWork()
        }
        // A job's cancel reaches the request.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func endMachineWork() {
        machineWork -= 1
    }

    func serve(_ request: RoamingRequest) async throws -> RoamingReply {
        switch request {
        case .addStore(let addition, let secret, let recoveryKey):
            .storeAdded(try await addStore(addition, secret: secret, recoveryKey: recoveryKey))
        case .testStore(let name): .store(try await testStore(name))
        case .removeStore(let name): try await removeStore(name)
        case .devices(let store): .devices(try await devices(store: store))
        case .approve(let device, let store, let fingerprint):
            .rosterChanged(try await approve(device, store: store, fingerprint: fingerprint))
        case .removeDevice(let device, let store): .rosterChanged(try await removeDevice(device, store: store))
        case .join(let store, let recoveryKey): .join(try await join(store, recoveryKey: recoveryKey))
        case .replaceRecoveryKey(let store, let secret): .rosterChanged(try await replaceRecoveryKey(store, secret))
        case .useRecoveryKey(let store): .rosterChanged(try await useRecoveryKey(store))
        case .enable, .checkpoint, .park, .moveHere, .prefetch, .status, .disable, .setCheckpointAtShutdown:
            try await serveMachines(request) { _ in }
        }
    }

    // MARK: - Stores

    private func addStore(_ addition: RoamingStoreAddition, secret: String, recoveryKey: Data?) async throws
        -> RoamingStoreAdded
    {
        let name = addition.name
        guard RoamingStoreName.isValid(name) else {
            throw ServiceError.invalidInput(
                "A store's name is 1 to \(RoamingStoreName.longest) letters, digits, -, _ and ., not starting with - or ."
            )
        }
        guard try stores().first(where: { $0.name == name }) == nil else {
            throw ServiceError.invalidInput("This Mac has a store named \(name) already.")
        }
        if let refusal = RoamingEndpoint(addition.location.endpoint).refusal {
            throw ServiceError.roaming(.storeRefused(store: name, status: nil, code: "", reason: refusal))
        }
        try await editions.require(.machineRoaming, .add)
        let credential = RoamingCredential(accessKeyID: addition.accessKeyID, secret: secret)
        let store = try connector.store(at: addition.location, name: name, credential: credential)
        try await RoamingProbe(store: store, name: name).run()
        var state = RoamingStoreState(name: name, location: addition.location, probedBuild: build)
        let keys = try keys()
        if let existing = try await read(RoamingObjectKey.store, in: store, name: name) {
            try await adopt(existing, into: &state, store: store, keys: keys)
            try keep(state, credential: credential)
            return .existing(summary(state, keys: keys))
        }
        guard let recoveryKey else { return .needsRecoveryKey(summary(state, keys: keys)) }
        guard let recovery = RecoveryKey(recoveryKey) else {
            throw ServiceError.invalidInput("A recovery key is 32 bytes.")
        }
        let file = RoamingStoreFile()
        let fileBytes = try file.encoded()
        if case .exists = try await create(RoamingObjectKey.store, fileBytes, in: store, state: &state) {
            guard let found = try await read(RoamingObjectKey.store, in: store, name: name) else {
                throw ServiceError.roaming(.storeDamaged(store: name, reason: "store.json went as it was made"))
            }
            if (try? RoamingStoreFile(json: found.data))?.store != file.store {
                try await adopt(found, into: &state, store: store, keys: keys)
                try keep(state, credential: credential)
                return .existing(summary(state, keys: keys))
            }
        }
        let first = try Roster.sign(
            Roster.Content(
                store: file.store, number: 1, previous: nil, recovery: RecoveryRecipient(recovery),
                macs: [RoamingMac(keys, approvedBy: nil)], names: [keys.deviceID.hexText: macName]),
            by: [recovery.signingKey])
        state.store = file.store
        if case .exists = try await create(RoamingObjectKey.roster(1), first.bytes, in: store, state: &state),
            try await !Self.isSame(read(RoamingObjectKey.roster(1), in: store, name: name), as: first, after: nil)
        {
            throw ServiceError.roaming(.storeDamaged(store: name, reason: "another roster 1 took this store's place"))
        }
        state.rosters = [first.bytes]
        try keep(state, credential: credential)
        await followRecovery(state, me: keys.deviceID.hexText, chosenHere: true)
        return .created(summary(state, keys: keys))
    }

    // A store found in the prefix: its ID and the rosters as they stand, which a join pins.
    private func adopt(
        _ file: RoamingObject, into state: inout RoamingStoreState, store: any RoamingStore, keys: DeviceKeys
    )
        async throws
    {
        let name = state.name
        let record = try checked(name, RoamingObjectKey.store) { () throws(JOSE.Problem) in
            try RoamingStoreFile(json: file.data)
        }
        guard let first = try await read(RoamingObjectKey.roster(1), in: store, name: name) else {
            throw ServiceError.roaming(.storeDamaged(store: name, reason: "roster 1 is missing"))
        }
        var chain = try checked(name, RoamingObjectKey.roster(1)) { () throws(JOSE.Problem) in
            let roster = try Roster(json: first.data)
            guard roster.store == record.store else { throw .mismatched("roster 1 is another store's") }
            return try RosterChain(first: roster)
        }
        state.store = record.store
        state.rosters = [first.data]
        _ = try await follow(&chain, state: &state, store: store, forChange: false)
        state.rosters = chain.rosters.map(\.bytes)
        state.requested = try await read(RoamingObjectKey.request(keys.deviceID.hexText), in: store, name: name) != nil
    }

    private func testStore(_ name: String) async throws -> RoamingStoreSummary {
        var session = try await open(name, probing: false)
        try await RoamingProbe(store: session.store, name: name).run()
        session.state.probedBuild = build
        session.state.needsProbe = false
        try save(session.state)
        if session.state.store != nil {
            _ = try await refresh(&session, forChange: false)
        }
        return summary(session.state, keys: session.keys)
    }

    private func removeStore(_ name: String) async throws -> RoamingReply {
        var recorded = try stores()
        guard recorded.contains(where: { $0.name == name }) else { throw ServiceError.roaming(.unknownStore(name)) }
        try await editions.require(.machineRoaming, .remove)
        try credentials.removeCredential(store: name)
        for machine in recorded.first(where: { $0.name == name })?.machines ?? [] {
            try? chunkCache?.discardAll(of: machine.roamingID)
        }
        recorded.removeAll { $0.name == name }
        try records.save(recorded, device: keys().deviceID.hexText)
        if settings?.storeRecoveryOffer?.store == name {
            settings?.setStoreRecoveryOffer(nil)
        }
        return .done
    }

    // MARK: - Macs

    // Every store, or the one named. A store that can't be read is listed as this Mac last verified it, with why.
    private func devices(store name: String?) async throws -> [RoamingDevices] {
        if let name {
            var session = try await open(name)
            let problem = try await refresh(&session, forChange: false)
            return [try await devices(of: session, problem: problem.map { ServiceError.roaming($0).explanation })]
        }
        var listed: [RoamingDevices] = []
        for state in try stores() where state.store != nil {
            do {
                var session = try await open(state.name)
                let problem = try await refresh(&session, forChange: false)
                listed.append(
                    try await devices(of: session, problem: problem.map { ServiceError.roaming($0).explanation }))
            } catch let error as ServiceError {
                listed.append(try held(state, problem: error.explanation))
            }
        }
        return listed
    }

    // The store's Macs as the newest roster this Mac verified names them.
    private func held(_ state: RoamingStoreState, problem: Explanation) throws -> RoamingDevices {
        let keys = try keys()
        let chain = try Session.chain(of: state)
        return RoamingDevices(
            store: state.name, fingerprint: chain.fingerprint, roster: chain.newest.number,
            thisMac: keys.deviceID.hexText, macs: try Self.macs(of: chain.newest, keys: keys, store: state.name),
            requests: [], problem: problem)
    }

    private static func macs(of roster: Roster, keys: DeviceKeys, store: String) throws -> [RoamingDevice] {
        let names = (try? roster.names(kid: keys.recipient.kid, key: keys.agreementKey)) ?? [:]
        return try roster.macs.map { mac in
            RoamingDevice(
                device: mac.device, name: names[mac.device],
                fingerprint: try Session.fingerprint(of: mac, store: store),
                keyKind: mac.keyKind, approvedBy: mac.approvedBy)
        }
    }

    private func devices(of session: Session, problem: Explanation?) async throws -> RoamingDevices {
        let chain = try session.chain()
        let newest = chain.newest
        let macs = try Self.macs(of: newest, keys: session.keys, store: session.state.name)
        var requests: [RoamingDevice] = []
        for request in try await self.requests(in: session) where newest.mac(request.mac.device) == nil {
            requests.append(
                RoamingDevice(
                    device: request.mac.device,
                    name: try? request.name(kid: session.keys.recipient.kid, key: session.keys.agreementKey),
                    fingerprint: try session.fingerprint(of: request.mac), keyKind: request.mac.keyKind))
        }
        return RoamingDevices(
            store: session.state.name, fingerprint: chain.fingerprint, roster: newest.number,
            thisMac: session.keys.deviceID.hexText, macs: macs, requests: requests, problem: problem)
    }

    // Each request of the store that verifies, for this store.
    private func requests(in session: Session) async throws -> [RoamingJoinRequest] {
        var found: [RoamingJoinRequest] = []
        for object in try await list(RoamingObjectKey.requests, in: session) {
            let device = object.key.dropFirst(RoamingObjectKey.requests.count).dropLast(".json".count)
            guard object.key.hasSuffix(".json"), RoamingIDs.isID(device),
                let read = try await read(object.key, in: session.store, name: session.state.name),
                let request = try? RoamingJoinRequest(json: read.data), request.mac.device == device,
                request.store == session.state.store
            else { continue }
            found.append(request)
        }
        return found
    }

    // The keys approved are the request's while it shows the fingerprint the person confirmed, which covers its
    // device ID too: a request that changed since it was shown names other keys. An approve whose roster landed but
    // whose reseal didn't end runs the reseal again.
    private func approve(_ device: String, store name: String?, fingerprint: String) async throws
        -> RoamingRosterChange
    {
        try await editions.require(.machineRoaming, .add)
        var session = try await open(try storeName(name))
        try await refreshForChange(&session)
        let me = try session.member()
        let previous = try session.chain()
        var mac: RoamingMac
        var requestName: String?
        if let approved = previous.newest.mac(device) {
            mac = approved
        } else {
            guard
                let read = try await read(RoamingObjectKey.request(device), in: session.store, name: session.state.name)
            else { throw ServiceError.invalidInput("\(session.state.name) has no request to join from \(device).") }
            let request = try checked(session.state.name, RoamingObjectKey.request(device)) {
                () throws(JOSE.Problem) in
                let request = try RoamingJoinRequest(json: read.data)
                guard request.mac.device == device, request.store == session.state.store else {
                    throw .mismatched("the request is another Mac's or another store's")
                }
                return request
            }
            requestName = try? request.name(kid: session.keys.recipient.kid, key: session.keys.agreementKey)
            mac = request.mac
            mac.approvedBy = me.device
        }
        guard (try? mac.fingerprint())?.matches(fingerprint) == true else {
            throw ServiceError.invalidInput(
                "\(device)'s request doesn't show the fingerprint \(fingerprint): list the store's Macs again and "
                    + "compare the fingerprint it shows now.")
        }
        let roster =
            if previous.newest.mac(device) != nil {
                previous.newest
            } else {
                try await commit(&session, signers: [session.keys.signingKey], opener: session.opener()) {
                    newest, names in
                    guard newest.mac(device) == nil else { throw CommitEnded() }
                    var names = names
                    names[device] = requestName
                    return Roster.Content(
                        store: newest.store, number: newest.number + 1, previous: newest.sha256,
                        recovery: newest.recovery, macs: newest.macs + [mac], names: names)
                }
            }
        try? await session.store.delete(RoamingObjectKey.request(device))
        let resealing = try await reseal(&session, from: previous, opener: session.opener())
        return RoamingRosterChange(store: session.state.name, roster: roster.number, resealing: resealing)
    }

    private func removeDevice(_ device: String, store name: String?) async throws -> RoamingRosterChange {
        try await editions.require(.machineRoaming, .remove)
        var session = try await open(try storeName(name))
        try await refreshForChange(&session)
        _ = try session.member()
        guard let removed = try session.chain().newest.mac(device) else {
            throw ServiceError.invalidInput("\(device) is not one of \(session.state.name)'s Macs.")
        }
        // Once out of the roster this Mac can't park: a machine it has would stay here alone.
        if device == session.keys.deviceID.hexText {
            let held = session.state.machines.filter { $0.pointer?.mac == device || !$0.unresolved.isEmpty }
            if !held.isEmpty {
                var names: [String] = []
                for record in held {
                    names.append((try? await library.machine(roamingID: record.roamingID))?.name ?? record.roamingID)
                }
                let list = names.sorted().joined(separator: ", ")
                throw ServiceError.invalidInput("Park \(list) before removing this Mac from \(session.state.name).")
            }
        }
        let machines = try await signedObjects(of: removed, in: session)
        let roster = try await commit(&session, signers: [session.keys.signingKey], opener: session.opener()) {
            newest, names in
            guard newest.mac(device) != nil else { throw CommitEnded() }
            return Roster.Content(
                store: newest.store, number: newest.number + 1, previous: newest.sha256, recovery: newest.recovery,
                macs: newest.macs.filter { $0.device != device }, names: names.filter { $0.key != device },
                removed: RoamingRemoval(device: device, machines: machines))
        }
        return RoamingRosterChange(
            store: session.state.name, roster: roster.number,
            resealing: RecoveryKeyResealing(resealed: 0, notResealed: []))
    }

    // What a roster that removes `mac` keeps accepted of what it signed: each key protector, and each machine's pointer
    // with the manifest it names, that verifies now.
    private func signedObjects(of mac: RoamingMac, in session: Session) async throws -> [RoamingRemoval.Machine] {
        let chain = try session.chain()
        var machines: [String: RoamingRemoval.Machine] = [:]
        for object in try await list(RoamingObjectKey.machines, in: session) {
            if let roamingID = RoamingObjectKey.pointerOwner(object.key) {
                guard let read = try await read(object.key, in: session.store, name: session.state.name),
                    let signed = try? SignedRoamingPointer(json: read.data), signed.signerKID == mac.signerKID,
                    let pointer = try? signed.accept(in: chain, roamingID: roamingID)
                else { continue }
                machines[roamingID, default: RoamingRemoval.Machine(roamingID: roamingID)].pointer = .init(
                    sequence: pointer.sequence, sha256: signed.sha256)
                machines[roamingID]?.manifest = pointer.manifest
                continue
            }
            guard let place = RoamingObjectKey.keyProtectorPlace(object.key),
                let read = try await read(object.key, in: session.store, name: session.state.name),
                let protector = try? RoamingKeyProtector(json: read.data), protector.signer == mac.device,
                protector.signerKID == mac.signerKID,
                (try? protector.accept(in: chain, at: place.roamingID, epoch: place.epoch)) != nil
            else { continue }
            machines[place.roamingID, default: RoamingRemoval.Machine(roamingID: place.roamingID)].keyProtectors
                .append(protector.sha256)
        }
        return machines.keys.sorted().compactMap { machines[$0] }
    }

    private func join(_ name: String, recoveryKey: Data?) async throws -> RoamingJoin {
        try await editions.require(.machineRoaming, .add)
        var session = try await open(name)
        if let recoveryKey {
            guard let recovery = RecoveryKey(recoveryKey) else {
                throw ServiceError.roaming(.recoveryKeyInvalid(store: name))
            }
            try await refreshForChange(&session)
            let me = RoamingMac(session.keys, approvedBy: nil)
            if try session.chain().newest.mac(me.device) == nil {
                guard try session.chain().newest.recovery == RecoveryRecipient(recovery) else {
                    throw ServiceError.roaming(.recoveryKeyInvalid(store: name))
                }
            }
            let macName = self.macName
            let opener = Opener(kid: RecoveryRecipient(recovery).kid, key: recovery.agreementKey)
            let previous = try session.chain()
            let roster = try await commit(&session, signers: [recovery.signingKey], opener: opener) { newest, names in
                guard newest.mac(me.device) == nil else { throw CommitEnded() }
                guard newest.recovery == RecoveryRecipient(recovery) else {
                    throw ServiceError.roaming(.recoveryKeyInvalid(store: name))
                }
                var names = names
                names[me.device] = macName
                return Roster.Content(
                    store: newest.store, number: newest.number + 1, previous: newest.sha256, recovery: newest.recovery,
                    macs: newest.macs + [me], names: names)
            }
            session.state.requested = false
            try save(session.state)
            try? await session.store.delete(RoamingObjectKey.request(me.device))
            let resealing = try await reseal(&session, from: previous, opener: opener)
            await followRecovery(session.state, me: me.device, chosenHere: true)
            return .joined(RoamingRosterChange(store: name, roster: roster.number, resealing: resealing))
        }
        _ = try await refresh(&session, forChange: false)
        let chain = try session.chain()
        if chain.newest.mac(session.keys.deviceID.hexText) != nil {
            return .joined(
                RoamingRosterChange(
                    store: name, roster: chain.newest.number,
                    resealing: RecoveryKeyResealing(resealed: 0, notResealed: [])))
        }
        let request = try RoamingJoinRequest.make(session.keys, name: macName, roster: chain.newest)
        let key = RoamingObjectKey.request(request.mac.device)
        if case .exists = try await create(key, request.bytes, in: session.store, state: &session.state) {
            let found = try await read(key, in: session.store, name: name)
            guard let found, let existing = try? RoamingJoinRequest(json: found.data), existing.mac == request.mac
            else {
                throw ServiceError.roaming(
                    .objectUnverified(store: name, key: key, reason: "it names keys this Mac doesn't hold"))
            }
        }
        session.state.requested = true
        try save(session.state)
        return .requested(
            store: name,
            thisMac: RoamingDevice(
                device: request.mac.device, name: macName, fingerprint: try session.fingerprint(of: request.mac),
                keyKind: request.mac.keyKind),
            storeFingerprint: chain.fingerprint)
    }

    // A roster that names the new recovery recipient, signed by this Mac and the new key, and every key protector of
    // the store sealed again to it.
    private func replaceRecoveryKey(_ name: String, _ secret: Data) async throws -> RoamingRosterChange {
        try await editions.require(.machineRoaming, .keep)
        guard let recovery = RecoveryKey(secret) else { throw ServiceError.invalidInput("A recovery key is 32 bytes.") }
        var session = try await open(name)
        try await refreshForChange(&session)
        _ = try session.member()
        let recipient = RecoveryRecipient(recovery)
        let previous = try session.chain()
        let roster = try await commit(
            &session, signers: [session.keys.signingKey, recovery.signingKey], opener: session.opener()
        ) { newest, names in
            guard newest.recovery != recipient else { throw CommitEnded() }
            return Roster.Content(
                store: newest.store, number: newest.number + 1, previous: newest.sha256, recovery: recipient,
                macs: newest.macs, names: names)
        }
        let resealing = try await reseal(&session, from: previous, opener: session.opener())
        await followRecovery(session.state, me: session.keys.deviceID.hexText, chosenHere: true)
        return RoamingRosterChange(store: name, roster: roster.number, resealing: resealing)
    }

    // MARK: - Rosters

    // The next roster from the newest, created once: a race lost to another Mac reads its roster and starts again from
    // it, and a create whose answer was lost finds its own bytes.
    private func commit(
        _ session: inout Session, signers: [any JOSESigningKey], opener: Opener,
        _ next: (Roster, [String: String]) throws -> Roster.Content
    ) async throws -> Roster {
        let name = session.state.name
        for attempt in 1...Self.attempts {
            if attempt > 1 {
                try await refreshForChange(&session)
            }
            var chain = try session.chain()
            let names: [String: String]
            do {
                names = try chain.newest.names(kid: opener.kid, key: opener.key)
            } catch {
                throw ServiceError.roaming(
                    .notARecipient(store: name, key: RoamingObjectKey.roster(chain.newest.number)))
            }
            let content: Roster.Content
            do {
                content = try next(chain.newest, names)
            } catch is CommitEnded {
                return chain.newest
            }
            let roster = try Roster.sign(content, by: signers)
            let key = RoamingObjectKey.roster(roster.number)
            let landed: Bool
            switch try await create(key, roster.bytes, in: session.store, state: &session.state) {
            case .created: landed = true
            case .exists:
                landed = try await Self.isSame(
                    read(key, in: session.store, name: name), as: roster, after: chain.newest)
            }
            guard landed else { continue }
            try chain.append(roster)
            session.state.rosters = chain.rosters.map(\.bytes)
            try save(session.state)
            return roster
        }
        throw ServiceError.roaming(.storeUnavailable(store: name, reason: "other Macs kept changing its roster"))
    }

    func refreshForChange(_ session: inout Session) async throws {
        if let problem = try await refresh(&session, forChange: true) {
            throw ServiceError.roaming(problem)
        }
    }

    // The rosters after the newest this Mac holds, each taken once it verifies. Nil when the store is as this Mac
    // holds it, or a change put it right; otherwise what a listing shows and a change refuses.
    func refresh(_ session: inout Session, forChange: Bool) async throws -> RoamingProblem? {
        var chain = try session.chain()
        let before = session.state
        let problem = try await follow(&chain, state: &session.state, store: session.store, forChange: forChange)
        let grew = session.state.rosters.count != chain.rosters.count
        if grew {
            session.state.rosters = chain.rosters.map(\.bytes)
            if chain.newest.mac(session.keys.deviceID.hexText) != nil {
                session.state.requested = false
            }
        }
        if session.state != before {
            try save(session.state)
        }
        if grew {
            await followRecovery(session.state, me: session.keys.deviceID.hexText, chosenHere: false)
        }
        return problem
    }

    private func follow(
        _ chain: inout RosterChain, state: inout RoamingStoreState, store: any RoamingStore, forChange: Bool
    ) async throws -> RoamingProblem? {
        let name = state.name
        while true {
            let next = chain.newest.number + 1
            let key = RoamingObjectKey.roster(next)
            guard let found = try await read(key, in: store, name: name) else { break }
            do {
                try chain.append(try Roster(json: found.data))
                continue
            } catch {
                // A newer build's roster, which a Mac or the recovery key of the roster before signed, stays.
                if Roster.isNewerFormat(found.data, after: chain.newest) {
                    return .rosterTooNew(store: name, number: next)
                }
                let reason = Self.reason(error)
                note(
                    .init(store: name, kind: .rosterUnverified, roster: next, reason: reason),
                    once: "unverified \(next) \(Self.sha256(found.data))", in: &state)
                guard forChange else { return .rosterUnverified(store: name, number: next, reason: reason) }
                try await store.delete(key)
                note(.init(store: name, kind: .rosterDeleted, roster: next, reason: reason), in: &state)
                break
            }
        }
        let held = chain.newest
        let key = RoamingObjectKey.roster(held.number)
        let found = try await read(key, in: store, name: name)
        if Self.isSame(found, as: held, after: chain.roster(held.number - 1)) {
            state.noted = []
            return nil
        }
        if let found {
            let replacing = try? Roster(json: found.data)
            let verifies =
                if let replacing, let before = chain.roster(held.number - 1) {
                    (try? replacing.verify(after: before)) != nil
                } else {
                    (try? replacing?.verifyFirst()) != nil
                }
            if verifies {
                note(
                    .init(store: name, kind: .rosterReplaced, roster: held.number, reason: "another roster verifies"),
                    once: "replaced \(held.number) \(Self.sha256(found.data))", in: &state)
                return .rosterReplaced(store: name, number: held.number)
            }
            note(
                .init(store: name, kind: .rosterUnverified, roster: held.number, reason: "it isn't the one verified"),
                once: "unverified \(held.number) \(Self.sha256(found.data))", in: &state)
            guard forChange else {
                return .rosterUnverified(
                    store: name, number: held.number, reason: "it isn't the roster this Mac verified")
            }
            try await store.delete(key)
        } else {
            note(
                .init(store: name, kind: .rosterRollback, roster: held.number, reason: "the newest roster is missing"),
                once: "rollback \(held.number)", in: &state)
            guard forChange else { return .rosterRollback(store: name, held: held.number) }
        }
        try await restore(chain, store: store, state: &state)
        return nil
    }

    // The roster this Mac verified, as the store may serialize it again: its payload, and signatures that verify.
    static func isSame(_ found: RoamingObject?, as roster: Roster, after previous: Roster?) -> Bool {
        guard let data = found?.data, let read = try? Roster(json: data), read.sha256 == roster.sha256 else {
            return false
        }
        if let previous {
            return (try? read.verify(after: previous)) != nil
        }
        return (try? read.verifyFirst()) != nil
    }

    // Every roster this Mac holds that the store lacks, put back before a change.
    private func restore(_ chain: RosterChain, store: any RoamingStore, state: inout RoamingStoreState) async throws {
        var restored = 0
        for roster in chain.rosters {
            let key = RoamingObjectKey.roster(roster.number)
            if try await store.head(key) == nil,
                case .created = try await create(key, roster.bytes, in: store, state: &state)
            {
                restored += 1
            }
        }
        note(
            .init(
                store: state.name, kind: .rostersRestored, roster: chain.newest.number,
                reason: "\(restored) put back"), in: &state)
    }

    // An event that lasts, such as a roster that doesn't verify, is recorded once until the store is as this Mac
    // verified it again; what this Mac did about it is recorded each time.
    func note(_ event: RoamingSecurityEvent, once key: String? = nil, in state: inout RoamingStoreState) {
        if let key {
            guard state.noted.insert(key).inserted else { return }
        }
        audit?.note(.roamingSecurity(event))
    }

    // MARK: - Key protectors

    // Each key protector of the store sealed again for the newest roster, once the chain accepts it or `previous` did,
    // as before a new recovery key; opened with `opener` and signed by this Mac, with If-Match; a race reads it again.
    private func reseal(_ session: inout Session, from previous: RosterChain, opener: Opener) async throws
        -> RecoveryKeyResealing
    {
        let chain = try session.chain()
        let newest = chain.newest
        var resealed = 0
        var notResealed: [String] = []
        for object in try await list(RoamingObjectKey.machines, in: session) {
            guard let place = RoamingObjectKey.keyProtectorPlace(object.key) else { continue }
            var done = false
            for _ in 1...3 where !done {
                guard let read = try await read(object.key, in: session.store, name: session.state.name) else {
                    done = true
                    break
                }
                guard let protector = try? RoamingKeyProtector(json: read.data) else { break }
                if protector.roster == newest.number,
                    (try? protector.accept(in: chain, at: place.roamingID, epoch: place.epoch)) != nil
                {
                    done = true
                    break
                }
                let accepted = [chain, previous].contains { chain in
                    (try? protector.accept(in: chain, at: place.roamingID, epoch: place.epoch)) != nil
                }
                guard accepted, let key = try? protector.key(kid: opener.kid, key: opener.key)
                else { break }
                let sealed = try RoamingKeyProtector.seal(
                    key, roamingID: place.roamingID, epoch: place.epoch, began: protector.began, for: newest,
                    signedBy: RoamingSigner(session.keys))
                switch try await replace(object.key, sealed.bytes, ifMatch: read.etag, in: &session) {
                case .replaced:
                    resealed += 1
                    done = true
                case .preconditionFailed, .missing:
                    continue
                }
            }
            if !done {
                notResealed.append(place.roamingID)
            }
        }
        return RecoveryKeyResealing(resealed: resealed, notResealed: Array(Set(notResealed)).sorted())
    }

    // MARK: - Sessions

    struct Session {
        var state: RoamingStoreState
        let store: any RoamingStore
        let keys: DeviceKeys

        func chain() throws -> RosterChain {
            try Self.chain(of: state)
        }

        static func chain(of state: RoamingStoreState) throws -> RosterChain {
            do {
                return try RosterChain(bytes: state.rosters)
            } catch {
                throw ServiceError.roaming(.storeDamaged(store: state.name, reason: "this Mac's rosters don't verify"))
            }
        }

        // This Mac in the newest roster.
        func member() throws -> RoamingMac {
            guard let mac = try chain().newest.mac(keys.deviceID.hexText) else {
                throw ServiceError.roaming(.deviceNotApproved(store: state.name))
            }
            return mac
        }

        func opener() -> Opener {
            Opener(kid: keys.recipient.kid, key: keys.agreementKey)
        }

        func fingerprint(of mac: RoamingMac) throws -> DeviceFingerprint {
            try Self.fingerprint(of: mac, store: state.name)
        }

        static func fingerprint(of mac: RoamingMac, store: String) throws -> DeviceFingerprint {
            do {
                return try mac.fingerprint()
            } catch {
                throw ServiceError.roaming(
                    .objectUnverified(store: store, key: RoamingObjectKey.request(mac.device), reason: "its keys"))
            }
        }
    }

    struct Opener {
        let kid: String
        let key: any JOSEAgreementKey
    }

    // A change already made, by this Mac or another.
    struct CommitEnded: Error {}

    // A recorded store, its probe run first when this build hasn't passed it or a write answered what the client
    // doesn't expect.
    func open(_ name: String, probing: Bool = true) async throws -> Session {
        guard let state = try stores().first(where: { $0.name == name }) else {
            throw ServiceError.roaming(.unknownStore(name))
        }
        guard let credential = try credentials.credential(store: name) else {
            throw ServiceError.roaming(
                .storeRefused(store: name, status: nil, code: "", reason: "this Mac keeps no access key for it"))
        }
        var session = Session(
            state: state, store: try connector.store(at: state.location, name: name, credential: credential),
            keys: try keys())
        if probing, session.state.needsProbe || session.state.probedBuild != build {
            try await RoamingProbe(store: session.store, name: name).run()
            session.state.probedBuild = build
            session.state.needsProbe = false
            try save(session.state)
        }
        guard session.state.store != nil, !session.state.rosters.isEmpty else {
            throw ServiceError.roaming(.storeDamaged(store: name, reason: "this Mac holds none of its rosters"))
        }
        return session
    }

    func storeName(_ name: String?) throws -> String {
        if let name { return name }
        let recorded = try stores()
        guard recorded.count == 1, let only = recorded.first else {
            throw ServiceError.invalidInput(
                recorded.isEmpty ? "This Mac has no store." : "Name the store: this Mac has \(recorded.count).")
        }
        return only.name
    }

    func keys() throws -> DeviceKeys {
        if let cachedKeys { return cachedKeys }
        let keys = try deviceKeys.deviceKeys()
        cachedKeys = keys
        return keys
    }

    func stores() throws -> [RoamingStoreState] {
        try records.stores(device: keys().deviceID.hexText)
    }

    private func keep(_ state: RoamingStoreState, credential: RoamingCredential) throws {
        try credentials.setCredential(credential, store: state.name)
        try save(state)
    }

    // The store's own record; its machines' are `keep(machine:)`'s, which a session's copy never overwrites.
    func save(_ state: RoamingStoreState) throws {
        var recorded = try stores()
        if let index = recorded.firstIndex(where: { $0.name == state.name }) {
            var state = state
            state.machines = recorded[index].machines
            recorded[index] = state
        } else {
            recorded.append(state)
        }
        try records.save(recorded, device: keys().deviceID.hexText)
    }

    private func summary(_ state: RoamingStoreState, keys: DeviceKeys) -> RoamingStoreSummary {
        let chain = try? RosterChain(bytes: state.rosters)
        return RoamingStoreSummary(
            name: state.name, location: state.location, fingerprint: chain?.fingerprint, roster: chain?.newest.number,
            joined: chain?.newest.mac(keys.deviceID.hexText) != nil, requested: state.requested)
    }

    // Cut to what a roster keeps, by its UTF-8 bytes and on a character's edge.
    var macName: String {
        var name = ""
        for character in host.computerName ?? "" {
            guard name.utf8.count + character.utf8.count <= Roster.longestName else { break }
            name.append(character)
        }
        return name.isEmpty ? "Mac" : name
    }

    // MARK: - The store's calls

    func read(_ key: String, in store: any RoamingStore, name: String) async throws -> RoamingObject? {
        try await store.get(key, limit: RoamingObjectKey.smallObjectLimit)
    }

    func list(_ prefix: String, in session: Session) async throws -> [RoamingListedObject] {
        try await session.store.list(prefix)
    }

    // A conditional write the store answers with a 400 or a 501 runs the probe at the next request (ADR-0260 point 4).
    func create(_ key: String, _ data: Data, in store: any RoamingStore, state: inout RoamingStoreState)
        async throws -> RoamingCreate
    {
        do {
            return try await store.create(key, data)
        } catch ServiceError.roaming(.storeRefused(let name, let status, let code, let reason))
            where status == 400 || status == 501
        {
            state.needsProbe = true
            if try stores().contains(where: { $0.name == state.name }) {
                try save(state)
            }
            throw ServiceError.roaming(.storeRefused(store: name, status: status, code: code, reason: reason))
        }
    }

    func replace(_ key: String, _ data: Data, ifMatch etag: String, in session: inout Session) async throws
        -> RoamingReplace
    {
        do {
            return try await session.store.replace(key, data, ifMatch: etag)
        } catch ServiceError.roaming(.storeRefused(let name, let status, let code, let reason))
            where status == 400 || status == 501
        {
            session.state.needsProbe = true
            try save(session.state)
            throw ServiceError.roaming(.storeRefused(store: name, status: status, code: code, reason: reason))
        }
    }

    func checked<T>(_ store: String, _ key: String, _ body: () throws(JOSE.Problem) -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw ServiceError.roaming(.objectUnverified(store: store, key: key, reason: Self.reason(error)))
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).hexText
    }

    static func reason(_ error: any Error) -> String {
        switch error as? JOSE.Problem {
        case .malformed(let what)?: what
        case .unsupported(let what)?: "it uses \(what), which this build doesn't take"
        case .badSignature?: "no key it may be signed by signed it"
        case .notARecipient?: "it isn't sealed to this Mac"
        case .undecryptable?: "it doesn't open"
        case .mismatched(let what)?: what
        case nil: String(describing: error)
        }
    }
}
