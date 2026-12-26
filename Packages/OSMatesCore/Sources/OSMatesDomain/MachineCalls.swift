import Foundation

// What a device reads about machines. osmates-remoted asks, and osmatesd answers as the device may see it.
public enum MachineRead: Codable, Hashable, Sendable {
    case machines
    case machine(String)
    case picture(machine: String)
    case usage(machine: String)
    case activity(machine: String, session: String?, actor: ServedStep.Actor?, before: UInt64?, limit: Int)
    case undo(machine: String)
    case systems
    case estimate(system: String, diskSize: UInt64?, volume: String?)
    case creations
    case creation(String)
    case jobs(machine: String?)
    case job(String, wait: Duration)
    case snapshots(machine: String)
    case snapshot(machine: String, String)
    case snapshotPicture(machine: String, String)
    case settings(machine: String)
    case moveTargets(machine: String)
    case files(DeviceFileCall.Place, limit: Int, cursor: String?)
    // After the one with the ID in `after`.
    case recordings(machine: String, after: String?, limit: Int)
    // After the step at `after`, counted from 1.
    case recordingSteps(machine: String, recording: String, after: Int, limit: Int)
    case recordingMedia(machine: String, recording: String, media: String, from: UInt64, count: Int)
}

// What a device has done with a machine, once for the request that osmatesd admitted.
public enum MachineOrder: Codable, Hashable, Sendable {
    public struct NewMachine: Codable, Hashable, Sendable {
        public var system: String
        public var name: String
        public var cpuCount: Int?
        public var memorySize: UInt64?
        public var diskSize: UInt64?
        public var userName: String?
        public var password: String?
        public var volume: String?
        public var startsWhenReady: Bool

        public init(
            system: String, name: String, cpuCount: Int? = nil, memorySize: UInt64? = nil, diskSize: UInt64? = nil,
            userName: String? = nil, password: String? = nil, volume: String? = nil, startsWhenReady: Bool = true
        ) {
            self.system = system
            self.name = name
            self.cpuCount = cpuCount
            self.memorySize = memorySize
            self.diskSize = diskSize
            self.userName = userName
            self.password = password
            self.volume = volume
            self.startsWhenReady = startsWhenReady
        }
    }

    case start(String)
    case startFromDisk(String)
    case suspend(String)
    case shutDown(String)
    case restart(String)
    case forceStop(String)
    case resume(String)
    case create(NewMachine)
    case deleteCreation(String)
    case resumeCreation(String)
    case clone(String, name: String, snapshot: String?, replacesTPM: Bool, acceptsStall: Bool)
    case delete(String, snapshotCount: Int)
    case cancelJob(String)
    case takeControl(String)
    case returnControl(String)
    case endSession(String)
    case undoSession(String, snapshot: String)
    case signIn(String, locked: Bool)
    case takeSnapshot(String, name: String?, includesMemory: Bool, acceptsStall: Bool)
    case renameSnapshot(String, String, name: String?)
    case keepSnapshot(String, String)
    case releaseSnapshot(String, String)
    case deleteSnapshot(String, String, acceptsStall: Bool)
    case revert(String, String, savesFirst: ServedSavedFirst)
    case changeSettings(String, ServedSettingsPatch, ifMatch: String)
    case changeNetwork(String, network: String?, internetAccess: String?, ifMatch: String)
    case growDisk(String, size: UInt64)
    case move(String, to: String, volume: String?)
    case takeBack(String)
    case receive(machine: String, store: String, volume: String?)
    // Once the person saw these fingerprints.
    case acceptHostKeys(String, fingerprints: [String])
    case readClipboard(String)
    case writeClipboard(String, text: String)

    // The machine the order uses, which ends an agent's time limit on it (ADR-0289).
    public var usedMachine: String? {
        if case .delete = self { nil } else { machine }
    }

    // As the document names it, which the request has to have been admitted for.
    public var operation: String {
        switch self {
        case .start: "startMachine"
        case .startFromDisk: "startMachineFromDisk"
        case .suspend: "suspendMachine"
        case .shutDown: "shutDownMachine"
        case .restart: "restartMachine"
        case .forceStop: "forceStopMachine"
        case .resume: "resumeMachine"
        case .create: "createMachine"
        case .deleteCreation: "deleteCreation"
        case .resumeCreation: "resumeCreation"
        case .clone: "cloneMachine"
        case .delete: "deleteMachine"
        case .cancelJob: "cancelJob"
        case .takeControl: "takeControl"
        case .returnControl: "returnControl"
        case .endSession: "endAgentSession"
        case .undoSession: "undoAgentSession"
        case .signIn: "signIn"
        case .takeSnapshot: "takeSnapshot"
        case .renameSnapshot: "updateSnapshot"
        case .keepSnapshot: "keepSnapshot"
        case .releaseSnapshot: "releaseSnapshot"
        case .deleteSnapshot: "deleteSnapshot"
        case .revert: "revertSnapshot"
        case .changeSettings: "updateSettings"
        case .changeNetwork: "changeNetwork"
        case .growDisk: "growDisk"
        case .move: "moveMachine"
        case .takeBack: "takeMachineBack"
        case .receive: "receiveMachine"
        case .acceptHostKeys: "acceptHostKeys"
        case .readClipboard: "getClipboard"
        case .writeClipboard: "setClipboard"
        }
    }

    // The one in the request's path; nil without one.
    public var machine: String? {
        switch self {
        case .start(let machine), .startFromDisk(let machine), .suspend(let machine), .shutDown(let machine),
            .restart(let machine), .forceStop(let machine), .resume(let machine), .takeControl(let machine),
            .returnControl(let machine), .endSession(let machine), .takeBack(let machine),
            .clone(let machine, _, _, _, _), .delete(let machine, _), .undoSession(let machine, _),
            .signIn(let machine, _),
            .takeSnapshot(let machine, _, _, _), .renameSnapshot(let machine, _, _), .keepSnapshot(let machine, _),
            .releaseSnapshot(let machine, _), .deleteSnapshot(let machine, _, _), .revert(let machine, _, _),
            .changeSettings(let machine, _, _), .changeNetwork(let machine, _, _, _), .growDisk(let machine, _),
            .move(let machine, _, _), .acceptHostKeys(let machine, _), .readClipboard(let machine),
            .writeClipboard(let machine, _):
            machine
        case .create, .deleteCreation, .resumeCreation, .cancelJob, .receive: nil
        }
    }
}

public enum MachineAnswer: Codable, Hashable, Sendable {
    case done
    case machines([ServedSummary])
    case machine(ServedMachine)
    // Nil when there is none.
    case picture(ServedPicture?)
    case usage(ServedUsage)
    // Newest first, with where the next page goes on.
    case activity([ServedStep], next: UInt64?)
    case undo(ServedUndo)
    case systems([ServedSystem])
    case estimate(ServedEstimate)
    case creations([ServedCreation])
    case creation(ServedCreation)
    case jobs([ServedJob])
    case job(ServedJob)
    case snapshots(ServedSnapshots)
    case snapshot(ServedSnapshot)
    case settings(ServedSettings)
    case agent(ServedSummary.Agent)
    case moveTargets([ServedMoveTarget])
    // By name with folders first, and where the next page goes on.
    case files([HomeFile], next: String?)
    case text(String)
    case recordings(ServedRecordings)
    case recordingSteps([ServedRecordingStep], next: Int?)
    case recordingMedia(ServedMediaPart)
}

// What changed, named and not told: a client reads it again.
public struct ServedEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case macChanged, machineCreated, machineDeleted, machineChanged, creationChanged, questionChanged, jobChanged
    }

    public enum Part: String, Codable, Hashable, Sendable, CaseIterable {
        case summary, settings, snapshots, agent, displays, activity, recordings
    }

    public var kind: Kind
    public var machine: VirtualMachineID?
    public var creation: VirtualMachineID?
    public var question: String?
    public var job: JobID?
    public var changed: [Part]

    public init(
        _ kind: Kind, machine: VirtualMachineID? = nil, creation: VirtualMachineID? = nil, question: String? = nil,
        job: JobID? = nil, changed: [Part] = []
    ) {
        self.kind = kind
        self.machine = machine
        self.creation = creation
        self.question = question
        self.job = job
        self.changed = changed
    }
}

public struct ServedEvents: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public var id: String
        public var event: ServedEvent

        public init(id: String, event: ServedEvent) {
            self.id = id
            self.event = event
        }
    }

    // The client's last one isn't known here any more, so it reads everything again.
    public var isResync: Bool
    public var items: [Item]
    // Where the next read goes on.
    public var next: String

    public init(isResync: Bool, items: [Item], next: String) {
        self.isResync = isResync
        self.items = items
        self.next = next
    }
}
