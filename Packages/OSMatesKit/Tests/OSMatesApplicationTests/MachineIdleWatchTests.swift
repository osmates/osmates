import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// The Mac's clocks as a test moves them, with the date apart.
private final class MacClocks: Sendable {
    private struct State {
        var awake = Duration.seconds(5000)
        var asleep = Duration.seconds(1000)
        var suspending = SuspendingClock.now
    }

    private let state = Mutex(State())

    var uptime: HostUptime { state.withLock { HostUptime(awake: $0.awake, total: $0.awake + $0.asleep) } }
    var now: SuspendingClock.Instant { state.withLock { $0.suspending } }

    func pass(_ duration: Duration) {
        state.withLock {
            $0.awake += duration
            $0.suspending = $0.suspending.advanced(by: duration)
        }
    }

    func sleep(_ duration: Duration) {
        state.withLock { $0.asleep += duration }
    }

    func restart(up: Duration) {
        state.withLock {
            $0.awake = up
            $0.asleep = .zero
        }
    }
}

// Every time is the test's own (ADR-0289).
@Suite(.timeLimit(.minutes(1))) struct MachineIdleWatchTests {
    private let target = FakeIdleWatchTarget()
    private let store = FakeTimeLimitStore()
    private let clocks = MacClocks()

    private func watch(gate: UpdateGate = UpdateGate()) -> MachineIdleWatch {
        let clocks = clocks
        return MachineIdleWatch(
            target: target, store: store, audit: nil, gate: gate, uptime: { clocks.uptime }, now: { clocks.now })
    }

    private func machine(
        idle: Int? = nil, limit: Int? = nil, creator: String? = "team:EXAMPLE123",
        _ change: (inout MachineConfiguration) -> Void = { _ in }
    ) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "scratch", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "me"))
        machine.creator = creator
        machine.suspendsAfterIdle = idle
        machine.timeLimit = limit.map { MachineTimeLimit(hours: $0) }
        change(&machine)
        return machine
    }

    private func pass(_ minutes: Int, _ watch: MachineIdleWatch) async {
        for _ in 0..<minutes {
            clocks.pass(.seconds(60))
            await watch.check()
            await watch.stopsEnded()
        }
    }

    // A whole hour at once, as the counts take what passed whatever the ticks.
    private func passHours(_ hours: Int, _ watch: MachineIdleWatch) async {
        for _ in 0..<hours {
            clocks.pass(.seconds(3600))
            await watch.check()
            await watch.stopsEnded()
        }
    }

    // MARK: - Idle

    @Test func suspendsAMachineNothingUsedForItsMinutes() async {
        let watch = watch()
        let machine = machine(idle: 30)
        target.add(machine)
        await watch.check()

        await pass(29, watch)
        #expect(target.actions.isEmpty)
        await pass(1, watch)

        #expect(target.actions == [.suspend(machine.id)])
        await pass(60, watch)
        #expect(target.actions.count == 1, "a suspended machine is left alone")
    }

    @Test func stopsASandboxNothingUsedForItsMinutes() async {
        let watch = watch()
        let sandbox = machine {
            $0.isEphemeral = true
            $0.sandbox = SandboxRecord()
        }
        let lasting = machine {
            $0.isEphemeral = true
            $0.sandbox = SandboxRecord(stopsAfterIdle: nil)
        }
        target.add(sandbox)
        target.add(lasting)
        await watch.check()

        await pass(SandboxRecord.idleMinutes - 1, watch)
        #expect(target.actions.isEmpty)
        target.change(sandbox.id) { $0.stopFailure = .workerNotReady("scratch") }
        await pass(1, watch)
        #expect(target.actions == [.stop(sandbox.id)])
        target.change(sandbox.id) { $0.stopFailure = nil }

        await pass(24 * 60, watch)
        #expect(target.actions == [.stop(sandbox.id), .stop(sandbox.id)], "asked again after as long")
    }

    @Test func leavesAMachineWithoutTheSettingRunning() async {
        let watch = watch()
        target.add(machine(creator: nil))
        await pass(24 * 60, watch)
        #expect(target.actions.isEmpty)
    }

    @Test func countsFromTheEndOfTheUse() async {
        let watch = watch()
        let machine = machine(idle: 30)
        target.add(machine, use: .inUse)
        await pass(60, watch)
        #expect(target.actions.isEmpty)

        target.change(machine.id) { $0.use = .unused(since: nil) }
        await pass(30, watch)
        #expect(target.actions.isEmpty, "first seen unused a minute after its use")
        await pass(1, watch)
        #expect(target.actions == [.suspend(machine.id)])
    }

    // Between two looks a call came and went.
    @Test func aCallBeginsTheMinutesAgain() async {
        let watch = watch()
        let machine = machine(idle: 30)
        target.add(machine)
        await watch.check()
        await pass(20, watch)
        let called = clocks.now
        target.change(machine.id) { $0.use = .unused(since: called) }

        await pass(29, watch)
        #expect(target.actions.isEmpty)
        await pass(1, watch)
        #expect(target.actions == [.suspend(machine.id)])
    }

    @Test func theMacsSleepIsNoIdleTime() async {
        let watch = watch()
        let machine = machine(idle: 30)
        target.add(machine)
        await watch.check()
        await pass(10, watch)
        clocks.sleep(.seconds(8 * 3600))
        await pass(19, watch)
        #expect(target.actions.isEmpty)
        await pass(1, watch)
        #expect(target.actions == [.suspend(machine.id)])
    }

    @Test func aMachineThatCannotSuspendGoesOnAndIsToldOnce() async {
        let watch = watch()
        let machine = machine(idle: 30)
        target.add(machine)
        target.change(machine.id) { $0.suspendFailure = .cannotSuspend("scratch", reason: .suspend(.noPlace)) }
        await watch.check()

        await pass(100, watch)

        #expect(target.machine(machine.id)?.state == .running)
        #expect(target.actions == Array(repeating: .suspend(machine.id), count: 3), "tried again after another 30")
        #expect(target.announced(of: machine.id) == [.idleSuspendRefused(reason: .suspend(.noPlace))])
    }

    // It could not resume it again before the update.
    @Test func anOutdatedOsmatesdSuspendsNothing() async {
        let watch = watch(gate: UpdateGate(check: { true }))
        target.add(machine(idle: 30))
        await watch.check()
        await pass(120, watch)
        #expect(target.actions.isEmpty)
    }

    // MARK: - The time limit

    @Test func turnsAMachineOffAtItsLimitAndDeletesItADayLater() async {
        let watch = watch()
        let machine = machine(limit: 2)
        target.add(machine)
        await watch.check()
        #expect(target.timeLeft[machine.id] == .seconds(2 * 3600))

        await passHours(1, watch)
        #expect(target.actions.isEmpty)
        #expect(target.timeLeft[machine.id] == .seconds(3600))
        await passHours(1, watch)

        #expect(target.actions == [.stop(machine.id)])
        #expect(target.announced(of: machine.id) == [.timeLimitReached(hours: 2, deletion: .afterADayOff)])
        await passHours(23, watch)
        #expect(target.actions == [.stop(machine.id)])
        #expect(target.timeLeft[machine.id] == .seconds(3600))
        await passHours(1, watch)
        #expect(target.actions == [.stop(machine.id), .delete(machine.id)])
        #expect(store.counts.machines.isEmpty)
    }

    // Sleep counts to the limit, as a day is a day to the agent; the day off lets the person see the notice first.
    @Test func sleepCountsToTheLimitAndNotToTheDayOff() async {
        let watch = watch()
        let machine = machine(limit: 10)
        target.add(machine)
        await watch.check()
        clocks.sleep(.seconds(10 * 3600))
        await pass(1, watch)
        #expect(target.actions == [.stop(machine.id)])

        clocks.sleep(.seconds(14 * 24 * 3600))
        await pass(1, watch)
        #expect(target.actions == [.stop(machine.id)])
        await passHours(24, watch)
        #expect(target.actions.last == .delete(machine.id))
    }

    @Test func aStopThatFailsIsTriedAgainAndTheDayOffWaits() async {
        let watch = watch()
        let machine = machine(limit: 1)
        target.add(machine)
        target.change(machine.id) { $0.stopFailure = .controlFailed("busy") }
        await watch.check()
        await passHours(40, watch)
        #expect(!target.actions.contains(.delete(machine.id)))
        #expect(target.announced(of: machine.id).isEmpty)

        target.change(machine.id) { $0.stopFailure = nil }
        await pass(1, watch)
        #expect(target.announced(of: machine.id).count == 1)
        await passHours(23, watch)
        #expect(!target.actions.contains(.delete(machine.id)))
        await passHours(1, watch)
        #expect(target.actions.last == .delete(machine.id))
    }

    @Test func aTemporaryMachineIsToldBeforeItGoes() async {
        let watch = watch()
        let machine = machine(limit: 1) { $0.isEphemeral = true }
        target.add(machine)
        await watch.check()
        await passHours(1, watch)
        #expect(target.announced(of: machine.id) == [.timeLimitReached(hours: 1, deletion: .atStop)])
        #expect(target.actions == [.stop(machine.id)])
    }

    // MARK: - What is never deleted

    enum Kept: CaseIterable {
        case ofThePerson, template, withAWorkspace, runWithoutAnAnswer
    }

    @Test(arguments: Kept.allCases) func neverDeletes(_ kept: Kept) async throws {
        let watch = watch()
        let machine = machine(limit: 1) { machine in
            switch kept {
            case .ofThePerson: machine.creator = nil
            case .template: machine.templateSince = Date(timeIntervalSince1970: 1_900_000_000)
            case .withAWorkspace:
                machine.workspace = WorkspaceRecord(
                    folder: "/Users/me/app", guestPath: "/home/me/app", isGitWorkTree: true, files: 1, bytes: 1)
            case .runWithoutAnAnswer: machine.timeLimit?.runUnaccounted = true
            }
        }
        target.add(machine)
        await watch.check()
        await passHours(24 * 30, watch)
        #expect(target.actions == [.stop(machine.id)])
        #expect(target.announced(of: machine.id) == [.timeLimitReached(hours: 1, deletion: .never)])
        #expect(target.timeLeft[machine.id] == nil)
    }

    @Test func leavesAMachineWithoutALimitAlone() async {
        let watch = watch()
        target.add(machine())
        await watch.check()
        await passHours(24 * 60, watch)
        #expect(target.actions.isEmpty)
        #expect(store.saves == 0)
    }

    // The library's list shows no limit once the person used the machine.
    @Test func aPersonsUseBeforeOrAfterTheLimitKeepsIt() async {
        for hoursBefore in [1, 5] {
            let target = FakeIdleWatchTarget()
            let clocks = clocks
            let watch = MachineIdleWatch(
                target: target, store: FakeTimeLimitStore(), audit: nil, gate: UpdateGate(),
                uptime: { clocks.uptime }, now: { clocks.now })
            let machine = machine(limit: 3)
            target.add(machine)
            await watch.check()
            await passHours(hoursBefore, watch)
            target.change(machine.id) { $0.configuration.timeLimit = nil }
            await passHours(60, watch)
            #expect(!target.actions.contains(.delete(machine.id)))
        }
    }

    // The use came after the list was read.
    @Test func aPersonsUseAsItIsDeletedKeepsIt() async {
        let watch = watch()
        let machine = machine(limit: 1)
        target.add(machine)
        await watch.check()
        await passHours(24, watch)
        target.change(machine.id) { $0.isPersons = true }
        await passHours(10, watch)
        #expect(target.machine(machine.id) != nil)
        #expect(!target.actions.contains(.delete(machine.id)))
    }

    // MARK: - Restarts, updates and the date

    @Test func aRestartedOsmatesdGoesOnCounting() async {
        let machine = machine(limit: 4)
        target.add(machine)
        let first = watch()
        await first.check()
        await passHours(1, first)

        clocks.pass(.seconds(2 * 3600))
        let second = watch()
        await second.check()
        #expect(target.timeLeft[machine.id] == .seconds(3600), "the hours no osmatesd ran count, as the Mac was on")
        await passHours(1, second)
        #expect(target.actions == [.stop(machine.id)])
    }

    // Time the Mac was off can't be told from its clocks, so none counts.
    @Test func aRestartedMacCountsOnlyWhatItsClocksRead() async {
        let machine = machine(limit: 4)
        target.add(machine)
        let first = watch()
        await first.check()
        await passHours(1, first)

        clocks.restart(up: .seconds(600))
        let second = watch()
        await second.check()
        #expect(target.timeLeft[machine.id] == .seconds(3 * 3600 - 600))
    }

    @Test func countsThatCannotBeReadBeginAgain() async {
        let machine = machine(limit: 4)
        store.failLoads(true)
        target.add(machine)
        let watch = watch()
        await watch.check()
        #expect(target.timeLeft[machine.id] == .seconds(4 * 3600))
    }

    @Test func aListThatCannotBeReadChangesNothing() async {
        let watch = watch()
        let machine = machine(limit: 4)
        target.add(machine)
        await watch.check()
        await passHours(1, watch)
        target.failReads(true)
        await passHours(1, watch)
        target.failReads(false)
        await watch.check()
        #expect(target.timeLeft[machine.id] == .seconds(2 * 3600))
    }

    // osmatesd about to give way leaves it all to the next one.
    @Test func aDrainingOsmatesdStopsAndDeletesNothing() async {
        let gate = UpdateGate()
        let watch = watch(gate: gate)
        let machine = machine(idle: 30, limit: 1)
        target.add(machine)
        await watch.check()
        gate.startDraining()
        await passHours(60, watch)
        #expect(target.actions.isEmpty)
        #expect(target.timeLeft[machine.id] == .zero)
    }

    @Test func anOutdatedOsmatesdStillKeepsTheLimit() async {
        let watch = watch(gate: UpdateGate(check: { true }))
        let machine = machine(limit: 1)
        target.add(machine)
        await watch.check()
        await passHours(1, watch)
        #expect(target.actions == [.stop(machine.id)])
    }
}
