import Foundation
import OSMatesDomain

// What a program asks for: a temporary machine from a container image (ADR-0304).
public struct SandboxCreation: Sendable {
    public var image: RegistryReference
    // Nil gives it one of its own.
    public var name: String?
    public var request: SandboxRequest
    // Nil is the preset's; one that lets more out is refused, as for any agent (ADR-0086).
    public var egress: EgressPolicy?
    public var timeLimitHours: Int?
    // How long it has to be running, the person's answer included. Nil gives it as long as it takes.
    public var timeout: Duration?

    public init(
        image: RegistryReference, name: String? = nil, request: SandboxRequest, egress: EgressPolicy? = nil,
        timeLimitHours: Int? = nil, timeout: Duration? = nil
    ) {
        self.image = image
        self.name = name
        self.request = request
        self.egress = egress
        self.timeLimitHours = timeLimitHours
        self.timeout = timeout
    }
}

public struct Sandbox: Hashable, Sendable, Identifiable {
    public enum State: Hashable, Sendable {
        // The person has yet to allow it.
        case waiting
        case preparing
        case starting
        case running
        case stopping
        case stopped
        case failed(Explanation)
    }

    public var id: UUID
    public var name: String
    public var image: String
    public var labels: [String: String]
    public var state: State
    public var user: String?
    public var folder: String?
    // Zero until its machine is there, unless the request named them.
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskSize: UInt64
    public var stopsAfterIdle: Int?
    public var createdAt: Date
    // Nil until its clone is made.
    public var machine: VirtualMachineID?
}

public enum SandboxError: Error, Hashable, Sendable {
    case noSuchSandbox(UUID)
    case noSuchProcess(String)
    // The key came before with another request.
    case keyReused(UUID)
    case notRunning(Sandbox)
}

// Container sandboxes for programs that speak no MCP. Each call goes through the session of the program's token, so the
// person is asked as for an agent, and a token sees only the sandboxes it made.
public actor Sandboxes {
    private static let poll = Duration.milliseconds(250)
    private static let personPoll = Duration.seconds(5)
    // A failed one stays readable this long, as a finished job does.
    private static let failureRetention = Duration.seconds(15 * 60)
    private static let mostPending = 64

    private struct Pending {
        var owner: String
        var sandbox: Sandbox
        var key: SandboxRequestKey?
        var task: Task<Void, Never>?
        var isLate = false
        var failedAt: ContinuousClock.Instant?
    }

    private var pending: [UUID: Pending] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
    }

    private static func owner(_ link: any RemoteSessionLink) -> String { link.session.credential.clientKey }

    // MARK: - Lifetime

    // Answers at once; the machine is made in the background. A request that came before answers with its sandbox.
    public func create(_ creation: SandboxCreation, for link: any RemoteSessionLink) async throws -> Sandbox {
        try creation.request.record.validate()
        let owner = Self.owner(link)
        prune()
        if let key = creation.request.record.request, let known = try await sandbox(asked: key, for: link) {
            return known
        }
        // The library was read in between: two requests with one key still make one sandbox.
        if let key = creation.request.record.request, let known = try pending(asked: key, of: owner) { return known }
        guard pending.values.count(where: { $0.owner == owner && $0.failedAt == nil }) < Self.mostPending else {
            throw ServiceError.invalidInput("\(Self.mostPending) sandboxes are still being made; wait for one of them.")
        }
        let record = creation.request.record
        let sandbox = Sandbox(
            id: record.id, name: creation.name ?? "sandbox-\(record.id.uuidString.prefix(8).lowercased())",
            image: creation.image.description, labels: record.labels, state: .preparing, user: record.user,
            folder: nil, cpuCount: creation.request.cpuCount ?? 0, memorySize: creation.request.memorySize ?? 0,
            diskSize: 0, stopsAfterIdle: record.stopsAfterIdle, createdAt: now(), machine: nil)
        pending[sandbox.id] = Pending(owner: owner, sandbox: sandbox, key: record.request)
        pending[sandbox.id]?.task = Task { await self.make(creation, named: sandbox.name, id: sandbox.id, link) }
        return sandbox
    }

    public func sandbox(_ id: UUID, for link: any RemoteSessionLink) async throws -> Sandbox {
        guard let found = try await sandboxes(for: link).first(where: { $0.id == id }) else {
            throw SandboxError.noSuchSandbox(id)
        }
        return found
    }

    // Newest first.
    public func sandboxes(for link: any RemoteSessionLink) async throws -> [Sandbox] {
        prune()
        let owner = Self.owner(link)
        let machines = Self.machines(try await link.service.library(), of: owner)
        // Read after the library: what a creation finished meanwhile is in one of the two.
        let making = pending.values.filter { $0.owner == owner }.map(\.sandbox)
        let ids = Set(making.map(\.id))
        return (making + machines.filter { !ids.contains($0.id) }).sorted {
            ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString)
        }
    }

    // Until `isReached` holds for them, in the order asked and nil for one gone; what they are at the deadline.
    public func wait(
        for ids: [UUID], upTo limit: Duration, for link: any RemoteSessionLink,
        until isReached: @Sendable ([Sandbox?]) -> Bool
    ) async throws -> [Sandbox] {
        let deadline = ContinuousClock.now + limit
        while true {
            let all = try await sandboxes(for: link)
            let found = ids.map { id in all.first { $0.id == id } }
            if isReached(found) || ContinuousClock.now >= deadline { return found.compactMap(\.self) }
            try await Task.sleep(for: Self.poll)
        }
    }

    public func delete(_ id: UUID, for link: any RemoteSessionLink) async throws {
        let owner = Self.owner(link)
        if let making = pending[id], making.owner == owner {
            guard let task = making.task, making.failedAt == nil else {
                pending[id] = nil
                return
            }
            // Its task takes back what it made.
            pending[id]?.sandbox.state = .stopping
            task.cancel()
            return
        }
        _ = try await sandbox(id, for: link)
        try await remove(id, of: owner, link)
    }

    // A temporary machine that runs goes by itself once it is off.
    private func remove(_ id: UUID, of owner: String, _ link: any RemoteSessionLink) async throws {
        let listed = try await link.service.library().machines.first {
            $0.configuration?.creator == owner && $0.configuration?.sandbox?.id == id
        }
        guard let status = listed?.status else { return }
        try await allowed(link, id: nil) {
            if status.state.isFinal {
                // By its ID: another may have the name by now, or a second request took it back first.
                do {
                    _ = try await finished(try await link.jobs.startJob(.deleteMachine(status.id.description)), link)
                } catch ServiceError.noSuchMachine {}
            } else {
                _ = try await link.service.stop(
                    status.id, force: true, workspace: .discard, discardingMemory: true)
            }
        }
    }

    // MARK: - Making one

    private func make(_ creation: SandboxCreation, named name: String, id: UUID, _ link: any RemoteSessionLink) async {
        let clone = CloneRequest(
            source: nil, name: name, isEphemeral: true, preset: .agentSandbox, egress: creation.egress,
            agentTerms: AgentMachineTerms(timeLimitHours: creation.timeLimitHours), containerImage: creation.image,
            sandbox: creation.request)
        let timer = creation.timeout.map { limit in
            Task {
                try await Task.sleep(for: limit)
                self.late(id)
            }
        }
        defer { timer?.cancel() }
        do {
            let job = try await allowed(link, id: id) { try await link.jobs.startJob(.cloneMachine(clone)) }
            guard case .machine(let machine) = try await finished(job, link) else { throw CancellationError() }
            show(machine, as: id)
            let start = try await allowed(link, id: id) {
                try await link.jobs.startJob(
                    .startMachine(name: machine.name, readiness: .agent, options: StartOptions(opensWindow: false)))
            }
            _ = try await finished(start, link)
            try Task.checkCancellation()
            pending[id] = nil
        } catch {
            // Not in the cancelled task. A clone that ended as it was cancelled left its machine without saying so.
            await Task { try? await self.remove(id, of: Self.owner(link), link) }.value
            let isLate = pending[id]?.isLate == true
            if Task.isCancelled, !isLate {
                pending[id] = nil
            } else {
                pending[id]?.sandbox.state = .failed(
                    isLate
                        ? Explanation(problem: "It was not running in the time it had.") : Self.explanation(of: error))
                pending[id]?.failedAt = .now
                pending[id]?.task = nil
            }
        }
    }

    private func late(_ id: UUID) {
        guard let making = pending[id], making.sandbox.state != .stopping, making.failedAt == nil else { return }
        pending[id]?.isLate = true
        making.task?.cancel()
    }

    private func show(_ machine: MachineDetails, as id: UUID) {
        guard pending[id]?.sandbox.state != .stopping, var sandbox = pending[id]?.sandbox else { return }
        sandbox = Self.sandbox(machine, state: .starting) ?? sandbox
        pending[id]?.sandbox = sandbox
    }

    // Runs `call` again once the person answered each question it met, for as long as a question stays open. `id` is
    // the sandbox whose state says so.
    private func allowed<Result>(
        _ link: any RemoteSessionLink, id: UUID?, _ call: () async throws -> Result
    ) async throws -> Result {
        let before = id.flatMap { pending[$0]?.sandbox.state }
        var deadline: Date?
        while true {
            do {
                let result = try await call()
                setState(before, of: id)
                return result
            } catch ServiceError.approvalPending(let ticket) {
                guard let access = link.access else { throw ServiceError.approvalPending(ticket) }
                let last = deadline ?? ticket.expiresAt
                deadline = last
                setState(.waiting, of: id)
                var isOver = false
                while !isOver {
                    guard now() < last else { throw Self.unanswered }
                    isOver = try await access.waitForApproval(ticket.id, waiting: Self.personPoll, keepingOpen: false)
                    try Task.checkCancellation()
                }
                // A question that expired is over too, and another would be asked in its place.
                guard now() < last else { throw Self.unanswered }
            }
        }
    }

    private static let unanswered = ServiceFailure(
        explanation: Explanation(problem: "Nobody answered OSMates' question on the Mac in time."))

    private func setState(_ state: Sandbox.State?, of id: UUID?) {
        guard let id, let state, let current = pending[id]?.sandbox.state, current != .stopping else { return }
        pending[id]?.sandbox.state = state
    }

    // A cancelled creation cancels its job and waits for the job to end, so a clone made meanwhile is known.
    private func finished(_ job: JobStatus, _ link: any RemoteSessionLink) async throws -> JobResult {
        var status = job
        var told = false
        while !status.state.isFinal {
            if Task.isCancelled, !told {
                told = true
                await Task { try? await link.jobs.cancelJob(job.id) }.value
            }
            // A wait of its own: a cancelled task's ends at once.
            status = try await Task { try await link.jobs.job(job.id, waiting: .seconds(1)) }.value
        }
        switch status.state {
        case .succeeded: return status.result ?? .deleted(creation: false)
        case .cancelled: throw CancellationError()
        default: throw status.failure ?? ServiceFailure(explanation: Self.explanation(of: CancellationError()))
        }
    }

    private static func explanation(of error: any Error) -> Explanation {
        switch error {
        case let failure as ServiceFailure: failure.explanation
        case let error as ServiceError: error.explanation
        case is CancellationError: Explanation(problem: "The sandbox's creation was cancelled.")
        default: ServiceError.invalidInput(FailureReason(String(describing: error))).explanation
        }
    }

    // MARK: - Programs

    public func execute(
        _ process: GuestProcessRequest, in id: UUID, for link: any RemoteSessionLink
    ) async throws -> JobStatus {
        let name = try await running(id, link).name
        return try await allowed(link, id: nil) {
            try await link.jobs.startJob(.execute(machine: name, process: process, input: nil))
        }
    }

    public func process(
        _ job: JobID, in id: UUID, waiting wait: Duration = .zero, for link: any RemoteSessionLink
    ) async throws -> JobStatus {
        let sandbox = try await sandbox(id, for: link)
        let status: JobStatus
        do {
            status = try await link.jobs.job(job, waiting: wait)
        } catch ServiceError.noSuchJob {
            throw SandboxError.noSuchProcess(job.description)
        }
        guard status.kind == .execute, status.machine == sandbox.name else {
            throw SandboxError.noSuchProcess(job.description)
        }
        return status
    }

    // Up to `limit` bytes of each stream from `offsets`, and the program as it was before they were read; waits for the
    // first when there are none.
    public func output(
        of job: JobID, in id: UUID, from offsets: [GuestOutputStream: UInt64], limit: Int, waiting wait: Duration,
        for link: any RemoteSessionLink
    ) async throws -> (status: JobStatus, chunks: [GuestOutputStream: GuestOutputChunk]) {
        let deadline = ContinuousClock.now + wait
        var status = try await process(job, in: id, for: link)
        while !status.state.isFinal, ContinuousClock.now < deadline,
            !GuestOutputStream.allCases.contains(where: { (status.output[$0] ?? 0) > offsets[$0] ?? 0 })
        {
            try await Task.sleep(for: Self.poll)
            status = try await link.jobs.job(job, waiting: .zero)
        }
        var chunks: [GuestOutputStream: GuestOutputChunk] = [:]
        for stream in GuestOutputStream.allCases {
            chunks[stream] = try await link.jobs.jobOutput(
                job, stream: stream, at: offsets[stream] ?? 0, length: limit, waiting: .zero)
        }
        return (status, chunks)
    }

    public func cancel(_ job: JobID, in id: UUID, for link: any RemoteSessionLink) async throws {
        _ = try await process(job, in: id, for: link)
        try await link.jobs.cancelJob(job)
    }

    // MARK: - Its machine

    // For its files, which the session's service reads and writes.
    public func running(
        _ id: UUID, _ link: any RemoteSessionLink
    ) async throws -> (name: String, machine: VirtualMachineID, sandbox: Sandbox) {
        let sandbox = try await sandbox(id, for: link)
        guard sandbox.state == .running, let machine = sandbox.machine else { throw SandboxError.notRunning(sandbox) }
        return (sandbox.name, machine, sandbox)
    }

    private func sandbox(asked key: SandboxRequestKey, for link: any RemoteSessionLink) async throws -> Sandbox? {
        let owner = Self.owner(link)
        if let known = try pending(asked: key, of: owner) { return known }
        let listed = try await link.service.library().machines.first {
            $0.configuration?.creator == owner && $0.configuration?.sandbox?.request?.key == key.key
        }
        guard let listed, let machine = listed.configuration, let details = machine.sandbox else { return nil }
        guard details.request == key else { throw SandboxError.keyReused(details.id) }
        // Its maker ended between its clone and its start, and a temporary machine that stopped is gone.
        if listed.status.state == .stopped {
            try await remove(details.id, of: owner, link)
            return nil
        }
        return Self.sandbox(machine, state: Self.state(listed.status))
    }

    private func pending(asked key: SandboxRequestKey, of owner: String) throws -> Sandbox? {
        guard let known = pending.values.first(where: { $0.owner == owner && $0.key?.key == key.key }) else {
            return nil
        }
        guard known.key == key else { throw SandboxError.keyReused(known.sandbox.id) }
        return known.sandbox
    }

    private func prune() {
        pending = pending.filter { $0.value.failedAt.map { .now - $0 < Self.failureRetention } ?? true }
    }

    private static func machines(_ library: LibraryListing, of owner: String) -> [Sandbox] {
        library.machines.compactMap { listed in
            guard let machine = listed.configuration, machine.creator == owner else { return nil }
            return sandbox(machine, state: state(listed.status))
        }
    }

    private static func sandbox(_ machine: MachineDetails, state: Sandbox.State) -> Sandbox? {
        guard let details = machine.sandbox else { return nil }
        let image = machine.source?.container
        return Sandbox(
            id: details.id, name: machine.name, image: machine.source?.location ?? "", labels: details.labels,
            state: state, user: details.user ?? image?.user, folder: image?.folder, cpuCount: machine.cpuCount,
            memorySize: machine.memorySize, diskSize: machine.diskSize, stopsAfterIdle: details.stopsAfterIdle,
            createdAt: machine.createdAt, machine: machine.id)
    }

    private static func state(_ status: VirtualMachineStatus) -> Sandbox.State {
        switch status.state {
        case .starting: .starting
        case .running, .paused: .running
        case .stopping: .stopping
        case .stopped, .suspended, .offline: .stopped
        case .failed: .failed(status.failure ?? Explanation(problem: "Its machine failed."))
        }
    }
}
