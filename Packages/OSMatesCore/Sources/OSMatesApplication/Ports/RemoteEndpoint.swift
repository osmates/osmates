import Foundation
import OSMatesDomain
import Synchronization

// An HTTP header field as it came, or as an answer sends it.
public struct HTTPField: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

// What a listener read of a request before its body.
public struct HTTPHead: Hashable, Sendable {
    public var method: String
    public var target: String
    public var fields: [HTTPField]

    public init(method: String, target: String, fields: [HTTPField]) {
        self.method = method
        self.target = target
        self.fields = fields
    }

    public var path: String {
        String(target.prefix { $0 != "?" && $0 != "#" })
    }

    // Field names compare without case (RFC 9110 5.1).
    public func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    public func value(_ name: String) -> String? {
        values(name).first
    }

    // One Host, and one of `hosts`: any other is a name rebound to this Mac.
    public func isSent(to hosts: Set<String>) -> Bool {
        let sent = values("Host")
        return sent.count == 1 && hosts.contains(sent[0].lowercased())
    }

    // One of `origins`, or none, as clients that are not browsers send.
    public func comes(from origins: Set<String>) -> Bool {
        let sent = values("Origin")
        return sent.count <= 1 && sent.allSatisfy { origins.contains($0.lowercased()) }
    }
}

// A whole answer: a status, its fields and its body. A refusal travels as the answer it gets.
public struct HTTPAnswer: Error, Hashable, Sendable {
    public var status: Int
    public var fields: [HTTPField]
    public var body: Data

    public init(status: Int, fields: [HTTPField] = [], body: Data = Data()) {
        self.status = status
        self.fields = fields
        self.body = body
    }

    public static let accepted = HTTPAnswer(status: 202)
}

// The listener writes a heartbeat while a stream is quiet, and 503 when the parts end before anything was written.
public final class HTTPReplyStream: Sendable {
    public enum Part: Hashable, Sendable {
        // The whole answer; nothing follows it.
        case answer(HTTPAnswer)
        // A stream begins with status 200 and these fields.
        case begin([HTTPField])
        case body(Data)
    }

    public let parts: AsyncStream<Part>
    public let heartbeat: Data
    private let continuation: AsyncStream<Part>.Continuation
    private let closed: Mutex<(@Sendable () -> Void)?>

    public init(heartbeat: Data, whenClientCloses: @escaping @Sendable () -> Void = {}) {
        self.heartbeat = heartbeat
        (parts, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        closed = Mutex(whenClientCloses)
    }

    public func yield(_ part: Part) {
        continuation.yield(part)
    }

    public func finish() {
        closed.withLock { $0 = nil }
        continuation.finish()
    }

    // The client went before the answer ended.
    public func clientClosed() {
        let handler = closed.withLock { closed in
            defer { closed = nil }
            return closed
        }
        continuation.finish()
        handler?()
    }
}

// A body read as it is needed: the next part once the one before it is used, and nil at its end. One reader asks at a
// time. A request's body throws when its client goes or sends nothing for too long, and after its answer.
public protocol HTTPBodySource: Sendable {
    func next() async throws -> Data?
}

public enum HTTPReply: Sendable {
    case answer(HTTPAnswer)
    case stream(HTTPReplyStream)
    // Status 200 with these fields and a body the listener asks for as it writes; a body that fails closes the
    // connection before its end.
    case content([HTTPField], any HTTPBodySource)
}

// What holds the helper's agent sessions: the HTTP endpoint's and the paired Macs' (ADR-0150 point 9).
public protocol RemoteSessionHolder: Sendable {
    // osmatesd's sessions as of its state's sequence: one it ended goes here too, without telling it again.
    func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async
    // Sessions without a request for the idle limit, or whose token expired, end, and osmatesd ends them.
    func sweep() async
    // Nothing more is taken, every answer ends, and the sessions are what the helper hands osmatesd.
    func drain() async -> [RemoteDetachedSession]
    // Local or This Network went off: every session ends, which osmatesd already did.
    func closeAll() async
}

// The listener reads nothing of a body that `screen` refuses (ADR-0150 points 4 and 9).
public protocol RemoteRoutes: Sendable {
    func screen(_ head: HTTPHead) -> HTTPAnswer?
    func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply
    // Whether `respond` reads the body of this request as it comes, past the size and time a whole one has.
    func takesStream(_ head: HTTPHead) -> Bool
    func respond(to head: HTTPHead, streaming body: any HTTPBodySource, peer: String) async -> HTTPReply
}

extension RemoteRoutes {
    public func takesStream(_ head: HTTPHead) -> Bool { false }

    public func respond(to head: HTTPHead, streaming body: any HTTPBodySource, peer: String) async -> HTTPReply {
        .answer(HTTPAnswer(status: 501))
    }
}

public protocol RemoteEndpoint: RemoteRoutes, RemoteSessionHolder {}

// Why a token's request reached no session, beside osmatesd's own refusals.
public enum RemoteSessionRefusal: Error, Hashable, Sendable {
    // Too many tokens no session holds yet.
    case busy
    case draining
}

// The agent session of a token, which `/mcp` and the sandbox API share (ADR-0304).
public protocol RemoteTokenSessions: Sendable {
    // Opens it when there is none, and counts as a request of it. ServiceError.remoteTokenRefused for a token that is
    // unknown or over.
    func link(
        for token: RemoteTokenDigest, peer: String, reportedName: String?
    ) async throws -> any RemoteSessionLink
}

// The Funnel name's MCP endpoint, which forgets the access tokens of grants osmatesd no longer has (ADR-0194).
public protocol CloudMCPEndpoint: RemoteEndpoint {
    func keepGrants(_ grants: Set<CloudGrantID>) async
}

// `/mcp` for the agents of paired Macs. The connection says which Mac asks, and that Mac which of its programs does
// (docs/remote-protocol.md, An agent on another Mac).
public protocol DeviceMCPEndpoint: RemoteSessionHolder {
    func respond(
        to head: HTTPHead, body: Data, peer: String, of client: AgentClient, on mac: RemoteDeviceID
    ) async -> HTTPReply
}

// A listener the helper started, which it closes when Local goes off or it drains.
public protocol RemoteListener: Sendable {
    func close() async
}

// One agent session in osmatesd, over its own XPC session (ADR-0150 point 8).
public protocol RemoteSessionLink: Sendable {
    // As osmatesd opened it, or gave it back after a restart of osmatesd's session.
    var session: RemoteAgentSession { get }
    var service: any VirtualMachineService { get }
    var jobs: any JobService { get }
    var access: (any AgentAccessService)? { get }
    // The organization's keys, which the session's instructions name (ADR-0195).
    var policy: (any ManagedPolicySource)? { get }
    // An older client's DELETE, 30 minutes idle or the token's expiry: osmatesd ends the session and its leases.
    func end() async
    // Only the XPC session closes; osmatesd keeps the agent session 2 minutes for the next helper.
    func close() async
}

public protocol RemoteSessionOpener: Sendable {
    // remoteTokenRefused for an unknown or expired token, remoteUnavailable while Local is off.
    func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink
    // The same refusals, without a session.
    func check(_ token: RemoteTokenDigest) async throws
    // A cloud client's access token: its grant and expiry, or remoteTokenRefused (ADR-0194).
    func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess
}

extension RemoteSessionOpener {
    // Only the Funnel's endpoint takes access tokens.
    public func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        throw ServiceError.remoteTokenRefused
    }
}
