import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Container sandboxes for programs that speak no MCP, through a token's agent session and osmatesd's own gate (ADR-0304).
@Suite(.timeLimit(.minutes(1))) struct SandboxesTests {
    let world = AgentWorld()
    let sandboxes: Sandboxes
    static let image = "python:3.12-slim"

    init() {
        let clock = world.clock
        sandboxes = Sandboxes(now: { clock.now })
    }

    struct Link: RemoteSessionLink {
        let session: RemoteAgentSession
        let service: any VirtualMachineService
        let jobs: any JobService
        let access: (any AgentAccessService)?
        let policy: (any ManagedPolicySource)? = nil
        var key: String { session.credential.clientKey }

        func end() async {}
        func close() async {}
    }

    // A token's session; `jobs` takes the gate's place between them.
    func link(
        named name: String = "ci", jobs: (any JobService) -> any JobService = { $0 }
    ) async throws -> Link {
        let (id, credential) = (RemoteSessionID(), RemoteCredentialID.token(RemoteTokenID()))
        let agent = try await world.access.openRemoteSession(
            id, client: AgentClient(key: credential.clientKey, kind: .remote, name: name), profile: .full,
            transport: .http, origin: RemoteOrigin(address: "127.0.0.1:52144", era: .modern), reportedName: nil)
        let gate = world.gate(agent)
        return Link(
            session: RemoteAgentSession(id: id, credential: credential, profile: .full, era: .modern, opened: 1),
            service: gate, jobs: jobs(gate), access: gate)
    }

    @discardableResult
    func template() async throws -> MachineConfiguration {
        var machine = try await world.machine("python-3-12-slim")
        machine.source = ImageSource(
            image: MachineTemplate.containerID,
            location: ContainerTemplate.location(of: try RegistryReference(parsing: Self.image)),
            container: ContainerDefaults(environment: ["PATH=/usr/bin", "LANG=C"], user: "1000:1000", folder: "/app"))
        try await world.store.update(machine)
        return try await world.supervisor.template(of: machine.name)
    }

    // The person's yes, given before.
    func allow(_ link: Link) async throws {
        try await world.grant(.newMachines, to: link.key, for: .always)
        try await world.allowUse("python-3-12-slim", to: link.key, for: .always)
    }

    func creation(
        named name: String? = "py", key: String? = nil, body: String = "a", environment: [String: String] = [:],
        cpuCount: Int? = nil, memorySize: UInt64? = nil, egress: EgressPolicy? = nil,
        timeout: Duration? = nil
    ) throws -> SandboxCreation {
        let record = SandboxRecord(
            labels: ["team": "web"],
            request: key.map { SandboxRequestKey(key: $0, digest: OCIDigest.of(Data(body.utf8))) },
            environment: environment)
        return SandboxCreation(
            image: try RegistryReference(parsing: Self.image), name: name,
            request: SandboxRequest(record: record, cpuCount: cpuCount, memorySize: memorySize), egress: egress,
            timeout: timeout)
    }

    // Each worker launched meanwhile checks in, its machine runs unless it `hangs`, and a power-off ends both.
    func serving<Result>(
        _ guest: FakeGuestAgent = FakeGuestAgent(), hangs: Bool = false, _ body: () async throws -> Result
    ) async throws -> Result {
        let (launcher, supervisor) = (world.launcher, world.supervisor)
        let serving = Task {
            var served = 0
            while true {
                let launched = launcher.launched
                for id in launched.dropFirst(served) {
                    let worker = launcher.nextWorker
                    launcher.nextWorker += 1
                    let control = FakeMachineControl(guest: guest)
                    control.onPowerOff = {
                        Task {
                            try? await supervisor.report(.stopped, detail: nil, for: id)
                            launcher.exit(worker)
                        }
                    }
                    _ = try await supervisor.checkIn(id, worker: worker, control: control)
                    if !hangs { try await supervisor.report(.running, detail: nil, for: id) }
                }
                served = launched.count
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { serving.cancel() }
        return try await body()
    }

    func state(_ id: UUID, _ link: Link) async throws -> Sandbox.State? {
        try await sandboxes.sandboxes(for: link).first { $0.id == id }?.state
    }

    // The sandbox once it is in `state`, nil for one that is gone, or as it is after the limit.
    func wait(
        for id: UUID, _ state: Sandbox.State?, upTo limit: Duration = .seconds(15), _ link: Link
    ) async throws -> Sandbox? {
        try await sandboxes.wait(for: [id], upTo: limit, for: link) { $0.contains { $0?.state == state } }.first
    }

    func running(_ creation: SandboxCreation, _ link: Link) async throws -> Sandbox {
        let made = try await sandboxes.create(creation, for: link)
        let reached = try #require(try await wait(for: made.id, .running, link))
        try #require(reached.state == .running)
        return reached
    }

    // The library without the image's template.
    func machines() async throws -> [String] {
        try await world.supervisor.library.machines().filter { $0.templateSince == nil }.map(\.name)
    }

    func openQuestion() async throws -> ApprovalRequest {
        var found: ApprovalRequest?
        try await eventually {
            found = try await world.access.approvals(after: nil, waiting: .zero).last { $0.state == .pending }
            return found != nil
        }
        return try #require(found)
    }

    // Until the sandbox waits for no answer, each question gets a yes for the session.
    func allowEach(for id: UUID, _ link: Link) async throws -> Int {
        var answered = 0
        try await eventually {
            guard try await state(id, link) == .waiting else { return answered > 0 }
            let asked = try await world.access.approvals(after: nil, waiting: .zero)
            for question in asked where question.state == .pending {
                try await world.access.answer(question.id, with: .allow(.session))
                answered += 1
            }
            return false
        }
        return answered
    }

    // MARK: - Making one

    @Test func aSandboxIsATemporaryMachineOfTheImageWithWhatWasAskedFor() async throws {
        let template = try await template()
        let link = try await link()
        try await allow(link)

        let sandbox = try await serving {
            let asked = try creation(environment: ["TOKEN": "s3"], cpuCount: 3, memorySize: 3 << 30)
            let first = try await sandboxes.create(asked, for: link)
            #expect(first.id == asked.request.record.id && first.state == .preparing && first.machine == nil)
            return try #require(try await wait(for: first.id, .running, link))
        }

        #expect(sandbox.state == .running)
        #expect(sandbox.name == "py" && sandbox.labels == ["team": "web"] && sandbox.image.hasSuffix(Self.image))
        #expect(sandbox.cpuCount == 3 && sandbox.memorySize == 3 << 30 && sandbox.stopsAfterIdle == 15)
        #expect(sandbox.user == "1000:1000" && sandbox.folder == "/app")
        let machine = try #require(try await world.supervisor.library.machines().first { $0.id == sandbox.machine })
        #expect(machine.origin?.machine == template.id && machine.isEphemeral && machine.preset == .agentSandbox)
        #expect(machine.creator == link.key && machine.sandbox?.environment == ["TOKEN": "s3"])
        #expect(machine.cpuCount == 3 && machine.memorySize == 3 << 30)
        #expect(try await world.access.approvals(after: nil, waiting: .zero).isEmpty)
    }

    @Test func withoutANameASandboxGetsOneOfItsOwn() async throws {
        try await template()
        let link = try await link(jobs: { HeldJobStarts($0) })

        let first = try await sandboxes.create(creation(named: nil), for: link)
        let second = try await sandboxes.create(creation(named: nil), for: link)

        #expect(first.name.hasPrefix("sandbox-") && first.name != second.name)
    }

    @Test func aSandboxWaitsForThePersonAndThenRuns() async throws {
        try await template()
        let link = try await link()

        try await serving {
            let made = try await sandboxes.create(creation(), for: link)
            try await eventually { try await state(made.id, link) == .waiting }
            #expect(try await machines().isEmpty, "nothing is made before the yes")
            #expect(try await allowEach(for: made.id, link) >= 1)
            #expect(try await wait(for: made.id, .running, link)?.state == .running)
        }
    }

    @Test func aNoIsTheSandboxsFailure() async throws {
        try await template()
        let link = try await link()
        let made = try await sandboxes.create(creation(), for: link)

        try await world.access.answer(openQuestion().id, with: .deny)

        try await eventually {
            if case .failed = try await state(made.id, link) { true } else { false }
        }
        #expect(try await machines().isEmpty)
        try await sandboxes.delete(made.id, for: link)
        #expect(try await sandboxes.sandboxes(for: link).isEmpty)
    }

    @Test func aQuestionNobodyAnswersFailsTheSandboxAndIsAskedOnce() async throws {
        try await template()
        let link = try await link()
        let made = try await sandboxes.create(creation(), for: link)
        let question = try await openQuestion()

        world.clock.advance(minutes: 11)

        try await eventually {
            if case .failed = try await state(made.id, link) { true } else { false }
        }
        #expect(try await world.access.approvals(after: nil, waiting: .zero).allSatisfy { $0.id == question.id })
        #expect(try await machines().isEmpty)
    }

    @Test func aMachineThatCannotStartFailsWithItsReasonAndGoes() async throws {
        try await template()
        let link = try await link()
        try await allow(link)
        world.launcher.fail(with: ServiceError.invalidInput("no worker today"))

        let made = try await sandboxes.create(creation(), for: link)

        var reason: Explanation?
        try await eventually {
            guard case .failed(let explanation)? = try await state(made.id, link) else { return false }
            reason = explanation
            return true
        }
        #expect(reason?.description.contains("no worker today") == true, "\(String(describing: reason))")
        try await eventually { try await machines().isEmpty }
    }

    @Test func oneNotRunningInItsTimeFailsAndItsMachineGoes() async throws {
        try await template()
        let link = try await link()
        try await allow(link)

        try await serving(hangs: true) {
            let made = try await sandboxes.create(creation(timeout: .seconds(2)), for: link)
            let late = Explanation(problem: "It was not running in the time it had.")
            #expect(try await wait(for: made.id, .failed(late), link)?.state == .failed(late))
            try await eventually { try await machines().isEmpty }
            #expect(try await state(made.id, link) == .failed(late), "it stays readable")
        }
    }

    @Test func aWiderNetworkThanTheSandboxsIsRefused() async throws {
        try await template()
        let link = try await link()
        try await allow(link)
        let made = try await sandboxes.create(creation(egress: .open), for: link)

        try await eventually {
            if case .failed = try await state(made.id, link) { true } else { false }
        }
        #expect(try await machines().isEmpty)
    }

    // MARK: - Asked twice

    @Test func oneKeyIsOneSandbox() async throws {
        try await template()
        let link = try await link()
        try await allow(link)

        try await serving {
            async let first = sandboxes.create(creation(key: "k"), for: link)
            async let second = sandboxes.create(creation(key: "k"), for: link)
            let id = try await first.id
            #expect(try await second.id == id)
            await #expect(throws: SandboxError.keyReused(id)) {
                try await sandboxes.create(creation(key: "k", body: "b"), for: link)
            }

            _ = try await wait(for: id, .running, link)
            // From the library now, as after a restart of the helper.
            let clock = world.clock
            let restarted = Sandboxes(now: { clock.now })
            #expect(try await restarted.create(creation(key: "k"), for: link).id == id)
            await #expect(throws: SandboxError.keyReused(id)) {
                try await restarted.create(creation(key: "k", body: "b"), for: link)
            }
        }
        #expect(try await machines() == ["py"])
    }

    // As one whose maker ended between its clone and its start.
    @Test func aKeyWhoseMachineIsOffMakesAnotherSandbox() async throws {
        try await template()
        let link = try await link()
        try await allow(link)
        let first = try creation(key: "k")
        let clone = try await link.jobs.startJob(
            .cloneMachine(
                CloneRequest(
                    source: nil, name: "py", isEphemeral: true, preset: .agentSandbox, containerImage: first.image,
                    sandbox: first.request)))
        try await eventually { try await link.jobs.job(clone.id, waiting: .zero).state == .succeeded }
        #expect(try await state(first.request.record.id, link) == .stopped)

        try await serving {
            await #expect(throws: SandboxError.keyReused(first.request.record.id)) {
                try await sandboxes.create(creation(key: "k", body: "b"), for: link)
            }
            let second = try creation(key: "k")
            let sandbox = try await running(second, link)
            #expect(sandbox.id == second.request.record.id)
            #expect(try await sandboxes.sandboxes(for: link).map(\.id) == [sandbox.id])
        }
        #expect(try await machines() == ["py"])
    }

    // MARK: - Deleting

    @Test func deletingOneThatWaitsMakesNothing() async throws {
        try await template()
        let link = try await link()
        let made = try await sandboxes.create(creation(), for: link)
        _ = try await openQuestion()

        try await sandboxes.delete(made.id, for: link)

        try await eventually { try await sandboxes.sandboxes(for: link).isEmpty }
        #expect(try await machines().isEmpty)
    }

    // The clone may be made as its job is cancelled.
    @Test func deletingOneBeingMadeLeavesNoMachine() async throws {
        try await template()
        let held = Locked<HeldJobStarts?>(nil)
        let link = try await link(jobs: { gate in
            let jobs = HeldJobStarts(gate)
            held.withLock { $0 = jobs }
            return jobs
        })
        try await allow(link)
        let jobs = try #require(held.withLock { $0 })
        try await serving {
            let made = try await sandboxes.create(creation(), for: link)
            try await eventually { await jobs.waiting == 1 }

            try await sandboxes.delete(made.id, for: link)
            #expect(try await state(made.id, link) == .stopping)
            await jobs.release()

            try await eventually { try await sandboxes.sandboxes(for: link).isEmpty }
            try await eventually { try await machines().isEmpty }
        }
    }

    @Test func deletingARunningOneTurnsItOffAndRemovesIt() async throws {
        try await template()
        let link = try await link()
        try await allow(link)

        try await serving {
            let sandbox = try await running(creation(), link)
            try await sandboxes.delete(sandbox.id, for: link)
            #expect(try await wait(for: sandbox.id, nil, link) == nil)
        }
        #expect(try await machines().isEmpty)
    }

    // MARK: - Whose it is

    @Test func aTokenReachesOnlyItsOwnSandboxes() async throws {
        try await template()
        let (link, other) = (try await link(), try await link(named: "cd"))
        try await allow(link)

        try await serving {
            let sandbox = try await running(creation(), link)
            let job = try await sandboxes.execute(GuestProcessRequest(["id"]), in: sandbox.id, for: link)

            #expect(try await sandboxes.sandboxes(for: other).isEmpty)
            let unknown = SandboxError.noSuchSandbox(sandbox.id)
            await #expect(throws: unknown) { try await sandboxes.sandbox(sandbox.id, for: other) }
            await #expect(throws: unknown) { try await sandboxes.delete(sandbox.id, for: other) }
            await #expect(throws: unknown) {
                try await sandboxes.execute(GuestProcessRequest(["id"]), in: sandbox.id, for: other)
            }
            await #expect(throws: unknown) { try await sandboxes.process(job.id, in: sandbox.id, for: other) }
            await #expect(throws: unknown) { try await sandboxes.running(sandbox.id, other) }
            #expect(try await state(sandbox.id, link) == .running)
        }
    }

    // MARK: - Programs

    @Test func aProgramHasTheSandboxsSettingsAndItsOutputStaysApart() async throws {
        try await template()
        let link = try await link()
        try await allow(link)
        let guest = FakeGuestAgent { _ in
            GuestCommandResult(exitCode: 3, standardOutput: Data("out\n".utf8), standardError: Data("no\n".utf8))
        }

        try await serving(guest) {
            let sandbox = try await running(creation(environment: ["TOKEN": "s3", "LANG": "vi"]), link)
            let job = try await sandboxes.execute(
                GuestProcessRequest(["/bin/sh", "-c", "make"], environment: ["ONE": "1"]), in: sandbox.id, for: link)
            var status = job
            try await eventually {
                status = try await sandboxes.process(job.id, in: sandbox.id, for: link)
                return status.state.isFinal
            }
            guard case .process(let ended)? = status.result else {
                Issue.record("The program ended \(status.state).")
                return
            }
            #expect(ended.exitCode == 3)
            let command = try #require(guest.commands.first { $0.arguments == ["/bin/sh", "-c", "make"] })
            #expect(command.environment == ["PATH": "/usr/bin", "LANG": "vi", "TOKEN": "s3", "ONE": "1"])
            #expect(command.user == "1000:1000" && command.workingDirectory == "/app")

            let (_, all) = try await sandboxes.output(
                of: job.id, in: sandbox.id, from: [:], limit: 1024, waiting: .zero, for: link)
            #expect(all[.standardOutput]?.data == Data("out\n".utf8) && all[.standardOutput]?.isEnd == true)
            #expect(all[.standardError]?.data == Data("no\n".utf8))
            let (_, rest) = try await sandboxes.output(
                of: job.id, in: sandbox.id, from: [.standardOutput: 1, .standardError: 3], limit: 2, waiting: .zero,
                for: link)
            #expect(rest[.standardOutput]?.data == Data("ut".utf8) && rest[.standardError]?.data.isEmpty == true)
        }
    }

    @Test func aCancelledProgramEndsAndAnUnknownOneIsRefused() async throws {
        try await template()
        let link = try await link()
        try await allow(link)
        let guest = FakeGuestAgent()
        guest.endless = ["sleep"]

        try await serving(guest) {
            let sandbox = try await running(creation(), link)
            let job = try await sandboxes.execute(GuestProcessRequest(["sleep", "9"]), in: sandbox.id, for: link)
            #expect(try await sandboxes.process(job.id, in: sandbox.id, for: link).state == .running)

            try await sandboxes.cancel(job.id, in: sandbox.id, for: link)
            try await eventually { try await sandboxes.process(job.id, in: sandbox.id, for: link).state == .cancelled }

            let unknown = JobID()
            await #expect(throws: SandboxError.noSuchProcess(unknown.description)) {
                try await sandboxes.process(unknown, in: sandbox.id, for: link)
            }
        }
    }

    @Test func aSandboxThatDoesNotRunTakesNoProgram() async throws {
        try await template()
        let link = try await link(jobs: { HeldJobStarts($0) })
        let made = try await sandboxes.create(creation(), for: link)

        let waiting = try await sandboxes.sandbox(made.id, for: link)
        await #expect(throws: SandboxError.notRunning(waiting)) {
            try await sandboxes.execute(GuestProcessRequest(["id"]), in: made.id, for: link)
        }
    }

    @Test func aWaitEndsAtItsLimitWithWhatThereIs() async throws {
        try await template()
        let link = try await link(jobs: { HeldJobStarts($0) })
        let made = try await sandboxes.create(creation(), for: link)

        #expect(try await wait(for: made.id, .running, upTo: .zero, link)?.state == .preparing)
    }

    // MARK: - Its clone

    @Test func onlyAContainerImagesTemplateGivesASandbox() async throws {
        let machine = try await world.machine("dev")
        _ = try await world.supervisor.template(of: machine.name)
        try await template()
        let sandbox = SandboxRequest(record: SandboxRecord(labels: ["a": "b"]), cpuCount: 1)

        await #expect(throws: ServiceError.invalidInput("Only a container image's template gives such a sandbox.")) {
            try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "x", sandbox: sandbox))
        }
        let clone = try await world.supervisor.cloneMachine(
            CloneRequest(source: "python-3-12-slim", name: "x", sandbox: sandbox))
        #expect(clone.sandbox?.labels == ["a": "b"] && clone.cpuCount == 1 && clone.memorySize == 2 << 30)
        // A copy of it is no sandbox of the program's.
        let copy = try await world.supervisor.clone(CloneRequest(source: "x", name: "y"))
        #expect(copy.sandbox == nil && copy.cpuCount == 1)
        await #expect(throws: ServiceError.self) {
            try await world.supervisor.cloneMachine(
                CloneRequest(
                    source: "python-3-12-slim", name: "z",
                    sandbox: SandboxRequest(record: SandboxRecord(stopsAfterIdle: 1))))
        }
    }
}
