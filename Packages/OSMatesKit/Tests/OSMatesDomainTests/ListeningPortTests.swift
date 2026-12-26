import Foundation
import OSMatesDomain
import Testing

// What a guest's listening sockets become on the Mac: a port, where a forward reaches it, and the Mac port offered
// (ADR-0285).
@Suite struct ListeningPortTests {
    static func listener(_ address: String, _ port: UInt16, _ program: String? = "node", system: Bool = false) throws
        -> GuestListener
    {
        GuestListener(
            address: try #require(IPAddress(address)), port: port, program: program, system: system)
    }

    @Test(
        arguments: [
            ("0.0.0.0", "localhost"), ("::", "localhost"), ("127.0.0.1", "localhost"), ("::1", "localhost"),
            ("127.0.0.53", "127.0.0.53"), ("192.168.64.5", "192.168.64.5"), ("fd00::5", "fd00::5"), ("fe80::1", nil),
        ] as [(String, String?)])
    func aForwardReachesTheAddressItListensOn(_ address: String, _ target: String?) throws {
        #expect(try Self.listener(address, 80).target?.description == target)
    }

    @Test func onePortAProgramWhateverItsAddresses() throws {
        let ports = ListeningPorts(
            listeners: [
                try Self.listener("0.0.0.0", 135, "svchost.exe", system: true),
                try Self.listener("fe80::1", 3000), try Self.listener("192.168.64.5", 3000),
                try Self.listener("::", 3000), try Self.listener("127.0.0.1", 3000, "python3"),
                try Self.listener("fe80::1", 22, nil),
            ], truncated: true)
        #expect(
            ports.ports == [
                ListeningPort(port: 22, guest: nil), ListeningPort(port: 3000, program: "node"),
                ListeningPort(port: 3000, program: "python3"),
                ListeningPort(port: 135, program: "svchost.exe", system: true),
            ])
        #expect(ports.truncated)
    }

    @Test func aForwardOfTheSamePlaceReachesIt() throws {
        let port = ListeningPort(port: 80)
        #expect(port.isReached(by: PortForward(hostPort: 8080, guestPort: 80)))
        #expect(port.isReached(by: try PortForward(parsing: "8080:127.0.0.1:80")))
        #expect(!port.isReached(by: PortForward(hostPort: 8080, guestPort: 81)))
        #expect(!port.isReached(by: PortForward(transport: .udp, hostPort: 8080, guestPort: 80)))
        #expect(!port.isReached(by: try PortForward(parsing: "8080:192.168.64.5:80")))
    }

    @Test func offersAMacPortThisMachineDoesNotForward() {
        func offered(_ port: UInt16, _ taken: UInt16...) -> UInt16 {
            PortForward.suggestedHostPort(for: port, besides: taken.map { PortForward(hostPort: $0, guestPort: 1) })
        }
        #expect(offered(3000) == 3000 && offered(80) == 8080 && offered(1023) == 9023)
        #expect(offered(3000, 3000, 3001) == 3002 && offered(80, 8080) == 8081)
        #expect(offered(65_535, 65_535) == PortForward.lowestHostPort)
    }

    // An addition that fails then leaves what it was to replace.
    @Test func addsBeforeItRemoves() throws {
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let moved = PortForward(hostPort: 8081, guestPort: 80)
        #expect(
            PortForward.steps(from: [web], adding: [moved], removing: [web.key])
                == [.forward(moved), .unforward(web.key)])
        let retargeted = PortForward(hostPort: 8080, guestPort: 81)
        #expect(
            PortForward.steps(from: [web], adding: [retargeted], removing: [web.key])
                == [.unforward(web.key), .forward(retargeted)])
        let full = (0..<PortForward.maximumPerMachine).map {
            PortForward(hostPort: 20_000 + UInt16($0), guestPort: 80)
        }
        #expect(
            PortForward.steps(from: full, adding: [moved], removing: [full[0].key])
                == [.unforward(full[0].key), .forward(moved)], "a machine never holds more than it may")
    }
}
