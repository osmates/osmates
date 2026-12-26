import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// `osmates snapshot delete` with several names (ADR-0286).
@Suite(.timeLimit(.minutes(1))) struct SnapshotCommandLineTests {
    let store = FakeMachineStore()
    let supervisor: VirtualMachineSupervisor

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
    }

    func snapshots(_ names: [String]) async throws -> [SnapshotRecord] {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        var records: [SnapshotRecord] = []
        for name in names {
            records.append(try await supervisor.createSnapshot(of: "dev", named: name, includingMemory: false))
        }
        return records
    }

    func delete(_ names: [String]) async throws -> (allGone: Bool, said: [String], refused: [String]) {
        var (said, refused): ([String], [String]) = ([], [])
        let allGone = try await SnapshotCommandLine(service: supervisor).delete(
            names, of: "dev", force: false, said: { said.append($0) }, refused: { refused.append($0) })
        return (allGone, said, refused)
    }

    func left() async throws -> [String] {
        try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.name).sorted()
    }

    // One named twice, once by its identifier, goes once.
    @Test func deletesEachOnce() async throws {
        let records = try await snapshots(["one", "two", "three"])

        let done = try await delete(["one", records[2].id.uuidString, "three"])

        #expect(done.allGone && done.said.count == 2 && done.refused.isEmpty)
        #expect(try await left() == ["two"])
    }

    @Test func anUnknownNameDeletesNone() async throws {
        _ = try await snapshots(["one", "two"])

        await #expect(throws: ServiceError.noSuchSnapshot("tow")) { _ = try await delete(["one", "tow"]) }

        #expect(try await left() == ["one", "two"])
    }

    @Test func goesOnPastOneThatFails() async throws {
        let records = try await snapshots(["one", "two", "three"])
        await store.failSnapshotDeletes(with: TestFailure(), of: [records[0].id])

        let done = try await delete(["one", "two", "three"])

        #expect(!done.allGone && done.said.count == 2)
        #expect(done.refused.count == 1 && done.refused[0].contains("\"one\""))
        #expect(try await left() == ["one"])
    }

    @Test func theOnlyOnesFailureIsTheCommands() async throws {
        _ = try await snapshots(["one"])
        await store.failSnapshotDeletes(with: TestFailure())

        await #expect(throws: (any Error).self) { _ = try await delete(["one"]) }
    }
}
