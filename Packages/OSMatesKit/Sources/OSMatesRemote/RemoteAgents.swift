import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import OSMatesApplication
import OSMatesDomain
import OSMatesRemoteAPI
import OSMatesRemoteProtocol

// `/mcp` beside the operations: MCP's own specification is its contract. Only a program on a paired Mac gets a session,
// and it is the one that Mac names (docs/remote-protocol.md, An agent on another Mac).
struct RemoteAgents: Sendable {
    static let path = "/mcp"
    // As the audit trail names a refused request.
    static let operation = "mcp"
    // What a tool writes into a machine travels in the message, as on Local.
    static let longestMessage = 16 << 20
    // For the whole of it, over a slow VPN too.
    static let messageTime = Duration.seconds(120)

    let endpoint: any DeviceMCPEndpoint
    let service: any DeviceCallService
    var heartbeat = Duration.seconds(15)

    func register(on router: Router<BasicRequestContext>) {
        for method in [HTTPRequest.Method.get, .post, .delete] {
            router.on(RouterPath(Self.path), method: method) { request, _ in try await respond(to: request) }
        }
    }

    private func respond(to request: Request) async throws -> Response {
        guard let caller = RemoteCaller.current, let device = caller.device else {
            throw ProblemError(401, .deviceNotPaired, "This Mac isn't paired with the device.")
        }
        guard device.kind == .mac else {
            throw await refusal(
                ProblemError(404, .callerNotAllowed, "This device can't do that."), of: request, by: device.id, caller)
        }
        let fields = request.headers[values: .osmatesAgent]
        guard fields.count == 1, let agent = AgentField(field: fields.first),
            let hello = DeviceMCPHello(client: AgentClient(agent), profile: .readOnly).checked
        else {
            throw await refusal(
                ProblemError(400, .invalidRequest, "The request doesn't say which program sends it."), of: request,
                by: device.id, caller)
        }
        RemoteAPI.channel?.triggerUserOutboundEvent(
            RemoteConnectionHandler.BodyIsLong(limit: Self.messageTime), promise: nil)
        let body: ByteBuffer
        do {
            body = try await request.body.collect(upTo: Self.longestMessage)
        } catch is NIOTooManyBytesError {
            throw ProblemError(413, .tooLarge, "This is more than the Mac takes at once.")
        }
        let head = HTTPHead(
            method: request.method.rawValue, target: request.uri.string,
            fields: request.headers.map { OSMatesApplication.HTTPField($0.name.rawName, $0.value) })
        let reply = await endpoint.respond(
            to: head, body: Data(body.readableBytesView), peer: caller.address, of: hello.client, on: device.id)
        switch reply {
        case .answer(let answer): return Self.response(answer)
        case .stream(let stream): return await response(stream)
        case .content(let fields, let source):
            return Response(
                status: .ok, headers: Self.headers(fields),
                body: ResponseBody { writer in
                    while let part = try await source.next() {
                        try await writer.write(ByteBuffer(bytes: part))
                    }
                    try await writer.finish(nil)
                })
        }
    }

    private func refusal(
        _ problem: ProblemError, of request: Request, by device: RemoteDeviceID, _ caller: RemoteCaller
    ) async -> ProblemError {
        let asked = DeviceRequest(
            device: device, address: caller.address, operation: Self.operation, method: request.method.rawValue,
            target: Self.path, isAudited: true)
        _ = try? await service.answer(.refused(asked, code: problem.code.rawValue))
        return problem
    }

    // The first part says whether it is a stream.
    private func response(_ reply: HTTPReplyStream) async -> Response {
        // A 2026-07-28 client that leaves cancels its request.
        RemoteAPI.channel?.closeFuture.whenComplete { [weak reply] _ in reply?.clientClosed() }
        for await part in reply.parts {
            switch part {
            case .answer(let answer): return Self.response(answer)
            case .body: continue
            case .begin(let fields):
                let beats = Task { [heartbeat, weak reply] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: heartbeat)
                        guard !Task.isCancelled, let reply else { return }
                        reply.yield(.body(reply.heartbeat))
                    }
                }
                return Response(
                    status: .ok, headers: Self.headers(fields),
                    body: ResponseBody { writer in
                        defer {
                            beats.cancel()
                            reply.clientClosed()
                        }
                        for await part in reply.parts {
                            if case .body(let data) = part { try await writer.write(ByteBuffer(bytes: data)) }
                        }
                        try await writer.finish(nil)
                    })
            }
        }
        return Self.response(HTTPAnswer(status: 503))
    }

    private static func response(_ answer: HTTPAnswer) -> Response {
        Response(
            status: .init(code: answer.status), headers: headers(answer.fields),
            body: ResponseBody(byteBuffer: ByteBuffer(bytes: answer.body)))
    }

    private static func headers(_ fields: [OSMatesApplication.HTTPField]) -> HTTPFields {
        var headers = HTTPFields()
        for field in fields {
            guard let name = HTTPTypes.HTTPField.Name(field.name) else { continue }
            headers.append(HTTPTypes.HTTPField(name: name, value: field.value))
        }
        return headers
    }
}

extension AgentClient {
    // As the calling Mac's osmatesd found it.
    init(_ field: AgentField) {
        let kind: Kind =
            switch field.identity {
            case .signed: .team
            case .apple: .apple
            case .adHoc: .adHoc
            case .unsigned: .unsigned
            case .unidentified: .unidentified
            }
        self.init(
            key: field.key, kind: kind, name: field.name,
            organization: kind == .team || kind == .apple ? field.signer : nil,
            signer: kind == .team || kind == .apple ? nil : field.signer, reportedName: field.reportedName)
    }
}
