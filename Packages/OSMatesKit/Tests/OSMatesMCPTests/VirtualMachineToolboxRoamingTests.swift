import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_list and vm_info give a roaming machine's store, roamingID and Mac, which only `roam` changes (ADR-0260 point
// 24).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxRoamingTests {
    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func aRoamingMachineSaysWhereItRoams() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let roamingID = String(repeating: "ab", count: 16)
        let mac = String(repeating: "cd", count: 16)
        var held = MachineConfiguration(
            name: "held", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        held.roaming = MachineRoaming(store: "home", roamingID: roamingID, mac: mac)
        var parked = MachineConfiguration(
            name: "parked", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: nil, account: GuestAccount(user: "me"))
        parked.roaming = MachineRoaming(store: "home", roamingID: RoamingIDs.make(), mac: nil)
        try await store.update(held)
        try await store.update(parked)

        let list = text(try await harness.callTool("vm_list", ["include_stopped": true]))
        #expect(list.contains("held (\(held.id)): stopped, no display, roams through the store home"), "\(list)")
        #expect(list.contains(", parked here from the store home"), "\(list)")

        let info = try await harness.callTool("vm_info", ["vm": "held"])
        #expect(
            text(info).contains(
                "It moves between Macs through the store home, as \(roamingID): the Mac \(mac) has it."),
            "\(text(info))")
        let roaming = info["structuredContent"]?["configuration"]?["roaming"]
        #expect(
            roaming?["store"] == "home" && roaming?["roamingID"] == .string(roamingID)
                && roaming?["mac"] == .string(mac))
    }
}
