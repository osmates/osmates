import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_list names every template, stopped as each is, so that an agent clones it; vm_start's refusal says why
// (ADR-0161).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxTemplateTests {
    static let since = Date(timeIntervalSince1970: 1_800_000_000)

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    // The machine isn't made when what the agent asked of it can't be kept (ADR-0289).
    @Test(arguments: [("idle_suspend_minutes", 2), ("time_limit_hours", 721), ("time_limit_hours", 0)])
    func refusesALifetimeOutOfItsRange(_ argument: String, _ value: Int) async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(
            MachineConfiguration(
                name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "me"), templateSince: Self.since))
        let refused = try await harness.callTool(
            "vm_clone", ["source": "base", "name": "web", argument: .number(Double(value))])
        #expect(refused["isError"] == true)
        let list = try await harness.callTool("vm_list", [:])
        #expect(!text(list).contains("web"))
    }

    @Test func listsTemplatesAndClonesThem() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        let base = MachineConfiguration(
            name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"), templateSince: Self.since)
        try await store.update(base)

        let cloned = try await harness.callTool("vm_clone", ["source": "base", "name": "web"])
        #expect(cloned["isError"] != true, "\(text(cloned))")
        let list = try await harness.callTool("vm_list", [:])

        #expect(
            text(list).contains(
                "Template base (\(base.id)): Linux, 8 GiB disk, since \(Self.since.formatted(.iso8601)); vm_clone makes "
                    + "a machine from it. Made from it: web."))
        let templates = try #require(list["structuredContent"]?["templates"]?.arrayValue)
        #expect(templates.count == 1 && templates.first?["name"] == "base")
        #expect(templates.first?["machines"]?.arrayValue?.first?["name"] == "web")
        #expect(templates.first?["machines"]?.arrayValue?.first?["current"] == true)

        let started = try await harness.callTool("vm_start", ["name": "base"])
        #expect(started["isError"] == true)
        #expect(text(started).contains("base is a template, which never starts or changes"))
    }

    // An agent finds the machines a person tagged (ADR-0284).
    @Test func listsAndDescribesTags() async throws {
        let store = FakeMachineStore()
        let harness = Harness(store: store)
        try await store.update(
            MachineConfiguration(
                name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "me"), tags: ["work", "client"]))

        let list = text(try await harness.callTool("vm_list", ["include_stopped": true]))
        let info = text(try await harness.callTool("vm_info", ["vm": "dev"]))

        #expect(list.contains(", tagged work, client"), "\(list)")
        #expect(info.contains("Tags: work, client."), "\(info)")
    }
}
