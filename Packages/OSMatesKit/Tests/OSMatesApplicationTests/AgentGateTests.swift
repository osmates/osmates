import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd's own boundary, below whatever `osmates mcp` lists or filters (ADR-0077).
@Suite(.timeLimit(.minutes(1))) struct AgentGateTests {
    let world = AgentWorld()

    // A call, what a client that may do nothing yet is asked for it, in order, and whether it takes the machine's lease
    // once allowed; nil leaves that to a test of its own.
    struct Call: Sendable {
        var name: String
        var asked: [PermissionTarget.EncodedCase] = [.machine]
        var leases: Bool?
        var body: @Sendable (AgentGate, MachineConfiguration) async throws -> Void
    }

    static let process = GuestProcessRequest(["id"])
    static let calls: [Call] = [
        Call(name: "info", leases: false) { gate, machine in
            _ = try await gate.info(of: machine.name)
        },
        Call(name: "screenshot", leases: false) { gate, machine in
            _ = try await gate.screenshot(of: machine.id)
        },
        Call(name: "display state", leases: false) { gate, machine in
            _ = try await gate.displayState(of: machine.id)
        },
        Call(name: "wait for display", leases: false) { gate, machine in
            _ = try await gate.waitForDisplay(of: machine.id, until: .stable(quiet: .zero), timeout: .zero)
        },
        Call(name: "wait for agent", leases: false) { gate, machine in
            _ = try await gate.waitForGuestAgent(of: machine.id, upTo: .zero)
        },
        Call(name: "thumbnail", leases: false) { gate, machine in
            _ = try await gate.thumbnail(of: machine.id)
        },
        Call(name: "snapshots", leases: false) { gate, machine in
            _ = try await gate.snapshots(of: machine.name, includingReclaimableBytes: false)
        },
        Call(name: "snapshot screen", leases: false) { gate, machine in
            _ = try await gate.snapshotScreen("x", of: machine.name)
        },
        Call(name: "resource limits", leases: false) { gate, machine in
            _ = try await gate.resourceLimits(of: machine.name)
        },
        Call(name: "log", leases: false) { gate, machine in
            _ = try await gate.log(.events, of: machine.name, limit: 10)
        },
        Call(name: "events", leases: false) { gate, machine in
            _ = try await gate.events(after: nil, of: machine.name, waiting: .zero)
        },
        Call(name: "perform", leases: true) { gate, machine in
            try await gate.perform([.press(Keystroke(.a))], on: machine.id)
        },
        Call(name: "resize", leases: true) { gate, machine in
            _ = try await gate.resizeDisplay(of: machine.name, width: 1024, height: 768, scale: nil)
        },
        Call(name: "sign in", leases: true) { gate, machine in
            _ = try await gate.signIn(machine.name, assumingLocked: false)
        },
        Call(name: "run", leases: true) { gate, machine in
            _ = try await gate.guest(.startProcess(Self.process, id: "0123456789abcdef", again: false), in: machine.id)
        },
        Call(name: "read", leases: false) { gate, machine in
            _ = try await gate.guest(.readFile(path: "/etc/hosts", offset: 0, length: 10), in: machine.id)
        },
        Call(name: "write", leases: true) { gate, machine in
            _ = try await gate.guest(
                .writeFile(GuestFileWrite(path: "/tmp/a", offset: 0, data: Data(), truncates: true)), in: machine.id)
        },
        Call(name: "snapshot", leases: true) { gate, machine in
            _ = try await gate.createSnapshot(of: machine.name, named: nil, includingMemory: false)
        },
        Call(name: "revert", leases: true) { gate, machine in
            _ = try await gate.revert(machine.name, to: "x")
        },
        Call(name: "delete snapshot", leases: true) { gate, machine in
            try await gate.deleteSnapshot("x", of: machine.name)
        },
        Call(name: "start", leases: true) { gate, machine in
            _ = try await gate.startMachine(named: machine.name)
        },
        Call(name: "stop", leases: true) { gate, machine in
            try await gate.stop(machine.id, force: false)
        },
        Call(name: "delete", asked: [.deletion], leases: nil) { gate, machine in
            try await gate.deleteMachine(named: machine.name)
        },
        Call(name: "grow disk", leases: true) { gate, machine in
            _ = try await gate.startJob(.growDisk(machine: machine.name, size: 16 << 30), media: nil)
        },
        Call(name: "clone", asked: [.newMachines, .machine], leases: false) { gate, machine in
            _ = try await gate.cloneMachine(CloneRequest(source: machine.name, name: "copy"))
        },
        Call(name: "create", asked: [.newMachines], leases: nil) { gate, _ in
            _ = try await gate.startJob(
                .createMachine(
                    MachineRequest(
                        name: "new", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)),
                media: nil)
        },
        // The Mac fetches what an agent names (ADR-0090).
        Call(name: "offered checksum", asked: [.newMachines], leases: nil) { gate, _ in
            _ = try await gate.offeredChecksum(for: URL(string: "https://dl.example/os.qcow2")!)
        },
        Call(name: "estimate by URL", asked: [.newMachines], leases: nil) { gate, _ in
            _ = try await gate.storageEstimate(
                template: MachineTemplate.linuxImage.id, diskSize: 32 << 30, file: nil,
                imageURL: URL(string: "https://dl.example/os.qcow2")!, image: nil, volume: nil,
                macOSVersion: nil)
        },
        Call(name: "throwaway run", asked: [.newMachines, .machine], leases: false) { gate, machine in
            _ = try await gate.startJob(.run(RunRequest(source: machine.name, process: Self.process)), media: nil)
        },
        Call(name: "exec job", leases: true) { gate, machine in
            _ = try await gate.startJob(.execute(machine: machine.name, process: Self.process, input: nil), media: nil)
        },
        Call(name: "list forwards", leases: false) { gate, machine in
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [])
        },
        // An agent narrows a machine's network access with the lease (ADR-0086).
        Call(name: "narrow egress", leases: true) { gate, machine in
            _ = try await gate.change(.egress(.mode(.blocked)), of: machine.name)
        },
        Call(name: "remove a forward", leases: true) { gate, machine in
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [PortForward.Key(hostPort: 8080)])
        },
        Call(name: "push", asked: [.machine, .folder], leases: true) { gate, machine in
            _ = try await gate.startJob(
                .transfer(
                    FileTransfer(
                        machine: machine.name, direction: .push,
                        paths: FileCopy(host: "/Users/me/Downloads/a.txt", guest: "/tmp/a.txt"))),
                media: nil)
        },
        Call(name: "workspace push", asked: [.machine, .folder], leases: true) { gate, machine in
            _ = try await gate.startJob(
                .workspacePush(
                    machine: machine.name, request: WorkspaceRequest(folder: "/Users/me/Documents/app"),
                    replace: false),
                media: nil)
        },
        // The machine is stopped, so the diff starts and stops it.
        Call(name: "workspace diff", asked: [.machine, .folder], leases: true) { gate, machine in
            _ = try await gate.startJob(
                .workspaceDiff(machine: machine.name, output: "/Users/me/Downloads/app.patch"), media: nil)
        },
        Call(name: "pull", asked: [.machine, .folder], leases: false) { gate, machine in
            _ = try await gate.startJob(
                .transfer(
                    FileTransfer(
                        machine: machine.name, direction: .pull,
                        paths: FileCopy(host: "/Users/me/Downloads/a.txt", guest: "/tmp/a.txt"))),
                media: nil)
        },
    ]

    // Allows each question a call raises, as the person would for the call, and returns what was asked; other errors,
    // such as a stopped machine's, come after the authorization this is about.
    func allowing(_ body: () async throws -> Void) async throws -> [ApprovalSubject] {
        var asked: [ApprovalSubject] = []
        while asked.count < 4 {
            do {
                try await body()
                return asked
            } catch ServiceError.approvalPending(let ticket) {
                let question = try await world.question(ticket)
                asked.append(question.subject)
                try await world.access.answer(ticket.id, with: .allow(try #require(question.durations.last)))
            } catch {
                return asked
            }
        }
        throw TestFailure(description: "It still asks.")
    }

    @Test(arguments: calls.map(\.name)) func eachCallNeedsItsYesesAndTheLease(_ name: String) async throws {
        let call = try #require(Self.calls.first { $0.name == name })
        let machine = try await world.machine()
        let session = try await world.session()
        let gate = world.gate(session)

        let asked = try await allowing { try await call.body(gate, machine) }

        #expect(asked.flatMap(\.targets).map(\.encodedCase) == call.asked, "\(name)")
        if let leases = call.leases {
            let holder = try await world.supervisor.info(of: machine.name).control?.holder.session
            #expect((holder == session.id) == leases, "\(name)")
        }
    }

    // A person who holds the machine, or a pause, refuses the call and leaves the answer for its next try.
    @Test func anAnswerIsNotLostToAMachineAnotherHolds() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse()
        try await world.allowUse(to: AgentWorld.codex.executable)
        let codex = world.gate(try await world.session(501, client: AgentWorld.codex, clientProcess: 301))
        try await codex.perform([.press(Keystroke(.a))], on: machine.id)
        let gate = world.gate(try await world.session())
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let add = { _ = try await gate.changeForwards(of: machine.name, adding: [web], removing: []) }
        let ticket = try await world.ticket(add)
        try await world.access.answer(ticket.id, with: .allow(.once))

        await #expect { try await add() } throws: { error in
            if case ServiceError.controlHeld = error { true } else { false }
        }
        try await codex.releaseControl(of: machine.name)

        try await add()
        _ = try await world.ticket {
            _ = try await gate.changeForwards(
                of: machine.name, adding: [PortForward(hostPort: 8081, guestPort: 81)], removing: [])
        }
    }

    // Two calls at once with one answer for one call: the second asks again.
    @Test func anAnswerForOneCallLetsOneThrough() async throws {
        let machine = try await world.machine()
        try await world.allowUse()
        let gate = world.gate(try await world.session())
        let pull = { @Sendable in
            _ = try await gate.startJob(
                .transfer(
                    FileTransfer(
                        machine: machine.name, direction: .pull,
                        paths: FileCopy(host: "/Users/me/Downloads/a.txt", guest: "/tmp/a.txt"))), media: nil)
        }
        let ticket = try await world.ticket(pull)
        try await world.access.answer(ticket.id, with: .allow(.once))

        let asked = await withTaskGroup(of: Bool.self) { group in
            for _ in 1...2 {
                group.addTask {
                    do {
                        try await pull()
                        return false
                    } catch {
                        return true
                    }
                }
            }
            return await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
        }

        #expect(asked == 1)
    }

    @Test func viewOnlyStopsTheNextCall() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse()
        let gate = world.gate(try await world.session())
        try await gate.perform([.press(Keystroke(.a))], on: machine.id)

        try await world.grant(.machine(machine.id), viewOnly: true)

        _ = try await gate.screenshot(of: machine.id)
        #expect(try await gate.info(of: "dev", includingSpace: false).access == .viewOnly)
        await #expect { try await gate.perform([.press(Keystroke(.b))], on: machine.id) } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .viewOnly
        }
    }

    // An agent's growth takes the lease, so its session's snapshot has the size before, which Undo gives back
    // (ADR-0088).
    @Test func undoGivesBackTheSizeBeforeAnAgentGrewTheDisk() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        let started = try await gate.startJob(.growDisk(machine: machine.name, size: 16 << 30), media: nil)
        let ended = try await gate.job(started.id, waiting: .seconds(30))

        #expect(ended.state == .succeeded, "\(ended)")
        #expect(try await world.library.machine(named: "dev").diskSize == 16 << 30)
        let taken = try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record)
            .filter { $0.session != nil }
        #expect(taken.map(\.hardware.diskSize) == [8 << 30] && taken.first?.partitionGrowth == nil)

        try await world.undoAgentSession(of: "dev")

        let undone = try await world.library.machine(named: "dev")
        #expect(undone.diskSize == 8 << 30 && undone.partitionGrowth == nil)
    }

    // Each snapshot keeps its own rule, and Undo Agent Session goes back to the session's (ADR-0094).
    @Test func anAgentsStartOnAnotherVersionSavesItsSessionThenTheUpdate() async throws {
        let world = AgentWorld(build: FakeInstalledApp.a)
        _ = try await world.machine()
        var machine = try await world.library.machine(named: "dev")
        machine.lastBuild = FakeInstalledApp.b
        try await world.store.update(machine)
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        _ = try await gate.startMachine(named: "dev", options: StartOptions())

        let taken = try await world.library.snapshots(of: machine)
        #expect(taken.map(\.origin.kind) == [.agentSession, .beforeUpdate], "\(taken.map(\.origin))")
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        try await world.undoAgentSession(of: "dev")
        #expect(await world.store.reverts.last?.snapshot == taken.first?.id)
    }

    // A workspace's folder is asked about as a copy's is (ADR-0082).
    @Test func anAllowedFolderCoversAWorkspace() async throws {
        let machine = try await world.machine()
        try await world.allowUse()
        try await world.grant(.folder(path: "/Users/me/Documents", access: .from))
        let gate = world.gate(try await world.session())
        let push = { (folder: String) in
            _ = try await gate.startJob(
                .workspacePush(machine: machine.name, request: WorkspaceRequest(folder: folder), replace: false),
                media: nil)
        }

        #expect(try await allowing { try await push("/Users/me/Documents/app") }.isEmpty)
        let ticket = try await world.ticket { try await push("/Users/me/Downloads/app") }
        #expect(try await world.question(ticket).subject == .folder(path: "/Users/me/Downloads", access: .from))
    }

    // ADR-0147 point 8: an export writes a file of the Mac's, whose path comes from the descriptor.
    @Test func anExportAsksAboutItsFolder() async throws {
        let machine = try await world.machine()
        world.files.addFolder("/Users/me/Exports")
        world.files.hand("dev.qcow2", from: "/Users/me/Exports/dev.qcow2")
        try await world.allowUse()
        let gate = world.gate(try await world.session())
        let file = HandedSource(HandedFile(handle: FileHandle.nullDevice, name: "dev.qcow2"))

        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .exportDisk(DiskExportRequest(machine: machine.name, format: .qcow2)), media: file)
        }

        #expect(try await world.question(ticket).subject == .folder(path: "/Users/me/Exports", access: .into))
    }

    // ADR-0082 point 11: a workspace's diff comes out at an agent's stop, whatever its request says.
    @Test func anAgentsStopTakesTheDiff() async throws {
        var machine = try await world.machine()
        machine.isEphemeral = true
        machine.workspace = WorkspaceRecord(
            folder: "/Users/me/app", guestPath: "/home/me/app", isGitWorkTree: false, files: 1, bytes: 1)
        try await world.store.update(machine)
        try await world.run(machine)
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        _ = try await gate.stop(machine.id, force: false, workspace: .discard)

        #expect(try await world.library.machine(named: "dev").workspace != nil, "not let go as .discard would")
    }

    @Test func takingTheLeaseAsksForTheMachine() async throws {
        let machine = try await world.machine()
        let gate = world.gate(try await world.session())
        let acquire = { try await gate.acquireControl(of: machine.name, minutes: 5, waiting: .zero) }

        _ = try await world.ticket { _ = try await acquire() }
        try await world.allowUse()

        #expect(try await acquire().length == 5)
    }

    // Installation media handed to a creation is a file of the Mac's, whose folder is asked about.
    @Test func handedMediaIsAskedAbout() async throws {
        world.files.hand("win.iso", from: "/Users/me/Downloads/win.iso")
        try await world.grant(.newMachines)
        let gate = world.gate(try await world.session())
        let creation = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)

        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .createMachine(creation), media: HandedFile(handle: FileHandle.nullDevice, name: "win.iso"))
        }

        #expect(
            try await world.question(ticket).subject
                == .folder(path: "/Users/me/Downloads", access: .from))
    }

    // A disk image by path is a file of the Mac's, whose folder is asked about; one by URL, and user-data, ask nothing beyond
    // creating machines (ADR-0090).
    @Test func aDiskImagesPathIsAskedAboutAndItsURLIsNot() async throws {
        world.files.hand("alpine.qcow2", from: "/Users/me/Downloads/alpine.qcow2")
        try await world.grant(.newMachines)
        let gate = world.gate(try await world.session())
        var byPath = MachineRequest(template: .linuxImage, name: "alpine")
        byPath.installationFileName = "alpine.qcow2"
        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .createMachine(byPath), media: HandedFile(handle: FileHandle.nullDevice, name: "alpine.qcow2"))
        }
        #expect(
            try await world.question(ticket).subject
                == .folder(path: "/Users/me/Downloads", access: .from))

        var byURL = MachineRequest(template: .linuxImage, name: "web")
        byURL.imageURL = URL(string: "https://dl.example/os.qcow2")
        byURL.checksum = .digest(FileDigest(algorithm: .sha256, hex: String(repeating: "a", count: 64)))
        byURL.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        _ = try await gate.startJob(.createMachine(byURL), media: nil)
    }

    // A handed file outside another app's machine's folder refuses the job (ADR-0117).
    @Test func anImportAsksAboutItsFolder() async throws {
        world.files.addFolder("/Users/me/VMs/Windows 11")
        world.files.hand("Windows 11.vmx", from: "/Users/me/VMs/Windows 11/Windows 11.vmx")
        world.files.hand("Windows 11.vmdk", from: "/Users/me/VMs/Windows 11/Windows 11.vmdk")
        world.files.hand("other.vmdk", from: "/Users/me/Elsewhere/other.vmdk")
        try await world.grant(.newMachines)
        let gate = world.gate(try await world.session())
        var request = MachineRequest(template: .windowsImport, name: "win")
        request.importIdentity = .keep
        func source(_ names: [String]) -> HandedSource {
            HandedSource(
                folder: "/tmp/not-taken", chosen: nil, entries: names,
                files: names.map { HandedFile(handle: FileHandle.nullDevice, name: $0) })
        }

        let ticket = try await world.ticket {
            _ = try await gate.startJob(.createMachine(request), media: source(["Windows 11.vmx", "Windows 11.vmdk"]))
        }
        #expect(
            try await world.question(ticket).subject
                == .folder(path: "/Users/me/VMs/Windows 11", access: .from))

        await #expect(throws: ServiceError.invalidInput("The handed files do not lie in one folder.")) {
            _ = try await gate.startJob(.createMachine(request), media: source(["Windows 11.vmx", "other.vmdk"]))
        }
    }

    @Test func theSurveyAsksAsTheImportDoesAndTheDiscIsThePersons() async throws {
        world.files.addFolder("/Users/me/VMs")
        world.files.hand("disk.vmdk", from: "/Users/me/VMs/disk.vmdk")
        try await world.grant(.newMachines)
        let gate = world.gate(try await world.session())
        let ticket = try await world.ticket {
            _ = try await gate.surveyImport(HandedSource(HandedFile(handle: FileHandle.nullDevice, name: "disk.vmdk")))
        }
        #expect(
            try await world.question(ticket).subject
                == .folder(path: "/Users/me/VMs", access: .from))
        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "Saving the preparation disc", reason: .personOnly))
        ) {
            try await gate.writePreparationDisc(into: FileHandle.nullDevice)
        }
    }

    // An estimate without a URL reads only the volume.
    @Test func estimatesWithoutAURLAskNothing() async throws {
        let gate = world.gate(try await world.session())
        _ = try await gate.storageEstimate(
            template: "debian-13", diskSize: 8 << 30, file: nil, imageURL: nil, image: nil, volume: nil,
            macOSVersion: nil)
    }

    // A run without the virtio GPU and a driver install are the person's, from the command line, as a call or a job
    // (ADR-0114).
    @Test func refusesTheBasicDisplayAndTheDriversToAnAgent() async throws {
        _ = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        for options in [
            StartOptions(basicDisplay: true), StartOptions(installsDrivers: true), StartOptions(discardsChanges: true),
        ] {
            for asJob in [false, true] {
                do {
                    if asJob {
                        _ = try await gate.startJob(
                            .startMachine(name: "dev", readiness: .running, options: options), media: nil)
                    } else {
                        _ = try await gate.startMachine(named: "dev", options: options)
                    }
                    Issue.record("The agent started dev with \(options).")
                } catch ServiceError.notPermitted(let denial) {
                    #expect(denial.reason == .personOnly, "\(denial)")
                }
            }
        }
        #expect(world.launcher.launched.isEmpty)
    }

    // Backups are the person's setting (ADR-0124 point 7).
    @Test func refusesChangingBackups() async throws {
        let gate = world.gate(try await world.session())

        do {
            try await gate.setMachineBackups(included: true)
            Issue.record("The agent changed backups.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly && denial.operation == "Changing backups")
        }
        #expect(try await world.supervisor.status().backsUpMachines == false)
    }

    // A template is the person's to make and turn back; an agent clones it (ADR-0161).
    @Test func refusesMakingTemplatesAndClonesThem() async throws {
        _ = try await world.machine()
        try await world.allowUse(for: .always)
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())

        for (operation, makes) in [("Making a template", true), ("Turning a template back into a machine", false)] {
            do {
                _ = try await makes ? gate.makeTemplate(of: "dev") : gate.removeTemplate(of: "dev")
                Issue.record("The agent did: \(operation).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly && denial.operation == operation)
            }
        }
        #expect(try await world.supervisor.library().templates.isEmpty)

        _ = try await world.supervisor.template(of: "dev")
        let clone = try await gate.cloneMachine(CloneRequest(source: "dev", name: "web"))
        #expect(clone.origin?.templateSince != nil && !clone.isTemplate)
    }

    // The snapshot a session began with is the person's way back, whatever the agent names it by.
    @Test func aSessionsSnapshotIsNotTheAgentsToDelete() async throws {
        let machine = try await world.machine()
        try await world.allowUse()
        let gate = world.gate(try await world.session())
        _ = try await gate.createSnapshot(of: machine.name, named: "mine", includingMemory: false)
        let began = try #require(
            try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record).first {
                $0.session != nil
            })
        _ = try await gate.createSnapshot(of: machine.name, named: began.id.uuidString, includingMemory: false)

        for reference in [began.name, began.id.uuidString] {
            do {
                try await gate.deleteSnapshot(reference, of: machine.name)
                Issue.record("The agent deleted its session's snapshot by \(reference).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
        try await gate.deleteSnapshot("mine", of: machine.name)
        #expect(
            try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).contains {
                $0.id == began.id
            })
    }

    @Test func aReadOnlySessionIsRefusedBelowTheMCPFilter() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session(profile: .readOnly))

        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "running programs in dev", reason: .profile(.readOnly)))
        ) {
            _ = try await gate.guest(
                .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), in: machine.id)
        }
    }

    @Test func specFilesPasswordsSettingsAndSharesAreRefused() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        let refusals: [@Sendable () async throws -> Void] = [
            { _ = try await gate.start(Fixtures.spec()) },
            { try await gate.setPassword("x", of: machine.name) },
            { _ = try await gate.change(.clipboard(.both), of: machine.name) },
            {
                _ = try await gate.change(
                    .share(SharedFolder(name: "home", folder: URL(filePath: "/Users/me"))), of: machine.name)
            },
            { _ = try await gate.sshEndpoint(of: machine.name, user: nil, renewHostKey: false) },
            { _ = try await gate.openGuestStream(of: machine.name, port: 22) },
            { _ = try await gate.change(.forward(PortForward(hostPort: 8080, guestPort: 80)), of: machine.name) },
            { _ = try await gate.change(.unforward(PortForward.Key(hostPort: 8080)), of: machine.name) },
            { _ = try await gate.change(.keepsMacAwake(true), of: machine.name) },
            { _ = try await gate.control(.resume, of: machine.name) },
            { _ = try await gate.undoAgentSession(of: machine.name, expecting: UUID()) },
            { _ = try await gate.editSnapshot("x", of: machine.name, SnapshotEdit(isKept: true)) },
            { try await gate.pause(machine.id) },
            { _ = try await gate.requestShutDown(machine.id) },
            { _ = try await gate.startJob(.compactDisk(machine: machine.name), media: nil) },
            {
                _ = try await gate.grant(
                    GrantRequest(client: "x", target: .newMachines, duration: .day))
            },
            { try await gate.answer(ApprovalID(), with: .allow(.always)) },
            { _ = try await gate.remountShares(of: machine.name) },
        ]
        for refusal in refusals {
            do {
                try await refusal()
                Issue.record("An agent's session did something the person's alone.")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
    }

    // Rosetta is the person's setting, which an agent's session never turns on (ADR-0134).
    @Test func agentsCannotTurnOnRosetta() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        do {
            _ = try await gate.change(.rosetta(true), of: machine.name)
            Issue.record("An agent's session turned Rosetta on.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly)
        }
        #expect(try await world.library.machine(named: machine.name).rosetta == nil)
    }

    // A disc is the person's: no tool and no session changes it (ADR-0152).
    @Test func refusesDiscChanges() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        for change: DiscChange in [
            .insert(URL(filePath: "/Users/me/osmdisc1.iso"), drive: 1, force: false), .eject(drive: 1, force: true),
        ] {
            do {
                _ = try await gate.change(.disc(change), of: machine.name)
                Issue.record("An agent's session changed a disc.")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
        #expect(try await world.library.machine(named: machine.name).disc == nil)
    }

    // Widening is the person's, whatever the session holds (ADR-0086 decision 13).
    @Test func aWideningIsPersonOnly() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        _ = try await gate.change(.egress(.mode(.blocked)), of: machine.name)
        for edit in [EgressEdit.mode(.open), .allow([try EgressRule("example.com")])] {
            await #expect {
                _ = try await gate.change(.egress(edit), of: machine.name)
            } throws: { error in
                guard case ServiceError.notPermitted(let denial) = error else { return false }
                return denial.reason == .personOnly
            }
        }
        #expect(try await world.library.machine(named: machine.name).egress == .blocked)
    }

    @Test func noOtherSettingReachesAnAgent() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        await #expect(throws: ServiceError.self) { _ = try await gate.change(.clipboard(.both), of: machine.name) }
    }

    @Test func restartIsPersonOnly() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        await #expect {
            _ = try await gate.restartMachine(named: machine.name)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
    }

    // As a job and at once, as vm_clone asks: a blocked source with rules gives no open clone, nor an allowlist one
    // that would let its rules out; a clone as narrow passes.
    @Test func aCloneIsNeverWiderThanItsSource() async throws {
        let machine = try await world.machine()
        let rules = [try EgressRule("example.com")]
        _ = try await world.supervisor.change(
            .egress(.replace(EgressPolicy(mode: .blocked, rules: rules))), of: machine.name)
        try await world.allowUse(for: .always)
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let personOnly: @Sendable (any Error) -> Bool = { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        await #expect {
            _ = try await gate.startJob(
                .cloneMachine(CloneRequest(source: machine.name, name: "wide", egress: .open)), media: nil)
        } throws: { personOnly($0) }
        for wider in [EgressPolicy.open, EgressPolicy(mode: .allowlist, rules: rules)] {
            await #expect {
                _ = try await gate.cloneMachine(CloneRequest(source: machine.name, name: "wide", egress: wider))
            } throws: { personOnly($0) }
        }
        let narrow = try await gate.cloneMachine(
            CloneRequest(source: machine.name, name: "narrow", egress: EgressPolicy(mode: .blocked, rules: rules)))
        #expect(narrow.egressPolicy.mode == .blocked)
    }

    // An agent's sandbox of an open machine may be blocked but gets no rule beyond the preset's, as a job or at once
    // (ADR-0082 point 12).
    @Test func anAgentsSandboxIsNeverWiderThanThePresetGivesIt() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let personOnly: @Sendable (any Error) -> Bool = { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        let mac = EgressPolicy(mode: .allowlist, rules: [try EgressRule("tcp host:22")])
        await #expect {
            _ = try await gate.startJob(
                .cloneMachine(CloneRequest(source: machine.name, name: "wide", preset: .agentSandbox, egress: mac)),
                media: nil)
        } throws: { personOnly($0) }
        await #expect {
            _ = try await gate.cloneMachine(
                CloneRequest(source: machine.name, name: "wide", preset: .agentSandbox, egress: mac))
        } throws: { personOnly($0) }
        let sandbox = try await gate.cloneMachine(
            CloneRequest(source: machine.name, name: "sandbox", preset: .agentSandbox))
        #expect(sandbox.egressPolicy == MachinePreset.agentSandbox.egress(from: .open).policy)
        let blocked = try await gate.cloneMachine(
            CloneRequest(
                source: machine.name, name: "blocked", preset: .agentSandbox,
                egress: EgressPolicy(mode: .blocked, rules: sandbox.egressPolicy.rules)))
        #expect(blocked.egressPolicy.mode == .blocked)
    }

    // A forward puts code the guest controls on a localhost port of the Mac: the person answers each request that adds
    // one, whatever the session holds (ADR-0084).
    @Test func anAdditionAsksEachTime() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        let web = PortForward(hostPort: 8080, guestPort: 80)

        for forward in [web, PortForward(hostPort: 8081, guestPort: 81)] {
            let ticket = try await world.ticket {
                _ = try await gate.changeForwards(of: machine.name, adding: [forward], removing: [])
            }
            let question = try await world.question(ticket)
            #expect(
                question.subject
                    == .forward(machine.id, name: "dev", forwards: [forward]))
            #expect(question.durations == [.once])
            try await world.access.answer(ticket.id, with: .allow(.once))
            _ = try await gate.changeForwards(of: machine.name, adding: [forward], removing: [])
        }
        #expect(try await world.supervisor.info(of: "dev").configuration?.forwards?.count == 2)
        // Removing asks nothing more.
        _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [web.key])

        let refused = PortForward(hostPort: 9000, guestPort: 9000)
        let ticket = try await world.ticket {
            _ = try await gate.changeForwards(of: machine.name, adding: [refused], removing: [])
        }
        try await world.access.answer(ticket.id, with: .deny)
        await #expect(throws: ServiceError.self) {
            _ = try await gate.changeForwards(of: machine.name, adding: [refused], removing: [])
        }
        #expect(try await world.supervisor.info(of: "dev").configuration?.forwards?.map(\.hostPort) == [8081])
    }

    @Test func aReadOnlySessionCannotForward() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session(profile: .readOnly))

        #expect(try await gate.changeForwards(of: machine.name, adding: [], removing: []).isEmpty)
        await #expect {
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [PortForward.Key(hostPort: 8080)])
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .profile(.readOnly)
        }
    }

    @Test func followsOnlyItsOwnProcesses() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.notThisSessionsProcess("abcd")) {
            _ = try await gate.guest(
                .readOutput(process: "abcd", stream: .standardOutput, offset: 0, length: 10, wait: .zero),
                in: machine.id)
        }
        // Another session's id, sent as a start sent again, would answer for its program.
        try await world.run(machine)
        let other = world.gate(try await world.session(600))
        let id = "0123456789abcdef"
        _ = try await other.guest(
            .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: false), in: machine.id)
        await #expect(throws: ServiceError.notThisSessionsProcess(id)) {
            _ = try await gate.guest(
                .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: true), in: machine.id)
        }
        _ = try await other.guest(
            .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: true), in: machine.id)
    }

    func read(_ gate: some VirtualMachineService, _ request: AccessibilityReadRequest, on machine: VirtualMachineID)
        async throws -> AccessibilityRead
    {
        guard case .accessibilityTree(let read) = try await gate.guest(.accessibilityTree(request), in: machine) else {
            throw TestFailure(description: "no read")
        }
        return read
    }

    // Another session's read holds the screen as it was, perhaps before this session's grant (ADR-0142).
    @Test func aSessionComparesOnlyWithItsOwnReads() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())
        let other = world.gate(try await world.session(600))
        let first = try await read(gate, .tree(AccessibilityTreeRequest(), mode: .full), on: machine.id)
        let asked = world.control.guest.treeRequests.count

        await #expect(throws: ServiceError.noSuchElementRead(first.id)) {
            try await read(other, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        }
        #expect(world.control.guest.treeRequests.count == asked, "the worker is not asked")

        let own = try await read(gate, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        #expect(own.changes?.since == first.id)
        let persons = try await read(
            world.supervisor, .changes(since: own.id, timeout: .seconds(5)), on: machine.id)
        #expect(persons.changes?.since == own.id, "the person's command line names any kept read")
        await #expect(throws: ServiceError.noSuchElementRead(persons.id)) {
            try await read(gate, .changes(since: persons.id, timeout: .seconds(5)), on: machine.id)
        }
    }

    @Test func listsJobsOfObservedMachinesAndCancelsOnlyItsOwn() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let job = try await world.queue.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["sleep", "5"]), input: nil))
        let gate = world.gate(try await world.session())

        #expect(try await gate.jobs().isEmpty)
        await #expect(throws: ServiceError.noSuchJob(job.id.description)) { try await gate.job(job.id, waiting: .zero) }
        await #expect(throws: ServiceError.notThisSessionsJob(job.id.description)) { try await gate.cancelJob(job.id) }

        try await world.allowUse()
        #expect(try await gate.jobs().map(\.id) == [job.id])
        try? await world.queue.cancelJob(job.id)
    }

    @Test func filtersEventsAndJobs() async throws {
        let seen = try await world.machine("seen")
        let hidden = try await world.machine("hidden")
        try await world.run(seen, worker: 7)
        try await world.run(hidden, worker: 8)
        var jobs: [JobID] = []
        for name in ["seen", "hidden"] {
            let job = try await world.queue.startJob(
                .execute(machine: name, process: GuestProcessRequest(["sleep", "5"]), input: nil))
            jobs.append(job.id)
        }
        try await world.allowUse("seen")
        let gate = world.gate(try await world.session())

        let events = try await gate.events(after: nil, of: nil, waiting: .zero)

        #expect(!events.isEmpty && events.allSatisfy { $0.name == "seen" })
        #expect(try await gate.jobs().map(\.machine) == ["seen"])
        await #expect(throws: ServiceError.noSuchJob(jobs[1].description)) {
            try await gate.job(jobs[1], waiting: .zero)
        }
        for job in jobs {
            try? await world.queue.cancelJob(job)
        }
    }

    @Test func takesTheLeaseBeforeAChange() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse()
        let session = try await world.session()

        try await world.gate(session).perform([.press(Keystroke(.a))], on: machine.id)

        let info = try await world.supervisor.info(of: "dev")
        #expect(info.control?.holder.session == session.id)
        #expect(world.control.inputOrigins == [.agent])
        #expect(world.control.begunControls.first?.lease.holder.session == session.id)
    }

    @Test func aHeldMachineNamesItsHolder() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse()
        try await world.allowUse(to: AgentWorld.codex.executable)
        let first = try await world.session()
        try await world.gate(first).perform([.press(Keystroke(.a))], on: machine.id)
        let second = world.gate(try await world.session(501, client: AgentWorld.codex, clientProcess: 301))

        do {
            try await second.perform([.press(Keystroke(.b))], on: machine.id)
            Issue.record("The second session's change goes through.")
        } catch ServiceError.controlHeld(let holder, _) {
            #expect(holder == "“claude-code” by Anthropic PBC")
        }
        let deletion = try await world.ticket { try await second.deleteMachine(named: "dev") }
        try await world.access.answer(deletion.id, with: .allow(.once))
        do {
            try await second.deleteMachine(named: "dev")
            Issue.record("The second session deletes the machine.")
        } catch ServiceError.controlHeld(let holder, _) {
            #expect(holder == "“claude-code” by Anthropic PBC")
        }
    }

    // An agent's clone is its own, without the source's shares or clipboard.
    @Test func setsTheCreatorOnCreateAndClone() async throws {
        _ = try await world.machine()
        try await world.allowUse()
        try await world.grant(.newMachines)
        let session = try await world.session()

        let clone = try await world.gate(session).cloneMachine(
            CloneRequest(
                source: "dev", name: "copy", clipboard: .both,
                shares: [SharedFolder(name: "home", folder: URL(filePath: "/Users/me"))], creator: "someone else"))

        #expect(clone.creator == session.client.key)
        #expect(clone.shares.isEmpty && clone.clipboard == .off)
    }

    @Test func anAgentsCloneGetsNoShares() async throws {
        var machine = try await world.machine()
        machine.shares = [SharedFolder(name: "home", folder: URL(filePath: "/Users/me"))]
        try await world.store.update(machine)
        try await world.allowUse()
        try await world.grant(.newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy"))

        #expect(clone.shares.isEmpty)
    }

    @Test func anAgentsCloneOfARecordedMachineIsRecorded() async throws {
        var machine = try await world.machine()
        machine.recording = .on
        try await world.store.update(machine)
        try await world.allowUse()
        try await world.grant(.newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy", recording: .off))

        #expect(clone.recording == .on)
    }

    @Test func aPendingQuestionCarriesItsTicket() async throws {
        let machine = try await world.machine()
        let gate = world.gate(try await world.session())

        let ticket = try await world.ticket { _ = try await gate.info(of: machine.name) }

        #expect(ticket.summary == "Let “claude-code” by Anthropic PBC use “dev”?")
        #expect(try await !gate.waitForApproval(ticket.id, waiting: .zero, keepingOpen: false))
    }

    @Test func inputCarriesTheSessionAsOrigin() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.allowUse()

        try await world.gate(try await world.session()).perform([.press(Keystroke(.a))], on: machine.id)
        try await world.supervisor.perform([.press(Keystroke(.b))], on: machine.id)

        #expect(world.control.inputOrigins == [.agent, .person])
    }
}

// What reaches a suspended machine's guest says how it resumes, and takes no lease nor a session's snapshot (ADR-0064).
extension AgentGateTests {
    @Test func anAgentsInputOnASuspendedMachineTakesNoLease() async throws {
        let machine = try await world.machine()
        try await world.allowUse()
        await world.store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            try await gate.perform([.press(Keystroke(.a))], on: machine.id)
        }
        await #expect(throws: ServiceError.machineSuspended("dev")) {
            _ = try await gate.guest(.readFile(path: "/etc/hostname", offset: 0, length: 16), in: machine.id)
        }

        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
        #expect(world.control.inputOrigins.isEmpty)
    }
}

// An engine machine's sound reaches an agent without the Mac's device names, and an agent's clone of one is muted
// whatever its request says (ADR-0099 points 11 and 13).
extension AgentGateTests {
    func windowsMachine(sound: SoundSettings) async throws -> MachineConfiguration {
        var machine = try await world.machine()
        machine.operatingSystem = .windows
        machine.processor = ProcessorModel.standard(for: machine.engine)
        machine.memorySize = 4 << 30
        machine.sound = sound
        try await world.store.update(machine)
        return machine
    }

    @Test func anAgentLearnsNoMacSoundDevice() async throws {
        let machine = try await windowsMachine(sound: .standard)
        try await world.run(machine)
        world.control.soundDevices = ("MacBook Pro Speakers", "MacBook Pro Microphone")
        try await world.allowUse()
        #expect(try await world.supervisor.info(of: "dev").sound?.input?.device == "MacBook Pro Microphone")

        let info = try await world.gate(try await world.session()).info(of: "dev")

        let sound = try #require(info.sound)
        #expect(sound.output?.frames == 48_000 && sound.input?.frames == 48_000)
        #expect(sound.output?.device == nil && sound.input?.device == nil)
    }

    @Test func anAgentsCloneIsMuted() async throws {
        _ = try await windowsMachine(sound: .standard)
        try await world.allowUse()
        try await world.grant(.newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy", muted: false, tpm: .copy))

        #expect(clone.sound == .quiet)
    }
}
