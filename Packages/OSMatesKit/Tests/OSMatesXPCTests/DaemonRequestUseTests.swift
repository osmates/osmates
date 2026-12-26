import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

// Which of a person's requests end an agent's time limit on the machine they name (ADR-0289).
@Suite struct DaemonRequestUseTests {
    static let id = VirtualMachineID()

    static let uses: [DaemonRequest] = [
        .startMachine(named: "dev", options: StartOptions()), .suspendMachine(named: "dev"),
        .changeSetting(.clipboard(.off), machine: "dev"), .signIn(machine: "dev", assumingLocked: false),
        .sshEndpoint(machine: "dev", user: nil, renewHostKey: false), .openGuestStream(machine: "dev", port: 22),
        .cloneMachine(CloneRequest(source: "dev", name: "copy")),
        .startJob(.startMachine(name: "dev", readiness: .running), source: nil),
        .startJob(.cloneMachine(CloneRequest(source: "dev", name: "copy")), source: nil),
        .startJob(.compactDisk(machine: "dev"), source: nil),
        .personControl(.pause, machine: "dev"),
        .changeSetting(.keep, machine: "dev"),
        .changeSetting(.tags(MachineTagEdit(adding: ["work"])), machine: "dev"),
        .startMachine(named: "dev", options: StartOptions(discardsChanges: true)),
        .changeForwards(machine: "dev", add: [PortForward(hostPort: 8080, guestPort: 80)], remove: []),
        .startJob(.resumeCreation("dev"), source: nil),
    ]

    static let byIdentifier: [DaemonRequest] = [
        .showWindow(machine: id), .screenshot(id, display: 0), .guest(.sessionState, machine: id),
        .perform([.type("x")], machine: id, frame: nil), .resume(id),
        .stop(id, force: false, workspace: .take, discardingMemory: false),
    ]

    static let noUse: [DaemonRequest] = [
        .status, .listVirtualMachines, .library(includingSpace: false), .info(machine: "dev", includingSpace: false),
        .thumbnail(id), .events(after: nil, machine: "dev", wait: .zero), .deleteMachine(named: "dev"),
        .guest(.listeningPorts, machine: id), .guest(.releaseProcess(process: "p"), machine: id),
        .changeForwards(machine: "dev", add: [], remove: []),
        .launcherApps(machine: id, list: GuestAppList(digest: "", apps: [])),
        .openLauncher(machine: id, app: "a"),
        .log(.console, machine: "dev", limit: ConsoleText.readLimit), .log(.egress, machine: "dev", limit: 1024),
        .startJob(.deleteMachine("dev"), source: nil), .report(WorkerReport(.stopped, worker: 7), machine: id),
    ]

    @Test(arguments: uses) func aPersonsRequestNamesWhatItUses(_ request: DaemonRequest) {
        #expect(request.usedMachine == "dev")
    }

    @Test(arguments: byIdentifier) func byItsIdentifierToo(_ request: DaemonRequest) {
        #expect(request.usedMachine == Self.id.description)
    }

    @Test(arguments: noUse) func looksAndDeletionsAreNoUse(_ request: DaemonRequest) {
        #expect(request.usedMachine == nil)
    }
}
