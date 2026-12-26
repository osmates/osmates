import Foundation
import OSMatesApplication
import OSMatesDomain

// What several machines take one after another, and how far it is (ADR-0284).
public struct TogetherProgress: Hashable, Sendable {
    public var action: MachineAction
    // The machine it is at, from 1.
    public var number: Int
    public var total: Int

    public init(action: MachineAction, number: Int, total: Int) {
        self.action = action
        self.number = number
        self.total = total
    }
}

// The machines of a selection that did not take an action, each with its reason; the others took it.
public struct TogetherFailure: Identifiable, Sendable {
    public struct Machine: Sendable {
        public var name: String
        public var error: any Error

        public init(name: String, error: any Error) {
            self.name = name
            self.error = error
        }
    }

    public let id = UUID()
    public var action: MachineAction
    public var total: Int
    public var machines: [Machine]

    public init(action: MachineAction, total: Int, machines: [Machine]) {
        self.action = action
        self.total = total
        self.machines = machines
    }
}

// The actions a selection of several machines takes, and the machines each acts on.
public struct SeveralMachines: Hashable, Sendable {
    public static let actions: [MachineAction] = [.start, .suspend, .shutDown, .takeSnapshot, .tags, .delete]

    public let entries: [LibraryEntry]

    public init(_ entries: [LibraryEntry]) {
        self.entries = entries
    }

    // Start resumes the suspended ones too. Delete takes every machine or none, so that its question is about what is
    // selected; a machine that roams has a question of its own (ADR-0260 point 23).
    public func targets(of action: MachineAction) -> [LibraryEntry] {
        switch action {
        case .start: entries.filter(\.canStart)
        case .suspend, .shutDown, .takeSnapshot, .tags: entries.filter { $0.actions.allows(action) }
        case .delete: entries.allSatisfy(Self.deletesTogether) ? entries : []
        default: []
        }
    }

    static func deletesTogether(_ entry: LibraryEntry) -> Bool {
        !entry.isCreation && entry.canDelete && entry.configuration?.roaming == nil
    }
}

// Why Duplicate asks first; nil for a machine whose copy is what the person sees.
public struct DuplicateQuestion: Hashable, Sendable {
    // The copy takes the disk alone, as after a power cut.
    public enum LeftOut: Hashable, Sendable {
        case openWork, savedMemory
    }

    public var leftOut: LeftOut?
    public var needsTPM: Bool

    public init?(_ entry: LibraryEntry) {
        leftOut =
            switch entry.condition.phase {
            case .running, .paused: .openWork
            case .suspended: .savedMemory
            default: nil
            }
        needsTPM = entry.system == .windows
        if leftOut == nil, !needsTPM { return nil }
    }
}

// "Dev copy", then "Dev copy 2"; a copy of "Dev copy" goes on counting.
public enum DuplicateName {
    public static func next(for name: String, copy: (String) -> String, isTaken: (String) -> Bool) -> String {
        let base = original(name, suffix: copy(""))
        for number in 1...10_000 {
            let candidate = fitted(base) { number == 1 ? copy($0) : "\(copy($0)) \(number)" }
            if !isTaken(candidate) { return candidate }
        }
        return name
    }

    private static func original(_ name: String, suffix: String) -> String {
        var base = Substring(name)
        if let space = base.lastIndex(of: " "), base[base.index(after: space)...].allSatisfy(\.isWholeNumber) {
            let counted = base[..<space]
            if counted.hasSuffix(suffix) { base = counted }
        }
        guard !suffix.isEmpty, base.hasSuffix(suffix), base.count > suffix.count else { return name }
        return String(base.dropLast(suffix.count))
    }

    private static func fitted(_ base: String, _ name: (String) -> String) -> String {
        var base = base
        while !base.isEmpty, name(base).unicodeScalars.count > MachineName.maximumLength {
            base.removeLast()
        }
        return MachineName.normalized(name(base))
    }
}

extension LibraryModel {
    // The selected machines and creations, in the sidebar's order.
    public var selectedItems: [LibraryEntry] {
        LibrarySections(entries: items).entries.filter { selectedMachines.contains($0.id) }
    }

    // MARK: - Tags

    public var tags: [String] {
        MachineTag.all(of: items.map(\.tags))
    }

    // What the search field offers: the library's tags it doesn't hold yet, those with the typed text first typed.
    public var suggestedTags: [String] {
        let held = Set(searchTags.map(MachineTag.key))
        let query = SearchQuery(searchText)
        return tags.filter { !held.contains(MachineTag.key($0)) && query.matches([$0]) }
    }

    public func change(_ edit: MachineTagEdit, of machines: [LibraryEntry]) async {
        await together(.tags, machines) { item in
            _ = try await self.service.change(.tags(edit), of: item.id.description)
        }
    }

    // MARK: - Several machines

    // Each machine as the listing has it when its turn comes: one that no longer takes the action is left as it is.
    public func perform(_ action: MachineAction, on machines: [LibraryEntry]) async {
        await together(action, SeveralMachines(machines).targets(of: action)) { item in
            guard SeveralMachines([item]).targets(of: action) == [item] else { return }
            switch action {
            case .start:
                _ = try await self.service.startMachine(named: item.id.description, options: StartOptions())
            case .suspend: _ = try await self.service.suspendMachine(named: item.id.description)
            case .shutDown: _ = try await self.service.requestShutDown(item.id)
            case .takeSnapshot:
                _ = try await self.service.createSnapshot(
                    of: item.id.description, named: nil,
                    includingMemory: item.actions.snapshotMemory.includesByDefault)
            case .delete: try await self.service.deleteMachine(named: item.id.description)
            default: break
            }
        }
    }

    // One at a time: starts would compete for the Mac's memory, whose check answers for one.
    private func together(
        _ action: MachineAction, _ machines: [LibraryEntry], _ run: (LibraryEntry) async throws -> Void
    ) async {
        guard isAvailable, togetherProgress == nil, !machines.isEmpty else { return }
        var failed: [TogetherFailure.Machine] = []
        for (index, machine) in machines.enumerated() {
            togetherProgress = TogetherProgress(action: action, number: index + 1, total: machines.count)
            guard let item = item(machine.id) else { continue }
            do {
                try await run(item)
            } catch {
                failed.append(TogetherFailure.Machine(name: item.name, error: error))
            }
            try? await reloadListing()
        }
        togetherProgress = nil
        // One machine's failure is the library's alert, with what the person can do about it.
        if machines.count == 1, let one = failed.first {
            report(Self.failure(of: action), machine: one.name, error: one.error)
        } else if !failed.isEmpty {
            togetherFailure = TogetherFailure(action: action, total: machines.count, machines: failed)
        }
    }

    private static func failure(of action: MachineAction) -> Action {
        switch action {
        case .suspend: .suspend
        case .shutDown: .shutDown
        case .takeSnapshot: .takeSnapshot
        case .delete: .delete
        case .tags: .tags
        default: .start
        }
    }

    // MARK: - Duplicate

    // `copy` words the name, as "Dev copy".
    public func duplicateName(of item: LibraryEntry, copy: (String) -> String) -> String {
        let index = nameIndex
        let underway = Set(duplicates.values.map(MachineName.key))
        return DuplicateName.next(for: item.name, copy: copy) {
            index.isTaken($0) || underway.contains(MachineName.key($0))
        }
    }

    // The copy takes the selection its original still has.
    public func duplicate(_ item: LibraryEntry, as name: String, tpm: TPMChoice? = nil, force: Bool = false) async {
        guard isAvailable, item.actions.allows(.duplicate), duplicates[item.id] == nil else { return }
        setDuplicate(name, of: item.id)
        defer { setDuplicate(nil, of: item.id) }
        do {
            let copy = try await service.cloneMachine(
                CloneRequest(source: item.id.description, name: name, force: force, tpm: tpm))
            try await reloadListing()
            if selection == item.id, self.item(copy.id) != nil {
                selection = copy.id
            }
        } catch {
            fail(.duplicate, item, error)
        }
    }

    private func setDuplicate(_ name: String?, of id: VirtualMachineID) {
        duplicates[id] = name
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].isDuplicating = name != nil
        }
    }
}
