import Foundation
import OSMatesApplication
import OSMatesDomain

// What Local's listener serves, without sockets: MCP at `/mcp` and the sandbox API below its own path, to the same Host
// values, Origins and tokens (ADR-0150 point 4, ADR-0304). The sessions are the MCP endpoint's.
public final class LocalEndpoint: RemoteEndpoint, Sendable {
    private let mcp: any RemoteEndpoint
    private let sandboxes: any RemoteRoutes
    private let hosts: Set<String>
    private let origins: Set<String>

    public init(
        mcp: any RemoteEndpoint, sandboxes: any RemoteRoutes, hosts: Set<String> = LocalListener.hosts,
        origins: Set<String> = LocalListener.origins
    ) {
        self.mcp = mcp
        self.sandboxes = sandboxes
        self.hosts = hosts
        self.origins = origins
    }

    private static func isSandboxes(_ head: HTTPHead) -> Bool {
        head.path.hasPrefix(SandboxRequestTarget.prefix + "/")
    }

    public func screen(_ head: HTTPHead) -> HTTPAnswer? {
        // Any other path too: the MCP endpoint refuses what is not its own.
        guard Self.isSandboxes(head) else { return mcp.screen(head) }
        guard head.isSent(to: hosts) else { return HTTPAnswer(status: 421) }
        guard head.comes(from: origins) else { return HTTPAnswer(status: 403) }
        return sandboxes.screen(head)
    }

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        guard Self.isSandboxes(head) else { return await mcp.respond(to: head, body: body, peer: peer) }
        if let refusal = screen(head) { return .answer(refusal) }
        return await sandboxes.respond(to: head, body: body, peer: peer)
    }

    public func takesStream(_ head: HTTPHead) -> Bool {
        Self.isSandboxes(head) && sandboxes.takesStream(head)
    }

    public func respond(to head: HTTPHead, streaming body: any HTTPBodySource, peer: String) async -> HTTPReply {
        if let refusal = screen(head) { return .answer(refusal) }
        return await sandboxes.respond(to: head, streaming: body, peer: peer)
    }

    // MARK: - Sessions are the MCP endpoint's

    public func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {
        await mcp.keep(open: open, detached: detached, sequence: sequence)
    }

    public func sweep() async {
        await mcp.sweep()
    }

    public func drain() async -> [RemoteDetachedSession] {
        await mcp.drain()
    }

    public func closeAll() async {
        await mcp.closeAll()
    }
}
