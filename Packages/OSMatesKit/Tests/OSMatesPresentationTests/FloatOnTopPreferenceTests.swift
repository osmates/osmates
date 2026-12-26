import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// View > Float on Top, each machine's own (ADR-0288).
@Suite struct FloatOnTopPreferenceTests {
    @Test func remembersEachMachinesChoice() {
        let suite = "com.osmates.tests.float.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let machine = VirtualMachineID()
        let other = VirtualMachineID()
        #expect(!FloatOnTopPreference(machine: machine, suite: suite).isOn)

        FloatOnTopPreference(machine: machine, suite: suite).isOn = true
        #expect(FloatOnTopPreference(machine: machine, suite: suite).isOn)
        #expect(!FloatOnTopPreference(machine: other, suite: suite).isOn)

        FloatOnTopPreference(machine: machine, suite: suite).isOn = false
        #expect(!FloatOnTopPreference(machine: machine, suite: suite).isOn)
    }
}
