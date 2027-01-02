import Foundation
import OSMatesDomain

// Use of a machine, its suspend or stop while idle and an agent's time limit (ADR-0289, ADR-0304).
struct MachineUses {
    // The last start or call that needed the machine; none since osmatesd started.
    var last: [VirtualMachineID: SuspendingClock.Instant] = [:]
    // Calls its worker has not answered.
    var unanswered: [VirtualMachineID: Int] = [:]
    // Machines a person used since osmatesd started, whose windows count while they are open.
    var byPerson: Set<VirtualMachineID> = []
    // Idle suspends under way, which an agent's call waits for.
    var suspending: [VirtualMachineID: Task<Bool, any Error>] = [:]
    // Until each limited machine stops, or is deleted once it did.
    var timeLeft: [VirtualMachineID: Duration] = [:]
}

public enum MachineUse: Hashable, Sendable {
    case inUse
    // Since the last start or call that needed it, nil without one since osmatesd started.
    case unused(since: SuspendingClock.Instant?)
}

private struct UsedMeanwhile: Error {}

extension VirtualMachineSupervisor {
    public func noteUse(of id: VirtualMachineID) {
        uses.last[id] = now
    }

    func beginCall(to id: VirtualMachineID) {
        uses.unanswered[id, default: 0] += 1
    }

    // An answer counts as use too, so that a long call's end begins the idle time.
    func endCall(to id: VirtualMachineID) {
        noteUse(of: id)
        let left = (uses.unanswered[id] ?? 1) - 1
        uses.unanswered[id] = left > 0 ? left : nil
    }

    // A person's request about the machine, or their click or key in its window: from then on no time limit ends it.
    // The set comes first, so that a delete under way sees it before the machine's file changes.
    public func personUses(_ reference: String) async {
        let found = (try? await lookUp(reference)).flatMap { $0.configuration?.id ?? $0.record?.status.id }
        if let found { return await personUses(found) }
        guard let creation = try? await library.creation(named: reference) else { return }
        await personUses(creation.id)
    }

    public func personUses(_ id: VirtualMachineID) async {
        uses.byPerson.insert(id)
        noteUse(of: id)
        await endTimeLimit(of: id)
    }

    private func endTimeLimit(of id: VirtualMachineID) async {
        guard let machine = await library.machine(id: id) else { return await endTimeLimit(ofCreation: id) }
        guard machine.timeLimit != nil else { return }
        guard (try? await library.changeLimits(of: id, { $0.timeLimit = nil })) != nil else { return }
        uses.timeLeft[id] = nil
        append(.settingsChanged, for: id, name: machine.name)
    }

    // One the person resumes is made without its limit. While it's made, `byPerson` ends the limit once it joins.
    private func endTimeLimit(ofCreation id: VirtualMachineID) async {
        guard !isWorkedOn(id), !deleting.contains(id),
            var creation = try? await library.creations().first(where: { $0.id == id }),
            creation.request.agentTerms?.timeLimitHours != nil
        else { return }
        creation.request.agentTerms?.timeLimitHours = nil
        try? await library.update(creation)
    }

    // What osmatesd itself sees, then what the worker does. A worker that doesn't say leaves the machine in use.
    public func use(of id: VirtualMachineID) async -> MachineUse {
        guard !isInUse(id), let record = records[id], let control = record.control else { return .inUse }
        let creator = await library.machine(id: id)?.creator
        let seen = try? await answered(by: id, call: "what uses it", within: timing.quickAnswer) {
            try await control.use()
        }
        guard let seen, records[id]?.run == record.run else { return .inUse }
        if seen.window.wasUsed {
            uses.byPerson.insert(id)
            await endTimeLimit(of: id)
        }
        let window = seen.window
        // An agent's start opens the window too, which nobody may have looked at.
        let hasPerson = creator == nil || uses.byPerson.contains(id)
        if window.isOpen, window.isVisible || window.wasUsed || hasPerson { return .inUse }
        guard seen.connections == 0, !seen.runsProgram, !seen.isRecording, !isInUse(id) else { return .inUse }
        return .unused(since: uses.last[id])
    }

    private func isInUse(_ id: VirtualMachineID) -> Bool {
        reapExitedWorkers()
        guard let record = records[id], record.status.state == .running, record.installation == nil, !record.isEnding,
            !record.isSnapshotting, record.status.shutDownRequest != .asked, uses.unanswered[id] == nil,
            uses.suspending[id] == nil, remoteViewCount(of: id) == 0, leaseStarts[id] == nil,
            guestRestarts[id] == nil, !isUpdatingMacOS(id), !isWorkingOnWorkspace(id), takingDiffs[id] == nil
        else { return true }
        if (try? refuseWhileBusy(id, name: record.status.name)) == nil { return true }
        expireLeases()
        guard let lease = leases.lease(of: id) else { return false }
        return lease.isPaused || lease.length > MachineLease.defaultMinutes
    }

    // False when something used it since `since`. Memory the worker can't save throws, and the machine goes on.
    public func suspendIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        guard case .unused(let last) = await use(of: id), last == since, !isInUse(id),
            let control = records[id]?.control
        else { return false }
        let suspend = Task { () async throws -> Bool in
            defer { self.uses.suspending[id] = nil }
            if let refusal = try await control.suspendRefusal() {
                throw ServiceError.cannotSuspend(self.name(of: id), reason: .suspend(refusal))
            }
            // The refusal's answer took a while.
            guard self.uses.last[id] == since, self.uses.unanswered[id] == nil else { return false }
            _ = try await self.suspendMachine(named: id.description)
            guard let machine = await self.library.machine(id: id),
                let savedAt = await self.library.suspension(of: machine)?.suspension?.savedAt
            else { return false }
            _ = try await self.library.changeLimits(of: id) { $0.idleSuspension = savedAt }
            if let minutes = machine.suspendsAfterIdle {
                self.append(.idleSuspended(minutes: minutes), for: id, name: machine.name)
            }
            return true
        }
        uses.suspending[id] = suspend
        return try await suspend.value
    }

    // A sandbox's stop, which ends it: it is temporary, and its memory has no place. False when something used it since
    // `since`.
    public func stopIdle(_ id: VirtualMachineID, unusedSince since: SuspendingClock.Instant?) async throws -> Bool {
        guard case .unused(let last) = await use(of: id), last == since, !isInUse(id) else { return false }
        _ = try await stop(id, force: false, workspace: .take, discardingMemory: false)
        return true
    }

    // An agent's call resumes the machine when osmatesd suspended it, without its window. A suspend under way ends
    // first. One the person or an agent suspended stays suspended, as its refusal says.
    public func wakeIfIdle(_ id: VirtualMachineID) async throws {
        if let suspending = uses.suspending[id] {
            _ = try? await suspending.value
        }
        guard !isActive(id), let machine = await library.machine(id: id), await wasSuspendedIdle(machine) else {
            return
        }
        do {
            _ = try await startMachine(named: id.description, options: StartOptions(opensWindow: false))
        } catch ServiceError.alreadyRunning {
            // Another call woke it.
        }
    }

    // Whether an agent's call has to resume it first.
    public func isSuspendedIdle(_ id: VirtualMachineID) async -> Bool {
        if uses.suspending[id] != nil { return true }
        guard !isActive(id), let machine = await library.machine(id: id) else { return false }
        return await wasSuspendedIdle(machine)
    }

    // config.json keeps whole seconds.
    func wasSuspendedIdle(_ machine: MachineConfiguration) async -> Bool {
        guard let marked = machine.idleSuspension,
            let savedAt = await library.suspension(of: machine)?.suspension?.savedAt
        else { return false }
        return abs(savedAt.timeIntervalSince(marked)) < 1
    }

    // MARK: - An agent's time limit

    // Before its worker starts, so that no run goes unmarked: a start whose mark can't be written fails.
    func markRun(of id: VirtualMachineID) async throws {
        guard await library.machine(id: id)?.timeLimit != nil else { return }
        _ = try await library.changeLimits(of: id) { $0.timeLimit?.runUnaccounted = true }
    }

    // Before the record says the run ended, so before another can start. Without the worker's word the mark stays,
    // and the machine is never deleted by itself.
    func accountForRun(of id: VirtualMachineID, windowWasUsed: Bool?) async {
        guard let windowWasUsed, await library.machine(id: id)?.timeLimit != nil else { return }
        if windowWasUsed { return await personUses(id) }
        _ = try? await library.changeLimits(of: id) { $0.timeLimit?.runUnaccounted = nil }
    }

    // Those with an idle time or a limit. A write of a machine's file that began before the person's use can bring the
    // limit back, which ends here again.
    public func machinesToWatch() async -> [MachineConfiguration]? {
        guard let machines = try? await library.machines() else { return nil }
        for machine in machines where machine.timeLimit != nil && uses.byPerson.contains(machine.id) {
            await endTimeLimit(of: machine.id)
        }
        return machines.compactMap { machine in
            var machine = machine
            if uses.byPerson.contains(machine.id) { machine.timeLimit = nil }
            let isWatched =
                machine.suspendsAfterIdle != nil || machine.sandbox?.stopsAfterIdle != nil || machine.timeLimit != nil
            return isWatched ? machine : nil
        }
    }

    // From here on agents can't use the machine. False when the person did meanwhile.
    public func reachTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        guard !uses.byPerson.contains(id), let limit = await library.machine(id: id)?.timeLimit else { return false }
        if limit.reachedAt == nil {
            _ = try await library.changeLimits(of: id) { $0.timeLimit?.reachedAt = .now }
        }
        return !uses.byPerson.contains(id)
    }

    // Asks the guest first, which can't outlast the stop's bound. A temporary machine's workspace is taken as at any
    // stop. True once it is off.
    public func stopAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        guard !uses.byPerson.contains(id), let machine = await library.machine(id: id),
            machine.timeLimit?.reachedAt != nil
        else { return false }
        if let suspending = uses.suspending[id] {
            _ = try? await suspending.value
        }
        guard foreign[id] == nil else { return false }
        await endStartWait(of: id, because: .cancelled)
        // The waits above leave time for a person's use, such as Keep This Machine.
        guard !uses.byPerson.contains(id) else { return false }
        guard isActive(id) else { return true }
        try refuseWhileBusy(id, name: machine.name)
        if isUpdatingMacOS(id) { return false }
        cancelGuestRestart(id)
        if machine.isEphemeral {
            _ = try await stop(id, force: false, workspace: .take, discardingMemory: false)
            return false
        }
        return try await watchdogStop(id, while: nil)
    }

    // False when a rule keeps the machine.
    public func deleteAtTimeLimit(_ id: VirtualMachineID) async throws -> Bool {
        guard let machine = await library.machine(id: id), await mayDeleteAtTimeLimit(id), !isActive(id),
            foreign[id] == nil
        else { return false }
        do {
            try await remove(machine) {
                guard await self.mayDeleteAtTimeLimit(id) else { throw UsedMeanwhile() }
            }
        } catch is UsedMeanwhile {
            return false
        }
        uses.timeLeft[id] = nil
        return true
    }

    private func mayDeleteAtTimeLimit(_ id: VirtualMachineID) async -> Bool {
        let machine = await library.machine(id: id)
        return machine?.mayBeDeletedAtTimeLimit == true && !uses.byPerson.contains(id)
    }

    public func noteTimeLeft(_ left: [VirtualMachineID: Duration]) {
        uses.timeLeft = left
    }
}

extension MachineLibrary {
    @discardableResult
    func changeLimits(
        of id: VirtualMachineID, _ change: @Sendable (inout MachineConfiguration) -> Void
    ) async throws -> MachineConfiguration? {
        guard var current = try await machines().first(where: { $0.id == id }) else { return nil }
        let before = current
        change(&current)
        guard current != before else { return current }
        try await storing { [current] in try await store.update(current) }
        return current
    }
}
