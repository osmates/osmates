import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Settings window's model over the real supervisor with fakes (ADR-0079).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineSettingsModelTests {
    let launcher = FakeWorkerLauncher()
    let networks = FakeNetworkProvider()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let service: ForwardingService
    let jobs: JobQueue
    let rosettaAvailability: Locked<RosettaAvailability>

    init() {
        let rosettaAvailability = Locked(RosettaAvailability.installed)
        self.rosettaAvailability = rosettaAvailability
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)),
            rosettaAvailability: { rosettaAvailability.value })
        service = ForwardingService(supervisor)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    func machine(_ name: String = "dev") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    // On the engine, at 200%.
    func windows(_ name: String = "dev", display: DisplaySpec = DisplaySpec(width: 2048, height: 1280, scale: 2))
        async throws -> MachineConfiguration
    {
        var machine = try await machine(name)
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.memorySize = 4 << 30
        machine.display = display
        try await store.update(machine)
        return machine
    }

    func run(_ machine: some ConfiguredMachine) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func model(
        _ machine: some ConfiguredMachine, registration: ServiceRegistration? = nil
    ) async throws -> MachineSettingsModel {
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs,
            timing: MachineSettingsModel.Timing(
                eventWait: .milliseconds(100), retry: .milliseconds(20), ports: .milliseconds(20)),
            registration: registration)
        #expect(await model.load())
        return model
    }

    // `dev` roams through "home", and osmatesd's status of it says `problem`.
    func roaming(_ place: RoamingMachineStatus.Place, problem: Explanation?) async throws -> MachineConfiguration {
        var machine = try await machine()
        machine.roaming = MachineRoaming(store: "home", roamingID: "r1", mac: "me")
        try await store.update(machine)
        await follow(place, problem: problem)
        return machine
    }

    func follow(_ place: RoamingMachineStatus.Place, problem: Explanation?) async {
        await supervisor.followRoaming(
            with: KeptPlace(
                RoamingMachineStatus(store: "home", roamingID: "r1", machine: "dev", place: place, problem: problem)))
    }

    nonisolated static let roamAgain = RecoveryAction.roam(machine: "dev", store: "home")
    nonisolated static let offline = RoamingProblem.storeUnavailable(store: "home", reason: "offline")
    nonisolated static let unverified = RoamingProblem.objectUnverified(store: "home", key: "pointer.json", reason: "")
    nonisolated static let unverifiedHere = Explanation(
        problem: ServiceError.roaming(unverified).explanation.problem, actions: [roamAgain])

    nonisolated static func explained(_ problem: RoamingProblem) -> Explanation {
        ServiceError.roaming(problem).explanation
    }

    // A request's failure without a step of its own offers the machine's (ADR-0260 point 26): Stop Roaming… over a
    // pointer that doesn't verify, or Roam Again with the store out of reach, still leaves Roam Again.
    @Test(
        arguments: [
            (RoamingMachineStatus.Place.enabling, explained(.enableStopped(store: "home", machine: "dev"))),
            (.enabling, explained(offline)), (.enabling, nil),
            (.thisMac, explained(.pointerGone(store: "home", machine: "dev"))), (.thisMac, unverifiedHere),
            (.thisMac, nil),
        ] as [(RoamingMachineStatus.Place, Explanation?)],
        [
            (offline, nil), (unverified, nil),
            (.storeRefused(store: "home", status: 403, code: "AccessDenied", reason: ""), nil),
            (.storeRefused(store: "home", status: 403, code: "RequestTimeTooSkewed", reason: ""), .openDateAndTime),
            (.pointerGone(store: "home", machine: "dev"), roamAgain),
        ] as [(RoamingProblem, RecoveryAction?)])
    func aFailedRoamRequestKeepsTheMachinesNextStep(
        _ standing: (place: RoamingMachineStatus.Place, problem: Explanation?),
        _ request: (failure: RoamingProblem, step: RecoveryAction?)
    ) async throws {
        let model = try await model(try await roaming(standing.place, problem: standing.problem))
        let step = standing.place == .thisMac && standing.problem == nil ? nil : Self.roamAgain
        #expect(model.roamingProblem?.actions ?? [] == (standing.problem == nil ? [] : [Self.roamAgain]))

        model.roamingFailure = ServiceError.roaming(request.failure)

        let shown = try #require(model.roamingProblem)
        #expect(shown.problem == ServiceError.roaming(request.failure).explanation.problem)
        #expect(shown.actions == [request.step ?? step].compactMap(\.self))
    }

    // It shows until osmatesd's status of the machine changes, and any other change of the machine keeps it.
    @Test func aFailedRoamRequestShowsUntilTheMachinesStatusChanges() async throws {
        var machine = try await roaming(.thisMac, problem: nil)
        let model = try await model(machine)
        model.roamingFailure = ServiceError.roaming(Self.offline)
        machine.memorySize = 3 << 30
        try await store.update(machine)
        #expect(await model.load())
        #expect(model.configuration?.memorySize == 3 << 30 && model.roamingFailure != nil)

        await follow(.thisMac, problem: Self.explained(.pointerGone(store: "home", machine: "dev")))
        #expect(await model.load())

        #expect(model.roamingFailure == nil && model.roamingProblem?.actions == [Self.roamAgain])
    }

    @Test func hardwareIsEditableOnlyWhileStopped() async throws {
        let machine = try await machine()
        #expect(try await model(machine).isHardwareEditable)
        try await run(machine)
        let running = try await model(machine)
        #expect(!running.isHardwareEditable && running.isRunning)

        await running.setProcessors(4)
        #expect(running.error(of: .processors) as? ServiceError == .settingNeedsStoppedMachine("dev"))
    }

    // ADR-0064: its saved memory holds the hardware it was saved with.
    @Test func hardwareIsNotEditableWhileSuspended() async throws {
        let machine = try await machine()
        await store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))

        let model = try await model(machine)

        #expect(model.isSuspended && !model.isRunning && !model.isHardwareEditable)
        await model.setProcessors(4)
        #expect(model.error(of: .processors) as? ServiceError == .machineSuspended("dev"))
    }

    @Test func stepperRangesComeFromTheLimits() async throws {
        let model = try await model(try await machine())
        #expect(model.processorRange == 1...10)
        #expect(model.memoryRange.upperBound == 28 << 30)
    }

    // The memory field reads what a person types as `Formats` does for every size field.
    @Test func memoryTypedInTheFieldParsesAndRounds() {
        let english = Locale(identifier: "en_US")
        #expect(Formats.size(parsing: "8192 MB", locale: english) == 8 << 30)
        #expect(Formats.size(parsing: "2.5", locale: english) == (2 << 30) + (512 << 20))
        #expect(Formats.size(parsing: "1.0000001 GB", locale: english) == 1 << 30)
        #expect(Formats.size(parsing: "lots", locale: english) == nil)
        #expect(Formats.size(parsing: "0", locale: english) == nil)
    }

    @Test func setsProcessorsAndMemory() async throws {
        let model = try await model(try await machine())

        await model.setMemory(3 << 30)
        await model.setProcessors(3)

        let changed = try await library.machine(named: "dev")
        #expect(changed.memorySize == 3 << 30 && changed.cpuCount == 3)
        #expect(model.configuration?.memorySize == 3 << 30 && model.configuration?.cpuCount == 3)
    }

    @Test func showsTheErrorUnderItsControl() async throws {
        let model = try await model(try await machine())

        await model.setProcessors(64)
        await model.setMemory(64 << 30)

        #expect(model.error(of: .processors) != nil && model.error(of: .memory) != nil)
        #expect(model.configuration?.cpuCount == 2 && model.configuration?.memorySize == 2 << 30)
        #expect(model.error(of: .network) == nil && model.failure == nil)
        await model.setProcessors(3)
        #expect(model.error(of: .processors) == nil)
    }

    // The library's networks of each kind, also one no machine runs, and not one a spec file's machine made with
    // settings of its own, which would refuse this machine at its start (ADR-0148).
    @Test func offersTheLibrarysNetworksOfEachKind() async throws {
        let web = try await machine("web")
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: web.name)
        _ = try await networks.acquire(NetworkSpec(name: "ci"))
        networks.run(NetworkSpec(name: "x", externalInterface: "utun4"))
        let model = try await model(try await machine())

        #expect(model.network == .nat)
        #expect(model.knownNetworks(.hostOnly) == ["lab"])
        #expect(model.knownNetworks(.shared) == ["ci"])

        await model.setNetwork(.shared(name: "build"))
        #expect(model.knownNetworks(.shared) == ["build", "ci"])
        await model.setNetwork(.shared(name: "lab"))
        #expect(model.error(of: .network) != nil && model.network == .shared(name: "build"))
    }

    // A kind's default name is never one another machine or a running network holds with other settings (ADR-0148).
    @Test func pickingAKindSkipsANameHeldOtherwise() async throws {
        let web = try await machine("web")
        _ = try await supervisor.change(.network(.shared(name: "host-only")), of: web.name)
        networks.run(NetworkSpec(name: "shared", externalInterface: "utun4"))
        let model = try await model(try await machine())

        #expect(model.network(for: .hostOnly) == .hostOnly(name: "host-only-2"))
        #expect(model.network(for: .shared) == .shared(name: "host-only"))
        await model.setNetwork(model.network(for: .hostOnly))

        #expect(model.error(of: .network) == nil)
        #expect(model.network == .hostOnly(name: "host-only-2"))
    }

    @Test func pickingAKindKeepsTheMachinesOwnName() async throws {
        let dev = try await machine()
        _ = try await supervisor.change(.network(.shared(name: "host-only")), of: dev.name)
        let model = try await model(dev)

        #expect(model.network(for: .hostOnly) == .hostOnly(name: "host-only"))
        await model.setNetwork(model.network(for: .hostOnly))
        #expect(model.error(of: .network) == nil && model.network == .hostOnly(name: "host-only"))
    }

    @Test func setsAHostOnlyNetwork() async throws {
        let machine = try await machine()
        let model = try await model(machine)

        await model.setNetwork(.hostOnly(name: "lab"))

        #expect(model.error(of: .network) == nil)
        #expect(model.network == .hostOnly(name: "lab"))
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .hostOnly(name: "lab"))
        #expect(model.knownNetworks(.hostOnly) == ["lab"] && model.knownNetworks(.shared).isEmpty)
    }

    @Test func displayUsesResizeDisplay() async throws {
        var machine = try await machine()
        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        let model = try await model(machine)

        await model.setDisplay(width: 1920, height: 1200, scale: 1)

        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 1920, height: 1200))
        #expect(service.calls("resizeDisplay") == 1)
        #expect(!model.displaySizes(screenWidth: 1512, screenHeight: 945).isEmpty)
    }

    // The Network pane lists forwards, and what the worker serves once the machine runs (ADR-0084).
    @Test func listsForwardsAndWhatTheWorkerServes() async throws {
        let machine = try await machine()
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(model.forwards.isEmpty)

        _ = try await supervisor.changeForwards(of: "dev", adding: [web], removing: [])
        try await observing { model.forwards == [ForwardStatus(forward: web, state: .stopped)] }

        let served = [ForwardStatus(forward: web, state: .listening, connections: 2)]
        control.forwardStatuses = served
        try await run(machine)
        try await observing { model.forwards == served }
    }

    @Test func addsChangesAndRemovesForwards() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        let moved = PortForward(hostPort: 18_090, guestPort: 81)

        #expect(await model.setForward(web))
        #expect(model.forwards == [ForwardStatus(forward: web, state: .stopped)])
        #expect(await model.setForward(moved, replacing: web.key))
        #expect(try await library.machine(named: "dev").forwards == [moved])
        await model.removeForwards([moved.key, web.key])
        #expect(model.forwards.isEmpty && model.error(of: .forwards) == nil)
    }

    // The sheet stays open over it, and the forward it was to move stays.
    @Test func aTakenMacPortSaysSo() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        #expect(await model.setForward(web))
        try await run(machine)
        let busy = PortForward(hostPort: 18_090, guestPort: 80)
        control.busyPorts = [busy.key]

        #expect(await !model.setForward(busy, replacing: web.key))

        guard case ServiceError.forwardUnavailable? = model.error(of: .forward) as? ServiceError else {
            Issue.record("\(String(describing: model.error(of: .forward)))")
            return
        }
        #expect(try await library.machine(named: "dev").forwards == [web])
    }

    @Test func checksAForwardAsItIsTyped() async throws {
        let model = try await model(try await machine())
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        #expect(await model.setForward(web))
        func check(_ hostPort: String, _ guestPort: String, _ guest: String = "") -> ForwardCheck {
            var draft = ForwardDraft(hostPort: hostPort, guestPort: guestPort)
            draft.guest = guest
            return model.checkForward(draft)
        }

        #expect(check("", "80") == .blank && check("8080", "") == .blank)
        #expect(check("8080", "80") == .forward(PortForward(hostPort: 8080, guestPort: 80)))
        #expect(check("8080", "80", "localhost") == check("8080", "80"))
        #expect(check("80", "80") == .refused(.privilegedPort(80)))
        #expect(check("8080", "70000") == .refused(.invalidPort("70000")))
        #expect(check("8080", "80", "example.com") == .refused(.notAGuestAddress("example.com")))
        #expect(check("18080", "81") == .refused(.duplicate(web.key)), "it would replace the other")
        #expect(model.checkForward(ForwardDraft(web), replacing: web.key) == .forward(web))
    }

    // Read only while the guest answers, and a port forwards only once the person asks (ADR-0285).
    @Test(.timeLimit(.minutes(1))) func readsTheListeningPortsOfARunningGuest() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(!model.readsListeningPorts)
        await model.followListeningPorts()
        #expect(model.listening == nil && service.calls("guest") == 0)

        let web = ListeningPort(port: 80, program: "nginx")
        control.guest.listeningPortsAnswer = ListeningPorts(ports: [web])
        try await run(machine)
        #expect(await model.load())
        #expect(model.readsListeningPorts)
        let following = Task { await model.followListeningPorts() }
        try await observing { model.listening?.ports == [web] }
        #expect(model.forward(to: web) == nil && control.appliedChanges.isEmpty)
        #expect(model.draft(for: web) == ForwardDraft(hostPort: "8080", guestPort: "80"))

        control.guest.listeningPortsFailure = .guestAgentUnavailable("gone")
        try await observing { model.listeningProblem != nil && model.listening == nil }
        following.cancel()
        await following.value
    }

    @Test func clipboardForWindowsAndLinux() async throws {
        #expect(try await model(try await machine()).offersClipboard)
        #expect(try await model(try await windows("win")).offersClipboard)
    }

    // The panes disable what osmatesd refuses an agent sandbox, which still says why when asked (ADR-0082 point 12).
    @Test func anAgentSandboxKeepsItsClipboardSharesAndNetworkClosed() async throws {
        let machine = try await machine()
        #expect(!(try await model(machine)).isAgentSandbox)
        let sandbox = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "sbx", preset: .agentSandbox))
        let model = try await model(sandbox)
        #expect(model.isAgentSandbox && model.egress.policy.mode == .allowlist)

        await model.setClipboard(.both)
        await model.setEgressMode(.open)

        #expect(model.error(of: .clipboard) as? ServiceError == .agentSandbox(machine: "sbx", refused: .clipboard))
        #expect(model.error(of: .egress) as? ServiceError == .agentSandbox(machine: "sbx", refused: .openNetwork))
        let stored = try #require(await store.configurations[sandbox.id])
        #expect(stored.clipboard == .off && stored.egressPolicy.mode == .allowlist)
    }

    // Linux and macOS machines on Virtualization.framework take shares too (ADR-0082).
    @Test func sharesOnEveryLibraryMachine() async throws {
        let model = try await model(try await machine())
        #expect(model.offersShares && model.shares.isEmpty)
        #expect(model.shareName(for: URL(filePath: "/Users/me/src")) == "src")
        #expect(try await self.model(try await windows("win")).offersShares)
    }

    @Test func showsWhyTheGuestHasNotMountedAShare() async throws {
        let machine = try await machine()
        try await run(machine)
        control.sharesUnmounted = "its agent has not answered yet"
        let model = try await model(machine)

        await model.addShare(folder: URL(filePath: "/Users/me/src"))
        try await observing { model.shares.first?.unmounted != nil }
        #expect(model.shares.map(\.unmounted) == ["its agent has not answered yet"])
        #expect(model.shares.first?.problem == nil)
    }

    // A macOS machine's window sets its scale, and osmatesd refuses one from elsewhere (ADR-0048); a Linux machine's
    // is its own, as a Windows machine's is (ADR-0157).
    @Test func retinaOnWindowsAndLinux() async throws {
        var mac = try await machine()
        mac.operatingSystem = .macOS
        mac.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        try await store.update(mac)
        #expect(try await !model(mac).offersRetina)
        #expect(try await model(try await windows("win")).offersRetina)
        var linux = try await machine("deb")
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        let model = try await model(linux)
        #expect(model.offersRetina)

        await model.setRetina(true)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "deb").display == DisplaySpec(width: 2560, height: 1600, scale: 2))
    }

    // The same points at the other scale, in the engine's steps of 8 pixels and within its 4088.
    @Test func retinaKeepsThePointsWithinTheEnginesRule() async throws {
        let model = try await model(try await windows(display: DisplaySpec(width: 2568, height: 1604, scale: 2)))

        await model.setRetina(false)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 1280, height: 802))
        var machine = try await library.machine(named: "dev")
        machine.display = DisplaySpec(width: 2560, height: 1440)
        try await store.update(machine)
        _ = await model.load()

        await model.setRetina(true)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 5120, height: 2880, scale: 2))
    }

    @Test func showsAPendingShareAndItsDenial() async throws {
        let machine = try await windows(display: DisplaySpec(width: 2048, height: 1280))
        try await run(machine)
        let model = try await model(machine)
        let clock = ManualClock()
        control.clock = clock
        control.settingDelay = .milliseconds(300)

        let adding = Task { await model.addShare(folder: URL(filePath: "/Users/me/Documents")) }
        try await observing { model.shares.first?.isApplying == true }
        #expect(model.shares.map(\.share.name) == ["Documents"])
        try #require(await clock.untilSleepers(1))
        clock.advance(by: .milliseconds(300))
        await adding.value
        #expect(model.shares.first?.isApplying == false)

        control.settingDelay = .zero
        control.settingRefusal = .shareUnavailable("The worker cannot open /Users/me/Desktop: not permitted")
        await model.addShare(folder: URL(filePath: "/Users/me/Desktop"))
        #expect(model.error(of: .newShare) != nil)
        #expect(!model.shares.contains { $0.share.name == "Desktop" })
    }

    @Test func loweringKeepAsksFirst() async throws {
        let machine = try await machine()
        for _ in 0..<3 {
            _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        }
        let model = try await model(machine)

        await model.setKeep(1)
        let confirmation = try #require(model.keepConfirmation)
        #expect(confirmation == MachineSettingsModel.KeepConfirmation(keep: 1, deletes: 2))
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 3,
            "nothing goes before the person agrees")

        await model.confirmKeep(confirmation)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 1)
        #expect(model.policy.keep == 1)
    }

    // The pane asks for what deleting each snapshot frees, which vm_snapshots leaves out (ADR-0079 point 9).
    @Test func automaticSnapshotsSizeCountsOnlyAutomaticSnapshots() async throws {
        let machine = try await machine()
        let automatic = try await supervisor.takeSnapshot(
            of: machine, origin: .schedule(.hourly), includingMemory: false)
        let manual = try await supervisor.takeSnapshot(of: machine, origin: .manual, includingMemory: false)
        await store.setReclaimable(3 << 30, of: automatic.id)
        await store.setReclaimable(5 << 30, of: manual.id)

        let model = try await model(machine)
        #expect(model.automaticSnapshotsSize == 3 << 30)

        await store.setReclaimable(4 << 30, of: automatic.id)
        await model.setKeep(model.policy.keep + 1)
        #expect(model.error(of: .policy) == nil)
        #expect(model.automaticSnapshotsSize == 4 << 30, "the change lists the snapshots again")
    }

    // The Agents pane holds the setting: off at first, applied at once, and how many recordings the machine has
    // (ADR-0101, ADR-0107 point 6).
    @Test func agentsPaneHoldsTheRecordingSetting() async throws {
        let machine = try await machine()
        let store = FakeRecordingStore()
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            recordings: RecordingReader(store: store))
        #expect(await model.load())
        #expect(model.recording == .off && model.recordingCount == 0)
        await model.setRecording(.on)
        #expect(model.recording == .on && model.error(of: .recording) == nil)
        #expect(try await library.machine(named: machine.name).recording == .on)

        let id = RecordingID()
        let open = try RecordingIndexLine.open(
            at: .now, seq: 1, by: AuditActor(kind: .agent, session: "500@1"), machine: RecordedMachine(machine)
        ).line
        store.seed(id, machine: machine.id, files: [RecordingFiles.index: open])
        await model.refreshRecordings()
        #expect(model.recordingCount == 1 && model.recordingsProblem == nil)
        await model.setRecording(.video)
        #expect(model.recording == .video && model.error(of: .recording) == nil)
        #expect(try await library.machine(named: machine.name).recording == .video)
        await model.setRecording(.off)
        #expect(try await library.machine(named: machine.name).recording == nil)
    }

    // Programs in This Machine: one switch, not a grant the editor makes (ADR-0131).
    @Test func programsInThisMachine() async throws {
        let machine = try await machine()
        let guest = AgentClient.guest(of: machine.id, named: machine.name)
        let access = FakeAgentAccess(
            AgentPermissions(
                clients: [KnownClient(client: guest, firstSeen: .now, lastSeen: .now)],
                grants: [try PermissionGrant(to: guest, on: .machine(machine.id), for: .always)]))
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            access: access)
        #expect(await model.load())
        await model.agents?.load()
        #expect(model.offersGuestRequests && model.guestRequests)

        await model.setGuestRequests(false)
        #expect(access.revokes == [RevokeRequest(client: GuestClient.name, target: .machine(machine.id))])
        await model.setGuestRequests(true)
        #expect(
            access.grants == [
                GrantRequest(client: GuestClient.name, target: .machine(machine.id), duration: .always)
            ])
    }

    // Any time, on either engine; the pane says when it holds: while the machine runs, not while it is paused
    // (ADR-0109).
    @Test func setsKeepsMacAwakeAndSaysWhenItHolds() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(!model.keepsMacAwake && !model.isKeepingMacAwake)

        await model.setKeepsMacAwake(true)
        #expect(model.keepsMacAwake && model.error(of: .keepsMacAwake) == nil)
        #expect(!model.isKeepingMacAwake, "a stopped machine keeps nothing awake")
        #expect(try await library.machine(named: machine.name).keepsMacAwake == true)

        try await run(machine)
        let following = Task { await model.run() }
        defer { following.cancel() }
        try await observing { model.isKeepingMacAwake }
        try await supervisor.report(.paused, detail: nil, for: machine.id)
        try await observing { !model.isKeepingMacAwake }
        await model.setKeepsMacAwake(false)
        #expect(control.appliedChanges.last == .keepsMacAwake(false), "the worker takes it at once")
        #expect(try await library.machine(named: machine.name).keepsMacAwake == nil)
    }

    // Recorded only, at any time; a temporary machine and one with an owner cannot have it; the pane says when the
    // login item is missing, registers it and says why a Register failed (ADR-0123 point 2, ADR-0104).
    @Test func setsStartsAtLoginAndSaysWhenTheLoginItemIsMissing() async throws {
        let machine = try await machine()
        let daemon = FakeLaunchAgentControl(status: .enabled)
        let loginJob = FakeLaunchAgentControl(status: .notRegistered)
        let registration = ServiceRegistration(
            control: daemon, loginJob: loginJob, remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false,
            build: "build-1", openLoginItems: {}, whenRegistered: {})
        let model = try await model(machine, registration: registration)
        #expect(!model.startsAtLogin && model.canStartAtLogin && model.startAtLoginRefusal == nil)

        await model.setStartsAtLogin(true)
        #expect(model.startsAtLogin && model.error(of: .startsAtLogin) == nil)
        #expect(try await library.machine(named: machine.name).startsAtLogin == true)
        #expect(model.loginItemMissing && model.loginItemProblem == nil)
        loginJob.answer(.failed("launchd refused it"))
        await model.registerLoginJob()
        #expect(model.loginItemMissing)
        #expect(model.loginItemProblem?.description == "macOS didn't register OSMates' login item: launchd refused it")
        await model.registerLoginJob()
        #expect(loginJob.calls == ["register", "register"] && !model.loginItemMissing && model.loginItemProblem == nil)
        loginJob.set(.notRegistered)
        model.refreshLoginItem()
        #expect(model.loginItemMissing, "read again as the pane shows")
        daemon.set(.requiresApproval)
        model.refreshLoginItem()
        #expect(!model.loginItemMissing, "osmatesd itself waits for the person")

        try await run(machine)
        await model.setStartsAtLogin(false)
        #expect(!model.startsAtLogin && control.appliedChanges.isEmpty, "a running worker takes nothing")
        #expect(try await library.machine(named: machine.name).startsAtLogin == nil)

        for (name, refusal) in [("temp", StartAtLogin.temporaryRefusal), ("owned", StartAtLogin.ownedRefusal)] {
            var other = try await self.machine(name)
            if name == "temp" {
                other.isEphemeral = true
            } else {
                other.owner = MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 4242))
            }
            try await store.update(other)
            let refused = try await self.model(other)
            #expect(!refused.canStartAtLogin && refused.startAtLoginRefusal?.description == refusal)
            await refused.setStartsAtLogin(true)
            #expect(refused.error(of: .startsAtLogin) as? ServiceError == .invalidInput(FailureReason(refusal)))
            #expect(try await library.machine(named: name).startsAtLogin == nil)
        }
    }

    // Never for a person's machine until it's chosen; the menu keeps a time `vm set` chose (ADR-0289).
    @Test func setsWhenAnIdleMachineSuspends() async throws {
        var machine = try await machine()
        let model = try await model(machine)
        #expect(model.suspendsAfterIdle == nil && model.idleChoices == IdleSuspend.offered)
        #expect(model.idleSuspendRefusal() == nil && model.timeLimit == nil)

        await model.setSuspendsAfterIdle(45)
        #expect(model.suspendsAfterIdle == 45 && model.error(of: .suspendsAfterIdle) == nil)
        #expect(model.idleChoices.contains(45) && model.idleChoices == model.idleChoices.sorted())
        #expect(try await library.machine(named: machine.name).suspendsAfterIdle == 45)
        await model.setSuspendsAfterIdle(nil)
        #expect(try await library.machine(named: machine.name).suspendsAfterIdle == nil)

        machine.isEphemeral = true
        try await store.update(machine)
        let temporary = try await self.model(machine)
        #expect(temporary.idleSuspendRefusal() != nil)
        await temporary.setSuspendsAfterIdle(30)
        #expect(temporary.error(of: .suspendsAfterIdle) != nil && temporary.suspendsAfterIdle == nil)
    }

    @Test func endsAnAgentsTimeLimit() async throws {
        var machine = try await machine()
        machine.creator = "team:EXAMPLE123"
        machine.timeLimit = MachineTimeLimit(hours: 48)
        try await store.update(machine)
        let model = try await model(machine)
        #expect(model.timeLimit == MachineTimeLimit(hours: 48))

        await model.keep()
        #expect(model.timeLimit == nil && model.error(of: .timeLimit) == nil)
        #expect(try await library.machine(named: machine.name).timeLimit == nil)
    }

    @Test func keepingATemporaryMachineWithALimitMakesItStay() async throws {
        var machine = try await machine()
        machine.creator = "team:EXAMPLE123"
        machine.timeLimit = MachineTimeLimit(hours: 48)
        machine.isEphemeral = true
        try await store.update(machine)
        let model = try await model(machine)
        #expect(model.canKeep)

        await model.keep()
        #expect(model.error(of: .timeLimit) == nil)
        let kept = try await library.machine(named: machine.name)
        #expect(!kept.isEphemeral && kept.timeLimit == nil)

        machine.owner = MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        try await store.update(machine)
        #expect(try await !self.model(machine).canKeep, "it goes with the program that made it")
    }

    // Recorded only, at any time, and never for a temporary machine (ADR-0158).
    @Test func setsTheWatchdog() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(!model.watchdog && model.canWatch && model.watchdogRefusal() == nil)

        await model.setWatchdog(true)
        #expect(model.watchdog && model.error(of: .watchdog) == nil)
        #expect(try await library.machine(named: machine.name).watchdog == true)
        try await run(machine)
        await model.setWatchdog(false)
        #expect(!model.watchdog && control.appliedChanges.isEmpty, "a running worker takes nothing")
        #expect(try await library.machine(named: machine.name).watchdog == nil)

        var temporary = try await self.machine("temp")
        temporary.isEphemeral = true
        try await store.update(temporary)
        let refused = try await self.model(temporary)
        #expect(!refused.canWatch && refused.watchdogRefusal() == Watchdog.temporaryRefusal)
        await refused.setWatchdog(true)
        #expect(
            refused.error(of: .watchdog) as? ServiceError == .invalidInput(FailureReason(Watchdog.temporaryRefusal)))
        #expect(try await library.machine(named: "temp").watchdog == nil)
    }

    // ADR-0134 decision 8: Linux machines only, changed while stopped, with a line when the Mac lacks Rosetta, a
    // suspension with it cannot resume, or the guest did not set it up.
    @Test func setsRosettaOnlyForLinux() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(model.hasRosetta && !model.rosetta && model.rosettaNote == nil)

        await model.setRosetta(true)
        #expect(model.rosetta && model.error(of: .rosetta) == nil)
        #expect(try await library.machine(named: machine.name).rosetta == true)
        rosettaAvailability.withLock { $0 = .notInstalled }
        #expect(await model.load() && model.rosettaNote == .notInstalled)
        rosettaAvailability.withLock { $0 = .notSupported }
        #expect(await model.load() && model.rosettaNote == .notSupported)
        rosettaAvailability.withLock { $0 = .installed }

        try await run(machine)
        try await supervisor.record(.rosettaNotRegistered(reason: "no virtiofs\u{202E}gnp.exe"), for: machine.id)
        #expect(await model.load() && model.rosettaNote == .guestFailed(reason: "no virtiofs\\u{202e}gnp.exe"))
        await model.setRosetta(false)
        #expect(model.error(of: .rosetta) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(model.rosetta && control.appliedChanges.isEmpty, "a running worker takes nothing")

        var mac = try await self.machine("mac")
        mac.operatingSystem = .macOS
        try await store.update(mac)
        for other in [try await windows("win"), mac] {
            let model = try await self.model(other)
            #expect(!model.hasRosetta && model.rosettaNote == nil)
            await model.setRosetta(true)
            #expect(
                model.error(of: .rosetta) as? ServiceError
                    == .rosettaNotOnThisMachine(FailureReason(RosettaError.notOnThisMachine)))
        }
    }

    // A Linux machine's, changed while stopped; absent shows as off (ADR-0167).
    @Test func setsSecureBootOnlyForLinuxWhileStopped() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(model.hasSecureBoot && !model.secureBoot)
        await model.setSecureBoot(true)
        #expect(model.secureBoot && model.error(of: .secureBoot) == nil)
        #expect(try await library.machine(named: machine.name).secureBoot == true)
        await model.setSecureBoot(false)
        #expect(!model.secureBoot)
        #expect(try await library.machine(named: machine.name).secureBoot == false)

        try await run(machine)
        await model.setSecureBoot(true)
        #expect(model.error(of: .secureBoot) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(!model.secureBoot && control.appliedChanges.isEmpty, "a running worker takes nothing")

        let windows = try await self.model(try await windows("win"))
        #expect(!windows.hasSecureBoot)
        await windows.setSecureBoot(true)
        #expect(
            windows.error(of: .secureBoot) as? ServiceError
                == .settingOutOfRange(FailureReason(SecureBootError.notOnThisMachine)))
    }

    // A Linux or Windows machine with a display, changed while stopped (ADR-0157, ADR-0193).
    @Test func setsAccelerationForAMachineWithADisplay() async throws {
        var machine = try await machine()
        let headless = try await model(machine)
        #expect(!headless.hasAcceleratedGraphics)
        await headless.setAcceleratedGraphics(true)
        #expect(
            headless.error(of: .acceleratedGraphics) as? ServiceError
                == .settingOutOfRange(FailureReason(AcceleratedGraphicsError.notOnThisMachine)))

        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        let model = try await model(machine)
        #expect(model.hasAcceleratedGraphics && !model.acceleratedGraphics)
        await model.setAcceleratedGraphics(true)
        #expect(model.acceleratedGraphics && model.error(of: .acceleratedGraphics) == nil)
        #expect(try await library.machine(named: machine.name).acceleratedGraphics == true)

        try await run(machine)
        await model.setAcceleratedGraphics(false)
        #expect(model.error(of: .acceleratedGraphics) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(model.acceleratedGraphics && control.appliedChanges.isEmpty, "a running worker takes nothing")

        // Windows shows the switch on until the person turns it off, with Direct3D's footer; the supervisor's tests
        // turn it off (ADR-0193).
        let windows = try await self.model(try await windows("win"))
        #expect(windows.hasAcceleratedGraphics && windows.acceleratedGraphics && windows.isWindows)
        #expect(!model.isWindows)
    }

    // The Display pane offers the switch to a Linux machine with a display on the engine too (ADR-0193).
    @Test func offersAccelerationOnTheEngine() async throws {
        var engine = try await machine("engine")
        engine.chosenEngine = .hypervisor
        engine.processor = .standard
        engine.secureBoot = nil
        engine.display = DisplaySpec(width: 1600, height: 900)
        try await store.update(engine)
        let model = try await model(engine)
        #expect(model.hasAcceleratedGraphics && !model.acceleratedGraphics)
        await model.setAcceleratedGraphics(true)
        #expect(model.acceleratedGraphics && model.error(of: .acceleratedGraphics) == nil)
        let recorded = try await library.machine(named: "engine")
        #expect(recorded.acceleratedGraphics == true && recorded.engine == .hypervisor)
        #expect(!recorded.engineFacts.has.contains(.memorySnapshots), "its GPU saves no state")
    }

    @Test func aSuspensionWithRosettaOnAMacWithoutItStartsOnlyFromItsDisk() async throws {
        let machine = try await machine()
        _ = try await supervisor.change(.rosetta(true), of: machine.name)
        var saved = Suspension(savedAt: .now, hostBuild: "26A434", bytes: 3 << 30, flushed: true, networkPath: .direct)
        saved.rosetta = true
        await store.suspend(machine.id, saved)
        rosettaAvailability.withLock { $0 = .notInstalled }
        let model = try await model(machine)
        #expect(model.rosettaNote == .savedMemoryNeedsIt(.notInstalled))

        await store.suspend(
            machine.id,
            Suspension(savedAt: .now, hostBuild: "26A434", bytes: 3 << 30, flushed: true, networkPath: .direct))
        #expect(await model.load() && model.rosettaNote == .notInstalled)
    }

    @Test func followsChangesFromTheCLI() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }

        _ = try await supervisor.change(.cpuCount(5), of: "dev")

        try await observing { model.configuration?.cpuCount == 5 }
    }

    @Test func aDeletedMachineEndsTheRunWithoutAnAlert() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        try #require(await service.untilCalls("events", atLeast: asked + 2))

        try await supervisor.deleteMachine(named: "dev")

        await running.value
        #expect(model.isGone && model.failure == nil)
    }

    // As for a window restored after its machine was deleted.
    @Test func aMachineDeletedBeforeTheFirstLoadEndsTheRun() async throws {
        let machine = try await machine()
        try await supervisor.deleteMachine(named: "dev")
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))

        await model.run()

        #expect(model.isGone && !model.isLoaded && model.failure == nil)
    }

    @Test func waitsQuietlyWhileTheConnectionIsInterrupted() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        defer { running.cancel() }
        try #require(await service.untilCalls("events", atLeast: asked + 2))

        service.interrupt(with: TestFailure())
        try await observing { model.connectionProblem != nil }
        let tries = service.calls("status")
        try #require(await service.untilCalls("status", atLeast: tries + 3))
        #expect(model.failure == nil && model.isLoaded && !model.isGone)
        _ = try await supervisor.change(.cpuCount(3), of: "dev")
        service.restart(as: supervisor)

        try await observing { model.connectionProblem == nil && model.configuration?.cpuCount == 3 }
        #expect(model.failure == nil)
    }

    @Test func windowRequestsAreTakenOnce() {
        let requests = WindowRequests()
        let machine = VirtualMachineID()
        requests.requestPane(.network, of: machine)
        requests.requestSnapshotSheet(of: machine)
        #expect(requests.takePane(of: machine) == .network && requests.takePane(of: machine) == nil)
        #expect(requests.takeSnapshotSheet(of: machine) && !requests.takeSnapshotSheet(of: machine))
    }

    // A file opened with OSMates waits for the creator with its descriptor, and a newer one replaces it and closes the
    // older one's (ADR-0122).
    @Test func theNewestCreationFileWaitsAndIsTakenOnce() throws {
        let requests = WindowRequests()
        weak var older: FileHandle?
        weak var newer: FileHandle?
        try autoreleasepool {
            let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "a.iso")
            older = file.handle
            requests.requestCreation(OpenedFile(name: file.name, content: .installationFile(file, .iso)))
        }
        #expect(older != nil)
        let newerID = try autoreleasepool {
            let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "b.ipsw")
            newer = file.handle
            let opened = OpenedFile(name: file.name, content: .installationFile(file, .ipsw))
            requests.requestCreation(opened)
            return opened.id
        }
        #expect(older == nil && newer != nil)

        #expect(requests.creationFile?.id == newerID)
        autoreleasepool {
            #expect(requests.takeCreationFile()?.id == newerID)
        }
        #expect(newer == nil, "a creator that took it and dropped it closed it")
        #expect(requests.takeCreationFile() == nil && requests.creationFile == nil)
    }
}
