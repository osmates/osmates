import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// An agent's run or clone that names no machine takes the template for agents, which only the person makes
// (ADR-0162).
extension AgentGateTests {
    // A library machine of the catalog's agent-linux, made a template.
    func agentTemplate() async throws -> MachineConfiguration {
        var machine = try await world.machine("agent-linux")
        machine.source = ImageSource(image: AgentTemplate.image)
        try await world.store.update(machine)
        return try await world.supervisor.template(of: "agent-linux")
    }

    @Test func namesTheTemplateForAgentsOrRefuses() async throws {
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.cloneMachine(CloneRequest(source: nil, name: "web", preset: .agentSandbox))
        }
        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.startJob(.run(RunRequest(source: nil, process: Self.process)), media: nil)
        }
        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.startJob(.cloneMachine(CloneRequest(source: nil, name: "web")), media: nil)
        }
        #expect(try await world.supervisor.library().creations.isEmpty, "an agent's request makes nothing")

        let template = try await agentTemplate()
        try await world.allowUse("agent-linux", for: .always)
        let sandbox = try await gate.cloneMachine(CloneRequest(source: nil, name: "web", preset: .agentSandbox))
        #expect(sandbox.origin?.machine == template.id && sandbox.preset == .agentSandbox)

        let job = try await gate.startJob(.cloneMachine(CloneRequest(source: nil, name: "api")), media: nil)
        #expect(job.summary == "Clone agent-linux as api")
        let ended = try await world.queue.job(job.id, waiting: .seconds(5))
        guard case .machine(let clone)? = ended.result else {
            Issue.record("The clone job ended \(ended.state): \(String(describing: ended.failure))")
            return
        }
        #expect(clone.origin?.machine == template.id && clone.creator != nil)
    }

    @Test func refusesMakingTheTemplateForAgents() async throws {
        try await world.grant(.newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let template = try #require(MachineTemplate.named(AgentTemplate.image))

        do {
            _ = try await gate.startJob(
                .createMachine(MachineRequest(template: template, name: "agent-linux")), media: nil)
            Issue.record("The agent made the template for agents.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly && denial.operation == "Making a template")
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }

    // An image without a template is asked about as a new machine; with one, its run is a clone of that template. Either
    // way the clone is an agent sandbox (ADR-0303).
    @Test func anAgentsContainerImageIsASandboxOfItsTemplate() async throws {
        let image = try RegistryReference(parsing: "python:3.12-slim")
        let gate = world.gate(try await world.session())
        await #expect(throws: ServiceError.sourceAndContainerImage) {
            try await gate.startJob(
                .run(RunRequest(source: "dev", process: Self.process, containerImage: image)), media: nil)
        }
        let wanted = try AgentOperation.classify(
            .run(RunRequest(source: nil, process: Self.process, containerImage: image)), by: "agent", media: nil,
            place: { path, _ in throw ServiceError.noSuchMachine(path) },
            machine: { throw ServiceError.noSuchMachine($0) })
        #expect(wanted == [.makeMachine(.create)])

        var machine = try await world.machine("python-3-12-slim")
        machine.source = ImageSource(
            image: MachineTemplate.containerID, location: ContainerTemplate.location(of: image),
            container: ContainerDefaults())
        try await world.store.update(machine)
        let template = try await world.supervisor.template(of: machine.name)
        try await world.grant(.newMachines, for: .always)
        try await world.allowUse(machine.name, for: .always)

        let sandbox = try await gate.cloneMachine(CloneRequest(source: nil, name: "py", containerImage: image))

        #expect(sandbox.origin?.machine == template.id && sandbox.preset == .agentSandbox && sandbox.isEphemeral)

        let job = try await gate.startJob(
            .run(RunRequest(source: nil, process: Self.process, containerImage: image)), media: nil)
        try await eventually {
            try await world.library.machines().contains {
                $0.origin?.machine == template.id && $0.id != sandbox.id && $0.preset == .agentSandbox
            }
        }
        try await world.queue.cancelJob(job.id)
    }

    // The template is still to be made, and its network is open: the preset's rules are the widest.
    @Test func anImageWithoutATemplateGivesAnAgentNoWiderNetworkThanTheSandboxs() async throws {
        let image = try RegistryReference(parsing: "python:3.12-slim")
        let gate = world.gate(try await world.session())
        try await world.grant(.newMachines, for: .always)

        for rule in ["192.168.1.0/24", "example.com"] {
            let egress = EgressPolicy(mode: .allowlist, rules: [try EgressRule(rule)])
            do {
                _ = try await gate.startJob(
                    .cloneMachine(CloneRequest(source: nil, name: "py", egress: egress, containerImage: image)),
                    media: nil)
                Issue.record("An agent's sandbox reached \(rule).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }
}
