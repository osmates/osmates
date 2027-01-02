import Foundation
import OSMatesDomain
import Testing

@Suite struct AgentOperationTests {
    let dev = MachineFacts(id: VirtualMachineID(), name: "dev", snapshotCount: 2)
    let spec = MachineFacts(id: VirtualMachineID(), name: "lab")
    let process = GuestProcessRequest(["whoami"])
    var use: ApprovalSubject { .machine(dev.id, name: "dev", shares: []) }

    let home = HomePlace(user: "ana", folder: .downloads)

    func classify(_ job: JobRequest, media: String? = nil) throws -> [AgentOperation] {
        let machines = ["dev": dev, "lab": spec]
        return try AgentOperation.classify(
            job, by: "me", media: media,
            place: { .folder(path: ($0 as NSString).deletingLastPathComponent, access: $1) },
            machine: { name in
                guard let facts = machines[name] else { throw AgentOperationError.personOnly(name) }
                return facts
            })
    }

    @Test func classifiesEveryGuestRequest() {
        let cases: [(GuestRequest, AgentOperation.Kind, Bool)] = [
            (.startProcess(process, id: "0123456789abcdef", again: false), .execute, true),
            (.startProcess(process, id: "0123456789abcdef", again: true), .execute, false),
            (.writeInput(process: "ab", data: Data(), offset: 0, closing: true, wait: .zero), .execute, false),
            (
                .readOutput(process: "ab", stream: .standardOutput, offset: 0, length: 1, wait: .zero), .execute,
                false
            ),
            (.readFile(path: "/etc/hosts", offset: 0, length: 1), .readFiles, false),
            (.fileStatus(path: "/etc"), .readFiles, false),
            (
                .writeFile(GuestFileWrite(path: "/tmp/a", offset: 0, data: Data(), truncates: true)), .writeFiles,
                true
            ),
            (.waitForProcess(process: "ab", wait: .zero), .execute, false),
            (.signalProcess(process: "ab", signal: .terminate), .execute, false),
            (.releaseProcess(process: "ab"), .execute, false),
            (.fileDigest(path: "/etc/hosts"), .readFiles, false),
            (.homeFiles(.list(home, limit: 1, after: nil)), .readFiles, false),
            (.homeFiles(.discard(home, upload: "0a")), .writeFiles, true),
            (.folders(.list(path: "/etc", limit: 1)), .readFiles, false),
            (.folders(.describe(path: "/etc")), .readFiles, false),
            (.folders(.makeFolder(path: "/a")), .writeFiles, true),
            (.folders(.remove(path: "/a", recursive: false)), .writeFiles, true),
            (.folders(.move(from: "/a", to: "/b")), .writeFiles, true),
            (.info, .observe, false),
            (.sessionState, .observe, false),
            (.listeningPorts, .observe, false),
            (.loginFocus(wait: .seconds(3)), .observe, false),
            (.clipboardState, .observe, false),
            (.readClipboard(part: .text, sequence: 1, offset: 0, length: 10), .observe, false),
            (.accessibilityTree(.tree(AccessibilityTreeRequest(), mode: .full)), .observe, false),
            (.accessibilityTree(.changes(since: "3f9a0c21", timeout: .seconds(5))), .observe, false),
            (.stageClipboard(stage: 1, offset: 0, total: 1, data: Data([1])), .input, true),
            (.setClipboard(ClipboardSet(stage: 1)), .input, true),
            (.elementAction(ElementAction(ref: "kqzxw3", kind: .invoke)), .input, true),
        ]
        for (request, kind, control) in cases {
            let operation = AgentOperation.classify(request, on: dev)
            #expect(operation.kind == kind, "\(request)")
            #expect(operation.needsControl == control, "\(request)")
            #expect(operation.needs == [use])
        }
    }

    @Test func classifiesEveryJobRequest() throws {
        let create = try classify(
            .createMachine(
                MachineRequest(name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)),
            media: "/Users/me/Downloads/win.iso")
        #expect(create.flatMap(\.needs) == [.newMachines, .folder(path: "/Users/me/Downloads", access: .from)])

        let clone = try classify(.cloneMachine(CloneRequest(source: "dev", name: "copy")))
        #expect(clone.count == 1 && clone[0].needs == [.newMachines, use] && !clone[0].needsControl)

        let run = try classify(
            .run(
                RunRequest(
                    source: "dev", process: process,
                    copiesIn: [
                        FileCopy(host: "/tmp/a/1", guest: "/in"), FileCopy(host: "/tmp/a/2", guest: "/in"),
                    ],
                    copiesOut: [FileCopy(host: "/tmp/a/out", guest: "/out")])))
        #expect(run.map(\.kind) == [.run, .copy, .copy, .copy] && !run.contains { $0.needsControl })
        #expect(
            Set(run.flatMap(\.needs)) == [
                .newMachines, use, .folder(path: "/tmp/a", access: .from), .folder(path: "/tmp/a", access: .into),
            ])

        for (direction, access) in [(FileTransfer.Direction.push, FolderAccess.from), (.pull, .into)] {
            let copy = try classify(
                .transfer(
                    FileTransfer(machine: "dev", direction: direction, paths: FileCopy(host: "/tmp/a", guest: "/a"))))
            #expect(copy.map(\.needs) == [[use, .folder(path: "/tmp", access: access)]])
            #expect(copy.map(\.needsControl) == [direction == .push])
        }

        for job: JobRequest in [
            .snapshot(machine: "dev", name: nil, includingMemory: false), .revert(machine: "dev", snapshot: "s"),
            .startMachine(name: "dev", readiness: .running),
        ] {
            let operations = try classify(job)
            #expect(operations.map(\.needs) == [[use]] && operations[0].needsControl, "\(job)")
        }
    }

    // Made for agents to clone (ADR-0162).
    @Test func cloningTheTemplateForAgentsNeedsOnlyNewMachines() {
        var template = dev
        template.isAgentTemplate = true
        #expect(AgentOperation.makeMachine(.clone, from: template).needs == [.newMachines])
    }

    @Test func deletingNeedsTheLeaseAndAsksUnlessTheClientMadeIt() {
        let delete = AgentOperation.delete(dev, by: "me")
        #expect(delete.needsControl && delete.needs == [.deleteMachine(dev.id, name: "dev", snapshots: 2)])
        var mine = dev
        mine.creator = "me"
        #expect(AgentOperation.delete(mine, by: "me").needs == [use])
    }

    @Test func specFilesPasswordsSettingsAndSharesAreNeverAllowed() {
        #expect(throws: AgentOperationError.personOnly("Compacting a disk")) {
            try classify(.compactDisk(machine: "dev"))
        }
        // It installs with the account's password and restarts the guest; an agent runs softwareupdate itself
        // (ADR-0133).
        #expect(throws: AgentOperationError.personOnly("Updating macOS")) {
            try classify(.updateMacOS(machine: "dev", label: nil, install: false))
        }
        // It suspends BitLocker in the guest, which puts the drive's key in the clear for a start (ADR-0172).
        for withoutAgent in [false, true] {
            #expect(throws: AgentOperationError.personOnly("Updating a machine's firmware")) {
                try classify(.updateFirmware(machine: "dev", withoutAgent: withoutAgent))
            }
        }
        // A move takes the machine off for as long as its copy runs, onto a volume the person chose (ADR-0159).
        #expect(throws: AgentOperationError.personOnly("Moving a machine to another volume")) {
            try classify(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))
        }
        // The images later machines start from stay where the person put them (ADR-0068).
        #expect(throws: AgentOperationError.personOnly("Moving the image cache")) {
            try classify(.moveImageCache(ImageCacheMoveRequest(folder: "/Volumes/Samsung T7/Images")))
        }
        // A push sends a template off the Mac and a pull makes one, which only the person does (ADR-0186).
        let reference = RegistryReference(registry: "ghcr.io", repository: "acme/base", tag: "1.0")
        #expect(throws: AgentOperationError.personOnly("Pushing a template to a registry")) {
            try classify(.pushTemplate(ImagePushRequest(template: "dev", reference: reference)))
        }
        #expect(throws: AgentOperationError.personOnly("Pulling a template from a registry")) {
            try classify(.pullTemplate(ImagePullRequest(reference: reference)))
        }
    }

    // Those that only a device's order starts, among them one that cuts a machine's power.
    @Test(arguments: [
        JobRequest.startFromDisk(machine: "dev"), .shutDown(machine: "dev"), .restart(machine: "dev"),
        .forceStop(machine: "dev"), .deleteSnapshot(machine: "dev", snapshot: "clean"),
        .undoSession(machine: "dev", snapshot: UUID()),
        .sendMachine(MachineSend(machine: "dev", mac: "mac-2", macName: "MacBook")),
    ]) func aDevicesJobsAreNotAnAgents(_ job: JobRequest) {
        #expect(throws: AgentOperationError.self) {
            try classify(job)
        }
    }

    // A growth reaches only the Mac's room, which the room check guards; it takes the lease, so that the session's
    // snapshot comes first and Undo gives the disk back with its size (ADR-0088).
    @Test func growingADiskTakesTheLease() throws {
        let operations = try classify(.growDisk(machine: "dev", size: 72 << 30))
        #expect(operations == [.growDisk(dev)])
        #expect(operations[0].kind.rawValue == "grow_disk")
        #expect(operations[0].needs == [use] && operations[0].needsControl)
        #expect(AgentProfile.operator.allows(.growDisk) && !AgentProfile.readOnly.allows(.growDisk))
    }

    // Removing needs the lease; each request that adds asks the person too (ADR-0084).
    @Test func forwardsAskForEachAddition() {
        let removal = AgentOperation.forward(dev, adding: [])
        #expect(removal.needs == [use] && removal.needsControl)

        let web = PortForward(hostPort: 8080, guestPort: 80)
        let addition = AgentOperation.forward(dev, adding: [web])
        #expect(addition.needsControl && !addition.reachesGuest)
        #expect(addition.needs == [use, .forward(dev.id, name: "dev", forwards: [web])])
    }
}
