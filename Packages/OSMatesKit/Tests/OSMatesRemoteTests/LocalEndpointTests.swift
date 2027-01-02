import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesRemote
import OSMatesTesting
import Testing

// Which of Local's two halves a request reaches, and what both refuse (ADR-0150 point 4, ADR-0304).
@Suite struct LocalEndpointTests {
    let mcp = FakeRemoteEndpoint(
        sessions: [
            RemoteDetachedSession(
                id: RemoteSessionID(), credential: .token(RemoteTokenID()), era: .legacy, address: "127.0.0.1:1",
                mcpSession: "a")
        ])
    let sandboxes = Routes()
    let endpoint: LocalEndpoint

    init() {
        endpoint = LocalEndpoint(mcp: mcp, sandboxes: sandboxes)
    }

    func head(_ target: String, host: String = "localhost:7330", origin: String? = nil) -> HTTPHead {
        HTTPHead(
            method: "POST", target: target,
            fields: [HTTPField("Host", host)] + (origin.map { [HTTPField("Origin", $0)] } ?? []))
    }

    func answer(_ reply: HTTPReply) -> String? {
        guard case .answer(let answer) = reply else { return nil }
        return String(decoding: answer.body, as: UTF8.self)
    }

    @Test func aPathReachesItsHalf() async {
        #expect(answer(await endpoint.respond(to: head("/mcp"), body: Data("a".utf8), peer: "")) == "a")
        #expect(mcp.requests == 1 && sandboxes.targets.value.isEmpty)
        #expect(
            answer(await endpoint.respond(to: head("/sandboxes/v2/sandboxes?a=b"), body: Data(), peer: ""))
                == "sandboxes")
        #expect(mcp.requests == 1 && sandboxes.targets.value == ["/sandboxes/v2/sandboxes?a=b"])
    }

    @Test func onlyTheSandboxAPITakesABodyAsItComes() {
        #expect(endpoint.takesStream(head("/sandboxes/v2/toolbox/a/files/upload")))
        #expect(!endpoint.takesStream(head("/mcp")) && !endpoint.takesStream(head("/sandboxes/v20/upload")))
    }

    @Test func aReboundNameOrAPagesRequestReachesNeither() {
        let path = "/sandboxes/v2/sandboxes"
        #expect(endpoint.screen(head(path)) == nil)
        #expect(endpoint.screen(head(path, origin: "http://127.0.0.1:7330")) == nil)
        #expect(endpoint.screen(head(path, host: "evil.example:7330"))?.status == 421)
        #expect(endpoint.screen(head(path, origin: "https://evil.example"))?.status == 403)
        #expect(endpoint.screen(HTTPHead(method: "GET", target: path, fields: []))?.status == 421)
    }

    @Test func itsSessionsAreTheMCPEndpoints() async {
        #expect(await endpoint.drain().map(\.mcpSession) == ["a"])
        #expect(await mcp.drain().isEmpty)
    }

    final class Routes: RemoteRoutes {
        let targets = Locked<[String]>([])

        func screen(_ head: HTTPHead) -> HTTPAnswer? { nil }

        func takesStream(_ head: HTTPHead) -> Bool { true }

        func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
            targets.withLock { $0.append(head.target) }
            return .answer(HTTPAnswer(status: 200, body: Data("sandboxes".utf8)))
        }
    }
}
