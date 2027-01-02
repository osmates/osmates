import Foundation
import OSMatesDomain

// Each minute: suspends the machines nothing used for the minutes their setting names, stops such sandboxes (ADR-0304),
// turns off the ones whose time limit is over, and deletes those a day later (ADR-0289). Time counts on the Mac's own
// clocks, never on its date.
public actor MachineIdleWatch {
    public struct Timing: Sendable {
        public var tick: Duration
        // The counts go to the disk this often; until the Mac restarts, its clocks make up for the time since.
        public var saving: Duration

        public init(tick: Duration = .seconds(60), saving: Duration = .seconds(5 * 60)) {
            self.tick = tick
            self.saving = saving
        }
    }

    public static let actor = AuditActor(kind: .osmatesd, session: "time limit")
    static let idleActor = AuditActor(kind: .osmatesd, session: "idle time")

    private let target: any IdleWatchTarget
    private let store: any TimeLimitStore
    private let audit: (any AuditRecorder)?
    private let gate: UpdateGate
    private let timing: Timing
    private let uptime: @Sendable () -> HostUptime
    // Stands still while the Mac sleeps, as the machines do.
    private let now: @Sendable () -> SuspendingClock.Instant
    private let log: @Sendable (String) -> Void

    private var counts: TimeLimitCounts?
    private var savedAt: HostUptime?
    private var unusedSince: [VirtualMachineID: SuspendingClock.Instant] = [:]
    // Machines whose run was told it can't suspend.
    private var refusalsTold: Set<VirtualMachineID> = []
    // Stops take as long as a guest's shutdown, so none holds up the other machines.
    private var stops: [VirtualMachineID: Task<Void, Never>] = [:]

    public init(
        target: any IdleWatchTarget, store: any TimeLimitStore, audit: (any AuditRecorder)?, gate: UpdateGate,
        timing: Timing = Timing(), uptime: @escaping @Sendable () -> HostUptime,
        now: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.target = target
        self.store = store
        self.audit = audit
        self.gate = gate
        self.timing = timing
        self.uptime = uptime
        self.now = now
        self.log = log
    }

    // Until cancelled.
    public func run() async {
        while !Task.isCancelled {
            await check()
            try? await Task.sleep(for: timing.tick)
        }
    }

    // An osmatesd about to give way to its update leaves the stops and deletions to the next one, and one of an
    // outdated build suspends nothing, as it could not resume it.
    public func check() async {
        guard let machines = await target.machines() else { return }
        count(machines.filter { $0.timeLimit != nil })
        if !gate.isDraining {
            for machine in machines where machine.timeLimit != nil {
                await keepTimeLimit(of: machine)
            }
            for machine in machines where machine.sandbox?.stopsAfterIdle != nil {
                await stopIfIdle(machine)
            }
            if await !gate.isOutdated() {
                for machine in machines where machine.suspendsAfterIdle != nil {
                    await suspendIfIdle(machine)
                }
            }
        }
        let watched = Set(
            machines.filter { $0.suspendsAfterIdle != nil || $0.sandbox?.stopsAfterIdle != nil }.map(\.id))
        unusedSince = unusedSince.filter { watched.contains($0.key) }
        refusalsTold.formIntersection(watched)
        await target.show(timeLeft: timeLeft(of: machines))
    }

    public func stopsEnded() async {
        for stop in stops.values { await stop.value }
    }

    // MARK: - Idle

    private func suspendIfIdle(_ machine: MachineConfiguration) async {
        let id = machine.id
        guard let minutes = machine.suspendsAfterIdle, await target.state(of: id) == .running else {
            unusedSince[id] = nil
            refusalsTold.remove(id)
            return
        }
        guard case .unused(let last)? = await idleUse(of: machine, for: minutes) else { return }
        do {
            guard try await target.suspendIdle(id, unusedSince: last) else { return }
            log("\(machine.name) was suspended after \(minutes) idle minutes.")
        } catch {
            log("\(machine.name) is idle and can't be suspended: \(error)")
            guard refusalsTold.insert(id).inserted, await target.state(of: id) == .running else { return }
            await target.announce(.idleSuspendRefused(reason: Self.reason(error)), for: machine)
        }
    }

    private func stopIfIdle(_ machine: MachineConfiguration) async {
        let id = machine.id
        guard let minutes = machine.sandbox?.stopsAfterIdle, stops[id] == nil, await target.state(of: id) == .running
        else {
            unusedSince[id] = nil
            return
        }
        guard case .unused(let last)? = await idleUse(of: machine, for: minutes) else { return }
        stops[id] = Task { await self.stop(machine, unusedFor: minutes, since: last) }
    }

    private func stop(_ machine: MachineConfiguration, unusedFor minutes: Int, since last: SuspendingClock.Instant?) async
    {
        defer { stops[machine.id] = nil }
        let call = AuditCall(
            op: "stop", machine: AuditMachine(id: machine.id, name: machine.name),
            detail: ["stopsAfterIdle": AuditValue(minutes)])
        let ticket = try? await audit?.begin(call, by: Self.idleActor, tool: nil)
        do {
            let isOff = try await target.stopIdle(machine.id, unusedSince: last)
            await audit?.end(ticket, isOff ? .ok : AuditOutcome(.cancelled), detail: [:])
            if isOff { log("\(machine.name) was stopped after \(minutes) idle minutes.") }
        } catch {
            log("\(machine.name) is idle and can't be stopped yet: \(error)")
            await audit?.end(ticket, Self.outcome(of: error), detail: [:])
        }
    }

    // What its use was last, once nothing used it for that long; its minutes then begin again.
    private func idleUse(of machine: MachineConfiguration, for minutes: Int) async -> MachineUse? {
        let id = machine.id
        let use = await target.use(of: machine)
        guard machine.timeLimit?.reachedAt == nil, case .unused(let last) = use else {
            unusedSince[id] = nil
            return nil
        }
        let at = now()
        let since = max(unusedSince[id] ?? at, last ?? unusedSince[id] ?? at)
        unusedSince[id] = since
        guard at - since >= .seconds(minutes * 60) else { return nil }
        unusedSince[id] = nil
        return use
    }

    private static func reason(_ error: any Error) -> FailureReason {
        if case ServiceError.cannotSuspend(_, let reason) = error { return reason }
        return FailureReason(error)
    }

    // MARK: - The time limit

    private func count(_ limited: [MachineConfiguration]) {
        var counts = counts ?? loaded()
        let at = uptime()
        let passed = counts.at.map(at.since) ?? HostUptime(awake: .zero, total: .zero)
        let hadLimits = !counts.machines.isEmpty
        var machines: [VirtualMachineID: TimeLimitCounts.Count] = [:]
        for machine in limited {
            guard var count = counts.machines[machine.id] else {
                machines[machine.id] = TimeLimitCounts.Count()
                continue
            }
            if count.isTold {
                count.off = Milliseconds(count.off.duration + passed.awake.duration)
            } else {
                count.lived = Milliseconds(count.lived.duration + passed.total.duration)
            }
            machines[machine.id] = count
        }
        let isNew = Set(machines.keys) != Set(counts.machines.keys)
        counts.at = at
        counts.machines = machines
        self.counts = counts
        guard hadLimits || !machines.isEmpty else { return }
        if isNew || savedAt.map({ at.since($0).total.duration >= timing.saving }) ?? true {
            save()
        }
    }

    // Counts that can't be read begin again, which only gives the machines more time.
    private func loaded() -> TimeLimitCounts {
        do {
            return try store.load()
        } catch {
            log("The time limits' counts can't be read: \(error)")
            return TimeLimitCounts()
        }
    }

    private func save() {
        guard let counts else { return }
        do {
            try store.save(counts)
            savedAt = counts.at
        } catch {
            log("The time limits' counts can't be written: \(error)")
        }
    }

    private func keepTimeLimit(of machine: MachineConfiguration) async {
        let id = machine.id
        guard let limit = machine.timeLimit, let count = counts?.machines[id], stops[id] == nil,
            limit.reachedAt != nil || count.lived.duration >= limit.duration
        else { return }
        do {
            guard try await target.reachTimeLimit(id) else { return }
        } catch {
            log("\(machine.name)'s time limit is over, and its machine can't be marked: \(error)")
            return
        }
        if count.isTold, count.off.duration >= MachineTimeLimit.grace {
            return await delete(machine)
        }
        stops[id] = Task { await self.stop(machine, limit) }
    }

    private func stop(_ machine: MachineConfiguration, _ limit: MachineTimeLimit) async {
        defer { stops[machine.id] = nil }
        // Told first of a temporary machine, which is gone once it's off.
        if machine.isEphemeral {
            await tell(machine, limit)
        }
        let wasOn = await target.state(of: machine.id).map { !$0.isFinal } ?? false
        let ticket = wasOn ? await begin("stop", machine, limit) : nil
        do {
            let isOff = try await target.stopAtTimeLimit(machine.id)
            await audit?.end(ticket, isOff || machine.isEphemeral ? .ok : AuditOutcome(.cancelled), detail: [:])
            if isOff {
                await tell(machine, limit)
            }
        } catch {
            log("\(machine.name)'s time limit is over, and it can't be turned off yet: \(error)")
            await audit?.end(ticket, Self.outcome(of: error), detail: [:])
        }
    }

    // The day off counts from here.
    private func tell(_ machine: MachineConfiguration, _ limit: MachineTimeLimit) async {
        guard counts?.machines[machine.id]?.isTold == false else { return }
        counts?.machines[machine.id]?.isTold = true
        save()
        var reached = machine
        reached.timeLimit?.reachedAt = limit.reachedAt ?? .now
        log("\(machine.name)'s time limit of \(limit.hours) hours is over.")
        await target.announce(
            .timeLimitReached(hours: limit.hours, deletion: reached.timeLimitDeletion), for: machine)
    }

    private func delete(_ machine: MachineConfiguration) async {
        guard machine.mayBeDeletedAtTimeLimit, let limit = machine.timeLimit else { return }
        let ticket = await begin("deleteMachine", machine, limit)
        do {
            let isDeleted = try await target.deleteAtTimeLimit(machine.id)
            await audit?.end(ticket, isDeleted ? .ok : AuditOutcome(.cancelled), detail: [:])
            guard isDeleted else { return }
            log("\(machine.name) was deleted a day after its time limit.")
            counts?.machines[machine.id] = nil
            save()
        } catch {
            log("\(machine.name) can't be deleted after its time limit: \(error)")
            await audit?.end(ticket, Self.outcome(of: error), detail: [:])
        }
    }

    private func timeLeft(of machines: [MachineConfiguration]) -> [VirtualMachineID: Duration] {
        var left: [VirtualMachineID: Duration] = [:]
        for machine in machines {
            guard let limit = machine.timeLimit, let count = counts?.machines[machine.id] else { continue }
            if !count.isTold {
                left[machine.id] = max(.zero, limit.duration - count.lived.duration)
            } else if machine.mayBeDeletedAtTimeLimit {
                left[machine.id] = max(.zero, MachineTimeLimit.grace - count.off.duration)
            }
        }
        return left
    }

    private func begin(_ op: String, _ machine: MachineConfiguration, _ limit: MachineTimeLimit) async -> AuditTicket? {
        let call = AuditCall(
            op: op, machine: AuditMachine(id: machine.id, name: machine.name),
            detail: ["timeLimitHours": AuditValue(limit.hours)])
        return try? await audit?.begin(call, by: Self.actor, tool: nil)
    }

    private static func outcome(of error: any Error) -> AuditOutcome {
        AuditOutcome(.failed, error: (error as? ServiceError)?.caseName, text: String(describing: error))
    }
}
