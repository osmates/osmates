import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_list, vm_info and vm_snapshots give a roaming machine's store, roamingID, the Mac that has it and the sequence,
// as this Mac last read its pointer (ADR-0260 point 24).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxRoamingTests {
    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    // What roaming last read of each machine.
    final class Runs: RoamingRuns {
        let statuses: [String: RoamingMachineStatus]

        init(_ statuses: [String: RoamingMachineStatus]) {
            self.statuses = statuses
        }

        func allowStart(_ machine: MachineConfiguration) async throws {}
        func noteRun(of machine: MachineConfiguration) async throws {}
        func kept(_ machine: MachineConfiguration) async -> RoamingMachineStatus? { statuses[machine.name] }
    }

    static func machine(_ name: String, roaming: MachineRoaming) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        machine.roaming = roaming
        return machine
    }

    @Test func aRoamingMachineSaysWhereItRoams() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let roamingID = String(repeating: "ab", count: 16)
        let mac = String(repeating: "cd", count: 16)
        let held = Self.machine("held", roaming: MachineRoaming(store: "home", roamingID: roamingID, mac: mac))
        let parked = Self.machine(
            "parked", roaming: MachineRoaming(store: "home", roamingID: RoamingIDs.make(), mac: nil))
        try await store.update(held)
        try await store.update(parked)

        let list = text(try await harness.callTool("vm_list", ["include_stopped": true]))
        #expect(
            list.contains(
                "held (\(held.id)): stopped, no display, roams through the store home (the Mac \(mac) has it)"),
            "\(list)")
        #expect(list.contains(", roams through the store home (parked here)"), "\(list)")

        let info = try await harness.callTool("vm_info", ["vm": "held"])
        #expect(
            text(info).contains(
                "It moves between Macs through the store home (the Mac \(mac) has it), as \(roamingID)."),
            "\(text(info))")
        let roaming = info["structuredContent"]?["configuration"]?["roaming"]
        #expect(
            roaming?["store"] == "home" && roaming?["roamingID"] == .string(roamingID)
                && roaming?["mac"] == .string(mac))
    }

    @Test func aRoamingMachineNamesTheMacThatHasItAndTheSequence() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let roamingID = String(repeating: "ab", count: 16)
        let mac = String(repeating: "cd", count: 16)
        let machine = Self.machine("dev", roaming: MachineRoaming(store: "home", roamingID: roamingID, mac: nil))
        try await store.update(machine)
        let status = RoamingMachineStatus(
            store: "home", roamingID: roamingID, machine: "dev", place: .anotherMac, mac: mac, macName: "Air",
            sequence: 7)
        await harness.supervisor.followRoaming(with: Runs(["dev": status]))

        let list = text(try await harness.callTool("vm_list", ["include_stopped": true]))
        #expect(
            list.contains(", roams through the store home (Air has it, and this copy is parked, checkpoint 7)"),
            "\(list)")
        let info = try await harness.callTool("vm_info", ["vm": "dev"])
        #expect(info["structuredContent"]?["configuration"]?["roamingStatus"]?["sequence"] == 7)
        let snapshots = try await harness.callTool("vm_snapshots", ["vm": "dev"])
        #expect(
            text(snapshots).hasPrefix(
                "It moves between Macs through the store home (Air has it, and this copy is parked, checkpoint 7)."),
            "\(text(snapshots))")
        #expect(snapshots["structuredContent"]?["roaming"]?["macName"] == "Air")
        ToolResultCheck.check(snapshots, tool: "vm_snapshots")
    }
}
