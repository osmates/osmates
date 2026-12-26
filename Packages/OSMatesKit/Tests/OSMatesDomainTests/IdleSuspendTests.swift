import Foundation
import OSMatesDomain
import Testing

@Suite struct IdleSuspendTests {
    static func machine(creator: String? = "team:EXAMPLE123") -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "scratch", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "me"))
        machine.creator = creator
        return machine
    }

    @Test func takesMinutesInItsRangeAndZeroForNever() throws {
        #expect(try IdleSuspend.setting(0) == nil)
        #expect(try IdleSuspend.setting(5) == 5 && IdleSuspend.setting(1440) == 1440)
        for refused in [-1, 1, 4, 1441] {
            #expect(throws: ServiceError.self) { try IdleSuspend.setting(refused) }
        }
        #expect(IdleSuspend.offered.allSatisfy(IdleSuspend.minutes.contains))
    }

    @Test func onlyAnAgentsMachineTakesTerms() {
        var agents = Self.machine()
        agents.take(AgentMachineTerms())
        #expect(agents.suspendsAfterIdle == 30 && agents.timeLimit == nil)
        agents.take(AgentMachineTerms(suspendsAfterIdle: 0, timeLimitHours: 48))
        #expect(agents.suspendsAfterIdle == nil && agents.timeLimit == MachineTimeLimit(hours: 48))

        var persons = Self.machine(creator: nil)
        persons.take(AgentMachineTerms(suspendsAfterIdle: 60, timeLimitHours: 48))
        #expect(persons.suspendsAfterIdle == nil && persons.timeLimit == nil)

        // A copy of a limited machine is a new one.
        var copy = agents
        copy.creator = nil
        copy.take(nil)
        #expect(copy.timeLimit == nil)

        var temporary = Self.machine()
        temporary.isEphemeral = true
        temporary.take(AgentMachineTerms(timeLimitHours: 1))
        #expect(temporary.suspendsAfterIdle == nil && temporary.timeLimitDeletion == .atStop)
    }

    @Test func refusesTermsItCannotKeep() {
        #expect(throws: ServiceError.self) { try AgentMachineTerms(timeLimitHours: 0).validate() }
        #expect(throws: ServiceError.self) { try AgentMachineTerms(timeLimitHours: 721).validate() }
        #expect(throws: ServiceError.self) { try AgentMachineTerms(suspendsAfterIdle: 2).validate() }
        #expect(throws: ServiceError.self) {
            try AgentMachineTerms(suspendsAfterIdle: 30).validate(isEphemeral: true)
        }
        #expect(throws: Never.self) { try AgentMachineTerms(suspendsAfterIdle: 0).validate(isEphemeral: true) }
    }

    @Test func deletesOnlyWhatMeetsEveryRule() {
        var machine = Self.machine()
        #expect(!machine.mayBeDeletedAtTimeLimit, "no limit")
        machine.timeLimit = MachineTimeLimit(hours: 1)
        #expect(!machine.mayBeDeletedAtTimeLimit, "not reached")
        machine.timeLimit?.reachedAt = .now
        #expect(machine.mayBeDeletedAtTimeLimit && machine.timeLimitDeletion == .afterADayOff)

        machine.timeLimit?.runUnaccounted = true
        #expect(!machine.mayBeDeletedAtTimeLimit)
        machine.timeLimit?.runUnaccounted = nil
        machine.creator = nil
        #expect(!machine.mayBeDeletedAtTimeLimit)
        machine.creator = "team:EXAMPLE123"
        machine.templateSince = .now
        #expect(!machine.mayBeDeletedAtTimeLimit && machine.timeLimitDeletion == .never)
    }

    // config.json of 0.9.1 has none of the keys, and says none for a machine without them.
    @Test func aMachineWithoutThemReadsAndWritesAsBefore() throws {
        let machine = Self.machine()
        let written = String(decoding: try machine.encoded(), as: UTF8.self)
        for key in ["suspendsAfterIdle", "idleSuspension", "timeLimit"] {
            #expect(!written.contains(key))
        }
        let read = try MachineConfiguration.decode(Data(written.utf8))
        #expect(read.suspendsAfterIdle == nil && read.timeLimit == nil)
    }

    @Test func uptimeSinceAnEarlierReading() {
        let earlier = HostUptime(awake: .seconds(100), total: .seconds(150))
        let later = HostUptime(awake: .seconds(130), total: .seconds(400))
        #expect(later.since(earlier) == HostUptime(awake: .seconds(30), total: .seconds(250)))
        // The Mac started again: what its clocks read now is all that is known to have passed.
        let restarted = HostUptime(awake: .seconds(20), total: .seconds(25))
        #expect(restarted.since(earlier) == restarted)
    }
}
