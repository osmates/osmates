import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesGuestAgent

// ports/listening: the guest's word, bounded and checked before anything shows it (ADR-0285).
extension GuestAgentClientTests {
    static func answering(_ listeners: [[String: Any]], truncated: Bool = false) throws -> ScriptedAgent {
        nonisolated(unsafe) let result: [String: Any] = ["listeners": listeners, "truncated": truncated]
        return try ScriptedAgent { id, method, _, _ in
            #expect(method == "ports/listening")
            return .send([ScriptedAgent.result(id, result)])
        }
    }

    @Test func namesTheListeningPortsAndTheirPrograms() async throws {
        let agent = try Self.answering(
            [
                ["address": "0.0.0.0", "port": 3000, "program": "node", "system": false],
                ["address": "::", "port": 3000, "program": "node", "system": false],
                ["address": "10.0.2.15", "port": 8080, "system": false],
                ["address": "0.0.0.0", "port": 135, "program": "svchost.exe", "system": true],
            ], truncated: true)
        let client = try await agent.connect()

        let ports = try await client.listeningPorts()

        let address = try #require(ForwardTarget("10.0.2.15"))
        #expect(
            ports
                == ListeningPorts(
                    ports: [
                        ListeningPort(port: 3000, program: "node"), ListeningPort(port: 8080, guest: address),
                        ListeningPort(port: 135, program: "svchost.exe", system: true),
                    ], truncated: true))
    }

    @Test func aProgramsNameKeepsNoControlCharacters() async throws {
        let agent = try Self.answering([
            ["address": "::1", "port": 80, "program": "web\u{1B}[2J\n", "system": false],
            ["address": "::1", "port": 81, "program": "", "system": false],
        ])
        let client = try await agent.connect()

        #expect(
            try await client.listeningPorts().ports == [
                ListeningPort(port: 80, program: "web [2J "), ListeningPort(port: 81),
            ])
    }

    @Test(arguments: ["address", "port", "range", "program", "count"])
    func closesTheConnectionOnAnAnswerOutOfBounds(_ wrong: String) async throws {
        var listener: [String: Any] = ["address": "0.0.0.0", "port": 80, "program": "web", "system": false]
        var count = 1
        switch wrong {
        case "address": listener["address"] = "example.com"
        case "port": listener["port"] = 0
        case "range": listener["port"] = 65_536
        case "program": listener["program"] = String(repeating: "x", count: ListeningPorts.maximumProgram + 1)
        default: count = ListeningPorts.maximumListeners + 1
        }
        let agent = try Self.answering(Array(repeating: listener, count: count))
        let client = try await agent.connect()

        await #expect {
            _ = try await client.listeningPorts()
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }
}
