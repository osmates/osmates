import Foundation
import OSMatesApplication
import OSMatesDomain

// The second generation of the Daytona SDKs' HTTP API, for container sandboxes on this Mac (ADR-0304): a token of the
// person's makes, finds and deletes them, and a token of a sandbox's own reaches its programs and files. What OSMates
// has nothing for is refused by name, never ignored.
public struct SandboxAPIEndpoint: RemoteRoutes {
    // How long a create is held, and a wait.
    static let createHold = 60
    static let longestWait = 60_000
    static let defaultWait = 30_000
    static let mostIDs = 200
    static let page = 100

    private let sessions: any RemoteTokenSessions
    private let sandboxes: Sandboxes
    private let toolbox: SandboxToolbox
    private let toolboxURL: String
    let tokens: SandboxTokens

    // `base` is the API's own address as a program has it, `http://127.0.0.1:7330/sandboxes/v2`.
    public init(
        sessions: any RemoteTokenSessions, sandboxes: Sandboxes, base: URL,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.sessions = sessions
        self.sandboxes = sandboxes
        toolbox = SandboxToolbox(sandboxes: sandboxes)
        toolboxURL = base.appending(path: Self.toolboxName).absoluteString
        tokens = SandboxTokens(now: now)
    }

    private static let toolboxName = "toolbox"

    // MARK: - Who asks

    public func screen(_ head: HTTPHead) -> HTTPAnswer? {
        guard let target = SandboxRequestTarget(head) else {
            return SandboxAPIError.notFound("There is nothing at \(head.path).").answer(from: .api)
        }
        let isToolbox = target.path[0] == Self.toolboxName
        let prefix = isToolbox ? SandboxTokens.prefix : RemoteTokenSecret.prefix
        guard SandboxTokens.bearer(head, prefix: prefix) == nil else { return nil }
        return SandboxAPIError.unauthorized.answer(from: isToolbox ? .toolbox : .api)
    }

    public func takesStream(_ head: HTTPHead) -> Bool {
        guard let target = SandboxRequestTarget(head), target.path[0] == Self.toolboxName else { return false }
        return SandboxToolbox.takesStream(head, target.dropping(2))
    }

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        if let refusal = screen(head) { return .answer(refusal) }
        guard let target = SandboxRequestTarget(head) else { return .answer(HTTPAnswer(status: 404)) }
        if target.path[0] == Self.toolboxName {
            return await throughToolbox(head, target, peer: peer) { sandbox, link in
                try await toolbox.respond(to: head, target.dropping(2), body: body, in: sandbox, for: link)
            }
        }
        do {
            return .answer(try await answer(head, target, body: body, peer: peer))
        } catch {
            return .answer(SandboxAPIError.answer(for: error, from: .api))
        }
    }

    public func respond(to head: HTTPHead, streaming body: any HTTPBodySource, peer: String) async -> HTTPReply {
        if let refusal = screen(head) { return .answer(refusal) }
        guard let target = SandboxRequestTarget(head), target.path[0] == Self.toolboxName else {
            return .answer(SandboxAPIError.notImplemented(head).answer(from: .api))
        }
        return await throughToolbox(head, target, peer: peer) { sandbox, link in
            try await toolbox.respond(to: head, target.dropping(2), streaming: body, in: sandbox, for: link)
        }
    }

    // In the session of the person's token that asked for the sandbox's, so that one revoked is refused here too.
    private func throughToolbox(
        _ head: HTTPHead, _ target: SandboxRequestTarget, peer: String,
        _ respond: (UUID, any RemoteSessionLink) async throws -> HTTPReply
    ) async -> HTTPReply {
        do {
            guard let secret = SandboxTokens.bearer(head, prefix: SandboxTokens.prefix),
                let access = tokens.access(secret), target.path.count > 1,
                target.path[1].lowercased() == access.sandbox.wireID
            else { throw SandboxAPIError.unauthorized }
            guard target.path.count > 2 else { throw SandboxAPIError.notImplemented(head) }
            do {
                let reply = try await respond(access.sandbox, try await link(access.owner, head, peer: peer))
                guard case .content(let fields, let body) = reply else { return reply }
                return .content(
                    fields, AttendedBody(body) { _ = try await link(access.owner, head, peer: peer) })
            } catch SandboxError.noSuchSandbox(let id) {
                tokens.forget(id, of: access.owner)
                throw SandboxError.noSuchSandbox(id)
            }
        } catch {
            return .answer(SandboxAPIError.answer(for: error, from: .toolbox))
        }
    }

    // A program says who it is only for the person to read.
    private func link(
        _ token: RemoteTokenDigest, _ head: HTTPHead, peer: String
    ) async throws -> any RemoteSessionLink {
        let program = head.value("User-Agent")?.prefix { $0 != "/" && $0 != " " }.prefix(64)
        return try await sessions.link(
            for: token, peer: peer, reportedName: program.flatMap { $0.isEmpty ? nil : String($0) })
    }

    // A long answer's session would end as idle while it is read, so each minute of it counts as a request; a token
    // revoked meanwhile ends it.
    private actor AttendedBody: HTTPBodySource {
        private let body: any HTTPBodySource
        private let attend: @Sendable () async throws -> Void
        private var attended = ContinuousClock.now

        init(_ body: any HTTPBodySource, attend: @escaping @Sendable () async throws -> Void) {
            self.body = body
            self.attend = attend
        }

        func next() async throws -> Data? {
            if ContinuousClock.now - attended > .seconds(60) {
                try await attend()
                attended = .now
            }
            return try await body.next()
        }
    }

    // MARK: - Sandboxes

    private func answer(
        _ head: HTTPHead, _ target: SandboxRequestTarget, body: Data, peer: String
    ) async throws -> HTTPAnswer {
        guard let owner = SandboxTokens.bearer(head, prefix: RemoteTokenSecret.prefix)?.digest else {
            throw SandboxAPIError.unauthorized
        }
        let link = try await link(owner, head, peer: peer)
        switch (head.method, target.path.count, target.path[0], target.path.count > 1 ? target.path[1] : "") {
        case ("POST", 1, "sandboxes", _):
            return try await create(head, body, owner: owner, link)
        case ("GET", 2, "sandboxes", "search"):
            return try await search(target, head, link)
        case ("GET", 2, "sandboxes", "batch-wait"):
            return try await batch(target, link)
        case ("GET", 2, "sandboxes", let id):
            return try await get(try Self.id(id), target, link)
        case ("DELETE", 2, "sandboxes", let id):
            let sandbox = try Self.id(id)
            try await sandboxes.delete(sandbox, for: link)
            tokens.forget(sandbox, of: owner)
            return .json(202, SandboxOperationWire(id: sandbox.wireID, status: .deleting))
        case ("POST", 3, "sandboxes", let id) where target.path[2] == "access-token":
            return try await makeToken(for: try Self.id(id), body, owner: owner, link)
        case ("POST", 3, "events", _) where target.path[2] == "ticket":
            // The SDK then waits with batch-wait.
            throw SandboxAPIError(
                status: 404, code: "REGION_NOT_FOUND", message: "OSMates has no stream of sandbox events.")
        default:
            throw SandboxAPIError.notImplemented(head)
        }
    }

    private static func id(_ text: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw SandboxAPIError.notFound("There is no sandbox \(text).") }
        return id
    }

    private static func checkRegion(_ head: HTTPHead) throws {
        if let region = head.value("X-Daytona-Region") { try SandboxCreateBody.check(region: region) }
    }

    private func create(
        _ head: HTTPHead, _ body: Data, owner: RemoteTokenDigest, _ link: any RemoteSessionLink
    ) async throws -> HTTPAnswer {
        try Self.checkRegion(head)
        let asked = try SandboxCreateBody(body, key: head.value("Idempotency-Key"))
        var sandbox = try await sandboxes.create(asked.creation, for: link)
        let hold = min(asked.waitSeconds, Self.createHold)
        if hold > 0 {
            let wait = Wait(.running, ends: SandboxStatusName.ends)
            // It is being made whatever becomes of the wait, and the program needs its id.
            let waited = try? await sandboxes.wait(
                for: [sandbox.id], upTo: .seconds(hold), for: link, until: wait.isOver)
            sandbox = waited?.first ?? sandbox
        }
        var created = SandboxCreatedWire(sandbox, toolbox: toolboxURL, waitCap: Self.createHold)
        if !SandboxStatusName.ends.contains(created.status) {
            let token = tokens.make(for: sandbox.id, owner: owner)
            created.token = token.secret.text
            created.tokenExpiresAt = token.expiresAt
        }
        return .json(202, created)
    }

    private func get(
        _ id: UUID, _ target: SandboxRequestTarget, _ link: any RemoteSessionLink
    ) async throws -> HTTPAnswer {
        if let (wait, limit) = try Self.wait(target, exactEnds: SandboxStatusName.exactEnds) {
            _ = try await sandboxes.wait(for: [id], upTo: limit, for: link, until: wait.isOver)
        }
        return .json(200, SandboxWire(try await sandboxes.sandbox(id, for: link), toolbox: toolboxURL))
    }

    // Held until one of them is where the program waits for it: it asks again for the others. One left out is gone.
    private func batch(_ target: SandboxRequestTarget, _ link: any RemoteSessionLink) async throws -> HTTPAnswer {
        let names = (target["ids"] ?? "").split(separator: ",")
        let ids = names.compactMap { UUID(uuidString: String($0)) }
        guard (1...Self.mostIDs).contains(names.count), ids.count == names.count else {
            throw SandboxAPIError.badRequest("ids has 1 to \(Self.mostIDs) sandbox IDs.")
        }
        let (wait, limit) =
            try Self.wait(target, exactEnds: SandboxStatusName.failures) ?? (Wait(.running, ends: []), .zero)
        let found = try await sandboxes.wait(for: ids, upTo: limit, for: link, until: wait.isOver)
        return .json(200, SandboxListWire(sandboxes: found.map { SandboxWire($0, toolbox: toolboxURL) }))
    }

    struct Wait: Sendable {
        let status: SandboxStatusName
        let ends: Set<SandboxStatusName>

        init(_ status: SandboxStatusName, ends: Set<SandboxStatusName>) {
            self.status = status
            self.ends = ends
        }

        // One that is gone never changes again.
        @Sendable func isOver(_ found: [Sandbox?]) -> Bool {
            found.contains { sandbox in
                guard let name = sandbox.map({ SandboxStatusName($0.state) }) else { return true }
                return name == status || ends.contains(name)
            }
        }
    }

    private static func wait(
        _ target: SandboxRequestTarget, exactEnds: Set<SandboxStatusName>
    ) throws -> (Wait, Duration)? {
        let limit = try target.number("timeout_ms", in: 0...longestWait) ?? defaultWait
        switch (target["wait"], target["wait_exact"]) {
        case (nil, nil): return nil
        case (let name?, nil):
            return (Wait(try SandboxStatusName(named: name), ends: SandboxStatusName.ends), .milliseconds(limit))
        case (nil, let name?):
            return (Wait(try SandboxStatusName(named: name), ends: exactEnds), .milliseconds(limit))
        case (_?, _?): throw SandboxAPIError.badRequest("Send wait or wait_exact, not both.")
        }
    }

    private func makeToken(
        for id: UUID, _ body: Data, owner: RemoteTokenDigest, _ link: any RemoteSessionLink
    ) async throws -> HTTPAnswer {
        var fields = try SandboxBodyFields(body.isEmpty ? Data("{}".utf8) : body)
        if let operations = try fields.strings("operations"), operations != ["toolbox"] {
            throw SandboxAPIError.badRequest("A sandbox's token is for toolbox, all of it and nothing else.")
        }
        try fields.refuse("ports")
        let most = Int(SandboxTokens.lifetime)
        let lifetime = try fields.integer("ttl_seconds") ?? most
        guard (1...most).contains(lifetime) else {
            throw SandboxAPIError.badRequest("ttl_seconds is from 1 to \(most).")
        }
        try fields.finish()
        let sandbox = try await sandboxes.sandbox(id, for: link)
        guard !SandboxStatusName.ends.contains(SandboxStatusName(sandbox.state)) else {
            throw SandboxAPIError(status: 409, code: "CONFLICT", message: "Sandbox \(sandbox.name) has ended.")
        }
        let token = tokens.make(for: id, owner: owner, lasting: TimeInterval(lifetime))
        return .json(201, SandboxTokenWire(token: token.secret.text, expiresAt: token.expiresAt))
    }

    // MARK: - Search

    private static let filters: Set<String> = [
        "labels", "status", "name_prefix", "id_prefix", "region_ids", "sort", "order", "limit", "cursor",
    ]

    // Newest first, and as the library is now.
    private func search(
        _ target: SandboxRequestTarget, _ head: HTTPHead, _ link: any RemoteSessionLink
    ) async throws -> HTTPAnswer {
        try Self.checkRegion(head)
        if let unknown = target.names.first(where: { !Self.filters.contains($0) }) {
            throw SandboxAPIError.badRequest("OSMates does not search by \(unknown).")
        }
        guard target["sort"] ?? "created_at" == "created_at", target["order"] ?? "desc" == "desc" else {
            throw SandboxAPIError.badRequest("OSMates lists sandboxes by created_at, desc.")
        }
        for region in (target["region_ids"] ?? "").split(separator: ",") {
            try SandboxCreateBody.check(region: String(region))
        }
        var labels: [String: String] = [:]
        if let text = target["labels"] {
            guard let asked = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) else {
                throw SandboxAPIError.badRequest("labels is a JSON object of strings.")
            }
            labels = asked
        }
        let statuses = Set(
            try (target["status"] ?? "").split(separator: ",").map { try SandboxStatusName(named: String($0)) })
        let after = try target["cursor"].map { try Cursor($0) }
        guard let limit = Int(target["limit"] ?? "\(Self.page)") else {
            throw SandboxAPIError.badRequest("limit is a number.")
        }

        let matching = try await sandboxes.sandboxes(for: link).filter { sandbox in
            labels.allSatisfy { sandbox.labels[$0.key] == $0.value }
                && (statuses.isEmpty || statuses.contains(SandboxStatusName(sandbox.state)))
                && sandbox.name.hasPrefix(target["name_prefix"] ?? "")
                && sandbox.id.wireID.hasPrefix((target["id_prefix"] ?? "").lowercased())
        }
        let rest = matching.filter { sandbox in after.map { Cursor(sandbox) < $0 } ?? true }
        let shown = rest.prefix(min(max(limit, 1), Self.mostIDs))
        return .json(
            200,
            SandboxPageWire(
                sandboxes: shown.map { SandboxWire($0, toolbox: toolboxURL, cursor: Cursor($0).text) },
                total: matching.count,
                nextCursor: rest.count > shown.count ? shown.last.map { Cursor($0).text } : nil))
    }

    // A place in the list that stays one when the sandbox it names is gone.
    struct Cursor: Comparable {
        let createdAt: Double
        let id: String

        init(_ sandbox: Sandbox) {
            createdAt = sandbox.createdAt.timeIntervalSinceReferenceDate
            id = sandbox.id.uuidString
        }

        init(_ text: String) throws {
            let parts = text.split(separator: ".", maxSplits: 1)
            guard parts.count == 2, let bits = UInt64(parts[0], radix: 16), let id = UUID(uuidString: String(parts[1]))
            else { throw SandboxAPIError.badRequest("The cursor is not one of this list.") }
            createdAt = Double(bitPattern: bits)
            self.id = id.uuidString
        }

        var text: String { String(createdAt.bitPattern, radix: 16) + "." + id.lowercased() }

        static func < (lhs: Cursor, rhs: Cursor) -> Bool {
            (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
        }
    }
}
