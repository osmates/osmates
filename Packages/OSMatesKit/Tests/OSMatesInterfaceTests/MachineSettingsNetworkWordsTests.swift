import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct MachineSettingsNetworkWordsTests {
    @Test func rulesSayTheirDefaults() throws {
        let name = try EgressRule("example.com")
        let range = try EgressRule("10.0.0.0/8")
        let udp = try EgressRule("udp 10.0.0.0/8:53")
        #expect(MachineSettingsWords.transport(of: name) == "TCP" && MachineSettingsWords.ports(of: name) == "80, 443")
        #expect(
            MachineSettingsWords.transport(of: range) == "TCP and UDP" && MachineSettingsWords.ports(of: range) == "All"
        )
        #expect(MachineSettingsWords.transport(of: udp) == "UDP" && MachineSettingsWords.ports(of: udp) == "53")
        #expect(
            MachineSettingsWords.destination(of: try EgressRule(transport: nil, destination: .preset(.github)))
                == "GitHub")
    }

    @Test func refusalsSayWhy() throws {
        #expect(MachineSettingsWords.destinationRefused(.blank) == nil)
        #expect(MachineSettingsWords.destinationRefused(.rule(try EgressRule("example.com"))) == nil)
        let allowed = MachineSettingsWords.destinationRefused(.allowed(try EgressRule("example.com")))
        #expect(allowed?.contains("“example.com”") == true)
        let wide = try #require(MachineSettingsWords.destinationRefused(.refused(.wildcardTooWide("*.com"))))
        #expect(wide.contains("*.com") && wide.hasSuffix(".") && !wide.hasSuffix(".."), "\(wide)")
    }

    @Test func countsReadAsWords() {
        #expect(
            MachineSettingsWords.keepConsequence(deletes: 1, of: "debian").hasPrefix(
                "OSMates deletes 1 automatic snapshot of"))
        #expect(
            MachineSettingsWords.keepConsequence(deletes: 2, of: "debian").hasPrefix(
                "OSMates deletes 2 automatic snapshots of"))
        #expect(MachineSettingsWords.recordings(nil) == nil && MachineSettingsWords.recordings(0) == "None yet")
        #expect(
            MachineSettingsWords.recordings(1) == "1 recording" && MachineSettingsWords.recordings(3) == "3 recordings")
    }

    // ADR-0243: the rule count reads as words, not as its markup.
    @Test func theReachCountsAnAllowlistsRules() {
        #expect(
            MachineSettingsWords.network(MachineReach.Network(mode: .allowlist, rules: 1))
                == "Allowed Destinations Only, 1 rule")
        #expect(
            MachineSettingsWords.network(MachineReach.Network(mode: .allowlist, rules: 3))
                == "Allowed Destinations Only, 3 rules")
        #expect(MachineSettingsWords.network(MachineReach.Network(mode: .blocked, rules: 0)) == "Blocked")
    }

    @Test func aPortSaysItsAddressWhenItIsNotLocalhost() throws {
        let address = try #require(IPAddress("192.168.64.5"))
        #expect(MachineSettingsWords.listeningAt(ListeningPort(port: 3000)) == "3000")
        #expect(MachineSettingsWords.listeningAt(ListeningPort(port: 3000, guest: nil)) == "3000")
        #expect(
            MachineSettingsWords.listeningAt(ListeningPort(port: 3000, guest: .address(address)))
                == "192.168.64.5:3000")
        #expect(MachineSettingsWords.forward(ListeningPort(port: 13_000)) == "Forward Port 13000…")
    }

    @Test func forwardsSayBothEnds() {
        let forward = PortForward(hostPort: 8080, guestPort: 80)
        #expect(MachineSettingsWords.forwardFrom(forward) == "localhost:8080")
        #expect(MachineSettingsWords.forwardTo(forward) == "To localhost:80 in the machine")
        #expect(
            MachineSettingsWords.forwardState(ForwardStatus(forward: forward, state: .listening, connections: 2))
                == "Listening, 2 connections")
    }
}
