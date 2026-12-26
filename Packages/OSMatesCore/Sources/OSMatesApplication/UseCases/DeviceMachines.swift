import Foundation
import OSMatesDomain

// Machines as a device reads and orders them: this Mac's own rules and use cases, in the document's words
// (docs/remote-protocol.md).
public struct DeviceMachines: Sendable {
    public typealias Arrived = @Sendable (VirtualMachineID, _ name: String, _ from: String) async -> Void

    let service: VirtualMachineSupervisor
    let jobs: JobQueue
    let audit: any AuditService
    let host: HostCapacity
    let roaming: Roaming?
    let moves: MachineMoves?
    let recordings: DeviceRecordings?
    let arrived: Arrived
    // How long an order waits to hear that its job was refused at once.
    let refusalWait: Duration

    public init(
        service: VirtualMachineSupervisor, jobs: JobQueue, audit: any AuditService, host: HostCapacity,
        roaming: Roaming? = nil, moves: MachineMoves? = nil, recordings: (any RecordingStore)? = nil,
        refusalWait: Duration = .milliseconds(400),
        arrived: @escaping Arrived = { _, _, _ in }
    ) {
        self.service = service
        self.jobs = jobs
        self.audit = audit
        self.host = host
        self.roaming = roaming
        self.moves = moves
        self.recordings = recordings.map { DeviceRecordings(store: $0, audit: audit) }
        self.refusalWait = refusalWait
        self.arrived = arrived
    }

    public func capabilities(for device: PairedDevice?) async -> [MacCapability] {
        var capabilities: [MacCapability] = [
            .createMachines, .cloneMachines, .snapshots, .settings, .files, .terminal, .clipboard,
        ]
        if await canSend() { capabilities.append(.moves) }
        if roaming != nil, device?.sendsAs != nil { capabilities.append(.receiveMachines) }
        if recordings != nil { capabilities.append(.recordings) }
        return capabilities
    }

    // MARK: - Reads

    public func read(_ read: MachineRead) async throws -> MachineAnswer {
        try await saying { try await answer(to: read) }
    }

    private func answer(to read: MachineRead) async throws -> MachineAnswer {
        switch read {
        case .machines:
            let (jobs, sends) = (await jobs.trackedJobs(), await canSend())
            let machines = try await service.library(includingSpace: false).machines
            return .machines(
                machines.map { FoundMachine($0, jobs: jobs, canSend: sends).summary }.sorted {
                    let order = $0.name.localizedStandardCompare($1.name)
                    return order == .orderedSame
                        ? $0.id.description < $1.id.description : order == .orderedAscending
                })
        case .machine(let id): return .machine(try await machine(id))
        case .picture(let id):
            let machine = try await find(id)
            return .picture(
                try await service.thumbnail(of: machine.id).map { ServedPicture(png: $0.png, takenAt: $0.takenAt) })
        case .usage(let id): return .usage(try await usage(of: try await find(id)))
        case .activity(let id, let session, let actor, let before, let limit):
            let page = try await DeviceActivity(audit: audit).page(
                of: try await find(id), session: session, actor: actor, before: before, limit: limit)
            return .activity(page.steps, next: page.next)
        case .undo(let id): return .undo(try await undo(of: try await find(id)))
        case .systems: return .systems(try await systems())
        case .estimate(let system, let size, let volume):
            return .estimate(try await estimate(system, size, volume))
        case .creations:
            let jobs = await jobs.trackedJobs()
            let creations = try await service.library(includingSpace: false).creations
            return .creations(creations.map { creation($0, jobs) }.sorted { $0.createdAt > $1.createdAt })
        case .creation(let id): return .creation(try await creation(id))
        case .jobs(let machine):
            if let machine { _ = try await find(machine) }
            let creations = try await service.library(includingSpace: false).creations
            let served = await jobs.trackedJobs().compactMap { ServedJob($0, creations: creations) }
            return .jobs(
                served.filter { machine == nil || $0.machine?.description == machine }
                    .sorted { $0.createdAt > $1.createdAt })
        case .job(let id, let wait): return .job(try await job(id, waiting: wait))
        case .snapshots(let id): return .snapshots(try await snapshots(of: try await find(id)))
        case .snapshot(let id, let snapshot):
            let machine = try await find(id)
            return .snapshot(ServedSnapshot(try await self.snapshot(snapshot, of: machine)))
        case .snapshotPicture(let id, let snapshot):
            let machine = try await find(id)
            let record = try await self.snapshot(snapshot, of: machine).record
            let png = try await service.snapshotScreen(record.id.uuidString, of: machine.reference)
            return .picture(png.map { ServedPicture(png: $0, takenAt: record.createdAt) })
        case .settings(let id): return .settings(try await settings(of: try await find(id)))
        case .files(let place, let limit, let cursor):
            return try await files(place, limit: limit, cursor: cursor)
        case .moveTargets(let id):
            let machine = try await find(id)
            let why = machine.problem(of: .move)
            return .moveTargets(
                await targets().map { target in
                    var target = target
                    target.problem = target.problem ?? why
                    return target
                })
        case .recordings(let id, let after, let limit):
            let (recordings, machine) = (try recorded(), try await find(id))
            return .recordings(try await recordings.page(of: machine, after: after, limit: limit))
        case .recordingSteps(let id, let recording, let after, let limit):
            let (recordings, machine) = (try recorded(), try await find(id))
            let page = try await recordings.steps(of: recording, on: machine, after: after, limit: limit)
            return .recordingSteps(page.items, next: page.next)
        case .recordingMedia(let id, let recording, let media, let offset, let count):
            let (recordings, machine) = (try recorded(), try await find(id))
            return .recordingMedia(
                try await recordings.media(media, of: recording, on: machine, from: offset, count: count))
        }
    }

    private func recorded() throws -> DeviceRecordings {
        guard let recordings else { throw DeviceRecordings.noSuchRecording }
        return recordings
    }

    // A name can belong to another machine by the time it is asked about, so only an ID finds one.
    func find(_ id: String) async throws -> FoundMachine {
        guard let wanted = VirtualMachineID(id),
            let listed = try await service.library(includingSpace: false).machines.first(where: { $0.id == wanted })
        else { throw ServedProblem(.noSuchMachine, "This Mac has no such machine.") }
        let info = try? await service.info(of: id, includingSpace: false)
        return FoundMachine(listed, info: info, jobs: await jobs.trackedJobs(), canSend: await canSend())
    }

    // Asks no other Mac, unlike the list of them.
    private func canSend() async -> Bool { await moves?.canSend() ?? false }

    private func targets() async -> [ServedMoveTarget] {
        (try? await moves?.targets()) ?? []
    }

    private func machine(_ id: String) async throws -> ServedMachine {
        let machine = try await find(id)
        let step = try? await DeviceActivity(audit: audit, pages: 2).page(of: machine, limit: 1).steps.first
        return machine.served(lastStep: step)
    }

    private func usage(of machine: FoundMachine) async throws -> ServedUsage {
        guard let space = try await service.info(of: machine.reference, includingSpace: true).space,
            let configuration = machine.listed.configuration
        else { throw ServedProblem(.machineOffline, "This Mac can't read what “\(machine.name)” takes.") }
        return ServedUsage(
            disk: configuration.diskSize, used: space.bundle.allocated,
            snapshots: space.snapshots.isEmpty ? nil : space.snapshotsTotal.allocated)
    }

    private func undo(of machine: FoundMachine) async throws -> ServedUndo {
        guard let snapshot = machine.info?.sessionSnapshot, let session = snapshot.session else {
            throw ServedProblem(.nothingToUndo, "No agent’s session on “\(machine.name)” can be undone.")
        }
        return ServedUndo(
            snapshot: snapshot.id, agent: session.clientName, sessionID: session.session.description,
            returnsTo: snapshot.createdAt, savesFirst: machine.savesFirst.saved, turnsOff: machine.turnsOff)
    }

    private func snapshots(of machine: FoundMachine) async throws -> ServedSnapshots {
        let details = try await service.snapshots(of: machine.reference, includingReclaimableBytes: true)
        let (saved, problem) = machine.savesFirst
        return ServedSnapshots(
            items: details.map { ServedSnapshot($0) }.sorted { $0.createdAt > $1.createdAt }, savesFirst: saved,
            turnsOff: machine.turnsOff, savesFirstProblem: problem)
    }

    private func snapshot(_ id: String, of machine: FoundMachine) async throws -> SnapshotDetails {
        let details = try await service.snapshots(of: machine.reference, includingReclaimableBytes: false)
        guard let wanted = UUID(uuidString: id), let found = details.first(where: { $0.record.id == wanted }) else {
            throw ServedProblem(
                .noSuchSnapshot, "“\(machine.name)” no longer has this snapshot.", machine: machine.id)
        }
        return found
    }

    // MARK: - Jobs and creations

    private func job(_ id: String, waiting wait: Duration) async throws -> ServedJob {
        guard let job = JobID(id), await jobs.tracked(job) != nil else { throw Self.noSuchJob }
        _ = try await jobs.job(job, waiting: min(max(wait, .zero), JobQueue.maximumWait))
        return try await served(job)
    }

    private func served(_ id: JobID) async throws -> ServedJob {
        let creations = try await service.library(includingSpace: false).creations
        guard let change = await jobs.tracked(id), let served = ServedJob(change, creations: creations) else {
            throw Self.noSuchJob
        }
        return served
    }

    private static let noSuchJob = ServedProblem(.noSuchJob, "This Mac no longer knows this job.")

    private func creation(_ status: CreationStatus, _ jobs: [JobChange]) -> ServedCreation {
        let title = MachineTemplate.named(status.creation.request.image)?.title
        var served = ServedCreation(
            id: status.id, name: status.name, systemTitle: title, state: .running,
            createdAt: status.creation.startedAt)
        switch status.state {
        case .inProgress(let step, let job):
            served.job = job
            served.progress = ServedProgress(step)
        case .interrupted(let interruption):
            served.state = .stopped
            served.problem =
                switch interruption {
                case .installationFileNeeded:
                    ServedProblem(
                        .creationNeedsMac, "Go on with “\(status.name)” at the Mac: it needs its installation file.")
                case .installerStopped, .setUpStopped:
                    ServedProblem(.creationFailed, interruption.text.description, kind: .temporary)
                case .failed(let explanation):
                    ServedProblem(explanation, else: .creationFailed)
                }
        }
        return served
    }

    private func creation(_ id: String) async throws -> ServedCreation {
        let library = try await service.library(includingSpace: false)
        if let found = library.creations.first(where: { $0.id.description == id }) {
            return creation(found, await jobs.trackedJobs())
        }
        guard let made = library.machines.first(where: { $0.id.description == id }),
            let configuration = made.configuration
        else { throw ServedProblem(.noSuchCreation, "This Mac isn’t making this machine any more.") }
        return ServedCreation(
            id: made.id, name: configuration.name,
            systemTitle: configuration.source.flatMap { MachineTemplate.named($0.image)?.title }, state: .done,
            createdAt: configuration.createdAt)
    }

    // MARK: - New machines

    private func templates() async throws -> [MachineTemplate] {
        try await service.templates().filter { template in
            !MachineTemplate.isImport(template.id) && !template.becomesTemplate && !template.setsUpXcode
        }
    }

    private func systems() async throws -> [ServedSystem] {
        let catalog = try await templates().map { template -> ServedSystem in
            let limits = ResourceLimits(of: template, host: host)
            let file: ServedProblem? =
                template.needsInstallationFile || template.needsDisc
                ? ServedProblem(
                    .creationNeedsMac, "\(template.title) needs its installation file, which you choose at the Mac.")
                : nil
            return ServedSystem(
                id: template.id, title: template.title, system: ServedSummary.System(template.system),
                kind: template.isDesktop ? .desktop : .system, problem: file,
                password: template.needsPassword ? .required : template.takesPassword ? .optional : .notAsked,
                takesUserName: template.takesPassword || template.takesUserData,
                cpuCount: .cpus(limits, usual: UInt64(template.defaults.cpuCount)),
                memorySize: .memory(limits, usual: template.defaults.memorySize),
                diskSize: ServedRange(
                    minimum: max(template.minimums.diskSize, MachineConfiguration.minimumDiskSize),
                    maximum: MachineConfiguration.maximumDiskSize, step: DiskGrowth.unit,
                    usual: template.defaults.diskSize))
        }
        let own = try await service.library(includingSpace: false).machines.compactMap { machine -> ServedSystem? in
            guard let configuration = machine.configuration, configuration.isTemplate else { return nil }
            return ServedSystem(
                id: machine.id.description, title: configuration.name,
                system: ServedSummary.System(configuration.operatingSystem), kind: .template, machine: machine.id)
        }
        return catalog + own
    }

    private func template(_ id: String) async throws -> MachineTemplate {
        guard let template = try await templates().first(where: { $0.id == id }) else {
            throw ServedProblem(.noSuchSystem, "This Mac doesn’t offer this system.")
        }
        return template
    }

    private func estimate(_ system: String, _ size: UInt64?, _ volume: String?) async throws -> ServedEstimate {
        let template = try await template(system)
        let estimate = try await service.storageEstimate(
            template: template.id, diskSize: size ?? template.defaults.diskSize, file: nil, imageURL: nil, image: nil,
            volume: volume, macOSVersion: nil)
        return ServedEstimate(needed: estimate.needed, available: estimate.available, download: estimate.download)
    }

    private func create(_ order: MachineOrder.NewMachine) async throws -> ServedCreation {
        if VirtualMachineID(order.system) != nil, try await systems().contains(where: { $0.id == order.system }) {
            throw ServedProblem.wrong([.init("/systemId", "A template is copied: clone it.")])
        }
        let template = try await template(order.system)
        if template.needsInstallationFile || template.needsDisc {
            throw ServedProblem(
                .creationNeedsMac, "\(template.title) needs its installation file, which you choose at the Mac.")
        }
        var request = MachineRequest(
            template: template, name: order.name, cpuCount: order.cpuCount, memorySize: order.memorySize,
            diskSize: order.diskSize)
        request.user = order.userName.flatMap { $0.isEmpty ? nil : $0 }
        request.password = order.password.flatMap { $0.isEmpty ? nil : $0 }
        request.volume = order.volume
        request.start = order.startsWhenReady ? CreationStart(opensWindow: false) : nil
        let library = try await service.library(includingSpace: false)
        let problems = request.problems(template: template, host: host, taken: library.nameIndex)
        if library.nameIndex.isTaken(order.name) { throw Self.exists(order.name) }
        let wrong = problems.filter { $0.severity == .error }
            .map { ServedProblem.Field(Self.pointer($0.field), $0.description) }
        if !wrong.isEmpty { throw ServedProblem.wrong(wrong) }
        let started = try await jobs.startJob(.createMachine(request), media: nil)
        return try await recorded(started)
    }

    // The library lists a creation once its name and its volume passed.
    private func recorded(_ started: JobStatus) async throws -> ServedCreation {
        while true {
            let library = try await service.library(includingSpace: false)
            if let found = library.creations.first(where: { $0.job == started.id }) {
                return creation(found, await jobs.trackedJobs())
            }
            let status = try await jobs.job(started.id, waiting: .milliseconds(100))
            guard status.state.isFinal else { continue }
            if case .machine(let made)? = status.result { return try await creation(made.id.description) }
            await jobs.forget(started.id)
            throw status.failure.map { ServedProblem($0.explanation, else: .creationFailed) }
                ?? ServedProblem(.creationFailed, "“\(started.machine)” wasn’t made.")
        }
    }

    private static func pointer(_ field: MachineRequestProblem.Field) -> String {
        switch field {
        case .name, .hostName: "/name"
        case .user: "/userName"
        case .password, .passwordConfirmation: "/password"
        case .cpuCount: "/cpuCount"
        case .memorySize: "/memoryBytes"
        case .diskSize: "/diskBytes"
        default: "/systemId"
        }
    }

    private static func exists(_ name: String) -> ServedProblem {
        ServedProblem(.machineExists, "This Mac already has a machine named “\(name)”.")
    }

    // MARK: - Orders

    public func perform(_ order: MachineOrder, by device: PairedDevice?) async throws -> MachineAnswer {
        try await saying {
            if let id = order.usedMachine, let machine = try? await find(id) {
                await service.personUses(machine.id)
            }
            return try await carryOut(order, by: device)
        }
    }

    private func carryOut(_ order: MachineOrder, by device: PairedDevice?) async throws -> MachineAnswer {
        switch order {
        case .start(let id):
            let machine = try await find(id, for: .start)
            return try await run(
                .startMachine(
                    name: machine.reference, readiness: .running, options: StartOptions(opensWindow: false)),
                on: machine)
        case .startFromDisk(let id):
            let machine = try await find(id, for: .startFromDisk)
            return try await run(.startFromDisk(machine: machine.reference), on: machine)
        case .suspend(let id):
            let machine = try await find(id, for: .suspend)
            return try await run(.suspend(machine: machine.reference), on: machine)
        case .shutDown(let id):
            let machine = try await find(id, for: .shutDown)
            return try await run(.shutDown(machine: machine.reference), on: machine)
        case .restart(let id):
            let machine = try await find(id, for: .restart)
            return try await run(.restart(machine: machine.reference), on: machine)
        // The way out while other work has the machine.
        case .forceStop(let id):
            return try await run(.forceStop(machine: try await find(id, for: .forceStop).reference))
        case .resume(let id):
            let machine = try await find(id)
            // Asked twice, the second changes nothing.
            if machine.condition.phase == .running { return .machine(try await self.machine(id)) }
            try machine.check(.resume)
            try await service.resume(machine.id)
            return .machine(try await self.machine(id))
        case .create(let request): return .creation(try await create(request))
        case .deleteCreation(let id): return try await deleteCreation(id)
        case .resumeCreation(let id): return .creation(try await resumeCreation(id))
        case .clone(let id, let name, let snapshot, let replacesTPM, let acceptsStall):
            return try await clone(
                try await find(id, for: .clone), name: name, snapshot: snapshot, replacesTPM: replacesTPM,
                acceptsStall: acceptsStall)
        case .delete(let id, let count):
            let machine = try await find(id)
            guard machine.snapshotCount == count else {
                throw ServedProblem(
                    .changedSinceShown, "“\(machine.name)” has other snapshots now. Look at them first.",
                    machine: machine.id)
            }
            try machine.check(.delete)
            return try await run(.deleteMachine(machine.reference), on: machine)
        case .cancelJob(let id): return .job(try await cancel(id))
        case .takeControl(let id): return .agent(try await control(.pause, of: id))
        case .returnControl(let id): return .agent(try await control(.resume, of: id))
        case .endSession(let id):
            let machine = try await find(id)
            if machine.condition.agent != nil { _ = try await service.control(.end, of: machine.reference) }
            return .done
        case .undoSession(let id, let snapshot):
            let machine = try await find(id)
            guard try await undo(of: machine).snapshot.uuidString.lowercased() == snapshot.lowercased(),
                let expected = UUID(uuidString: snapshot)
            else {
                throw ServedProblem(
                    .changedSinceShown, "The agent’s session on “\(machine.name)” has changed. Look at it again.",
                    machine: machine.id)
            }
            try machine.check(.undoSession)
            return try await run(.undoSession(machine: machine.reference, snapshot: expected), on: machine)
        case .signIn(let id, let locked):
            let machine = try await find(id)
            guard machine.condition.phase == .running else {
                throw ServedProblem(.machineNotRunning, "“\(machine.name)” isn’t running.", machine: machine.id)
            }
            return try await run(.signIn(machine: machine.reference, locked: locked), on: machine)
        case .takeSnapshot(let id, let name, let memory, let acceptsStall):
            let machine = try await find(id, for: memory ? .takeSnapshot : .takeSnapshotWithoutMemory)
            return try await run(
                .snapshot(machine: machine.reference, name: name, includingMemory: memory, force: acceptsStall),
                on: machine)
        case .renameSnapshot(let id, let snapshot, let name):
            guard let name, !name.isEmpty else {
                return .snapshot(ServedSnapshot(try await self.snapshot(snapshot, of: try await find(id))))
            }
            return try await edit(snapshot, of: id, SnapshotEdit(name: name))
        case .keepSnapshot(let id, let snapshot): return try await edit(snapshot, of: id, SnapshotEdit(isKept: true))
        case .releaseSnapshot(let id, let snapshot):
            return try await edit(snapshot, of: id, SnapshotEdit(isKept: false))
        case .deleteSnapshot(let id, let snapshot, let acceptsStall):
            let machine = try await find(id)
            let record = try await self.snapshot(snapshot, of: machine).record
            try machine.check(.deleteSnapshot)
            return try await run(
                .deleteSnapshot(
                    machine: machine.reference, snapshot: record.id.uuidString, force: acceptsStall),
                on: machine)
        case .revert(let id, let snapshot, let savesFirst):
            let machine = try await find(id)
            let record = try await self.snapshot(snapshot, of: machine).record
            guard savesFirst == machine.savesFirst.saved else {
                throw ServedProblem(
                    .changedSinceShown, "“\(machine.name)” has changed what it saves before a revert.",
                    machine: machine.id)
            }
            try machine.check(.revert)
            return try await run(
                .revert(machine: machine.reference, snapshot: record.id.uuidString), on: machine)
        case .changeSettings(let id, let patch, let tag):
            let machine = try await find(id)
            return .settings(try await change(machine, patch, ifMatch: tag))
        case .changeNetwork(let id, let network, let access, let tag):
            let machine = try await find(id)
            return .settings(try await changeNetwork(machine, network, access, ifMatch: tag))
        case .growDisk(let id, let size):
            let machine = try await find(id, for: .growDisk)
            guard let disk = try await settings(of: machine).diskSize, disk.range.holds(size), size > disk.value else {
                throw ServedProblem.wrong([.init("/diskBytes", "A disk only grows, in whole MiB and to 2 TiB.")])
            }
            return try await run(.growDisk(machine: machine.reference, size: size), on: machine)
        case .move(let id, let mac, let volume):
            let machine = try await find(id)
            guard machine.listed.configuration?.roaming != nil else {
                throw ServedProblem(
                    .moveUnavailable, "“\(machine.name)” isn’t set up to move between Macs.", machine: machine.id)
            }
            guard let target = await targets().first(where: { $0.mac == mac }) else {
                throw ServedProblem(.noSuchTarget, "This Mac isn’t paired with that one.")
            }
            try machine.check(.move)
            if let problem = target.problem { throw problem }
            return try await run(
                .sendMachine(
                    MachineSend(machine: machine.reference, mac: mac, macName: target.name, volume: volume)),
                on: machine)
        case .takeBack(let id):
            let machine = try await find(id)
            guard machine.condition.roaming == .parked || machine.condition.roaming == .arriving else {
                throw ServedProblem(
                    .notParked, "“\(machine.name)” isn’t between two Macs.", machine: machine.id)
            }
            try machine.check(.takeBack)
            return try await run(
                .roam(.moveHere(machine: machine.reference, name: nil, volume: nil, force: nil)), on: machine)
        case .receive(let machine, let store, let volume):
            return try await receive(MachineArrival(machine: machine, store: store, volume: volume), from: device)
        case .acceptHostKeys(let id, let fingerprints):
            try await acceptHostKeys(id, fingerprints)
            return .done
        case .readClipboard(let id): return .text(try await readClipboard(id))
        case .writeClipboard(let id, let text):
            try await writeClipboard(id, text: text)
            return .done
        }
    }

    private func find(_ id: String, for action: ServedAction.Kind) async throws -> FoundMachine {
        let machine = try await find(id)
        try machine.check(action)
        return machine
    }

    // A job that is refused at once is the request's own refusal, and leaves no job behind. On `machine`, it is the
    // only one.
    private func run(_ request: JobRequest, on machine: FoundMachine? = nil) async throws -> MachineAnswer {
        let started: JobStatus
        if let machine {
            switch try await jobs.startAlone(request, on: machine.id) {
            case .started(let status): started = status
            case .busy(let other): throw machine.busy(with: other)
            }
        } else {
            started = try await jobs.startJob(request, media: nil)
        }
        let status = try await jobs.job(started.id, waiting: refusalWait)
        if status.state == .failed, let failure = status.failure {
            let machine = await jobs.tracked(started.id)?.machine
            await jobs.forget(started.id)
            throw ServedProblem(failure.explanation, of: status.kind, machine: machine)
        }
        return .job(try await served(started.id))
    }

    private func cancel(_ id: String) async throws -> ServedJob {
        let job = try await job(id, waiting: .zero)
        guard job.state == .running else { return job }
        if job.creation != nil {
            throw ServedProblem(
                .cancelDeletesMachine, "Cancelling deletes the machine that is being made. Delete it instead.",
                job: job.id)
        }
        guard job.canCancel else {
            throw ServedProblem(.notCancellable, "This can’t be stopped once it has begun.", job: job.id)
        }
        try await jobs.cancelJob(job.id)
        return try await self.job(id, waiting: .seconds(2))
    }

    private func deleteCreation(_ id: String) async throws -> MachineAnswer {
        let creations = try await service.library(includingSpace: false).creations
        guard let creation = creations.first(where: { $0.id.description == id }) else {
            throw ServedProblem(.noSuchCreation, "This Mac isn’t making this machine any more.")
        }
        let started = try await jobs.startJob(.deleteMachine(creation.id.description), media: nil)
        while true {
            let status = try await jobs.job(started.id, waiting: JobQueue.maximumWait)
            guard status.state.isFinal else { continue }
            if let failure = status.failure { throw ServedProblem(failure.explanation, of: status.kind, machine: nil) }
            return .done
        }
    }

    private func resumeCreation(_ id: String) async throws -> ServedCreation {
        let creations = try await service.library(includingSpace: false).creations
        guard let found = creations.first(where: { $0.id.description == id }) else { return try await creation(id) }
        guard case .interrupted(let interruption) = found.state else { return try await creation(id) }
        if case .installationFileNeeded = interruption {
            throw ServedProblem(
                .creationNeedsMac, "Go on with “\(found.name)” at the Mac: it needs its installation file.")
        }
        await service.personUses(found.id)
        return try await recorded(try await jobs.startJob(.resumeCreation(id), media: nil))
    }

    private func clone(
        _ machine: FoundMachine, name: String, snapshot: String?, replacesTPM: Bool, acceptsStall: Bool
    ) async throws -> MachineAnswer {
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ServedProblem.wrong([.init("/name", "Enter a name.")])
        }
        if try await service.library(includingSpace: false).nameIndex.isTaken(name) { throw Self.exists(name) }
        var record: SnapshotRecord?
        if let snapshot { record = try await self.snapshot(snapshot, of: machine).record }
        if machine.hasTPM, !replacesTPM {
            throw ServedProblem(
                .newTPMNeeded,
                "The copy gets a new TPM: BitLocker asks for its recovery key, and Windows Hello is set up again.",
                machine: machine.id)
        }
        return try await run(
            .cloneMachine(
                CloneRequest(
                    source: machine.reference, snapshot: record?.id.uuidString, name: name, force: acceptsStall,
                    tpm: machine.hasTPM ? .replace : nil)),
            on: machine)
    }

    private func edit(_ snapshot: String, of id: String, _ edit: SnapshotEdit) async throws -> MachineAnswer {
        let machine = try await find(id)
        let record = try await self.snapshot(snapshot, of: machine).record
        _ = try await service.editSnapshot(record.id.uuidString, of: machine.reference, edit)
        return .snapshot(ServedSnapshot(try await self.snapshot(snapshot, of: machine)))
    }

    private func control(_ change: PersonControl, of id: String) async throws -> ServedSummary.Agent {
        let machine = try await find(id)
        guard let agent = machine.condition.agent else {
            throw ServedProblem(.noAgent, "No agent uses “\(machine.name)” now.", machine: machine.id)
        }
        // Asked twice, the second changes nothing.
        if agent.isPaused != (change == .pause) {
            _ = try await service.control(change, of: machine.reference)
        }
        guard let now = try await find(id).summary.agent else {
            throw ServedProblem(.noAgent, "No agent uses “\(machine.name)” now.", machine: machine.id)
        }
        return now
    }

    // MARK: - Arrivals

    private func receive(_ arrival: MachineArrival, from device: PairedDevice?) async throws -> MachineAnswer {
        guard let device else { throw ServedProblem(.arrivalsOff, "This Mac takes no machines from a browser.") }
        guard let sender = device.sendsAs else {
            throw ServedProblem(.arrivalsOff, "This Mac takes no machines from “\(device.name)”.")
        }
        guard let roaming else { throw ServedProblem(.moveUnavailable, "This Mac uses no store of machines.") }
        guard try await roaming.takesArrival(of: arrival.machine, in: arrival.store, from: sender) else {
            throw ServedProblem(.moveUnavailable, "“\(device.name)” wasn’t the last Mac to have this machine.")
        }
        let answer = try await run(
            .roam(.moveHere(machine: arrival.machine, name: nil, volume: arrival.volume, force: nil)))
        if case .job(let job) = answer { tell(job.id, from: device.name) }
        return answer
    }

    private func tell(_ job: JobID, from mac: String) {
        Task {
            while let status = try? await jobs.job(job, waiting: JobQueue.maximumWait) {
                guard status.state.isFinal else { continue }
                guard case .roamed(let machine)? = status.result, let name = machine.machine,
                    let id = await jobs.tracked(job)?.machine
                else { return }
                await arrived(id, name, mac)
                return
            }
        }
    }

    // MARK: - Refusals

    // The errors of this Mac's use cases as the document's problems.
    func saying<Answer>(_ body: () async throws -> Answer) async throws -> Answer {
        do {
            return try await body()
        } catch let problem as ServedProblem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ServedProblem(Explanation(error))
        }
    }
}
