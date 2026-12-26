import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0286: several snapshots deleted at once.
extension SnapshotsModelTests {
    func snapshots(_ names: [String]) async throws -> (SnapshotsModel, [SnapshotRecord]) {
        let machine = try await machine()
        var records: [SnapshotRecord] = []
        for name in names {
            records.append(try await supervisor.createSnapshot(of: "dev", named: name, includingMemory: false))
        }
        return (try await model(machine), records)
    }

    func left(_ model: SnapshotsModel) -> Set<String> {
        Set(model.snapshots.map(\.record.name))
    }

    @Test func deletesTheSelectionAndLeavesTheRest() async throws {
        let (model, records) = try await snapshots(["one", "two", "three"])
        model.selection = [records[0].id, records[2].id]
        #expect(model.selected == nil, "Revert, Rename and Keep take one")
        #expect(Set(model.selectedRows.map(\.id)) == model.selection)

        await model.delete(model.selectedRows.map(\.id))

        #expect(model.failure == nil && left(model) == ["two"])
        #expect(model.selection.isEmpty)
    }

    @Test func oneThatFailsLeavesTheOthersToGo() async throws {
        let (model, records) = try await snapshots(["one", "two", "three"])
        await store.failSnapshotDeletes(with: TestFailure(), of: [records[1].id])
        model.selection = Set(records.map(\.id))

        await model.delete(records.map(\.id))

        let failure = try #require(model.failure)
        #expect(left(model) == ["two"] && model.selection == [records[1].id])
        #expect(failure.together?.total == 3 && failure.together?.refused.map(\.name) == ["two"])
        #expect(failure.together?.waiting.isEmpty == true && model.actions(of: failure).isEmpty)
    }

    // Another client deleted one meanwhile.
    @Test func oneAlreadyGoneIsNamed() async throws {
        let (model, records) = try await snapshots(["one", "two"])
        try await supervisor.deleteSnapshot("one", of: "dev", force: false)

        await model.delete(records.map(\.id))

        #expect(left(model).isEmpty)
        #expect(model.failure?.together?.refused.map(\.name) == ["one"])
    }

    @Test func whatSeveralFreeNeedsEveryPart() async throws {
        let (_, records) = try await snapshots(["one", "two"])
        let details = records.enumerated().map {
            SnapshotDetails(record: $1, reclaimableBytes: UInt64($0 + 1) << 30, hasScreen: false)
        }
        #expect(SnapshotsModel.reclaimableBytes(of: details) == 3 << 30)
        var unknown = details
        unknown[0].reclaimableBytes = nil
        #expect(SnapshotsModel.reclaimableBytes(of: unknown) == nil)
    }
}
