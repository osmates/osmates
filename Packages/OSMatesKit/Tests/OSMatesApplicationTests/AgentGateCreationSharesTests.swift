import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A new machine's shares are the person's to give, as a machine's later shares are (ADR-0201).
extension AgentGateTests {
    @Test func refusesAnAgentsNewMachineWithShares() async throws {
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let template = try #require(MachineTemplate.named("debian-13"))
        var request = MachineRequest(template: template, name: "shared")
        request.shares = [SharedFolder(name: "Home", folder: FileManager.default.homeDirectoryForCurrentUser)]

        do {
            _ = try await gate.startJob(.createMachine(request), media: nil)
            Issue.record("The agent gave a new machine a share.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly)
            #expect(denial.operation == "Sharing a folder of this Mac with a new machine")
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }

    // Nor its forwards, network or nested virtualization (ADR-0287).
    @Test(arguments: [
        MachineSettingChange.forward(PortForward(hostPort: 18_080, guestPort: 80)), .network(.shared(name: "lab")),
        .nestedVirtualization(true),
    ])
    func refusesAnAgentsNewMachineWithAPersonsSetting(_ setting: MachineSettingChange) async throws {
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())
        var request = MachineRequest(template: try #require(MachineTemplate.named("debian-13")), name: "open")
        switch setting {
        case .forward(let forward): request.forwards = [forward]
        case .network(let choice, _, _): request.network = choice
        default: request.nestedVirtualization = true
        }

        do {
            _ = try await gate.startJob(.createMachine(request), media: nil)
            Issue.record("The agent gave a new machine \(setting).")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly)
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }

    // The library's check of a person's request: none of OSMates' own folders.
    @Test func refusesASharedFolderOfOSMatesOwn() async throws {
        let template = try #require(MachineTemplate.named("debian-13"))
        let library = try #require(world.library.protectedFolders.first)
        var request = MachineRequest(template: template, name: "shared")
        request.shares = [SharedFolder(name: "Library", folder: library)]
        #expect(throws: ServiceError.self) {
            try world.library.validate(request)
        }
        request.shares = [SharedFolder(name: "Elsewhere", folder: URL(filePath: "/Users/someone/Projects"))]
        #expect(throws: Never.self) {
            try world.library.validate(request)
        }
    }
}
