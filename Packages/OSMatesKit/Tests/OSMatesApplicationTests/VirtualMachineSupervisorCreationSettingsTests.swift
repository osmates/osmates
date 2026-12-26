import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0287: a creation takes the settings `vm set` changes, refuses what it can before anything is recorded, and keeps
// them out of the boots it makes itself.
extension VirtualMachineSupervisorTests {
    static let code = SharedFolder(name: "code", folder: URL(filePath: "/Users/ana/src"), readOnly: true)

    static func settled(_ name: String = "dev") -> MachineRequest {
        MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, shares: [code],
            forwards: [web, dns], network: .hostOnly(name: "lab"), nestedVirtualization: false)
    }

    func expectNothingRecorded(in supervisor: VirtualMachineSupervisor) async throws {
        #expect(try await supervisor.library().creations.isEmpty)
        #expect(try await library.machines().allSatisfy { $0.name != "dev" })
    }

    @Test func aCreationWritesItsSettingsWithTheMachine() async throws {
        let listening = FakeLoopbackListening()
        let supervisor = makeSupervisor(listening: listening)

        let made = try await supervisor.createMachine(Self.settled())

        let machine = try await library.machine(named: "dev")
        #expect(machine == made)
        #expect(machine.shares == [Self.code])
        #expect(machine.forwards == [Self.web, Self.dns])
        #expect(NetworkChoice(machine.network) == .hostOnly(name: "lab"))
        #expect(machine.nestedVirtualization != true)
        #expect(listening.listens.map(\.port) == [Self.web.hostPort, Self.dns.hostPort])
        #expect(!listening.isListening(Self.web.hostPort) && !listening.isListening(Self.dns.hostPort, .udp))
    }

    @Test func aCreationsOwnBootHasNoneOfThem() async throws {
        let supervisor = makeSupervisor()
        var request = Self.desktopRequest
        request.shares = [Self.code]
        request.forwards = [Self.web]
        request.network = .hostOnly(name: "lab")
        let creation = Task { [request] in try await supervisor.createMachine(request) }
        let id = try await launchedWorker()

        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)

        #expect(assignment.spec.shares == nil && assignment.spec.forwards == nil)
        #expect(NetworkChoice(assignment.spec.network) == .nat, "a set-up downloads its packages")
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole(Self.desktopConsole("progress 100", "installed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)
        let machine = try await creation.value
        #expect(machine.shares == [Self.code] && machine.forwards == [Self.web])
        #expect(NetworkChoice(machine.network) == .hostOnly(name: "lab"))
        #expect(machine.network?.macAddress == assignment.spec.network?.macAddress)
    }

    @Test func aCreationRefusesAMacPortAProgramHas() async throws {
        let listening = FakeLoopbackListening()
        listening.refuse(Self.dns.hostPort, with: .inUse(address: "127.0.0.1:15353"))
        let supervisor = makeSupervisor(listening: listening)

        await #expect {
            _ = try await supervisor.createMachine(Self.settled())
        } throws: { error in
            guard case ServiceError.forwardUnavailable(let reason) = error else { return false }
            return reason.description.contains("127.0.0.1:15353 (udp) is in use")
        }
        #expect(!listening.isListening(Self.web.hostPort), "the port checked before it is let go")
        try await expectNothingRecorded(in: supervisor)
    }

    @Test func aCreationRefusesAMacPortARunningMachineForwards() async throws {
        let supervisor = makeSupervisor()
        let lab = try await createMachine("lab", in: supervisor)
        _ = try await supervisor.changeForwards(of: "lab", adding: [Self.web], removing: [])
        try await run(lab, in: supervisor)

        await #expect(
            throws: ServiceError.invalidForward(.forward(.forwardedByAnother(Self.web.key, machine: "lab")))
        ) {
            _ = try await supervisor.createMachine(Self.settled())
        }
        try await expectNothingRecorded(in: supervisor)
    }

    @Test func aCreationRefusesANetworkNameOfTheOtherKind() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(.network(.shared(name: "lab")), of: "web")

        await #expect(throws: ServiceError.networkNameTaken(NetworkSpec(name: "lab"), machines: ["web"])) {
            _ = try await supervisor.createMachine(Self.settled())
        }
        try await expectNothingRecorded(in: supervisor)
    }

    // The rules a request breaks on its own come first, so no port is bound for it.
    @Test func aCreationThatBreaksARuleChecksNoPort() async throws {
        let listening = FakeLoopbackListening()
        let supervisor = makeSupervisor(listening: listening)
        var twice = Self.settled()
        twice.forwards = [Self.web, Self.web]
        let request = twice

        await #expect(
            throws: ServiceError.machineRequestRefused(
                MachineRequestProblem(.forwards, .settingRefused(.forward(.duplicate(Self.web.key)))))
        ) {
            _ = try await supervisor.createMachine(request)
        }
        #expect(listening.listens.isEmpty)
        try await expectNothingRecorded(in: supervisor)
    }
}
