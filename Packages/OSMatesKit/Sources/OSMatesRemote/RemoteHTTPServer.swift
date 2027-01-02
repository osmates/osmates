import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import NIOWebSocket
import Network
import OSMatesApplication
import OSMatesDomain
import Synchronization

// HTTP/1.1 through SwiftNIO on Network.framework (ADR-0150 point 4).
public final class RemoteHTTPServer: RemoteListener, Sendable {
    public struct Limits: Sendable {
        public var connections: Int
        public var body: Int
        // A connection waiting for a request, its head included, closes after this long.
        public var idle: Duration
        // A request's body ends this long after its head, else the answer is 408 and the connection closes. Each part of
        // one its endpoint reads as it comes has this long instead.
        public var request: Duration
        // A quiet stream gets its heartbeat this often.
        public var keepAlive: Duration
        // A body its endpoint reads as it comes is handed over in parts of about this size.
        public var part: Int

        public init(
            connections: Int = 256, body: Int = 16 << 20, idle: Duration = .seconds(120),
            request: Duration = .seconds(30), keepAlive: Duration = .seconds(15), part: Int = GuestFile.maximumChunk
        ) {
            self.connections = connections
            self.body = body
            self.idle = idle
            self.request = request
            self.keepAlive = keepAlive
            self.part = part
        }
    }

    // The connections open now, which the limit counts.
    final class Count: Sendable {
        private let value = Mutex(0)

        func admit(below limit: Int) -> Bool {
            value.withLock { value in
                guard value < limit else { return false }
                value += 1
                return true
            }
        }

        func release() {
            value.withLock { $0 -= 1 }
        }

        var current: Int { value.withLock { $0 } }
    }

    private let group: NIOTSEventLoopGroup
    private let channel: any Channel

    // The port it listens on, which a port of 0 picks.
    public let port: Int

    public init(host: String, port: Int, endpoint: any RemoteEndpoint, limits: Limits = Limits()) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        let open = Count()
        do {
            channel = try await NIOTSListenerBootstrap(group: group)
                .serverChannelOption(NIOTSChannelOptions.allowLocalEndpointReuse, value: true)
                .childChannelInitializer { channel in
                    guard open.admit(below: limits.connections) else { return channel.close() }
                    channel.closeFuture.whenComplete { _ in open.release() }
                    return channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.configureHTTPServerPipeline(withErrorHandling: true)
                        try pipeline.addHandler(
                            HTTPExchangeHandler(endpoint: endpoint, limits: limits, peer: Self.peer(of: channel)))
                    }
                }
                .bind(host: host, port: port).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        self.group = group
        self.port = channel.localAddress?.port ?? port
    }

    // The listener closes, and so does every connection it took.
    public func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    static func timeAmount(_ duration: Duration) -> TimeAmount {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
    }

    // 127.0.0.1:52144 or [::1]:52144, as osmatesd records a remote session's address. The connection hasn't started
    // yet, so only its endpoint names the peer: the channel's remote address comes once it is ready.
    static func peer(of channel: any Channel) -> String {
        guard let connection = try? channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
            case .hostPort(let host, let port) = connection.endpoint
        else { return "unknown" }
        switch host {
        case .ipv4(let address): return "\(address):\(port)"
        case .ipv6(let address): return "[\(String(describing: address).prefix { $0 != "%" })]:\(port)"
        default: return "unknown"
        }
    }
}

enum HTTPBodyFailure: Error {
    // Its connection closed, or its request has its answer.
    case closed
    case late
}

// The body of a connection's request of `number`.
private final class HTTPBodyReader: HTTPBodySource {
    private let handler: NIOLoopBound<HTTPExchangeHandler>
    private let channel: any Channel
    private let number: Int

    init(_ handler: NIOLoopBound<HTTPExchangeHandler>, channel: any Channel, number: Int) {
        self.handler = handler
        self.channel = channel
        self.number = number
    }

    func next() async throws -> Data? {
        try Task.checkCancellation()
        let (handler, channel, number) = (handler, channel, number)
        return try await withTaskCancellationHandler {
            try await channel.eventLoop.flatSubmit { handler.value.nextPart(of: number, on: channel) }.get()
        } onCancel: {
            channel.eventLoop.execute { handler.value.stopWaiting(for: number) }
        }
    }
}

// Only a request whose head was taken and whose body came in time runs without a deadline.
final class HTTPExchangeHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    private enum Phase {
        case waiting
        case reading(HTTPHead, keepAlive: Bool)
        // Its endpoint runs and reads the body as it comes.
        case streaming
        case refused
        case serving
    }

    private struct Upload {
        // Of a client that waits for 100 before it sends, until the endpoint asks for the first part.
        var awaited: HTTPVersion?
        var part = ByteBuffer()
        var asked: EventLoopPromise<Data?>?
        var isWhole = false
        var isLate = false
    }

    private let endpoint: any RemoteEndpoint
    private let limits: RemoteHTTPServer.Limits
    private let peer: String
    private var phase = Phase.waiting
    private var body: [UInt8] = []
    private var deadline: Scheduled<Void>?
    private var isOpen = true
    private var reply: HTTPReplyStream?
    private var upload: Upload?
    // A read the channel wanted while its endpoint had yet to ask for more.
    private var holdsRead = false
    // Requests that began, so that a pipelined request read before the last one's end was seen keeps its phase.
    private var requests = 0

    init(endpoint: any RemoteEndpoint, limits: RemoteHTTPServer.Limits, peer: String) {
        self.endpoint = endpoint
        self.limits = limits
        self.peer = peer
    }

    func handlerAdded(context: ChannelHandlerContext) {
        expect(limits.idle, on: context.channel)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        deadline?.cancel()
        refuseUpload(.closed)
    }

    // A body read as it comes leaves the socket alone until its endpoint asks, so a fast client waits for a slow guest.
    func read(context: ChannelHandlerContext) {
        if case .streaming = phase, upload?.asked == nil {
            holdsRead = true
        } else {
            context.read()
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let request):
            if case .refused = phase { return }
            let head = HTTPHead(
                method: request.method.rawValue, target: request.uri,
                fields: request.headers.map { HTTPField($0.name, $0.value) })
            body = []
            if let refusal = endpoint.screen(head) {
                refuse(refusal, context: context)
                return
            }
            let waits = request.headers.first(name: "Expect")?.lowercased() == "100-continue"
            if endpoint.takesStream(head) {
                phase = .streaming
                deadline?.cancel()
                upload = Upload(awaited: waits ? request.version : nil)
                requests += 1
                serve(streaming: head, number: requests, keepAlive: request.isKeepAlive, context: context)
                return
            }
            let length = request.headers.first(name: "Content-Length").flatMap { $0.isASCIIDigits() ? Int($0) : nil }
            if let length, length > limits.body {
                refuse(HTTPAnswer(status: 413), context: context)
                return
            }
            phase = .reading(head, keepAlive: request.isKeepAlive)
            expect(limits.request, on: context.channel)
            if waits {
                Self.tellToGoOn(request.version, on: context.channel)
            }
        case .body(var buffer):
            if case .streaming = phase {
                received(&buffer, on: context.channel)
                return
            }
            guard case .reading = phase else { return }
            guard body.count + buffer.readableBytes <= limits.body else {
                refuse(HTTPAnswer(status: 413), context: context)
                return
            }
            body += buffer.readBytes(length: buffer.readableBytes) ?? []
        case .end:
            if case .streaming = phase {
                phase = .serving
                deadline?.cancel()
                holdsRead = false
                upload?.isWhole = true
                handPart()
                return
            }
            guard case .reading(let head, let keepAlive) = phase else { return }
            deadline?.cancel()
            phase = .serving
            requests += 1
            serve(head, number: requests, keepAlive: keepAlive, body: Data(body), context: context)
            body = []
        }
    }

    // Nothing more of the request is read: the connection closes after the answer.
    private func refuse(_ answer: HTTPAnswer, context: ChannelHandlerContext) {
        deadline?.cancel()
        phase = .refused
        body = []
        Self.write(answer, on: context.channel, keepAlive: false)
    }

    // The next request's head, or this one's body, must come within `limit`.
    private func expect(_ limit: Duration, on channel: any Channel) {
        deadline?.cancel()
        let bound = NIOLoopBound(self, eventLoop: channel.eventLoop)
        deadline = channel.eventLoop.scheduleTask(in: RemoteHTTPServer.timeAmount(limit)) {
            bound.value.missed(channel)
        }
    }

    private func missed(_ channel: any Channel) {
        switch phase {
        case .waiting:
            channel.close(promise: nil)
        case .reading:
            phase = .refused
            body = []
            Self.write(HTTPAnswer(status: 408), on: channel, keepAlive: false)
        case .streaming:
            // The answer is 408 once the endpoint has let go of the request.
            upload?.isLate = true
            refuseUpload(.late)
        case .refused, .serving:
            break
        }
    }

    private func serve(_ head: HTTPHead, number: Int, keepAlive: Bool, body: Data, context: ChannelHandlerContext) {
        let (endpoint, peer) = (endpoint, peer)
        answer(number, on: context.channel, keepAlive: keepAlive) {
            await endpoint.respond(to: head, body: body, peer: peer)
        }
    }

    private func serve(streaming head: HTTPHead, number: Int, keepAlive: Bool, context: ChannelHandlerContext) {
        let (endpoint, peer) = (endpoint, peer)
        let body = HTTPBodyReader(
            NIOLoopBound(self, eventLoop: context.eventLoop), channel: context.channel, number: number)
        answer(number, on: context.channel, keepAlive: keepAlive) {
            await endpoint.respond(to: head, streaming: body, peer: peer)
        }
    }

    private func answer(
        _ number: Int, on channel: any Channel, keepAlive: Bool, _ respond: @escaping @Sendable () async -> HTTPReply
    ) {
        let limits = limits
        let bound = NIOLoopBound(self, eventLoop: channel.eventLoop)
        Task {
            let reply = await respond()
            let begun = try? await channel.eventLoop.submit {
                bound.value.begin(reply, on: channel, keepAlive: keepAlive)
            }.get()
            guard let begun else {
                if case .stream(let reply) = reply { reply.clientClosed() }
                return
            }
            switch begun.reply {
            case .answer(let answer):
                Self.write(answer, on: channel, keepAlive: begun.keepAlive)
            case .stream(let reply):
                await Self.write(reply, on: channel, keepAlive: begun.keepAlive, every: limits.keepAlive)
            case .content(let fields, let source):
                await Self.write(fields, source, on: channel, keepAlive: begun.keepAlive)
            }
            channel.eventLoop.execute {
                bound.value.served(number, on: channel, keepAlive: begun.keepAlive)
            }
        }
    }

    // Nil once the connection closed. One whose request's body was not read to its end closes after the answer.
    private func begin(
        _ reply: HTTPReply, on channel: any Channel, keepAlive: Bool
    ) -> (reply: HTTPReply, keepAlive: Bool)? {
        guard isOpen else { return nil }
        let isLate = upload?.isLate == true
        refuseUpload(.closed)
        upload = nil
        var keepAlive = keepAlive
        if case .streaming = phase {
            phase = .refused
            keepAlive = false
            deadline?.cancel()
            releaseRead(on: channel)
        }
        if case .stream(let stream) = reply {
            guard !isLate else {
                stream.clientClosed()
                return (.answer(HTTPAnswer(status: 408)), keepAlive)
            }
            self.reply = stream
        }
        return (isLate ? .answer(HTTPAnswer(status: 408)) : reply, keepAlive)
    }

    // MARK: - A body read as it comes

    fileprivate func nextPart(of number: Int, on channel: any Channel) -> EventLoopFuture<Data?> {
        let loop = channel.eventLoop
        guard isOpen, number == requests, let current = upload, current.asked == nil, !current.isLate else {
            return loop.makeFailedFuture(upload?.isLate == true ? HTTPBodyFailure.late : .closed)
        }
        let promise = loop.makePromise(of: Data?.self)
        upload?.asked = promise
        guard !current.isWhole, current.part.readableBytes < limits.part else {
            handPart()
            return promise.futureResult
        }
        if let version = current.awaited {
            upload?.awaited = nil
            Self.tellToGoOn(version, on: channel)
        }
        expect(limits.request, on: channel)
        releaseRead(on: channel)
        return promise.futureResult
    }

    fileprivate func stopWaiting(for number: Int) {
        guard number == requests, let asked = upload?.asked else { return }
        upload?.asked = nil
        deadline?.cancel()
        asked.fail(CancellationError())
    }

    private func received(_ buffer: inout ByteBuffer, on channel: any Channel) {
        upload?.part.writeBuffer(&buffer)
        guard let upload, upload.asked != nil else { return }
        if upload.part.readableBytes >= limits.part {
            handPart()
        } else {
            expect(limits.request, on: channel)
        }
    }

    // What came so far, or nil at the end.
    private func handPart() {
        guard let current = upload, let asked = current.asked else { return }
        deadline?.cancel()
        upload?.asked = nil
        upload?.part = ByteBuffer()
        asked.succeed(current.part.readableBytes == 0 ? nil : Data(current.part.readableBytesView))
    }

    private func refuseUpload(_ failure: HTTPBodyFailure) {
        let asked = upload?.asked
        upload?.asked = nil
        asked?.fail(failure)
    }

    private func releaseRead(on channel: any Channel) {
        guard holdsRead else { return }
        holdsRead = false
        channel.read()
    }

    private static func tellToGoOn(_ version: HTTPVersion, on channel: any Channel) {
        channel.writeAndFlush(
            HTTPServerResponsePart.head(HTTPResponseHead(version: version, status: .continue)), promise: nil)
    }

    private func served(_ number: Int, on channel: any Channel, keepAlive: Bool) {
        guard number == requests, case .serving = phase else { return }
        reply = nil
        guard keepAlive, isOpen else { return }
        phase = .waiting
        expect(limits.idle, on: channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        isOpen = false
        deadline?.cancel()
        refuseUpload(.closed)
        reply?.clientClosed()
        reply = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // A WebSocket the endpoint didn't take: the request comes next, and its answer says why.
        guard error as? NIOWebSocketUpgradeError != NIOWebSocketUpgradeError.unsupportedWebSocketTarget else { return }
        // Nothing more is written after the 400 a broken request got.
        isOpen = false
        refuseUpload(.closed)
        context.close(promise: nil)
    }

    static func write(_ answer: HTTPAnswer, on channel: any Channel, keepAlive: Bool) {
        var headers = HTTPHeaders(answer.fields.map { ($0.name, $0.value) })
        headers.replaceOrAdd(name: "Content-Length", value: String(answer.body.count))
        if !keepAlive {
            headers.replaceOrAdd(name: "Connection", value: "close")
        }
        let head = HTTPResponseHead(
            version: .http1_1, status: HTTPResponseStatus(statusCode: answer.status), headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        if !answer.body.isEmpty {
            channel.write(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: answer.body))), promise: nil)
        }
        let written = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if !keepAlive {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }

    // 503 when the parts end before anything was written.
    static func write(_ reply: HTTPReplyStream, on channel: any Channel, keepAlive: Bool, every interval: Duration)
        async
    {
        var beats: Task<Void, Never>?
        defer { beats?.cancel() }
        for await part in reply.parts {
            switch part {
            case .answer(let answer):
                write(answer, on: channel, keepAlive: keepAlive)
                return
            case .begin(let fields):
                guard beats == nil else { continue }
                let headers = HTTPHeaders(fields.map { ($0.name, $0.value) })
                channel.writeAndFlush(
                    HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)),
                    promise: nil)
                let heartbeat = reply.heartbeat
                beats = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled else { return }
                        channel.writeAndFlush(
                            HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: heartbeat))), promise: nil)
                    }
                }
            case .body(let data):
                guard beats != nil else { continue }
                channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data))), promise: nil)
            }
        }
        guard beats != nil else {
            write(HTTPAnswer(status: 503), on: channel, keepAlive: keepAlive)
            return
        }
        beats?.cancel()
        end(on: channel, keepAlive: keepAlive)
    }

    private static func write(
        _ fields: [HTTPField], _ source: any HTTPBodySource, on channel: any Channel, keepAlive: Bool
    ) async {
        var headers = HTTPHeaders(fields.map { ($0.name, $0.value) })
        if !keepAlive {
            headers.replaceOrAdd(name: "Connection", value: "close")
        }
        do {
            let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
            try await channel.writeAndFlush(HTTPServerResponsePart.head(head))
            while let part = try await source.next() {
                try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: part))))
            }
        } catch {
            try? await channel.close()
            return
        }
        end(on: channel, keepAlive: keepAlive)
    }

    private static func end(on channel: any Channel, keepAlive: Bool) {
        let written = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if !keepAlive {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }
}
