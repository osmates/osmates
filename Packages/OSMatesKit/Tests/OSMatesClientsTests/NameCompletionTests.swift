import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0287: Tab offers names, never starts osmatesd, never waits long and never hands a shell text it would run.
@Suite(.timeLimit(.minutes(1))) struct NameCompletionTests {
    let supervisor: VirtualMachineSupervisor
    let service: TracedService

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore(), images: FakeImageProvider()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        service = TracedService(supervisor)
    }

    func make(_ name: String) async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    func offered(
        _ names: NameCompletion, _ line: String = "osmates vm start", in shell: NameCompletion.Shell? = .bash,
        isServing: Bool = true, within limit: Duration = .seconds(30)
    ) async -> [String] {
        let words = line.components(separatedBy: "|").flatMap { part in
            part.hasPrefix("'") || part.hasPrefix("\"") || part.contains("\\")
                ? [part] : part.split(separator: " ").map(String.init)
        }
        return await names.candidates(
            completing: words.count, of: words + [""], in: shell, from: service, isServing: { isServing },
            within: limit)
    }

    @Test func offersMachinesAndTemplatesByHostNameEachWhereTheyGo() async throws {
        try await make("Build Server")
        try await make("base")
        _ = try await service.makeTemplate(of: "base")

        #expect(await offered(.machines) == ["build-server"])
        #expect(await offered(.templates) == ["base"])
        #expect(Set(await offered(.machinesAndTemplates)) == ["build-server", "base"])
    }

    @Test func offersTheSnapshotsOfTheMachineNamedBefore() async throws {
        try await make("Build Server")
        try await make("other")
        _ = try await service.createSnapshot(of: "Build Server", named: "clean", includingMemory: false, force: false)
        let revert = NameCompletion.snapshots(afterSubcommands: 2)

        #expect(await offered(revert, "osmates snapshot revert build-server") == ["clean"])
        #expect(await offered(revert, "osmates snapshot delete --force build-server") == ["clean"])
        #expect(await offered(revert, "osmates snapshot delete build-server other") == ["clean"], "a second one")
        #expect(await offered(revert, "osmates snapshot revert|'Build Server'") == ["clean"])
        #expect(await offered(revert, "osmates snapshot revert|Build\\ Server") == ["clean"])
        #expect(await offered(revert, "osmates snapshot revert other").isEmpty)
        #expect(await offered(revert, "osmates snapshot revert").isEmpty)
        #expect(await offered(.snapshots(afterSubcommands: 1), "osmates run build-server --snapshot") == ["clean"])
    }

    // bash's `compgen -W` expands its words, so a name is offered only when it is a plain word.
    @Test func neverOffersTextAShellWouldRun() async throws {
        try await make("dev")
        let name = "a $(touch /tmp/x) `id`:\t10:32"
        let snapshot = try await service.createSnapshot(of: "dev", named: name, includingMemory: false, force: false)
        let id = snapshot.id.uuidString
        let revert = NameCompletion.snapshots(afterSubcommands: 2)
        let line = "osmates snapshot revert dev"

        #expect(await offered(revert, line, in: .bash) == [id])
        #expect(await offered(revert, line, in: nil) == [id])
        #expect(await offered(revert, line, in: .zsh) == ["\(id):a (touch tmpx) id:10:32"])
        #expect(await offered(revert, line, in: .fish) == ["\(id)\ta (touch tmpx) id:10:32"])
    }

    @Test func aStoppedOsmatesdIsNotAsked() async throws {
        try await make("dev")
        let before = service.calls

        #expect(await offered(.machines, isServing: false).isEmpty)
        #expect(service.calls == before)
    }

    @Test func anAnswerThatTakesTooLongOffersNothing() async throws {
        try await make("dev")
        service.delay("library", by: .seconds(50))
        let start = ContinuousClock.now

        #expect(await offered(.machines, within: .milliseconds(50)).isEmpty)
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test func aFailureOffersNothing() async {
        #expect(await offered(.snapshots(afterSubcommands: 2), "osmates snapshot revert gone").isEmpty)
    }
}
