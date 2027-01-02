import Foundation
import OSMatesDomain

// Runs long operations as jobs in osmatesd, keeps their status and output, and forgets them a while after they end
// (ADR-0031). A job's handle works from any client and outlives the connection that started it.
public actor JobQueue {
    private struct Entry {
        var status: JobStatus
        var task: Task<Void, Never>?
        var finishedAt: SuspendingClock.Instant?
        // The progress before the guest's agent went silent, which comes back once it answers (ADR-0071).
        var beforeSilence: JobProgress??
        // A client read its final status or the end of its output (ADR-0093 point 7).
        var isRead = false
        // The call that started it, which its end in the audit trail refers to (ADR-0098).
        var ticket: AuditTicket?
        // The one its request names, by its ID at the start: a clone's is its source.
        var machine: VirtualMachineID?
        var arrives = false
    }

    // The machine a request is about, and its name where the job is that machine's own.
    private struct Subject {
        var id: VirtualMachineID?
        var name: String?
    }

    // Asks a running machine's guest to turn off, and returns once it was asked.
    public typealias ShutDownRequest = @Sendable (VirtualMachineID) async throws -> Void

    // Creations run only as jobs, through the supervisor's own call for them (ADR-0047).
    private let service: VirtualMachineSupervisor
    private let output: any JobOutputStore
    private let host: any HostFileSystem
    private let retention: Duration
    private let startTimeout: Duration
    // A drain of an update takes no new job (ADR-0093 point 7).
    private let gate: UpdateGate
    private let audit: (any AuditRecorder)?
    // An agent's program's output also goes to its session's recording (ADR-0101 point 7).
    private let recording: (any SessionRecording)?
    // Update macOS…, which saves the machine before it installs (ADR-0133).
    private let macOSUpdates: MacOSUpdates?
    // Templates through OCI registries (ADR-0186).
    private let images: MachineImages?
    // Machines through the person's stores (ADR-0260).
    private let roaming: Roaming?
    private let moves: MachineMoves?
    private let askToShutDown: ShutDownRequest
    private let shutDownTimeout: Duration
    nonisolated let offersAndroid: Bool
    private var entries: [JobID: Entry] = [:]
    private var follower: (@Sendable (JobChange) -> Void)?

    public init(
        service: VirtualMachineSupervisor, output: any JobOutputStore, host: any HostFileSystem,
        retention: Duration = .seconds(60 * 60), startTimeout: Duration = .seconds(180),
        gate: UpdateGate = UpdateGate(),
        audit: (any AuditRecorder)? = nil, recording: (any SessionRecording)? = nil,
        macOSUpdates: MacOSUpdates? = nil, images: MachineImages? = nil, roaming: Roaming? = nil,
        moves: MachineMoves? = nil, shutDownTimeout: Duration = .seconds(180),
        offersAndroid: Bool = GuestOperatingSystem.offersAndroid,
        askToShutDown: @escaping ShutDownRequest = { _ in
            throw ServiceError.controlFailed("This osmatesd can't ask a machine to shut down.")
        }
    ) {
        self.offersAndroid = offersAndroid
        self.moves = moves
        self.shutDownTimeout = shutDownTimeout
        self.askToShutDown = askToShutDown
        self.macOSUpdates = macOSUpdates
        self.images = images
        self.roaming = roaming
        self.gate = gate
        self.audit = audit
        self.recording = recording
        self.service = service
        self.output = output
        self.host = host
        self.retention = retention
        self.startTimeout = startTimeout
    }

    static let maximumWait = Duration.seconds(30)

    // Hears each start, step and end of a job.
    public func follow(_ follower: @escaping @Sendable (JobChange) -> Void) {
        self.follower = follower
    }

    private func tellFollower(_ id: JobID) {
        guard let follower, let entry = entries[id] else { return }
        follower(Self.change(entry))
    }

    private func setProgress(_ progress: JobProgress, of id: JobID) {
        guard entries[id]?.status.state == .running else { return }
        entries[id]?.status.progress = progress
        entries[id]?.status.updatedAt = .now
        tellFollower(id)
    }

    // While the guest's agent does not answer, the progress says so and what the guest does (ADR-0071).
    private func noteSilence(_ silence: GuestSilence?, of id: JobID, machine: String) {
        guard let entry = entries[id], entry.status.state == .running else { return }
        if let silence {
            if entry.beforeSilence == nil {
                entries[id]?.beforeSilence = .some(entry.status.progress)
            }
            entries[id]?.status.progress = JobProgress(
                message: "Waiting for the guest agent of \(host: machine): \(silence)")
        } else if let before = entry.beforeSilence {
            entries[id]?.status.progress = before
            entries[id]?.beforeSilence = nil
        }
        entries[id]?.status.updatedAt = .now
    }

    private func silenceNote(of id: JobID, machine: String) -> FollowedProcess.Note {
        { [weak self] silence in await self?.noteSilence(silence, of: id, machine: machine) }
    }

    private func write(_ data: Data, to stream: GuestOutputStream, of id: JobID) async throws {
        guard !data.isEmpty else { return }
        try await output.append(data, to: stream, of: id)
        entries[id]?.status.output[stream, default: 0] += UInt64(data.count)
        entries[id]?.status.updatedAt = .now
        if let recording, let ticket = entries[id]?.ticket {
            await recording.output(ticket, job: id, stream, data)
        }
    }

    // The step before ends as this one begins (ADR-0185).
    private func begin(_ step: RunStep, of id: JobID) {
        guard entries[id]?.status.state == .running else { return }
        let now = Date.now
        var steps = entries[id]?.status.steps ?? []
        if let last = steps.indices.last, steps[last].ended == nil {
            steps[last].ended = now
        }
        steps.append(JobStep(step, started: now))
        entries[id]?.status.steps = steps
        entries[id]?.status.updatedAt = now
    }

    private func noteProblem(_ problem: String, of id: JobID) {
        guard entries[id]?.status.state == .running, let last = entries[id]?.status.steps?.indices.last else { return }
        entries[id]?.status.steps?[last].problem = problem
    }

    private func finish(_ id: JobID, _ state: JobState, result: JobResult? = nil, failure: ServiceFailure? = nil) {
        if let before = entries[id]?.beforeSilence {
            entries[id]?.status.progress = before
            entries[id]?.beforeSilence = nil
        }
        if let last = entries[id]?.status.steps?.indices.last, entries[id]?.status.steps?[last].ended == nil {
            entries[id]?.status.steps?[last].ended = .now
        }
        entries[id]?.status.state = state
        entries[id]?.status.result = result
        entries[id]?.status.failure = failure
        entries[id]?.status.updatedAt = .now
        entries[id]?.task = nil
        entries[id]?.finishedAt = .now
        tellFollower(id)
        guard let entry = entries[id], audit != nil || recording != nil else { return }
        let (audit, recording) = (audit, recording)
        Task {
            await audit?.jobEnded(entry.status, ticket: entry.ticket)
            if let ticket = entry.ticket {
                await recording?.jobEnded(ticket, entry.status)
            }
        }
    }

    private func prune() async {
        let now = SuspendingClock.now
        for (id, entry) in entries {
            guard let finished = entry.finishedAt, now - finished > retention else { continue }
            entries[id] = nil
            await output.remove(id)
        }
    }

    private func execute(_ id: JobID, _ request: JobRequest, media: HandedSource?) async {
        let progress: FileTransfers.Progress = { [weak self] progress in await self?.setProgress(progress, of: id) }
        do {
            let result = try await perform(request, id: id, media: media, progress: progress)
            try Task.checkCancellation()
            if case .roam(let roaming) = request { await findArrival(of: id, roaming) }
            finish(id, .succeeded, result: result)
        } catch is CancellationError {
            finish(id, .cancelled)
        } catch {
            finish(
                id, Task.isCancelled ? .cancelled : .failed, failure: ServiceFailure(explanation: Explanation(error)))
        }
    }

    private func perform(
        _ request: JobRequest, id: JobID, media: HandedSource?, progress: @escaping FileTransfers.Progress
    ) async throws -> JobResult {
        let write: DisposableRun.Output = { [weak self] stream, data in try await self?.write(data, to: stream, of: id)
        }
        switch request {
        case .createMachine(let machine):
            await progress(JobProgress(.preparing))
            let made = try await following(id) { [service] steps in
                try await service.createMachine(machine, media: media, job: id, progress: steps)
            }
            return .machine(MachineDetails(made))
        case .resumeCreation(let name):
            await progress(JobProgress(.preparing))
            let made = try await following(id) { [service] steps in
                try await service.resumeCreation(named: name, media: media, job: id, progress: steps)
            }
            return .machine(MachineDetails(made))
        case .cloneMachine(var clone):
            // A clone that names no machine takes the template for agents, made first when there is none (ADR-0162).
            let source: String
            if let image = clone.containerImage {
                source = try await containerTemplate(
                    of: image, credential: clone.registryCredential, making: id, source: clone.source)
                (clone.source, clone.containerImage, clone.registryCredential) = (source, nil, nil)
            } else if let named = clone.source {
                source = named
            } else {
                source = try await agentTemplate(making: id)
                clone.source = source
            }
            await progress(JobProgress(message: "Cloning \(host: source) as \(host: clone.name)"))
            return .machine(try await service.cloneMachine(clone))
        case .deleteMachine(let name):
            await progress(JobProgress(message: "Deleting \(host: name)"))
            let creation =
                MachineReference(name).resolve(
                    try await service.creations(), id: \.id, name: \.name, hostName: { $0.hostName }) != nil
            try await service.deleteMachine(named: name)
            return .deleted(creation: creation)
        case .startMachine(let name, let readiness, let options):
            return try await start(name, readiness: readiness, options: options, progress: progress)
        case .suspend(let machine):
            await progress(JobProgress(message: "Saving \(host: machine)'s memory to suspend it"))
            return .suspended(try await service.suspendMachine(named: machine))
        case .startFromDisk(let machine):
            _ = try await service.stop(
                try await listed(machine).id, force: false, workspace: .take, discardingMemory: true)
            return try await start(
                machine, readiness: .running, options: StartOptions(opensWindow: false), progress: progress)
        case .shutDown(let machine):
            return .stopped(try await shutDown(try await running(machine), progress: progress))
        case .restart(let machine):
            let running = try await running(machine)
            await progress(JobProgress(message: "Asking \(host: running.name) to shut down"))
            let started = try await service.restart(
                named: running.id.description,
                by: .device(within: shutDownTimeout) { [askToShutDown] in try await askToShutDown(running.id) })
            // Somebody forced it off or gave it other work, which ends the restart.
            guard let started else { throw CancellationError() }
            await progress(JobProgress(message: "Starting \(host: running.name)"))
            return try await followStart(started, readiness: .running, earlier: nil, progress: progress)
        case .forceStop(let machine):
            let running = try await running(machine)
            await progress(JobProgress(message: "Turning \(host: running.name) off"))
            try await service.stop(running.id, force: true)
            return .stopped(try await waitUntilOff(running, within: startTimeout))
        case .snapshot(let machine, let name, let includingMemory, let force):
            await progress(JobProgress(message: "Snapshotting \(host: machine)"))
            return .snapshot(
                try await service.createSnapshot(
                    of: machine, named: name, includingMemory: includingMemory, force: force))
        case .revert(let machine, let snapshot):
            await progress(JobProgress(message: "Reverting \(host: machine) to \(host: snapshot)"))
            return .reverted(try await service.revert(machine, to: snapshot))
        case .deleteSnapshot(let machine, let snapshot, let force):
            await progress(JobProgress(message: "Deleting snapshot \(host: snapshot) of \(host: machine)"))
            let records = try await service.snapshotRecords(of: machine)
            let record: SnapshotRecord
            do {
                record = try records.find(snapshot)
            } catch SnapshotError.ambiguousName(let name, let ids) {
                throw ServiceError.ambiguousSnapshot(name, ids)
            } catch SnapshotError.noSuchSnapshot(let name) {
                throw ServiceError.noSuchSnapshot(name)
            }
            try await service.deleteSnapshot(record.id.uuidString, of: machine, force: force)
            return .snapshotDeleted(record)
        case .undoSession(let machine, let snapshot):
            await progress(JobProgress(message: "Undoing the agent's session on \(host: machine)"))
            return .reverted(try await service.undoAgentSession(of: machine, expecting: snapshot))
        case .signIn(let machine, let locked):
            await progress(JobProgress(message: "Signing in to \(host: machine)"))
            let verification = try await service.signIn(machine, assumingLocked: locked)
            // One that couldn't be read back may have worked, which the person sees.
            guard verification.status != .failed else {
                throw ServiceError.guestAgentUnavailable(FailureReason(verification.evidence))
            }
            return .signedIn(verification)
        case .execute(let machine, let process, let input):
            return .process(try await execute(process, input: input, in: running(machine), job: id, output: write))
        case .run(var run):
            if let image = run.containerImage {
                run.source = try await containerTemplate(
                    of: image, credential: run.registryCredential, making: id, source: run.source)
                (run.containerImage, run.registryCredential) = (nil, nil)
            } else if run.source == nil {
                run.source = try await agentTemplate(making: id)
            }
            let disposable = DisposableRun(service: service, host: host, startTimeout: startTimeout)
            let steps = DisposableRun.Steps(
                begin: { [weak self] step in await self?.begin(step, of: id) },
                problem: { [weak self] problem in await self?.noteProblem(problem, of: id) })
            return .run(try await disposable.perform(run, progress: progress, output: write, steps: steps))
        case .transfer(let transfer):
            return .transfer(
                try await FileTransfers(service: service, host: host)
                    .perform(transfer, in: running(transfer.machine).id, progress: progress))
        case .clipboard(let transfer):
            return .clipboard(try await copyClipboardFiles(transfer, progress: progress))
        case .installApp(let name, let files):
            let machine = try await running(name)
            guard try await service.info(of: machine.id.description).configuration?.operatingSystem == .android else {
                throw ServiceError.invalidGuestRequest("\(machine.name) does not run Android.")
            }
            let note = silenceNote(of: id, machine: machine.name)
            try await service.waitForGuest(machine.id, rule: .exec, note: note)
            let install = AppInstall(host: host) { [service] request in
                try await service.startFollowing(request, in: machine.id, machine: machine.name, note: note)
            }
            return .installedApp(try await install.install(files, in: machine.name, progress: progress))
        case .compactDisk(let machine):
            let message: HostText = "Compacting the disk of \(host: machine)"
            await progress(JobProgress(fraction: 0, message: message))
            // The store reports from its copy's thread; the newest fraction is enough.
            let (fractions, reporter) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            let reporting = Task {
                for await fraction in fractions {
                    await progress(JobProgress(fraction: fraction, message: message))
                }
            }
            defer { reporting.cancel() }
            let compaction = try await service.compactDisk(named: machine, job: id) { reporter.yield($0) }
            reporter.finish()
            await reporting.value
            return .compaction(compaction)
        case .growDisk(let machine, let size):
            return .diskGrowth(try await growDisk(machine, to: size, job: id, progress: progress))
        case .workspacePush(let machine, let request, let replace):
            return .workspace(
                try await service.pushWorkspace(request, to: machine, replace: replace, progress: progress))
        case .workspaceDiff(let machine, let output):
            return .workspaceDiff(try await service.diffWorkspace(of: machine, output: output, progress: progress))
        case .exportDisk(let request):
            return .exported(try await exportDisk(request, job: id, into: media, progress: progress))
        case .moveMachine(let request):
            return .moved(try await moveMachine(request, job: id, progress: progress))
        case .updateFirmware(let machine, let withoutAgent):
            return .firmwareUpdate(
                try await service.updateFirmware(
                    named: machine, withoutAgent: withoutAgent, job: id,
                    progress: { await progress(JobProgress($0)) }))
        case .updateAndroid(let machine, _):
            defer { media?.closeAll() }
            guard let file = media?.file else { throw ServiceError.invalidInput("An Android update takes its zip.") }
            return .machine(
                MachineDetails(
                    try await service.updateAndroid(named: machine, from: file, job: id) {
                        await progress(JobProgress(message: $0))
                    }))
        case .moveImageCache(let request):
            return .imageCacheMoved(try await moveImageCache(request, job: id, progress: progress))
        case .pushTemplate(let request):
            guard let images else { throw ServiceError.invalidInput("This osmatesd pushes no templates.") }
            return .pushed(try await images.push(request, job: id, progress: progress))
        case .pullTemplate(let request):
            guard let images else { throw ServiceError.invalidInput("This osmatesd pulls no templates.") }
            return .pulled(try await images.pull(request, progress: progress))
        case .roam(let request):
            return .roamed(try await roam(request, job: id, progress: progress))
        case .sendMachine(let send):
            guard let moves else { throw ServiceError.invalidInput("This Mac is paired with no Mac to move to.") }
            return .roamed(
                try await service.roam(job: id, machine: send.machine) {
                    try await moves.send(send, as: id, progress: progress) { [weak self] request in
                        guard let self else { throw CancellationError() }
                        return try await self.roaming(request, progress: progress)
                    }
                })
        case .updateMacOS(let machine, let label, let install):
            guard let macOSUpdates else { throw ServiceError.invalidInput("This osmatesd does not update macOS.") }
            return .macOSUpdate(
                try await macOSUpdates.update(
                    machine: machine, label: label, install: install,
                    progress: { await progress(JobProgress($0)) }, output: write))
        }
    }

    private func roam(
        _ request: RoamingRequest, job id: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        let enables = if case .enable = request { true } else { false }
        return try await service.roam(job: id, machine: request.machine, enables: enables) {
            try await self.roaming(request) { [weak self] step in
                await self?.findArrival(of: id, request)
                await progress(step)
            }
        }
    }

    private func roaming(
        _ request: RoamingRequest, progress: @escaping FileTransfers.Progress
    ) async throws -> RoamingMachineStatus {
        guard let roaming else { throw Roaming.noMachines }
        guard case .machine(let status) = try await roaming.roaming(request, progress: progress) else {
            throw ServiceError.invalidInput("A roaming job answers with its machine.")
        }
        return status
    }

    // One that comes here for the first time joins the library while its job runs.
    private func findArrival(of id: JobID, _ request: RoamingRequest) async {
        guard let entry = entries[id], entry.arrives, entry.machine == nil else { return }
        entries[id]?.machine = await subject(of: .roam(request))?.id
    }

    // Only a guest that turns itself off ends this well: nothing here cuts its power, however long it takes.
    private func shutDown(_ machine: VirtualMachineStatus, progress: @escaping FileTransfers.Progress) async throws
        -> VirtualMachineStatus
    {
        await progress(JobProgress(message: "Asking \(host: machine.name) to shut down"))
        try await askToShutDown(machine.id)
        return try await waitUntilOff(machine, within: shutDownTimeout)
    }

    // Windows that installs its updates takes as long as they need.
    private func waitUntilOff(_ machine: VirtualMachineStatus, within limit: Duration) async throws
        -> VirtualMachineStatus
    {
        var deadline = service.now + limit
        while true {
            // One from a spec file, or a throwaway clone, is gone from the listing once it is off.
            guard let status = try await service.virtualMachines().first(where: { $0.id == machine.id }) else {
                var gone = machine
                gone.state = .stopped
                return gone
            }
            if status.state.isFinal { return status }
            if status.shutdownWait?.work == .installingUpdates { deadline = service.now + limit }
            guard service.now < deadline else {
                throw ServiceError.stillOn(machine.name)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // The copy, then its reading back; a cancel leaves the machine where it was (ADR-0159).
    private func moveMachine(
        _ request: MachineMoveRequest, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> MachineMoveResult {
        await progress(JobProgress(fraction: 0, .movingMachine(request.machine, volume: request.volume)))
        let (reports, reporter) = AsyncStream.makeStream(of: MoveProgress.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await report in reports {
                await progress(JobProgress(fraction: report.fraction, Self.activity(of: report)))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.moveMachine(request, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // The copy's bytes, then the reading back's.
    private static func activity(of move: MoveProgress) -> JobActivity {
        move.checked == 0 ? .copied(move.copied, of: move.total) : .checked(move.checked, of: move.total)
    }

    // The copies, then their reading back; a cancel leaves the cache where it was, and moving there again goes on from
    // the copies (ADR-0068).
    private func moveImageCache(
        _ request: ImageCacheMoveRequest, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> ImageCacheMoveResult {
        await progress(JobProgress(fraction: 0, .movingImageCache))
        let (reports, reporter) = AsyncStream.makeStream(of: MoveProgress.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await report in reports {
                await progress(JobProgress(fraction: report.fraction, Self.activity(of: report)))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.moveImageCache(request, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // Its creation's steps are the job's progress while it is made.
    private func agentTemplate(making id: JobID) async throws -> String {
        try await following(id) { [service] steps in
            try await service.agentTemplate(making: id, progress: steps).name
        }
    }

    private func containerTemplate(
        of image: RegistryReference, credential: RegistryCredential?, making id: JobID, source: String?
    ) async throws -> String {
        guard source == nil else { throw ServiceError.sourceAndContainerImage }
        return try await following(id) { [service] steps in
            try await service.containerTemplate(of: image, credential: credential, making: id, progress: steps).name
        }
    }

    // The client's file comes as the job's one handed file, kept open for the job's life (ADR-0147 point 8).
    private func exportDisk(
        _ request: DiskExportRequest, job: JobID, into media: HandedSource?,
        progress: @escaping FileTransfers.Progress
    ) async throws -> DiskExportResult {
        defer { media?.closeAll() }
        guard let destination = media?.file else {
            throw ServiceError.invalidInput("An export writes into one file the client opened.")
        }
        await progress(JobProgress(fraction: 0, .exporting(machine: request.machine, disk: request.disk)))
        let (reads, reporter) = AsyncStream.makeStream(
            of: (UInt64, UInt64).self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await (read, total) in reads {
                let fraction = total == 0 ? 1 : min(1, Double(read) / Double(total))
                await progress(JobProgress(fraction: fraction, .exported(read, of: total)))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.exportDisk(request, into: destination, job: job) {
            reporter.yield(($0, $1))
        }
        reporter.finish()
        await reporting.value
        return result
    }

    // Only a macOS disk's recovery container reports a fraction (ADR-0088).
    private func growDisk(
        _ machine: String, to size: UInt64, job: JobID, progress: @escaping FileTransfers.Progress
    ) async throws -> DiskGrowthResult {
        await progress(JobProgress(.growingDisk(machine: machine)))
        let (fractions, reporter) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let reporting = Task {
            for await fraction in fractions {
                await progress(JobProgress(fraction: fraction, .movingRecoveryContainer))
            }
        }
        defer { reporting.cancel() }
        let result = try await service.growDisk(named: machine, to: size, job: job) { reporter.yield($0) }
        reporter.finish()
        await reporting.value
        return result
    }

    // As the worker copies them on a paste, without its window: through osmatesd and the agent's archive as the user.
    private func copyClipboardFiles(_ transfer: ClipboardFileTransfer, progress: @escaping FileTransfers.Progress)
        async throws -> ClipboardFileCopy
    {
        let machine = try await running(transfer.machine)
        let clipboard = ServiceGuestClipboard(service: service, machine: machine.id, name: machine.name)
        let files = ClipboardFiles(clipboard: clipboard, host: host)
        let report: ClipboardFiles.Progress = { fraction in
            await progress(JobProgress(fraction: fraction, message: "Copying the files"))
        }
        switch transfer.direction {
        case .toGuest:
            return try await files.put(transfer.paths, origin: .host, concealed: false, progress: report).copy
        case .toMac:
            guard let folder = transfer.paths.first, transfer.paths.count == 1 else {
                throw ServiceError.invalidGuestRequest("Name the one folder on this Mac the files go in.")
            }
            let state = try await clipboard.state()
            if let reason = state.withholding {
                throw ServiceError.clipboardWithheld(reason)
            }
            return try await files.copyToMac(state, into: folder, progress: report)
        }
    }

    // Each step the creation reports is the job's progress in turn, none sampled away, and joins the job's steps; the
    // last stays the job's progress until the job ends.
    private func following<Made: Sendable>(
        _ id: JobID, _ creation: (@escaping VirtualMachineSupervisor.CreationProgress) async throws -> Made
    ) async throws -> Made {
        let (updates, reporter) = AsyncStream.makeStream(of: JobProgress.self, bufferingPolicy: .unbounded)
        let applying = Task {
            for await update in updates {
                setProgress(update, of: id)
                if let step = update.step, entries[id]?.status.state == .running {
                    entries[id]?.status.note(step)
                }
            }
        }
        let made: Result<Made, any Error>
        do {
            made = .success(try await creation { reporter.yield($0) })
        } catch {
            made = .failure(error)
        }
        reporter.finish()
        await applying.value
        return try made.get()
    }

    // MARK: - Updates (ADR-0093)

    // The jobs an update waits for or cancels; a creation's are the creation's, which the plan lists apart.
    public func runningJobs() -> [JobStatus] {
        entries.values.map(\.status).filter { status in
            status.state == .running && status.kind != .createMachine && status.kind != .resumeCreation
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    // An MCP client reads a task's result at its next poll.
    public func hasUnreadEnded(within grace: Duration) -> Bool {
        let now = SuspendingClock.now
        return entries.values.contains { entry in
            guard let finished = entry.finishedAt, !entry.isRead else { return false }
            return now - finished < grace
        }
    }

    // A restarted osmatesd goes on with the downloads its predecessor left, each as a job.
    public func resumeCreations() async {
        for name in await service.resumableCreations() {
            _ = try? await startJob(.resumeCreation(name), media: nil)
        }
    }

    // A move that osmatesd's end cut goes on as the same job, or its machine stays on no Mac.
    public func resumeMoves() async {
        for move in await moves?.unfinished() ?? [] where entries[move.job] == nil {
            let request = JobRequest.sendMachine(move.send)
            begin(
                request, on: await subject(of: request), as: move.job, createdAt: move.createdAt, media: nil)
        }
    }

    // With the machine it is about, for clients that name machines by ID alone.
    public func tracked(_ id: JobID) -> JobChange? {
        entries[id].map(Self.change)
    }

    public func trackedJobs() async -> [JobChange] {
        await prune()
        return entries.values.map(Self.change)
    }

    private static func change(_ entry: Entry) -> JobChange {
        JobChange(entry.status, machine: entry.machine, arrives: entry.arrives)
    }

    enum Start {
        case started(JobStatus)
        case busy(JobChange)
    }

    // A device's, for which a machine has one job at a time. Nothing waits between the look at the others and the new
    // entry, so that of two orders at once one starts.
    func startAlone(_ request: JobRequest, on machine: VirtualMachineID) async throws -> Start {
        try await gate.allowJob()
        await prune()
        let held = entries.values.first { entry in
            entry.machine == machine && !entry.status.state.isFinal && ServedJob.Kind(entry.status.kind) != nil
        }
        if let held { return .busy(Self.change(held)) }
        return .started(begin(request, on: Subject(id: machine), as: JobID(), createdAt: .now, media: nil))
    }

    // One that ended before its caller got an answer, which then is its failure.
    func forget(_ id: JobID) async {
        guard entries[id]?.status.state.isFinal == true else { return }
        entries[id] = nil
        await output.remove(id)
    }

    // A machine that waits in line reports its wait as the progress, and its time to start counts from its launch;
    // a cancel takes it out of the line (ADR-0104, ADR-0164).
    private func start(
        _ name: String, readiness: MachineReadiness, options: StartOptions, progress: @escaping FileTransfers.Progress
    ) async throws -> JobResult {
        await progress(JobProgress(message: "Starting \(host: name)"))
        let earlier = try? await service.events(after: nil, of: name, waiting: .zero).last?.sequence
        let started = try await service.startMachine(named: name, options: options)
        return try await followStart(started, readiness: readiness, earlier: earlier, progress: progress)
    }

    private func followStart(
        _ started: VirtualMachineStatus, readiness: MachineReadiness, earlier: UInt64?,
        progress: @escaping FileTransfers.Progress
    ) async throws -> JobResult {
        let name = started.name
        var status = started
        status = try await Self.waitWhileStarting(status, within: startTimeout, in: service) { status in
            await progress(JobProgress(message: status.startWait?.text ?? "Starting \(host: name)"))
        }
        guard status.state == .running else {
            throw ServiceFailure(explanation: Self.notStarted(status))
        }
        guard readiness == .agent else { return .started(status, guest: nil, readiness: nil) }
        let waiting: HostText = "Waiting for the guest agent of \(host: name)"
        await progress(JobProgress(message: waiting))
        let drivers = Task { await Self.followDrivers(of: name, after: earlier, in: service, progress: progress) }
        defer { drivers.cancel() }
        let guest: ReadyGuest
        do {
            guest = try await service.readyGuest(status.id, timeout: startTimeout) { silence in
                await progress(JobProgress(message: silence.map { "\(waiting): \($0)" } ?? waiting))
            }
        } catch let error as ServiceError {
            guard case .guestAgentUnavailable = error else { throw error }
            throw await service.agentWaitEnded(status.id, error)
        }
        return .started(status, guest: guest.info, readiness: guest.readiness)
    }

    // The agent serves once the app's Windows drivers are in, which the start's progress says (ADR-0114).
    private static func followDrivers(
        of name: String, after earlier: UInt64?, in service: VirtualMachineSupervisor,
        progress: @escaping FileTransfers.Progress
    ) async {
        var after = earlier
        while !Task.isCancelled {
            guard let found = try? await service.events(after: after, of: name, waiting: .seconds(30)) else { return }
            for event in found {
                after = event.sequence
                switch event.kind {
                case .windowsDriversInstalling(let set, let snapshot):
                    await progress(
                        JobProgress(
                            message: "Installing Windows drivers \(host: set) after snapshot \"\(host: snapshot)\""))
                case .windowsDriversInstalled, .windowsDriversNotInstalled:
                    await progress(JobProgress(message: event.kind.text))
                    return
                default:
                    break
                }
            }
        }
    }

    // The limit counts on osmatesd's clock from the worker's launch; a start the line puts back waits again without a
    // limit.
    static func waitWhileStarting(
        _ started: VirtualMachineStatus, within limit: Duration, in service: VirtualMachineSupervisor,
        noting: (VirtualMachineStatus) async -> Void
    ) async throws -> VirtualMachineStatus {
        var status = started
        var deadline: SuspendingClock.Instant?
        var shown = status.startWait
        if shown != nil {
            await noting(status)
        }
        do {
            while status.state == .starting {
                if status.startWait != nil {
                    deadline = nil
                } else if deadline == nil, await service.hasLaunched(status.id) {
                    deadline = service.now + limit
                }
                if let deadline, service.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(250))
                if let listed = try await service.virtualMachines().first(where: { $0.id == started.id }) {
                    status = listed
                } else {
                    status = try await ended(status, in: service)
                }
                if status.startWait != shown {
                    shown = status.startWait
                    await noting(status)
                }
            }
        } catch is CancellationError {
            await service.cancelStartWait(of: started.id)
            throw CancellationError()
        }
        return status
    }

    // osmatesd deletes a temporary machine that ended at once, which its last state event still tells.
    private static func ended(_ status: VirtualMachineStatus, in service: VirtualMachineSupervisor) async throws
        -> VirtualMachineStatus
    {
        let events = try await service.events(after: nil, of: status.id.description, waiting: .zero)
        for event in events.reversed() {
            guard case .state(let state, let detail) = event.kind else { continue }
            var ended = status
            ended.state = state
            ended.detail = detail
            return ended
        }
        return status
    }

    // Why a start did not reach running, as osmatesd recorded it.
    static func notStarted(_ status: VirtualMachineStatus) -> Explanation {
        status.failure ?? Explanation(.notRunning(machine: status.name, status.state, detail: status.detail))
    }

    private func listed(_ machine: String) async throws -> VirtualMachineStatus {
        guard let found = MachineReference(machine).resolve(try await service.virtualMachines()) else {
            throw ServiceError.noSuchMachine(machine)
        }
        return found
    }

    private func running(_ machine: String) async throws -> VirtualMachineStatus {
        let machines = try await service.virtualMachines()
        if let found = MachineReference(machine).resolve(machines.filter { !$0.state.isFinal }) { return found }
        guard let stopped = MachineReference(machine).resolve(machines) else {
            throw ServiceError.noSuchMachine(machine)
        }
        throw ServiceError.machineNotRunning(stopped.name)
    }

    // The program starts once the agent answers, a starting machine's included, and is followed through a silent
    // agent; only a cancel kills it (ADR-0071).
    private func execute(
        _ request: GuestProcessRequest, input: Data?, in machine: VirtualMachineStatus, job: JobID,
        output: @escaping DisposableRun.Output
    ) async throws -> GuestProcessState {
        let note = silenceNote(of: job, machine: machine.name)
        try await service.waitForGuest(machine.id, rule: .exec, note: note)
        let channel = try await service.startFollowing(request, in: machine.id, machine: machine.name, note: note)
        let exit = try await channel.killingOnCancel {
            // Nobody can feed a job later, so a program that reads its input gets what there is and its end.
            async let feeding: Void = Self.feed(request.takesInput ? input ?? Data() : nil, to: channel)
            async let errors: Void = channel.receiveOutput(.standardError) { try await output(.standardError, $0) }
            try await channel.receiveOutput(.standardOutput) { try await output(.standardOutput, $0) }
            _ = try await (feeding, errors)
            return try await channel.waitForExit()
        }
        await channel.releaseWhenAnswered()
        return exit
    }

    private static func feed(_ input: Data?, to channel: FollowedProcess) async throws {
        guard let input else { return }
        var pending: Data? = input
        try await channel.sendInput {
            defer { pending = nil }
            return pending
        }
    }
}

extension JobQueue: JobService {
    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        do {
            try request.checkOffered(android: offersAndroid)
        } catch {
            media?.closeAll()
            throw error
        }
        try await gate.allowJob()
        // macOS Recovery runs no guest agent (ADR-0237).
        if case .startMachine(let name, .agent, let options) = request, options.inRecovery {
            throw ServiceError.recoveryRefused(machine: name, .waitsForAgent)
        }
        if case .roam(let roaming) = request, !JobRequest.isRoamingJob(roaming) {
            throw ServiceError.invalidInput(
                "Only an enable, a checkpoint, a park, a move here or a disable runs as a job.")
        }
        switch request {
        case .createMachine, .resumeCreation: break
        // The file a disk is written into, which the client opened (ADR-0147 point 8).
        case .exportDisk:
            guard media?.file != nil else {
                media?.closeAll()
                throw ServiceError.invalidInput("An export writes into one file the client opened.")
            }
        case .updateAndroid:
            guard media?.file != nil else {
                media?.closeAll()
                throw ServiceError.invalidInput("An Android update takes its zip.")
            }
        default:
            guard media == nil else { throw ServiceError.invalidInput("Only a creation takes an installation file.") }
        }
        if let media {
            do {
                _ = try media.checked()
            } catch {
                media.closeAll()
                throw ServiceError.importRefused(error)
            }
        }
        await prune()
        return begin(request, on: await subject(of: request), as: JobID(), createdAt: .now, media: media)
    }

    @discardableResult
    private func begin(
        _ request: JobRequest, on machine: Subject?, as id: JobID, createdAt: Date, media: HandedSource?
    ) -> JobStatus {
        // The app asks by identifier, and people read the job.
        let name = machine?.name ?? request.machine
        let status = JobStatus(
            id: id, kind: request.kind, summary: request.summary(of: name), machine: name, createdAt: createdAt)
        let ticket = AuditContext.ticket
        // Kept before the job's task starts, which a fast job can end first.
        entries[id] = Entry(status: status, ticket: ticket, machine: machine?.id)
        if case .roam(.moveHere) = request { entries[id]?.arrives = true }
        entries[id]?.task = Task { await execute(id, request, media: media) }
        tellFollower(id)
        return status
    }

    private func subject(of request: JobRequest) async -> Subject? {
        switch request {
        case .createMachine, .moveImageCache, .pullTemplate: return nil
        case .resumeCreation(let name): return Subject(id: nil, name: await found(name)?.name)
        case .cloneMachine(let clone):
            guard let source = clone.source else { return nil }
            return Subject(id: await found(source)?.id, name: nil)
        default: return await found(request.machine)
        }
    }

    private func found(_ name: String) async -> Subject? {
        guard !name.isEmpty else { return nil }
        if let status = try? await listed(name) { return Subject(id: status.id, name: status.name) }
        guard let library = try? await service.library(includingSpace: false) else { return nil }
        // A creation is no machine yet, and has no events of its own.
        if let creation = library.creations.map(\.creation).first(where: { $0.id.description == name }) {
            return Subject(id: nil, name: creation.name)
        }
        return library.machines
            .first { $0.configuration?.roaming?.roamingID == name }
            .map { Subject(id: $0.id, name: $0.status.name) }
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        guard wait >= .zero, wait <= Self.maximumWait else {
            throw ServiceError.invalidInput("A wait for a job lasts at most \(Self.maximumWait).")
        }
        let deadline = service.now + wait
        while true {
            guard let status = entries[id]?.status else { throw ServiceError.noSuchJob(id.description) }
            if status.state.isFinal {
                entries[id]?.isRead = true
                return status
            }
            if service.now >= deadline {
                return status
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        guard (1...GuestProcessLimits.maximumChunk).contains(length), wait >= .zero, wait <= Self.maximumWait else {
            throw ServiceError.invalidInput(
                "Read 1 to \(GuestProcessLimits.maximumChunk) bytes, waiting at most \(Self.maximumWait).")
        }
        let deadline = service.now + wait
        while true {
            guard let status = entries[id]?.status else { throw ServiceError.noSuchJob(id.description) }
            let total = status.output[stream] ?? 0
            guard offset <= total else {
                throw ServiceError.invalidInput("The job has written \(total) bytes there, not \(offset).")
            }
            if offset < total || status.state.isFinal || service.now >= deadline {
                let data =
                    offset < total
                    ? try await output.read(
                        stream, of: id, at: offset, length: Int(min(UInt64(length), total - offset)))
                    : Data()
                let isEnd = status.state.isFinal && offset + UInt64(data.count) == total
                if isEnd {
                    entries[id]?.isRead = true
                }
                return GuestOutputChunk(data: data, offset: offset, isEnd: isEnd)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func cancelJob(_ id: JobID) async throws {
        guard let entry = entries[id] else { throw ServiceError.noSuchJob(id.description) }
        entry.task?.cancel()
    }

    public func jobs() async throws -> [JobStatus] {
        await prune()
        return entries.values.map(\.status).sorted { $0.createdAt < $1.createdAt }
    }
}
