import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Tags on every machine of the library at any time, and which copies keep them (ADR-0284).
extension VirtualMachineSupervisorTests {
    private func tag(_ name: String, _ tags: String..., in supervisor: VirtualMachineSupervisor) async throws {
        _ = try await supervisor.change(.tags(MachineTagEdit(adding: tags)), of: name)
    }

    @Test func aRunningMachineTakesTagsWithoutItsWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let info = try await supervisor.change(
            .tags(MachineTagEdit(adding: [" work ", "client"])), of: "dev")

        #expect(info.configuration?.tags == ["work", "client"])
        #expect(try await library.machine(named: "dev").tags == ["work", "client"])
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func aTagKeepsTheLibrarysSpelling() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        _ = try await libraryMachine(supervisor, name: "web")
        try await tag("dev", "Work", in: supervisor)

        try await tag("web", "work", in: supervisor)

        #expect(try await library.machine(named: "web").tags == ["Work"])
    }

    @Test func aRefusedTagChangesNothing() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        await #expect(throws: ServiceError.invalidInput(.tag(.comma))) {
            try await tag("dev", "work", "a,b", in: supervisor)
        }
        #expect(try await library.machine(named: "dev").tags == nil)
    }

    @Test func aTemplateTakesTagsAndTheMachinesFromItHaveNone() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        _ = try await supervisor.makeTemplate(of: "dev")
        try await tag("dev", "work", in: supervisor)

        let made = try await supervisor.clone(CloneRequest(source: "dev", name: "made"))

        #expect(made.tags == nil)
        #expect(try await library.machine(named: "dev").tags == ["work"])
        _ = try await supervisor.removeTemplate(of: "dev")
        #expect(try await library.machine(named: "dev").tags == ["work"])
    }

    @Test func onlyThePersonsLastingCloneKeepsTags() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        try await tag("dev", "work", in: supervisor)

        #expect(try await supervisor.clone(CloneRequest(source: "dev", name: "copy")).tags == ["work"])
        #expect(
            try await supervisor.clone(CloneRequest(source: "dev", name: "throwaway", isEphemeral: true)).tags == nil)
        #expect(
            try await supervisor.clone(CloneRequest(source: "dev", name: "agents", creator: "an agent")).tags == nil)
    }
}

// Only the person tags; an agent reads them (ADR-0284).
extension AgentGateTests {
    @Test func anAgentChangesNoTags() async throws {
        let machine = try await world.machine()
        try await world.allowUse(for: .always)
        let gate = world.gate(try await world.session())

        await #expect {
            _ = try await gate.change(.tags(MachineTagEdit(adding: ["work"])), of: machine.name)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        #expect(try await world.library.machine(named: machine.name).tags == nil)

        _ = try await world.supervisor.change(.tags(MachineTagEdit(adding: ["work"])), of: machine.name)
        let listing = try await gate.library(includingSpace: false)
        #expect(listing.machines.first { $0.id == machine.id }?.configuration?.tags == ["work"])
    }
}
