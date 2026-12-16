import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Testing

// Which machine's caches each slot of the render server keeps (ADR-0255).
struct RenderServerSlotsTests {
    let file = FileManager.default.temporaryDirectory.appending(path: "osmates-slots-\(UUID().uuidString).json")

    final class Record: @unchecked Sendable {
        var emptied: [Int] = []
        var started: [(slot: Int, key: String)] = []
        var running: Set<Int32> = []
        var emptyFails: Set<Int> = []
    }

    func launch(_ slots: RenderServerSlots, _ machine: VirtualMachineID, _ record: Record) throws -> Int {
        let launched = try slots.launch(
            for: machine, isRunning: { record.running.contains($0.process) },
            empty: { slot in
                if record.emptyFails.contains(slot) { throw RenderServerError.notEmptied(slot + 1, "test") }
                record.emptied.append(slot)
            },
            start: { slot, key in
                record.started.append((slot, key))
                return LaunchedRenderServer(
                    identifier: RenderServerIdentifier(process: Int32(100 + slot), startedAt: 1),
                    socket: FileHandle.nullDevice)
            })
        record.running.insert(launched.identifier.process)
        return Int(launched.identifier.process) - 100
    }

    @Test func givesEachMachineItsOwnSlotEmptiedAtFirst() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 3)
        let record = Record()
        let (a, b) = (VirtualMachineID(), VirtualMachineID())
        #expect(try launch(slots, a, record) == 0)
        #expect(try launch(slots, b, record) == 1)
        #expect(try launch(slots, a, record) == 0)
        #expect(record.emptied == [0, 1], "a slot is emptied as a machine takes it, not each start")
        let keys = record.started.map { $0.key }
        #expect(keys[0] == keys[2])
        #expect(keys[0] != keys[1])
        #expect(record.started.allSatisfy { $0.key.count == 64 && $0.key.allSatisfy(\.isHexDigit) })

        let again = RenderServerSlots(file: file, count: 3)
        #expect(again.slots.map(\.machine) == [a, b, nil], "osmatesd keeps the table across its restarts")
    }

    @Test func takesTheSlotUsedLongestAgoOnceAllAreTaken() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        let (a, b, c) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        _ = try launch(slots, a, record)
        _ = try launch(slots, b, record)
        #expect(throws: RenderServerError.self, "both servers run") { _ = try launch(slots, c, record) }
        record.running = []
        _ = try launch(slots, b, record)
        record.running = []
        #expect(try launch(slots, c, record) == 0, "a's was used longest ago")
        #expect(record.emptied == [0, 1, 0])
        #expect(slots.slots.map(\.machine) == [c, b])
    }

    @Test func runsNothingInASlotItCouldNotEmpty() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        record.emptyFails = [0, 1]
        #expect(throws: RenderServerError.self) { _ = try launch(slots, VirtualMachineID(), record) }
        #expect(record.started.isEmpty)
    }

    @Test func goesOnToTheNextSlotPastOneItCouldNotEmpty() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 3)
        let record = Record()
        let machine = VirtualMachineID()
        #expect(try launch(slots, machine, record) == 0)
        record.running = []
        record.emptyFails = [0]
        slots.discard(
            machine, deleted: false, isRunning: { _ in false }, empty: { _ in throw RenderServerError.noSlot })
        #expect(try launch(slots, machine, record) == 1)
        #expect(slots.slots.map(\.machine) == [nil, machine, nil])
        #expect(try launch(slots, VirtualMachineID(), record) == 2, "the one that failed is tried last")
    }

    // Its contexts could still write there.
    @Test func leavesADeletedMachinesSlotWhileItsServerRuns() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        let machine = VirtualMachineID()
        _ = try launch(slots, machine, record)
        slots.discard(machine, deleted: true, isRunning: { _ in true }, empty: { record.emptied.append($0) })
        #expect(try launch(slots, VirtualMachineID(), record) == 1)
        #expect(record.emptied == [0, 1])
    }

    // A revert empties the slot and changes the key, so the pipeline caches the guest saved before start empty.
    @Test func emptiesTheSlotOfARevertedMachine() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        let machine = VirtualMachineID()
        _ = try launch(slots, machine, record)
        let key = record.started[0].key
        record.running = []
        slots.discard(machine, deleted: false, isRunning: { _ in false }, empty: { record.emptied.append($0) })
        #expect(record.emptied == [0, 0])
        #expect(slots.slots[0].machine == machine && !slots.slots[0].isStale && slots.slots[0].key != key)
        _ = try launch(slots, machine, record)
        #expect(record.emptied == [0, 0], "nothing left to empty")
        #expect(record.started[1].key == slots.slots[0].key)
    }

    // One whose server still runs, or that failed to empty, is emptied as it starts next.
    @Test func emptiesAStaleSlotBeforeItsNextStart() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        let machine = VirtualMachineID()
        _ = try launch(slots, machine, record)
        slots.discard(machine, deleted: false, isRunning: { _ in true }, empty: { record.emptied.append($0) })
        #expect(record.emptied == [0] && slots.slots[0].isStale)
        record.running = []
        _ = try launch(slots, machine, record)
        #expect(record.emptied == [0, 0])
        #expect(!slots.slots[0].isStale)
    }

    @Test func freesTheSlotOfADeletedMachine() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let slots = RenderServerSlots(file: file, count: 2)
        let record = Record()
        let machine = VirtualMachineID()
        _ = try launch(slots, machine, record)
        record.running = []
        slots.discard(machine, deleted: true, isRunning: { _ in false }, empty: { record.emptied.append($0) })
        #expect(record.emptied == [0, 0])
        #expect(slots.slots[0].machine == nil)
        #expect(slots.next(isRunning: { _ in false }) == 1, "one never used goes first")
        _ = try launch(slots, VirtualMachineID(), record)
        #expect(slots.next(isRunning: { _ in false }) == 0)
    }
}
