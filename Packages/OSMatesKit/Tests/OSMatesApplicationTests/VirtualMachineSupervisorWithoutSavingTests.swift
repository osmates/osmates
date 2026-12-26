import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0286: a start without saving changes runs a temporary copy, which every end of the run deletes, and the machine
// it was made from neither runs nor changes.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorWithoutSavingTests {
    let world = UpdateWorld(
        timing: VirtualMachineSupervisor.Timing(
            rejoinGrace: .milliseconds(50), workerExit: .milliseconds(200), quickAnswer: .seconds(2),
            agentHintDelay: .zero))
    let discarding = StartOptions(discardsChanges: true)

    @discardableResult
    func machine(
        _ name: String, _ system: GuestOperatingSystem = .linux,
        _ change: (inout MachineConfiguration) -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"),
            lastBuild: FakeInstalledApp.a)
        change(&machine)
        try await world.store.update(machine)
        return machine
    }

    // The copy of "dev", running in worker 8.
    func runningCopy(of name: String = "dev", control: FakeMachineControl = FakeMachineControl()) async throws
        -> MachineConfiguration
    {
        let started = try await world.supervisor.startMachine(named: name, options: discarding)
        _ = try await world.supervisor.checkIn(started.id, worker: 8, control: control)
        try await world.supervisor.report(.running, detail: nil, for: started.id)
        return try #require(await world.store.configurations[started.id])
    }

    func refusal(_ name: String, _ options: StartOptions? = nil) async -> ServiceError? {
        do {
            _ = try await world.supervisor.startMachine(named: name, options: options ?? discarding)
            return nil
        } catch {
            return error as? ServiceError
        }
    }

    func names() async throws -> [String] {
        try await world.supervisor.virtualMachines().map(\.name).sorted()
    }

    func isGone(_ copy: MachineConfiguration) async throws {
        try await eventually { await world.store.configurations[copy.id] == nil }
    }

    @Test func aTemporaryCopyRunsInItsPlace() async throws {
        let dev = try await machine("dev")

        let started = try await world.supervisor.startMachine(named: "dev", options: discarding)

        #expect(started.name == "dev copy" && started.state == .starting && started.id != dev.id)
        #expect(world.launcher.launched == [started.id])
        let copy = try #require(await world.store.configurations[started.id])
        #expect(copy.isEphemeral && copy.origin?.machine == dev.id && copy.snapshotPolicy == .none)
        #expect(await world.store.configurations[dev.id] == dev)
        let assignment = try await world.supervisor.checkIn(started.id, worker: 8, control: FakeMachineControl())
        #expect(assignment.isTemporary)
    }

    @Test func aShutDownDeletesTheCopyAndLeavesTheMachine() async throws {
        let dev = try await machine("dev")
        let copy = try await runningCopy()

        try await world.supervisor.report(.stopped, detail: nil, for: copy.id)
        world.launcher.exit(8)

        try await isGone(copy)
        #expect(await world.store.configurations[dev.id] == dev)
        try await eventually { try await names() == ["dev"] }
        #expect(try await world.supervisor.startMachine(named: "dev").state == .starting)
    }

    @Test func aForceStopDeletesTheCopy() async throws {
        let dev = try await machine("dev")
        let control = FakeMachineControl()
        let copy = try await runningCopy(control: control)
        control.onPowerOff = { [supervisor = world.supervisor] in
            Task { try? await supervisor.report(.stopped, detail: nil, for: copy.id) }
        }

        try await world.supervisor.forceStop(copy.id)
        world.launcher.exit(8)

        try await isGone(copy)
        #expect(control.powerOffCount == 1)
        #expect(await world.store.configurations[dev.id] == dev)
    }

    @Test func aWorkerCrashDeletesTheCopy() async throws {
        let dev = try await machine("dev")
        let copy = try await runningCopy()

        world.launcher.exit(8)

        try await isGone(copy)
        #expect(await world.store.configurations[dev.id] == dev)
    }

    @Test func theCopyDoesNotSuspend() async throws {
        try await machine("dev")
        let control = FakeMachineControl()
        let copy = try await runningCopy(control: control)

        await #expect(throws: ServiceError.cannotSuspend("dev copy", reason: .suspend(.noPlace))) {
            _ = try await world.supervisor.suspendMachine(named: "dev copy")
        }

        #expect(control.suspendCount == 0)
        #expect(await world.store.configurations[copy.id] != nil)
    }

    // As after a restart of the Mac.
    @Test func aCopyNobodyRejoinedGoesAtTheNextStart() async throws {
        let dev = try await machine("dev")
        let copy = try await runningCopy()

        await successor().resume()

        try await isGone(copy)
        #expect(await world.store.configurations[dev.id] == dev)
    }

    @Test func aCopyWhoseWorkerRejoinsRunsOn() async throws {
        try await machine("dev")
        let copy = try await runningCopy()
        let successor = successor()
        await successor.resume()

        let assignment = try await successor.rejoin(
            MachineAssignment(spec: try await world.library.startSpec(for: copy)), state: .running, worker: 8,
            control: FakeMachineControl())
        try await Task.sleep(for: .milliseconds(200))

        #expect(assignment.isTemporary)
        #expect(await world.store.configurations[copy.id] != nil)
        try await successor.report(.stopped, detail: nil, for: copy.id)
        world.launcher.exit(8)
        try await isGone(copy)
    }

    func successor() -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: world.networks, launcher: world.launcher, library: world.library, hostNetwork: FakeHostNetwork(),
            processes: world.processes, processIdentifier: 101, version: "0.2.0",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .milliseconds(50), workerExit: .milliseconds(200), quickAnswer: .seconds(2)),
            build: FakeInstalledApp.a, gate: world.gate)
    }

    @Test func aRefusedStartLeavesNoCopy() async throws {
        let dev = try await machine("dev")
        world.launcher.fail(with: ServiceError.controlFailed("no worker"))

        await #expect(throws: ServiceError.self) {
            _ = try await world.supervisor.startMachine(named: "dev", options: discarding)
        }

        try await eventually { try await names() == ["dev"] }
        #expect(await world.store.configurations.keys.sorted { $0.description < $1.description } == [dev.id])
    }

    // The two macOS machines of Apple's limit run, and the refusal names the machine, not the copy that is gone.
    @Test func aRefusalNamesTheMachine() async throws {
        for (index, name) in ["one", "two"].enumerated() {
            _ = try await world.run(try await machine(name, .macOS), worker: Int32(20 + index))
        }
        try await machine("mac", .macOS)

        guard case .macOSMachineLimit(let machine, _, _, let canWait)? = await refusal("mac") else {
            Issue.record("no refusal for a third macOS machine")
            return
        }

        #expect(machine == "mac" && !canWait)
        try await eventually { try await names() == ["mac", "one", "two"] }
    }

    // The app waits through a job, which still says why once osmatesd deleted the copy.
    @Test func aFailedStartSaysWhyThoughTheCopyIsGone() async throws {
        try await machine("dev")
        let job = try await world.jobs.startJob(
            .startMachine(name: "dev", readiness: .running, options: discarding), media: nil)
        try await eventually { !world.launcher.launched.isEmpty }
        let copy = try #require(world.launcher.launched.first)
        _ = try await world.supervisor.checkIn(copy, worker: 8, control: FakeMachineControl())

        try await world.supervisor.report(.failed, detail: "the disk image is locked", for: copy)
        world.launcher.exit(8)

        try await eventually { try await world.jobs.job(job.id, waiting: .zero).state == .failed }
        let failure = try #require(try await world.jobs.job(job.id, waiting: .zero).failure)
        #expect(failure.text.description.contains("the disk image is locked"), "\(failure.text)")
    }

    @Test func refusesWhatCannotBeSound() async throws {
        let suspended = try await machine("suspended")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)
        let running = try await machine("running")
        _ = try await world.run(running)
        try await machine("template") { $0.templateSince = .now }
        try await machine("temporary") { $0.isEphemeral = true }
        try await machine("dev")
        let before = await world.store.configurations

        #expect(await refusal("running") == .alreadyRunning("running"))
        #expect(await refusal("suspended") == .invalidInput(.machine(.suspendedBeforeDiscarding("suspended"))))
        #expect(await refusal("template") == .machineIsTemplate("template"))
        #expect(await refusal("temporary") == .invalidInput(.machine(.alreadyTemporary("temporary"))))
        #expect(await refusal("dev", StartOptions(queue: true, discardsChanges: true)) != nil)
        #expect(await refusal("dev", StartOptions(installsDrivers: true, discardsChanges: true)) != nil)
        #expect(await refusal("dev", StartOptions(inRecovery: true, discardsChanges: true)) != nil)

        #expect(await world.store.configurations == before, "nothing was copied")
        #expect(world.launcher.launched == [running.id])
        #expect(try await world.store.suspension(of: suspended.id) != nil)
    }

    // The machine may start, change and be deleted while its copy runs.
    @Test func theMachineGoesOnBesideItsCopy() async throws {
        let dev = try await machine("dev")
        let copy = try await runningCopy()

        _ = try await world.supervisor.change(.cpuCount(1), of: "dev")
        _ = try await world.run(try await world.library.machine(named: "dev"), worker: 9)
        let second = try await world.library.machine(named: "dev")

        #expect(second.cpuCount == 1)
        #expect(await world.store.configurations[copy.id]?.cpuCount == dev.cpuCount)
        #expect(await refusal("dev") == .alreadyRunning("dev"))
    }

    // A loop over the machines with a tag never meets a copy that goes, and a kept one is the person's to tag (ADR-0284).
    @Test func theCopyOfATaggedMachineHasNoTags() async throws {
        let dev = try await machine("dev") { $0.tags = ["work"] }
        let copy = try await runningCopy()

        #expect(copy.tags == nil)
        let listing = try await world.supervisor.library(includingSpace: false)
        #expect(listing.tagged(["work"]).machines.map(\.id) == [dev.id])

        _ = try await world.supervisor.change(.keep, of: "dev copy")
        #expect(await world.store.configurations[copy.id]?.tags == nil)
        _ = try await world.supervisor.change(.tags(MachineTagEdit(adding: ["work"])), of: "dev copy")
        #expect(await world.store.configurations[copy.id]?.tags == ["work"])
        #expect(await world.store.configurations[dev.id] == dev)
    }

    // The Mac's ports stay the machine's, which may start beside its copy.
    @Test func theCopyForwardsNoPortUntilThePersonAddsOne() async throws {
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        let dev = try await machine("dev") { $0.forwards = [web] }
        let copy = try await runningCopy()
        #expect(copy.forwards == nil)

        _ = try await world.supervisor.changeForwards(of: "dev copy", adding: [web], removing: [])

        #expect(await world.store.configurations[copy.id]?.forwards == [web])
        #expect(await world.store.configurations[dev.id] == dev)
    }

    // A Mac's identifier goes along, as iCloud and Xcode know it by it, so the two can't run at once (ADR-0176).
    @Test func aMacKeepsItsIdentifier() async throws {
        let mac = try await machine("mac", .macOS)
        world.store.setMachineIdentifier(Data([1, 2, 3]), of: mac.id)

        let copy = try await runningCopy(of: "mac")

        #expect(copy.origin?.keptIdentifier == true)
    }

    @Test func aWindowsMachinesCopyTakesItsTPMAlong() async throws {
        try await machine("win", .windows) { $0.display = DisplaySpec(width: 2560, height: 1600, scale: 2) }

        _ = try await world.supervisor.startMachine(named: "win", options: discarding)

        #expect(await world.store.clones.count == 1)
        #expect(await world.store.tpmCopies.count == 1)
    }

    // A store that can't write leaves the machine temporary, and its end deletes it.
    @Test func aKeepThatIsNotSavedLeavesItTemporary() async throws {
        try await machine("dev")
        let copy = try await runningCopy()
        await world.store.setFailure(TestFailure())

        await #expect(throws: (any Error).self) { _ = try await world.supervisor.change(.keep, of: "dev copy") }

        await world.store.setFailure(nil)
        #expect(await world.store.configurations[copy.id]?.isEphemeral == true)
        try await world.supervisor.report(.stopped, detail: nil, for: copy.id)
        world.launcher.exit(8)
        try await isGone(copy)
    }

    // ADR-0289: the machine's limit and idle time stay its own, and the copy ends as every temporary one does.
    @Test func theCopyOfAnAgentsLimitedMachineHasNoLimit() async throws {
        let dev = try await machine("dev") {
            $0.creator = "team:EXAMPLE123"
            $0.suspendsAfterIdle = 30
            $0.timeLimit = MachineTimeLimit(hours: 1)
        }
        let copy = try await runningCopy()

        #expect(copy.creator == nil && copy.timeLimit == nil && copy.suspendsAfterIdle == nil)
        #expect(await world.supervisor.machinesToWatch()?.map(\.id) == [dev.id])
        #expect(try await !world.supervisor.reachTimeLimit(copy.id))
        #expect(try await !world.supervisor.stopAtTimeLimit(copy.id))

        _ = try await world.supervisor.change(.keep, of: "dev copy")
        #expect(try await !world.supervisor.deleteAtTimeLimit(copy.id))
        #expect(await world.store.configurations[copy.id]?.timeLimit == nil)
    }

    // MARK: - Keep

    @Test func aKeptMachineStaysWhenItStops() async throws {
        let dev = try await machine("dev")
        let control = FakeMachineControl()
        let copy = try await runningCopy(control: control)

        _ = try await world.supervisor.change(.keep, of: "dev copy")
        try await world.supervisor.report(.stopped, detail: nil, for: copy.id)
        world.launcher.exit(8)
        try await Task.sleep(for: .milliseconds(400))

        let kept = try #require(await world.store.configurations[copy.id])
        #expect(!kept.isEphemeral && kept.snapshotPolicy == .standard && kept.lastBuild == FakeInstalledApp.a)
        #expect(control.appliedChanges == [.keep], "its window hears it")
        #expect(await world.store.configurations[dev.id] == dev)
        #expect(try await world.supervisor.startMachine(named: "dev copy").state == .starting)
    }

    // A deletion that read the machine before it was kept looks again.
    @Test func aDeletionUnderWayLeavesAMachineKeptMeanwhile() async throws {
        try await machine("dev")
        let copy = try await runningCopy()
        _ = try await world.supervisor.change(.keep, of: "dev copy")
        try await world.supervisor.report(.stopped, detail: nil, for: copy.id)
        world.launcher.exit(8)

        try await world.supervisor.remove(copy, onlyIfEphemeral: true)

        #expect(await world.store.configurations[copy.id] != nil)
        #expect(await world.supervisor.deleting.isEmpty)
    }

    @Test func refusesToKeepWhatIsBeingDeleted() async throws {
        try await machine("dev")
        let copy = try await runningCopy()
        try await world.supervisor.report(.stopped, detail: nil, for: copy.id)
        try await eventually { await world.supervisor.deleting.contains(copy.id) }

        await #expect(throws: ServiceError.machineBeingDeleted("dev copy")) {
            _ = try await world.supervisor.change(.keep, of: "dev copy")
        }

        world.launcher.exit(8)
        try await isGone(copy)
    }

    @Test func refusesToKeepWhatGoesWithItsOwnerOrIsKept() async throws {
        try await machine("dev")
        try await machine("run") {
            $0.isEphemeral = true
            $0.owner = MachineOwner(processIdentifier: 4242, startedAt: FakeProcessMonitor.defaultStart)
        }
        try await machine("sandbox") {
            $0.isEphemeral = true
            $0.preset = .agentSandbox
        }

        for (name, reason) in [
            ("dev", MachineFailure.notTemporary("dev")), ("run", .goesWithItsOwner("run")),
            ("sandbox", .goesWithItsOwner("sandbox")),
        ] {
            await #expect(throws: ServiceError.invalidInput(.machine(reason))) {
                _ = try await world.supervisor.change(.keep, of: name)
            }
        }
    }

    // A stop that was given up on would cut the power of a temporary machine past its limit.
    @Test func aKeptMachineIsNotForcedOff() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: world.networks, launcher: world.launcher, library: world.library, hostNetwork: FakeHostNetwork(),
            processes: world.processes, processIdentifier: 100, version: "0.2.0",
            timing: VirtualMachineSupervisor.Timing(stopTimeout: .milliseconds(200)), build: FakeInstalledApp.a,
            gate: world.gate)
        try await machine("dev")
        let control = FakeMachineControl()
        control.onStop = { throw ServiceError.controlFailed("the worker's connection ended") }
        let started = try await supervisor.startMachine(named: "dev", options: discarding)
        _ = try await supervisor.checkIn(started.id, worker: 8, control: control)
        try await supervisor.report(.running, detail: nil, for: started.id)

        await #expect(throws: ServiceError.self) { try await supervisor.stop(started.id) }
        await #expect(throws: ServiceError.machineStopping("dev copy")) {
            _ = try await supervisor.change(.keep, of: "dev copy")
        }
        try await supervisor.report(.running, detail: nil, for: started.id)
        _ = try await supervisor.change(.keep, of: "dev copy")
        try await Task.sleep(for: .milliseconds(500))

        #expect(control.powerOffCount == 0)
    }
}

struct MachineCopyNameTests {
    func copy(of name: String, _ taken: String...) -> String {
        MachineName.copy(
            of: name,
            avoiding: MachineNameIndex(taken.map { .init(.reserved, MachineNames(name: $0, hostName: "h-\($0)")) }))
    }

    @Test func countsPastTheNamesTaken() {
        #expect(copy(of: "dev") == "dev copy")
        #expect(copy(of: "dev", "dev copy") == "dev copy 2")
        #expect(copy(of: "dev copy", "Dev Copy") == "dev copy 2")
        #expect(copy(of: "dev copy 2", "dev copy", "dev copy 2") == "dev copy 3")
        #expect(copy(of: "copy") == "copy copy")
    }

    @Test func staysWithinANamesLength() {
        let name = copy(of: String(repeating: "x", count: 64), String(repeating: "x", count: 59) + " copy")
        #expect(name.unicodeScalars.count == 64 && name.hasSuffix(" copy 2"))
        #expect(MachineName.problem(of: name) == nil)
    }
}
