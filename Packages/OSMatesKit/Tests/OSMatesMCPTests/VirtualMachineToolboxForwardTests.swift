import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_forward and the forwards vm_info lists (ADR-0084).
extension VirtualMachineToolboxTests {
    @Test func vmForwardAddsAndRemoves() async throws {
        try await startMachine()

        let added = try await harness.callTool("vm_forward", ["vm": "alpine", "add": ["18080:80", "15353:53/udp"]])

        let web = PortForward(hostPort: 18_080, guestPort: 80)
        let dns = PortForward(transport: .udp, hostPort: 15_353, guestPort: 53)
        #expect(control.appliedChanges == [.forward(web), .forward(dns)])
        #expect(
            text(added) == """
                Forwards on the Mac's 127.0.0.1 and ::1:
                  tcp 18080 to localhost:80 in the guest: listening
                  udp 15353 to localhost:53 in the guest: listening
                """)
        #expect(added["structuredContent"]?["forwards"]?.arrayValue?.count == 2)

        let removed = try await harness.callTool("vm_forward", ["vm": "alpine", "remove": ["18080"]])
        #expect(control.appliedChanges.last == .unforward(web.key))
        #expect(!text(removed).contains("18080"))
    }

    @Test func vmCloneSaysForwardsAreNotCloned() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await harness.supervisor.changeForwards(
            of: "dev", adding: [PortForward(hostPort: 18_080, guestPort: 80)], removing: [])

        let result = try await harness.callTool("vm_clone", ["source": "dev", "name": "scratch"])

        #expect(text(result).contains("Forwards are not cloned"), "\(text(result))")
    }

    @Test func vmForwardListsWithoutChanges() async throws {
        try await startMachine()
        let served = [ForwardStatus(forward: PortForward(hostPort: 9000, guestPort: 9000), state: .listening)]
        control.forwardStatuses = served

        let listed = try await harness.callTool("vm_forward", ["vm": "alpine"])

        #expect(text(listed).contains("tcp 9000 to localhost:9000 in the guest: listening"))
        #expect(control.appliedChanges.isEmpty)
        let info = text(try await harness.callTool("vm_info", ["vm": "alpine"]))
        #expect(info.contains("Forwards on the Mac's 127.0.0.1 and ::1:"), "\(info)")
    }

    // The ports programs listen on come with the list, and open nothing (ADR-0285).
    @Test func vmForwardListsWhatTheGuestListensOn() async throws {
        try await startMachine()
        let web = PortForward(hostPort: 8080, guestPort: 80)
        control.forwardStatuses = [ForwardStatus(forward: web, state: .listening)]
        control.guest.listeningPortsAnswer = ListeningPorts(
            ports: [
                ListeningPort(port: 80, program: "nginx"), ListeningPort(port: 3000),
                ListeningPort(port: 135, program: "svchost.exe", system: true),
            ], truncated: true)

        let listed = try await harness.callTool("vm_forward", ["vm": "alpine"])

        #expect(
            text(listed).hasSuffix(
                """
                TCP ports programs in the guest listen on:
                  80: \(GuestMarkup.inline("nginx")), forwarded from localhost:8080
                  3000
                  135: \(GuestMarkup.inline("svchost.exe")), part of its system
                  More listen than the guest agent lists.
                """), "\(text(listed))")
        let ports = listed["structuredContent"]?["listening"]?["ports"]?.arrayValue
        #expect(ports?.count == 3 && ports?.first?["program"]?[GuestMarkup.key] == "nginx")
        #expect(control.appliedChanges.isEmpty)
        let changed = try await harness.callTool("vm_forward", ["vm": "alpine", "add": ["18080:80"]])
        #expect(changed["structuredContent"]?["listening"] == nil)
    }

    @Test func vmForwardListsForwardsOfAGuestThatDoesNotAnswer() async throws {
        try await startMachine()
        control.guest.listeningPortsFailure = .guestAgentUnavailable("gone")

        let listed = try await harness.callTool("vm_forward", ["vm": "alpine"])

        #expect(listed["isError"] != true && listed["structuredContent"]?["listening"] == nil)
        #expect(text(listed).contains("listening ports are not known: "), "\(text(listed))")
    }

    @Test func vmForwardNamesWhatIsWrongWithARule() async throws {
        try await startMachine()

        let privileged = try await harness.callTool("vm_forward", ["vm": "alpine", "add": ["80:80"]])
        #expect(privileged["isError"] == true)
        #expect(text(privileged) == PortForwardError.privilegedPort(80).description)
        let malformed = try await harness.callTool("vm_forward", ["vm": "alpine", "add": ["eighty"]])
        #expect(text(malformed) == PortForwardError.malformed("eighty").description)
        let key = try await harness.callTool("vm_forward", ["vm": "alpine", "remove": ["8080/sctp"]])
        #expect(text(key) == PortForwardError.malformed("8080/sctp").description)
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func describesForwards() {
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let dns = PortForward(transport: .udp, hostPort: 15353, guestPort: 53)
        let own = PortForward(hostPort: 9000, guest: .address(.ipv6(.loopback)), guestPort: 9000)
        let text = VirtualMachineToolbox.describeForwards([
            ForwardStatus(forward: web, state: .listening, connections: 2, dropped: 1),
            ForwardStatus(forward: dns, state: .unavailable("[::1]:15353 (udp) is in use on the Mac")),
            ForwardStatus(forward: own, state: .stopped),
        ]).description
        #expect(
            text == """
                Forwards on the Mac's 127.0.0.1 and ::1:
                  tcp 8080 to localhost:80 in the guest: listening, 2 connections, 1 dropped
                  udp 15353 to localhost:53 in the guest: not listening: [::1]:15353 (udp) is in use on the Mac; \
                trying again
                  tcp 9000 to [::1]:9000 in the guest: once running
                """)
        #expect(VirtualMachineToolbox.describeForwards([]).description == "No forwards of the Mac's ports.")
    }

    @Test func operatorsForwardAndReadersDoNot() async throws {
        #expect(VirtualMachineToolbox.allows(.operator, "vm_forward"))
        #expect(!VirtualMachineToolbox.allows(.readOnly, "vm_forward"))
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_forward" })
        #expect(tool.annotations["readOnlyHint"] == false && tool.annotations["destructiveHint"] == true)
        #expect(tool.inputSchema["properties"]?["add"]?["items"]?["type"] == "string")
        #expect(tool.inputSchema["required"] == ["vm"])
    }
}
