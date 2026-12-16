import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Which machine's caches each slot of the render server holds, in a file of osmatesd's (ADR-0255).
public final class RenderServerSlots: Sendable {
    public struct Slot: Codable, Equatable, Sendable {
        public var machine: VirtualMachineID?
        // What Venus signs the machine's pipeline caches with, in 64 hex digits.
        public var key: String
        public var lastUse: Date
        public var server: RenderServerIdentifier?
        // Its files are another state's or no one's, and go before its next start.
        public var isStale: Bool

        public init(
            machine: VirtualMachineID?, key: String, lastUse: Date, server: RenderServerIdentifier?, isStale: Bool
        ) {
            self.machine = machine
            self.key = key
            self.lastUse = lastUse
            self.server = server
            self.isStale = isStale
        }

        static func unused(since lastUse: Date = .distantPast) -> Slot {
            Slot(machine: nil, key: newKey(), lastUse: lastUse, server: nil, isStale: true)
        }
    }

    private let file: URL
    private let table: Mutex<[Slot]>

    public init(file: URL, count: Int) {
        self.file = file
        let read = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Slot].self, from: $0) } ?? []
        table = Mutex(read.count == count ? read : (0..<count).map { _ in .unused() })
    }

    public var slots: [Slot] { table.withLock { $0 } }

    // The machine's own slot, then those no machine has, then the others' from the one used longest ago. One whose server
    // still runs is the machine's own or none's to take.
    static func choices(
        for machine: VirtualMachineID, in slots: [Slot], isRunning: (RenderServerIdentifier) -> Bool
    ) -> [Int] {
        func rank(_ slot: Slot) -> Int { slot.machine == machine ? 0 : slot.machine == nil ? 1 : 2 }
        return slots.indices
            .filter { index in
                let slot = slots[index]
                return slot.machine == machine && !slot.isStale || !(slot.server.map(isRunning) ?? false)
            }
            .sorted { (rank(slots[$0]), slots[$0].lastUse, $0) < (rank(slots[$1]), slots[$1].lastUse, $1) }
    }

    // A slot another machine had, or one whose files are stale, is emptied first. One that can't be runs nothing, is no
    // machine's, and the next is tried.
    public func launch(
        for machine: VirtualMachineID, isRunning: (RenderServerIdentifier) -> Bool, empty: (Int) throws -> Void,
        start: (Int, String) throws -> LaunchedRenderServer
    ) throws -> LaunchedRenderServer {
        try table.withLock { slots in
            var failure: any Error = RenderServerError.noSlot
            for index in Self.choices(for: machine, in: slots, isRunning: isRunning) {
                if slots[index].machine != machine || slots[index].isStale {
                    do {
                        try empty(index)
                    } catch {
                        failure = error
                        slots[index] = .unused(since: .now)
                        save(slots)
                        continue
                    }
                    for old in slots.indices where slots[old].machine == machine {
                        slots[old].machine = nil
                        slots[old].isStale = true
                    }
                    slots[index] = Slot(
                        machine: machine, key: Self.newKey(), lastUse: .now, server: nil, isStale: false)
                    save(slots)
                }
                let launched = try start(index, slots[index].key)
                slots[index].server = launched.identifier
                slots[index].lastUse = .now
                save(slots)
                return launched
            }
            throw failure
        }
    }

    // Emptied now unless its server still runs, else before its next start.
    public func discard(
        _ machine: VirtualMachineID, deleted: Bool, isRunning: (RenderServerIdentifier) -> Bool,
        empty: (Int) throws -> Void
    ) {
        table.withLock { slots in
            guard let index = slots.firstIndex(where: { $0.machine == machine }) else { return }
            slots[index].isStale = true
            if deleted {
                slots[index].machine = nil
            }
            if slots[index].server.map(isRunning) != true, (try? empty(index)) != nil {
                slots[index].isStale = false
                slots[index].key = Self.newKey()
            }
            save(slots)
        }
    }

    // The slot a machine new to the table gets.
    public func next(isRunning: (RenderServerIdentifier) -> Bool) -> Int? {
        table.withLock { Self.choices(for: VirtualMachineID(), in: $0, isRunning: isRunning).first }
    }

    private func save(_ slots: [Slot]) {
        guard let data = try? JSONEncoder().encode(slots) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    // The system's generator, which is cryptographically secure.
    static func newKey() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}
