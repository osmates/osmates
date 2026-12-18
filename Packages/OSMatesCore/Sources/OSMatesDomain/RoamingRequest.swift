import Foundation

// A Mac's own access key to a store, typed on that Mac (ADR-0260 point 5).
public struct RoamingCredential: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var accessKeyID: String
    public var secret: String

    public init(accessKeyID: String, secret: String) {
        self.accessKeyID = accessKeyID
        self.secret = secret
    }

    public var description: String {
        "RoamingCredential(accessKeyID: \(accessKeyID), secret: <redacted>)"
    }

    public var debugDescription: String { description }
}

public struct RoamingStoreAddition: Codable, Hashable, Sendable {
    public var name: String
    public var location: RoamingStoreLocation
    public var accessKeyID: String

    public init(name: String, location: RoamingStoreLocation, accessKeyID: String) {
        self.name = name
        self.location = location
        self.accessKeyID = accessKeyID
    }
}

// The person's requests about stores, their Macs and the machines that roam (ADR-0260 point 22). A recovery key travels
// as its 32 bytes, and a store's secret as typed; neither reaches the trail.
public enum RoamingRequest: Codable, Hashable, Sendable {
    // Without a recovery key a store not made yet answers `needsRecoveryKey`, and nothing is kept.
    case addStore(RoamingStoreAddition, secret: String, recoveryKey: Data?)
    case testStore(String)
    case removeStore(String)
    // A store is named when this Mac has more than one.
    case devices(store: String?)
    // The fingerprint the person confirmed, 16 digits at least: the request is approved only while it shows it.
    case approve(device: String, store: String?, fingerprint: String)
    case removeDevice(device: String, store: String?)
    case join(store: String, recoveryKey: Data?)
    case replaceRecoveryKey(store: String, recoveryKey: Data)
    // This Mac has no recovery key of its own: the store's newest roster's covers its machines that don't roam.
    case useRecoveryKey(store: String)
    // The first checkpoint of a machine of this Mac's library, which then roams with this Mac as its Mac; or, after
    // `storeDamaged`, its pointer made again.
    case enable(machine: String, store: String)
    case checkpoint(machine: String)
    case park(machine: String)
    // By `roamingID`, or by the name this Mac's library or the store's checkpoints give it; `name` names a new bundle.
    // `force` is the Mac and the sequence the person was shown, which the pointer must still name.
    case moveHere(machine: String, name: String?, volume: String?, force: RoamingPointer.Force?)
    // The chunks of the checkpoint the pointer names that this Mac's copy lacks, read ahead of a move here.
    case prefetch(machine: String)
    // Every machine of this Mac's stores, or the one named.
    case status(machine: String?)
    // The machine leaves its store and stays here as a machine that doesn't roam.
    case disable(machine: String)
    case setCheckpointAtShutdown(Bool)

    public var carriesSecret: Bool {
        switch self {
        case .addStore, .replaceRecoveryKey: true
        case .join(_, let recoveryKey): recoveryKey != nil
        case .testStore, .removeStore, .devices, .approve, .removeDevice, .useRecoveryKey, .enable, .checkpoint, .park,
            .moveHere, .prefetch, .status, .disable, .setCheckpointAtShutdown:
            false
        }
    }

    public var isChange: Bool {
        switch self {
        case .devices, .status: false
        default: true
        }
    }

    // As the trail names it.
    public var operation: String {
        "roam." + (Mirror(reflecting: self).children.first?.label ?? String(describing: self))
    }

    public var store: String? {
        switch self {
        case .addStore(let addition, _, _): addition.name
        case .testStore(let name), .removeStore(let name), .join(let name, _), .replaceRecoveryKey(let name, _),
            .useRecoveryKey(let name), .enable(_, let name):
            name
        case .devices(let store), .approve(_, let store, _), .removeDevice(_, let store): store
        case .checkpoint, .park, .moveHere, .prefetch, .status, .disable, .setCheckpointAtShutdown: nil
        }
    }

    // Served beside the stores' requests, one at a time.
    public var isAboutMachines: Bool {
        switch self {
        case .status, .setCheckpointAtShutdown: true
        default: machine != nil
        }
    }

    public var machine: String? {
        switch self {
        case .enable(let machine, _), .checkpoint(let machine), .park(let machine), .moveHere(let machine, _, _, _),
            .prefetch(let machine), .disable(let machine):
            machine
        case .status(let machine): machine
        case .addStore, .testStore, .removeStore, .devices, .approve, .removeDevice, .join, .replaceRecoveryKey,
            .useRecoveryKey, .setCheckpointAtShutdown:
            nil
        }
    }
}

public enum RoamingReply: Codable, Hashable, Sendable {
    case storeAdded(RoamingStoreAdded)
    case store(RoamingStoreSummary)
    case devices([RoamingDevices])
    case rosterChanged(RoamingRosterChange)
    case join(RoamingJoin)
    case machine(RoamingMachineStatus)
    case machines([RoamingMachineStatus])
    case done
}

// A store as this Mac knows it.
public struct RoamingStoreSummary: Codable, Hashable, Sendable {
    public var name: String
    public var location: RoamingStoreLocation
    public var tier: RoamingTier
    // Roster 1's SHA-256, nil before the store is made.
    public var fingerprint: DeviceFingerprint?
    public var roster: UInt64?
    public var joined: Bool
    public var requested: Bool

    public init(
        name: String, location: RoamingStoreLocation, fingerprint: DeviceFingerprint? = nil, roster: UInt64? = nil,
        joined: Bool = false, requested: Bool = false
    ) {
        self.name = name
        self.location = location
        tier = location.tier
        self.fingerprint = fingerprint
        self.roster = roster
        self.joined = joined
        self.requested = requested
    }
}

public enum RoamingStoreAdded: Codable, Hashable, Sendable {
    // Made with roster 1, which the recovery key signed and which names this Mac.
    case created(RoamingStoreSummary)
    // The prefix holds a store already: this Mac joins it.
    case existing(RoamingStoreSummary)
    // The prefix holds none, and making one needs a recovery key the person has seen.
    case needsRecoveryKey(RoamingStoreSummary)
}

// A Mac of a roster or one that asks to join, with its name where this Mac can open it.
public struct RoamingDevice: Codable, Hashable, Sendable {
    public var device: String
    public var name: String?
    public var fingerprint: DeviceFingerprint
    public var keyKind: DeviceKeys.Kind
    // The Mac that approved it, nil for the store's recovery key or a request.
    public var approvedBy: String?

    public init(
        device: String, name: String?, fingerprint: DeviceFingerprint, keyKind: DeviceKeys.Kind,
        approvedBy: String? = nil
    ) {
        self.device = device
        self.name = name
        self.fingerprint = fingerprint
        self.keyKind = keyKind
        self.approvedBy = approvedBy
    }
}

// A store's Macs as its newest verified roster has them, and the requests to join it.
public struct RoamingDevices: Codable, Hashable, Sendable {
    public var store: String
    public var fingerprint: DeviceFingerprint
    public var roster: UInt64
    public var thisMac: String
    public var macs: [RoamingDevice]
    public var requests: [RoamingDevice]
    // What the reading found in the store's rosters, which a change on a Mac of the roster puts right.
    public var problem: Explanation?

    public init(
        store: String, fingerprint: DeviceFingerprint, roster: UInt64, thisMac: String, macs: [RoamingDevice],
        requests: [RoamingDevice], problem: Explanation? = nil
    ) {
        self.store = store
        self.fingerprint = fingerprint
        self.roster = roster
        self.thisMac = thisMac
        self.macs = macs
        self.requests = requests
        self.problem = problem
    }
}

// A roster this Mac signed, or the one whose recovery recipient it took for its machines that don't roam, and the key
// protectors it sealed again for it.
public struct RoamingRosterChange: Codable, Hashable, Sendable {
    public var store: String
    public var roster: UInt64
    public var resealing: RecoveryKeyResealing

    public init(store: String, roster: UInt64, resealing: RecoveryKeyResealing) {
        self.store = store
        self.roster = roster
        self.resealing = resealing
    }
}

public enum RoamingJoin: Codable, Hashable, Sendable {
    // The request is in the store: a Mac of the roster approves it once both show the same fingerprints.
    case requested(store: String, thisMac: RoamingDevice, storeFingerprint: DeviceFingerprint)
    case joined(RoamingRosterChange)
}

// What osmatesd keeps of a store, under this Mac's device ID: where it is, its ID, every roster this Mac verified from
// roster 1 on, and the build its write probe last passed on (ADR-0260 points 4 and 7).
public struct RoamingStoreState: Codable, Hashable, Sendable {
    public var name: String
    public var location: RoamingStoreLocation
    public var store: String?
    public var rosters: [Data]
    public var requested: Bool
    public var probedBuild: String?
    // A conditional write answered a status the client doesn't expect.
    public var needsProbe: Bool
    // The security events recorded while the store isn't as this Mac verified it, each once.
    public var noted: Set<String>
    public var machines: [RoamingMachineState]

    public init(
        name: String, location: RoamingStoreLocation, store: String? = nil, rosters: [Data] = [],
        requested: Bool = false, probedBuild: String? = nil, needsProbe: Bool = false, noted: Set<String> = [],
        machines: [RoamingMachineState] = []
    ) {
        self.name = name
        self.location = location
        self.store = store
        self.rosters = rosters
        self.requested = requested
        self.probedBuild = probedBuild
        self.needsProbe = needsProbe
        self.noted = noted
        self.machines = machines
    }

    enum CodingKeys: String, CodingKey {
        case name, location, store, rosters, requested, probedBuild, needsProbe, noted, machines
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        location = try container.decode(RoamingStoreLocation.self, forKey: .location)
        store = try container.decodeIfPresent(String.self, forKey: .store)
        rosters = try container.decode([Data].self, forKey: .rosters)
        requested = try container.decode(Bool.self, forKey: .requested)
        probedBuild = try container.decodeIfPresent(String.self, forKey: .probedBuild)
        needsProbe = try container.decode(Bool.self, forKey: .needsProbe)
        noted = try container.decodeIfPresent(Set<String>.self, forKey: .noted) ?? []
        machines = try container.decodeIfPresent([RoamingMachineState].self, forKey: .machines) ?? []
    }

    public func machine(_ roamingID: String) -> RoamingMachineState? {
        machines.first { $0.roamingID == roamingID }
    }
}

// What the trail records of a roster or a pointer that only someone with the store's credential could have put there
// or taken away, of a forced move, and what this Mac did about them (ADR-0260 points 6, 7 and 11). `roster` is the
// newest roster this Mac holds; a machine's event names its `roamingID` and the pointer's sequence.
public struct RoamingSecurityEvent: Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case rosterUnverified, rosterDeleted, rosterReplaced, rosterRollback, rostersRestored
        case pointerRollback, pointerUnverified, rollbackAnswered, forcedMove
    }

    public var store: String
    public var kind: Kind
    public var roster: UInt64
    public var reason: String
    public var roamingID: String?
    public var sequence: UInt64?

    public init(
        store: String, kind: Kind, roster: UInt64, reason: String, roamingID: String? = nil, sequence: UInt64? = nil
    ) {
        self.store = store
        self.kind = kind
        self.roster = roster
        self.reason = reason
        self.roamingID = roamingID
        self.sequence = sequence
    }
}

// A pointer this Mac wrote and saw land, as the trail records it: never a secret (ADR-0260 point 22).
public struct RoamingPointerWrite: Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case enable, checkpoint, park, moveHere, forcedMove, rollbackAnswer, disable
    }

    public var store: String
    public var roamingID: String
    public var machine: String
    public var kind: Kind
    public var sequence: UInt64
    public var manifest: String

    public init(store: String, roamingID: String, machine: String, kind: Kind, sequence: UInt64, manifest: String) {
        self.store = store
        self.roamingID = roamingID
        self.machine = machine
        self.kind = kind
        self.sequence = sequence
        self.manifest = manifest
    }
}

extension AuditDetail {
    // The store, the endpoint's host, the bucket and prefix, the Mac's device ID and a new recovery key by its
    // recipient's kid; never a secret or a recovery key (ADR-0260 point 22).
    public static func roaming(_ request: RoamingRequest) -> Detail {
        var detail: Detail = [:]
        if let store = request.store {
            detail["store"] = AuditValue(store)
        }
        switch request {
        case .addStore(let addition, _, let recoveryKey):
            detail["endpoint"] = AuditValue(addition.location.endpoint.host() ?? "")
            detail["bucket"] = AuditValue(addition.location.bucket)
            detail["prefix"] = AuditValue(addition.location.prefix)
            if let recipient = recoveryKey.flatMap(RecoveryKey.init).map(RecoveryRecipient.init) {
                detail["recipient"] = AuditValue(recipient.kid)
            }
        case .approve(let device, _, _), .removeDevice(let device, _):
            detail["device"] = AuditValue(device)
        case .join(_, let recoveryKey):
            detail["recoveryKey"] = AuditValue(recoveryKey != nil)
        case .replaceRecoveryKey(_, let recoveryKey):
            if let recipient = RecoveryKey(recoveryKey).map(RecoveryRecipient.init) {
                detail["recipient"] = AuditValue(recipient.kid)
            }
        case .moveHere(_, let name, let volume, let force):
            if let name {
                detail["name"] = AuditValue(name)
            }
            if let volume {
                detail["volume"] = AuditValue(volume)
            }
            if let force {
                detail["forcedFrom"] = AuditValue(force.mac)
                detail["forcedSequence"] = AuditValue(force.sequence)
            }
        case .setCheckpointAtShutdown(let on):
            detail["on"] = AuditValue(on)
        case .testStore, .removeStore, .devices, .useRecoveryKey, .enable, .checkpoint, .park, .prefetch, .status,
            .disable:
            break
        }
        if let machine = request.machine {
            detail["machine"] = AuditValue(machine)
        }
        return detail
    }
}
