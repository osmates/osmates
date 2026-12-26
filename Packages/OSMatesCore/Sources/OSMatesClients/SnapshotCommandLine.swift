import Foundation
import OSMatesApplication
import OSMatesDomain

// `snapshot delete`: every name is found before the first goes, so a mistyped one deletes nothing (ADR-0286).
public struct SnapshotCommandLine: Sendable {
    let service: any VirtualMachineService

    public init(service: any VirtualMachineService) {
        self.service = service
    }

    // Goes on past one osmatesd refuses, and returns whether all are gone. The only one's refusal is thrown.
    public func delete(
        _ names: [String], of machine: String, force: Bool, said: (String) -> Void, refused: (String) -> Void
    ) async throws -> Bool {
        let records = try await service.snapshots(of: machine, includingReclaimableBytes: false).map(\.record)
        var snapshots: [SnapshotRecord] = []
        for name in names {
            let snapshot = try find(name, in: records)
            if !snapshots.contains(where: { $0.id == snapshot.id }) {
                snapshots.append(snapshot)
            }
        }
        var allGone = true
        for snapshot in snapshots {
            do {
                try await service.deleteSnapshot(snapshot.id.uuidString, of: machine, force: force)
                said("Deleted snapshot \"\(snapshot.name)\" of \(machine).")
            } catch {
                guard snapshots.count > 1 else { throw error }
                allGone = false
                refused("Snapshot \"\(snapshot.name)\" of \(machine) wasn't deleted: \(Explanation(error).problem)")
            }
        }
        return allGone
    }

    private func find(_ name: String, in snapshots: [SnapshotRecord]) throws -> SnapshotRecord {
        do {
            return try snapshots.find(name)
        } catch SnapshotError.ambiguousName(let name, let ids) {
            throw ServiceError.ambiguousSnapshot(name, ids)
        } catch SnapshotError.noSuchSnapshot(let name) {
            throw ServiceError.noSuchSnapshot(name)
        }
    }
}
