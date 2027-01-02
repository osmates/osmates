import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// Bodies that pass the listener part by part, in and out (ADR-0304).
@Suite(.timeLimit(.minutes(1))) struct StreamedBodyTests {
    func server(
        _ limits: RemoteHTTPServer.Limits = RemoteHTTPServer.Limits(),
        _ respond: @escaping @Sendable (any HTTPBodySource) async -> HTTPReply
    ) async throws -> RemoteHTTPServer {
        try await RemoteHTTPServer(host: "127.0.0.1", port: 0, endpoint: StreamingEndpoint(respond), limits: limits)
    }

    static func head(_ length: Int, _ fields: String = "") -> String {
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1\r\n\(fields)Content-Length: \(length)\r\n\r\n"
    }

    static func all(_ body: any HTTPBodySource) async throws -> Data {
        var data = Data()
        while let part = try await body.next() {
            data += part
        }
        return data
    }

    // Past the limit of a body kept whole, and the connection takes the next request.
    @Test func aBodyReadAsItComesArrivesWholeAndKeepsTheConnection() async throws {
        let server = try await server(RemoteHTTPServer.Limits(body: 16, part: 1024)) { body in
            .answer(HTTPAnswer(status: 200, body: (try? await Self.all(body)) ?? Data("failed".utf8)))
        }
        defer { Task { await server.close() } }
        let text = (0..<2000).map { "line \($0);" }.joined()
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(
            Self.head(text.utf8.count) + text + Self.head(3, "Connection: close\r\n") + "end")
        let (answers, closed) = await connection.readUntilClosed()
        #expect(answers.components(separatedBy: "HTTP/1.1 200").count == 3 && answers.contains(text))
        #expect(answers.hasSuffix("end") && closed)
    }

    @Test func aClientWaitsForAnEndpointThatHasNotAsked() async throws {
        let asks = Locked(false)
        let size = 32 << 20
        let server = try await server { body in
            while !asks.value {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let count = (try? await Self.all(body))?.count
            return .answer(HTTPAnswer(status: count == size ? 200 : 500))
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        let sent = Locked(false)
        let sending = Task {
            try await connection.send(
                Self.head(size, "Connection: close\r\n") + String(repeating: "x", count: size), within: .seconds(30))
            sent.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!sent.value, "the sockets' buffers hold far less than the body")
        asks.withLock { $0 = true }
        try await sending.value
        #expect(await connection.readUntilClosed(within: .seconds(20)).text.hasPrefix("HTTP/1.1 200"))
    }

    @Test func anAnswerBeforeTheBodysEndClosesTheConnection() async throws {
        let server = try await server { _ in .answer(HTTPAnswer(status: 403)) }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(1000, "Expect: 100-continue\r\n"))
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.hasPrefix("HTTP/1.1 403") && text.contains("Connection: close") && closed)
    }

    // 100 goes out once the endpoint asks for the body, not before.
    @Test func aClientThatExpectsToBeToldIsToldOnce() async throws {
        let server = try await server { body in
            .answer(HTTPAnswer(status: 200, body: (try? await Self.all(body)) ?? Data()))
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(2, "Expect: 100-continue\r\nConnection: close\r\n"))
        let first = String(decoding: try await connection.read(), as: UTF8.self)
        #expect(first.hasPrefix("HTTP/1.1 100"))
        try await connection.send("ok")
        let (text, _) = await connection.readUntilClosed()
        #expect(text.hasPrefix("HTTP/1.1 200") && text.hasSuffix("ok"), "\(text)")
    }

    @Test func aBodyThatStopsComingIsAnswered408() async throws {
        let failure = Locked<(any Error)?>(nil)
        let server = try await server(RemoteHTTPServer.Limits(request: .milliseconds(200))) { body in
            do {
                return .answer(HTTPAnswer(status: 200, body: try await Self.all(body)))
            } catch {
                failure.withLock { $0 = error }
                return .answer(HTTPAnswer(status: 500))
            }
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(10) + "some")
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.hasPrefix("HTTP/1.1 408") && closed)
        #expect(failure.value as? HTTPBodyFailure == .late)
    }

    @Test func aBodyWhoseClientGoesThrows() async throws {
        let failure = Locked<(any Error)?>(nil)
        let server = try await server { body in
            do {
                _ = try await Self.all(body)
            } catch {
                failure.withLock { $0 = error }
            }
            return .answer(HTTPAnswer(status: 200))
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(10) + "some")
        connection.close()
        try await eventually { failure.value != nil }
        #expect(failure.value as? HTTPBodyFailure == .closed)
    }

    // MARK: - Out

    @Test(arguments: [true, false])
    func contentGoesOutPartByPart(_ sized: Bool) async throws {
        let server = try await server { body in
            _ = try? await Self.all(body)
            return .content(sized ? [HTTPField("Content-Length", "6")] : [], Parts(["one", "two"]))
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(0, "Connection: close\r\n"))
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.hasPrefix("HTTP/1.1 200") && closed)
        #expect(text.hasSuffix(sized ? "\r\n\r\nonetwo" : "3\r\none\r\n3\r\ntwo\r\n0\r\n\r\n"), "\(text)")
        #expect(text.lowercased().contains("transfer-encoding: chunked") != sized, "\(text)")
    }

    @Test func contentThatFailsClosesBeforeItsEnd() async throws {
        let server = try await server { body in
            _ = try? await Self.all(body)
            return .content([], Parts(["one"], fails: true))
        }
        defer { Task { await server.close() } }
        let connection = try await LoopbackPeer.connected(to: server.port)
        try await connection.send(Self.head(0))
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.contains("3\r\none\r\n") && !text.contains("0\r\n\r\n") && closed, "\(text)")
    }
}

private final class Parts: HTTPBodySource {
    private let rest: Locked<[String]>
    private let fails: Bool

    init(_ parts: [String], fails: Bool = false) {
        rest = Locked(parts)
        self.fails = fails
    }

    func next() async throws -> Data? {
        let part = rest.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        if part == nil, fails { throw HTTPBodyFailure.closed }
        return part.map { Data($0.utf8) }
    }
}

// Reads every request's body as it comes, and holds no session.
private final class StreamingEndpoint: RemoteEndpoint {
    private let answer: @Sendable (any HTTPBodySource) async -> HTTPReply

    init(_ answer: @escaping @Sendable (any HTTPBodySource) async -> HTTPReply) {
        self.answer = answer
    }

    func screen(_ head: HTTPHead) -> HTTPAnswer? { nil }

    func takesStream(_ head: HTTPHead) -> Bool { true }

    func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply { .answer(HTTPAnswer(status: 500)) }

    func respond(to head: HTTPHead, streaming body: any HTTPBodySource, peer: String) async -> HTTPReply {
        await answer(body)
    }

    func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {}
    func sweep() async {}
    func drain() async -> [RemoteDetachedSession] { [] }
    func closeAll() async {}
}
