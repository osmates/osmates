import Foundation

// What the rules need to know of a machine an agent names.
public struct MachineFacts: Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    // The client key that made it, and the machine a clone came from.
    public var creator: String?
    public var origin: VirtualMachineID?
    // Every client holds on it what it holds on `origin` (ADR-0203).
    public var sharesOriginAccess: Bool
    // Made for agents to clone, so making machines is enough to clone it (ADR-0162).
    public var isAgentTemplate: Bool
    public var shares: [SharedFolder]
    public var snapshotCount: Int
    // Only the person uses it from here on (ADR-0289).
    public var isPastTimeLimit: Bool

    public init(
        id: VirtualMachineID, name: String, creator: String? = nil, origin: VirtualMachineID? = nil,
        shares: [SharedFolder] = [], snapshotCount: Int = 0, sharesOriginAccess: Bool = false,
        isAgentTemplate: Bool = false, isPastTimeLimit: Bool = false
    ) {
        self.id = id
        self.name = name
        self.creator = creator
        self.origin = origin
        self.sharesOriginAccess = sharesOriginAccess
        self.isAgentTemplate = isAgentTemplate
        self.shares = shares
        self.snapshotCount = snapshotCount
        self.isPastTimeLimit = isPastTimeLimit
    }

    public init(_ machine: MachineConfiguration, snapshotCount: Int = 0) {
        self.init(
            id: machine.id, name: machine.name, creator: machine.creator, origin: machine.origin?.machine,
            shares: machine.shares, snapshotCount: snapshotCount,
            sharesOriginAccess: machine.origin?.sharesAccess == true,
            isAgentTemplate: AgentTemplate.newest(in: [machine]) != nil,
            isPastTimeLimit: machine.timeLimit?.reachedAt != nil)
    }

    public init(_ spec: VirtualMachineSpec) {
        self.init(id: spec.id, name: spec.name, shares: spec.shares ?? [])
    }
}

// One thing an agent's request does, and the yeses it needs (ADR-0282).
public struct AgentOperation: Hashable, Sendable {
    // What a profile allows, and what each MCP tool declares.
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case observe
        case readFiles = "read_files"
        case input
        case execute
        case writeFiles = "write_files"
        case snapshot
        case revert
        case start
        case stop
        case copy
        case control
        case cancel
        // Forwards ports of the Mac's loopback to the guest (ADR-0084).
        case forward
        case create
        case clone
        case run
        case delete
        // Grows a stopped machine's disk (ADR-0088).
        case growDisk = "grow_disk"
        // Narrows a machine's egress policy, or asks the person for a destination (ADR-0086, ADR-0242).
        case egress
        // Attaches or detaches a USB device of the Mac's, only in the full profile (ADR-0191).
        case usb
        // Gives a machine a new name; its host name is the person's (ADR-0235).
        case rename
    }

    public var kind: Kind
    public var machine: MachineFacts?
    public var needs: [ApprovalSubject]
    // The machine's lease, which the session takes when it is free.
    public var needsControl: Bool
    // Runs or types in the guest.
    public var reachesGuest: Bool

    private init(
        _ kind: Kind, on machine: MachineFacts?, needs: [ApprovalSubject]? = nil, needsControl: Bool = false,
        reachesGuest: Bool = false
    ) {
        self.kind = kind
        self.machine = machine
        self.needs = needs ?? machine.map { [Self.use($0)] } ?? []
        self.needsControl = needsControl
        self.reachesGuest = reachesGuest
    }

    private static func use(_ machine: MachineFacts) -> ApprovalSubject {
        .machine(machine.id, name: machine.name, shares: machine.shares)
    }

    public static func observe(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.observe, on: machine)
    }

    public static func readFiles(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.readFiles, on: machine, reachesGuest: true)
    }

    public static func writeFiles(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.writeFiles, on: machine, needsControl: true, reachesGuest: true)
    }

    public static func input(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.input, on: machine, needsControl: true, reachesGuest: true)
    }

    public static func execute(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.execute, on: machine, needsControl: true, reachesGuest: true)
    }

    // Input, output, waits and signals of a process the session started.
    public static func followProcess(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.execute, on: machine)
    }

    public static func snapshot(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.snapshot, on: machine, needsControl: true)
    }

    public static func revert(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.revert, on: machine, needsControl: true)
    }

    public static func start(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.start, on: machine, needsControl: true)
    }

    public static func stop(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.stop, on: machine, needsControl: true)
    }

    // Its disks and snapshots go with it, which nothing undoes.
    public static func delete(_ machine: MachineFacts, by client: String) -> AgentOperation {
        AgentOperation(
            .delete, on: machine,
            needs: machine.creator == client
                ? nil : [.deleteMachine(machine.id, name: machine.name, snapshots: machine.snapshotCount)],
            needsControl: true)
    }

    // The session's snapshot comes first, so Undo gives the disk back with its size.
    public static func growDisk(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.growDisk, on: machine, needsControl: true)
    }

    // A creation, a clone or a throwaway run makes a machine, `source`'s when it copies one.
    public static func makeMachine(_ kind: Kind, from source: MachineFacts? = nil) -> AgentOperation {
        let copied = source.flatMap { $0.isAgentTemplate ? nil : use($0) }
        return AgentOperation(kind, on: source, needs: [.newMachines] + (copied.map { [$0] } ?? []))
    }

    // `machine` nil for a file OSMates reads itself or a throwaway run's copies.
    public static func copy(
        _ access: FolderAccess, _ place: ApprovalSubject, on machine: MachineFacts? = nil
    ) -> AgentOperation {
        AgentOperation(
            .copy, on: machine,
            needs: (machine.map { [use($0)] } ?? []) + [place],
            needsControl: machine != nil && access == .from)
    }

    // An agent only narrows a policy; osmatesd refuses a wider edit as the person's.
    public static func egress(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.egress, on: machine, needsControl: true)
    }

    public static func egress(_ machine: MachineFacts, requesting request: EgressRequest) -> AgentOperation {
        AgentOperation(
            .egress, on: machine,
            needs: [
                use(machine),
                .destination(machine.id, name: machine.name, rule: request.rule, reason: request.reason),
            ],
            needsControl: true)
    }

    // A new name for the person and other sessions to read, without the lease: the guest sees none of it (ADR-0235).
    public static func rename(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.rename, on: machine)
    }

    // Detaching gives a device back.
    public static func usb(_ machine: MachineFacts, attaching device: USBDeviceKey? = nil) -> AgentOperation {
        AgentOperation(
            .usb, on: machine,
            needs: [use(machine)] + (device.map { [.usb(machine.id, name: machine.name, device: $0)] } ?? []),
            needsControl: true)
    }

    // A forward puts code the guest controls on a localhost port that Mac programs may trust (ADR-0084).
    public static func forward(_ machine: MachineFacts, adding: [PortForward]) -> AgentOperation {
        AgentOperation(
            .forward, on: machine,
            needs: [use(machine)]
                + (adding.isEmpty ? [] : [.forward(machine.id, name: machine.name, forwards: adding)]),
            needsControl: true)
    }

    // Taking the lease on purpose.
    public static func control(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(.control, on: machine)
    }

    // A request to the guest agent, after osmatesd found which machine it is for.
    public static func classify(_ request: GuestRequest, on machine: MachineFacts) -> AgentOperation {
        switch request {
        // A start sent again is about the program its first start ran (ADR-0071).
        case .startProcess(_, _, true): .followProcess(machine)
        case .startProcess(_, _, false): .execute(machine)
        case .writeInput, .readOutput, .waitForProcess, .signalProcess, .releaseProcess: .followProcess(machine)
        case .readFile, .fileStatus, .fileDigest: .readFiles(machine)
        case .writeFile: .writeFiles(machine)
        case .homeFiles(let request): request.isWrite ? .writeFiles(machine) : .readFiles(machine)
        case .folders(let request): request.isWrite ? .writeFiles(machine) : .readFiles(machine)
        case .info, .sessionState, .loginFocus, .clipboardState, .readClipboard, .accessibilityTree, .listeningPorts:
            .observe(machine)
        case .stageClipboard, .setClipboard, .elementAction: .input(machine)
        }
    }

    // A job's operations, with `machine` naming the machines it names, `media` the path of a file it was handed and
    // `place` what a path of this Mac is asked about as.
    public static func classify(
        _ job: JobRequest, by client: String, media: String?,
        place: (String, FolderAccess) throws -> ApprovalSubject,
        machine: (String) throws -> MachineFacts
    ) throws -> [AgentOperation] {
        // osmatesd names the template for agents in a request without a source once there is one (ADR-0162), and making
        // a template, the catalog's agent-linux and macos-xcode included, is the person's (ADR-0161 point 7).
        func sourceFacts(_ name: String?) throws -> MachineFacts {
            guard let name else { throw AgentOperationError.personOnly("Making the template for agents") }
            return try machine(name)
        }
        func copy(_ access: FolderAccess, _ path: String, on machine: MachineFacts? = nil) throws -> AgentOperation {
            .copy(access, try place(path, access), on: machine)
        }
        switch job {
        case .createMachine(let request) where MachineTemplate.named(request.image)?.becomesTemplate == true:
            throw AgentOperationError.personOnly("Making a template")
        case .createMachine, .resumeCreation:
            return [.makeMachine(.create)] + (try media.map { [try copy(.from, $0)] } ?? [])
        // The image's template is made first, which the person allows as they allow a new machine (ADR-0303).
        case .cloneMachine(let request) where request.containerImage != nil:
            return [.makeMachine(.create)]
        case .cloneMachine(let request):
            return [.makeMachine(.clone, from: try sourceFacts(request.source))]
        case .deleteMachine(let name):
            return [.delete(try machine(name), by: client)]
        case .startMachine(let name, _, _):
            return [.start(try machine(name))]
        // A suspend turns the machine off as a stop does, keeping its memory (ADR-0064).
        case .suspend(let name):
            return [.stop(try machine(name))]
        case .snapshot(let name, _, _, _):
            return [.snapshot(try machine(name))]
        case .revert(let name, _):
            return [.revert(try machine(name))]
        case .execute(let name, _, _):
            return [.execute(try machine(name))]
        // Its program and copies are in a clone, which has no shares (ADR-0043); a diff without a place of its own goes
        // to OSMates' folder (ADR-0082 point 13).
        case .run(let request):
            let sources = request.copiesIn.map(\.host) + (request.workspace.map { [$0.folder] } ?? [])
            let outputs = request.copiesOut.map(\.host) + (request.diffOutput.map { [$0] } ?? [])
            let clone: AgentOperation =
                request.containerImage == nil
                ? .makeMachine(.run, from: try sourceFacts(request.source)) : .makeMachine(.create)
            return [clone]
                + (try sources.map { try copy(.from, $0) }) + (try outputs.map { try copy(.into, $0) })
        case .transfer(let transfer):
            return [
                try copy(
                    transfer.direction == .push ? .from : .into, transfer.paths.host, on: try machine(transfer.machine))
            ]
        case .clipboard(let transfer):
            let facts = try machine(transfer.machine)
            let access = transfer.direction == .toGuest ? FolderAccess.from : .into
            return [.input(facts)] + (try transfer.paths.map { try copy(access, $0, on: facts) })
        case .installApp(let name, let files):
            let facts = try machine(name)
            return try files.map { try copy(.from, $0, on: facts) }
        case .compactDisk:
            throw AgentOperationError.personOnly("Compacting a disk")
        // It takes the machine off for as long as the copy runs, onto a volume the person chose (ADR-0159).
        case .moveMachine:
            throw AgentOperationError.personOnly("Moving a machine to another volume")
        // It restarts the guest with the account's password from the Keychain; an agent runs softwareupdate itself
        // after `vm_snapshot` (ADR-0133).
        case .updateMacOS:
            throw AgentOperationError.personOnly("Updating macOS")
        // It suspends BitLocker in the guest for a start, which puts the drive's key in the clear (ADR-0172).
        case .updateFirmware:
            throw AgentOperationError.personOnly("Updating a machine's firmware")
        // Its file is one the person chose on the Mac, which a client hands over.
        case .updateAndroid:
            throw AgentOperationError.personOnly("Updating Android")
        // The images later machines start from stay where the person put them (ADR-0068).
        case .moveImageCache:
            throw AgentOperationError.personOnly("Moving the image cache")
        // A push sends a template off the Mac, and a pull makes one, which only the person makes (ADR-0161, ADR-0186).
        case .pushTemplate:
            throw AgentOperationError.personOnly("Pushing a template to a registry")
        case .pullTemplate:
            throw AgentOperationError.personOnly("Pulling a template from a registry")
        // A machine's stores are the person's (ADR-0260 point 22).
        case .roam:
            throw AgentOperationError.personOnly("Roaming a machine")
        case .sendMachine:
            throw AgentOperationError.personOnly("Moving a machine to another Mac")
        // A device's orders alone; an agent has the requests of its own tools for these.
        case .startFromDisk, .shutDown, .restart, .forceStop, .deleteSnapshot, .undoSession, .signIn:
            throw AgentOperationError.personOnly("This job")
        case .growDisk(let name, _):
            return [.growDisk(try machine(name))]
        case .workspacePush(let name, let request, _):
            return [try copy(.from, request.folder, on: try machine(name))]
        case .workspaceDiff(let name, let output):
            let facts = try machine(name)
            return [try output.map { try copy(.into, $0, on: facts) } ?? .observe(facts)]
        // The file is the one the client's descriptor names (ADR-0147 point 8).
        case .exportDisk(let request):
            guard let media else {
                throw AgentOperationError.personOnly("Exporting a disk into a file that has no path")
            }
            return [try copy(.into, media, on: try machine(request.machine))]
        }
    }
}

public enum AgentOperationError: Error, Equatable, Sendable {
    // Starting a spec file, a password, a setting or a share, and the like (ADR-0077 point 11).
    case personOnly(String)
}

extension AgentOperationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .personOnly(let what): "\(what) is the person's; an agent's session cannot do it."
        }
    }
}
