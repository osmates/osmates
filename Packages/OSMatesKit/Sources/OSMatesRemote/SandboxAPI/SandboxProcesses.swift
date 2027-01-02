import Foundation
import OSMatesApplication
import OSMatesDomain

// A sandbox's programs, each a job of osmatesd's: a process id is its job's.
struct SandboxProcesses: Sendable {
    // What a wait holds that names no time.
    private static let waitWithoutTime = 60_000
    // The largest whole number JSON's readers agree on.
    private static let longestWait = 1 << 53
    // One call to osmatesd waits at most this long, below its own limit.
    private static let round = Duration.seconds(10)

    let sandboxes: Sandboxes
    let launches: SandboxLaunches
    let sandbox: UUID
    let link: any RemoteSessionLink

    func respond(to head: HTTPHead, _ target: SandboxRequestTarget, body: Data) async throws -> HTTPReply {
        let path = target.path
        do {
            switch (head.method, path.count, path.last) {
            case ("POST", 1, _): return .answer(try await create(target, body))
            case ("GET", 1, _): return .answer(try await list(target))
            case ("GET", 2, _): return .answer(.json(200, try await record(of: try job(path))))
            case ("GET", 3, "wait"): return .answer(try await wait(for: try job(path), target))
            case ("GET", 3, "logs"): return try await logs(of: try job(path), head, target)
            case ("POST", 3, "signals"): return .answer(try await signal(try job(path), body))
            default: throw SandboxAPIError.notImplemented(head)
            }
        } catch SandboxError.noSuchProcess(let id) {
            throw Self.noSuchProcess(id)
        }
    }

    private static func noSuchProcess(_ id: String) -> SandboxAPIError {
        SandboxAPIError(status: 404, code: "PROCESS_NOT_FOUND", message: "There is no process \(id).")
    }

    private func job(_ path: [String]) throws -> JobID {
        guard let job = JobID(path[1]) else { throw Self.noSuchProcess(path[1]) }
        return job
    }

    // MARK: - Starting

    private func create(_ target: SandboxRequestTarget, _ body: Data) async throws -> HTTPAnswer {
        let launch = try SandboxToolboxBody.read(SandboxLaunch.self, from: body)
        let wait = try target.number("waitMs", in: 0...Self.longestWait)
        let encoding = try target["logs"].map(SandboxLogPage.Encoding.init(named:))
        guard encoding == nil || wait != nil else { throw SandboxAPIError.badRequest("logs needs waitMs.") }
        do {
            try launch.process.validate()
            if let folder = launch.cwd { try GuestFile.validate(path: folder) }
        } catch let error as GuestRequestError {
            throw SandboxAPIError.badRequest(String(describing: error))
        }
        var status = try await sandboxes.execute(launch.process, in: sandbox, for: link)
        let job = status.id
        await launches.keep(launch, of: job)
        if let wait { status = try await finished(job, within: .milliseconds(wait)) }
        if wait != nil, let exit = SandboxProcessExit(status), exit.reason == .failed {
            throw SandboxAPIError(
                status: 400, code: "PROCESS_START_FAILED",
                message: status.failure?.description ?? "The program could not start.")
        }
        guard let encoding else { return .json(201, try await record(of: job)) }
        // Read before the record, which then is at least as far as its output.
        let page = try await page(of: job, from: .start, encoding: encoding)
        var record = try await record(of: job)
        record.logs = page
        return .json(201, record)
    }

    // The program as it is at the limit, or once it ended. Without a limit, until it ends.
    private func finished(_ job: JobID, within limit: Duration?) async throws -> JobStatus {
        let deadline = limit.map { ContinuousClock.now + $0 }
        while true {
            let left = deadline.map { max(.zero, min($0 - ContinuousClock.now, Self.round)) } ?? Self.round
            let status = try await sandboxes.process(job, in: sandbox, waiting: left, for: link)
            if status.state.isFinal { return status }
            if let deadline, ContinuousClock.now >= deadline { return status }
            try Task.checkCancellation()
        }
    }

    // MARK: - Reading

    private func list(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        struct Listing: Encodable {
            var items: [SandboxProcessRecord]
        }
        let state = target["state"] ?? "all"
        guard ["running", "terminal", "all"].contains(state) else {
            throw SandboxAPIError.badRequest("state is running, terminal or all, not \(state).")
        }
        let kind = target["kind"] ?? "exec"
        guard ["exec", "pty", "code", "session"].contains(kind) else {
            throw SandboxAPIError.badRequest("\(kind) is not a kind of process.")
        }
        let found = try await sandboxes.sandbox(sandbox, for: link)
        // No program here has one of these.
        let asksForMore = ["sessionId", "name", "pid", "tag"].contains { target[$0] != nil }
        guard kind == "exec", !asksForMore else { return .json(200, Listing(items: [])) }
        var items: [SandboxProcessRecord] = []
        // A job from before the sandbox was of another machine of its name.
        for status in try await link.jobs.jobs()
        where status.kind == .execute && status.machine == found.name && status.createdAt >= found.createdAt {
            guard state == "all" || status.state.isFinal == (state == "terminal") else { continue }
            items.append(SandboxProcessRecord(status, await launches.launch(of: status.id), in: found))
        }
        return .json(200, Listing(items: items))
    }

    func record(of job: JobID) async throws -> SandboxProcessRecord {
        let status = try await sandboxes.process(job, in: sandbox, for: link)
        return SandboxProcessRecord(
            status, await launches.launch(of: job), in: try await sandboxes.sandbox(sandbox, for: link))
    }

    private func wait(for job: JobID, _ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let limit = try target.number("timeoutMs", in: 0...Self.longestWait) ?? Self.waitWithoutTime
        let status = try await finished(job, within: limit == 0 ? nil : .milliseconds(limit))
        // The program goes on; only this wait is over.
        return .json(200, SandboxProcessExit(status) ?? SandboxProcessExit(reason: .timedOut))
    }

    // MARK: - Output

    private func logs(of job: JobID, _ head: HTTPHead, _ target: SandboxRequestTarget) async throws -> HTTPReply {
        let encoding = try SandboxLogPage.Encoding(named: target["encoding"] ?? "text")
        let limit = try target.number("limit", in: 0...Self.longestWait)
        guard try target.flag("follow") else {
            let cursor = try SandboxLogCursor(named: target["cursor"])
            try await check(cursor, of: job)
            let page = try await page(of: job, from: cursor, most: max(1, limit ?? .max), encoding: encoding)
            return .answer(.json(200, page))
        }
        let cursor = try SandboxLogCursor(named: head.value("Last-Event-ID") ?? target["cursor"])
        // What is refused is refused before the stream begins.
        try await check(cursor, of: job)
        return .content(
            [HTTPField("Content-Type", "text/event-stream"), HTTPField("Cache-Control", "no-cache")],
            SandboxLogStream(processes: self, job: job, from: cursor, encoding: encoding))
    }

    private func check(_ cursor: SandboxLogCursor, of job: JobID) async throws {
        let written = try await sandboxes.process(job, in: sandbox, for: link).output
        guard cursor.offsets.allSatisfy({ $0.value <= written[$0.key] ?? 0 }) else {
            throw SandboxLogCursor.invalid(cursor.description)
        }
    }

    func page(
        of job: JobID, from cursor: SandboxLogCursor, most: Int = .max, waiting wait: Duration = .zero,
        encoding: SandboxLogPage.Encoding
    ) async throws -> SandboxLogPage {
        let (status, chunks) = try await sandboxes.output(
            of: job, in: sandbox, from: cursor.offsets, limit: SandboxLogPage.bytes, waiting: wait, for: link)
        return SandboxLogPage(chunks, from: cursor, most: most, encoding: encoding, at: status.updatedAt)
    }

    // MARK: - Ending

    private func signal(_ job: JobID, _ body: Data) async throws -> HTTPAnswer {
        // osmatesd ends a cancelled program with SIGKILL at once, so an escalation has nothing left to do.
        _ = try SandboxToolboxBody.read(SandboxSignal.self, from: body)
        guard try await !sandboxes.process(job, in: sandbox, for: link).state.isFinal else {
            throw SandboxAPIError(status: 409, code: "PROCESS_TERMINAL", message: "Process \(job) has ended.")
        }
        try await sandboxes.cancel(job, in: sandbox, for: link)
        return HTTPAnswer(status: 204)
    }
}

// MARK: - Requests

struct SandboxLaunch: Decodable, Hashable, Sendable {
    var argv: [String]?
    var shellCommand: String?
    var cwd: String?
    var env: [String: String]
    var user: String?
    // Nil is no limit.
    var timeoutMs: Int?

    private enum Field: String, CodingKey, CaseIterable {
        case argv, shellCommand, cwd, env, user, timeoutMs, kind, stdin, login, keepLogs
        case code, language, name, sessionId, shell, tag, terminal
    }

    init(from decoder: any Decoder) throws {
        try SandboxToolboxBody.refuseFields(of: decoder, besides: Field.self)
        let fields = try decoder.container(keyedBy: Field.self)
        for field in [Field.code, .language, .name, .sessionId, .shell, .tag, .terminal] where fields.contains(field) {
            guard try fields.decodeNil(forKey: field) else { throw Self.unsupported(field.rawValue) }
        }
        if let kind = try fields.decodeIfPresent(String.self, forKey: .kind), kind != "exec" {
            throw Self.unsupported("kind \(kind)")
        }
        if let stdin = try fields.decodeIfPresent(String.self, forKey: .stdin), stdin != "closed" {
            throw Self.unsupported("stdin \(stdin)")
        }
        if try fields.decodeIfPresent(Bool.self, forKey: .login) == true { throw Self.unsupported("login") }
        // Output stays for an hour after the program ended, and goes with the sandbox.
        if let keepLogs = try fields.decodeIfPresent(String.self, forKey: .keepLogs), keepLogs != "on_exit_ttl" {
            throw Self.unsupported("keepLogs \(keepLogs)")
        }
        argv = try fields.decodeIfPresent([String].self, forKey: .argv)
        shellCommand = try fields.decodeIfPresent(String.self, forKey: .shellCommand)
        cwd = try fields.decodeIfPresent(String.self, forKey: .cwd)
        env = try fields.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        user = try fields.decodeIfPresent(String.self, forKey: .user)
        timeoutMs = try fields.decodeIfPresent(Int.self, forKey: .timeoutMs)
        if timeoutMs == 0 { timeoutMs = nil }
        guard (argv == nil) != (shellCommand == nil) else {
            throw SandboxAPIError.badRequest("A process has either argv or shellCommand.")
        }
    }

    private static func unsupported(_ what: String) -> SandboxAPIError {
        .unsupported("OSMates runs no process with \(what).")
    }

    var process: GuestProcessRequest {
        GuestProcessRequest(
            argv ?? ["/bin/sh", "-c", shellCommand ?? ""], environment: env, workingDirectory: cwd, user: user,
            timeout: timeoutMs.map { .milliseconds($0) })
    }
}

// What a program was asked for with, which its job doesn't say, and without its environment, which may hold secrets.
// One started by the helper before this one is shown without it.
actor SandboxLaunches {
    private static let most = 1000

    private var launches: [JobID: SandboxLaunch] = [:]
    private var order: [JobID] = []

    func keep(_ launch: SandboxLaunch, of job: JobID) {
        var launch = launch
        launch.env = [:]
        launches[job] = launch
        order.append(job)
        if order.count > Self.most { launches[order.removeFirst()] = nil }
    }

    func launch(of job: JobID) -> SandboxLaunch? { launches[job] }
}

struct SandboxSignal: Decodable {
    private static let longestEscalation = 600_000

    private enum Field: String, CodingKey, CaseIterable {
        case signal, escalateAfterMs, escalateTo
    }

    init(from decoder: any Decoder) throws {
        try SandboxToolboxBody.refuseFields(of: decoder, besides: Field.self)
        let fields = try decoder.container(keyedBy: Field.self)
        let signals = [
            try fields.decodeIfPresent(String.self, forKey: .signal),
            try fields.decodeIfPresent(String.self, forKey: .escalateTo),
        ]
        for signal in signals.compactMap(\.self) where !["", "SIGTERM", "SIGKILL"].contains(signal) {
            throw SandboxAPIError.unsupported("OSMates ends a process with SIGTERM or SIGKILL, not \(signal).")
        }
        if let after = try fields.decodeIfPresent(Int.self, forKey: .escalateAfterMs),
            !(0...Self.longestEscalation).contains(after)
        {
            throw SandboxAPIError.badRequest("escalateAfterMs is from 0 to \(Self.longestEscalation).")
        }
    }
}

// MARK: - Answers

struct SandboxProcessExit: Encodable, Hashable {
    enum Reason: String, Encodable {
        case exited, signaled
        case timedOut = "timed_out"
        // The machine or its agent went while the program ran.
        case lost
        case failed
    }

    var exitCode: Int32?
    var signal: String?
    var reason: Reason

    init(exitCode: Int32? = nil, signal: String? = nil, reason: Reason) {
        self.exitCode = exitCode
        self.signal = signal
        self.reason = reason
    }

    // Nil while it runs.
    init?(_ status: JobStatus) {
        switch status.state {
        case .running: return nil
        case .cancelled: self.init(signal: "SIGKILL", reason: .signaled)
        case .failed: self.init(reason: Self.losses.contains(status.failure?.explanation.code ?? "") ? .lost : .failed)
        case .succeeded:
            guard case .process(let state) = status.result else {
                self.init(reason: .lost)
                return
            }
            let signal = state.signal.map(Self.name(ofSignal:))
            self.init(
                exitCode: state.exitCode, signal: signal,
                reason: state.timedOut ? .timedOut : signal == nil ? .exited : .signaled)
        }
    }

    private static let losses: Set<String> = Set(
        [
            ServiceError.EncodedCase.guestProcessLost, .guestAgentStalled, .guestAgentSilent, .guestAgentUnavailable,
            .guestAgentNeverAnswered, .noSuchGuestProcess,
        ].map(\.rawValue))

    // Linux's on ARM64, signal(7).
    private static let signals = [
        "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM",
        "TERM", "STKFLT", "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ", "VTALRM", "PROF",
        "WINCH", "IO", "PWR", "SYS",
    ]

    private static func name(ofSignal number: Int32) -> String {
        let index = Int(number) - 1
        return "SIG" + (signals.indices.contains(index) ? signals[index] : String(number))
    }
}

struct SandboxProcessRecord: Encodable {
    var id: String
    var kind = "exec"
    var state: String
    var createdAt: Date
    var startedAt: Date
    var exitedAt: Date?
    var argv: [String]?
    var shellCommand: String?
    var cwd: String
    var user: String?
    var timeoutMs: Int?
    var stdin = "closed"
    var keepLogs = "on_exit_ttl"
    var truncatedHead = false
    var exitCode: Int32?
    var signal: String?
    var reason: SandboxProcessExit.Reason?
    var logs: SandboxLogPage?
    // Of a stream's event, where it stood then.
    var cursor: String?

    init(_ status: JobStatus, _ launch: SandboxLaunch?, in sandbox: Sandbox) {
        let exit = SandboxProcessExit(status)
        id = status.id.description
        state = exit == nil ? "running" : "terminal"
        createdAt = status.createdAt
        startedAt = status.createdAt
        exitedAt = exit == nil ? nil : status.updatedAt
        argv = launch?.argv
        shellCommand = launch?.shellCommand
        cwd = launch?.cwd ?? sandbox.folder ?? "/"
        user = launch?.user
        timeoutMs = launch?.timeoutMs
        exitCode = exit?.exitCode
        signal = exit?.signal
        reason = exit?.reason
    }
}

// Where a reader stands in both streams, as `<stdout>.<stderr>` bytes.
struct SandboxLogCursor: Hashable, CustomStringConvertible {
    static let start = SandboxLogCursor(offsets: [.standardOutput: 0, .standardError: 0])

    var offsets: [GuestOutputStream: UInt64]

    // None and an empty one are the beginning.
    init(named text: String?) throws {
        guard let text, !text.isEmpty else {
            self = .start
            return
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }),
            let output = UInt64(parts[0]), let errors = UInt64(parts[1])
        else { throw Self.invalid(text) }
        self.init(offsets: [.standardOutput: output, .standardError: errors])
    }

    private init(offsets: [GuestOutputStream: UInt64]) {
        self.offsets = offsets
    }

    var description: String { "\(offsets[.standardOutput] ?? 0).\(offsets[.standardError] ?? 0)" }

    static func invalid(_ text: String) -> SandboxAPIError {
        SandboxAPIError(status: 400, code: "INVALID_CURSOR", message: "\(text) is not a cursor of this process.")
    }
}

struct SandboxLogPage: Encodable, Hashable {
    // Of each stream.
    static let bytes = 256 << 10

    enum Encoding: String {
        case text, base64

        init(named name: String) throws {
            guard let encoding = Encoding(rawValue: name) else {
                throw SandboxAPIError.badRequest("Output is read as text or base64, not \(name).")
            }
            self = encoding
        }
    }

    struct Frame: Encodable, Hashable {
        var channel: String
        var data: String
        var cursor: String
        // Milliseconds since 1970.
        var timestamp: Int64
    }

    var frames: [Frame] = []
    var nextCursor: String
    var truncatedHead = false
    var eof: Bool

    private(set) var cursor: SandboxLogCursor

    private enum CodingKeys: String, CodingKey {
        case frames, nextCursor, truncatedHead, eof
    }

    // At most one frame of each stream. A character cut at a chunk's end waits for its rest, and one its stream ended in
    // is left out.
    init(
        _ chunks: [GuestOutputStream: GuestOutputChunk], from start: SandboxLogCursor, most: Int = .max,
        encoding: Encoding, at date: Date
    ) {
        cursor = start
        eof = true
        for stream in [GuestOutputStream.standardOutput, .standardError] {
            guard let chunk = chunks[stream] else {
                eof = false
                continue
            }
            let count = chunk.data.count
            guard frames.count < most else {
                eof = eof && chunk.isEnd && count == 0
                continue
            }
            eof = eof && chunk.isEnd
            let cut = encoding == .text ? Self.cutCharacter(at: chunk.data) : 0
            cursor.offsets[stream, default: 0] += UInt64(chunk.isEnd ? count : count - cut)
            guard count > cut else { continue }
            let data = chunk.data.prefix(count - cut)
            frames.append(
                Frame(
                    channel: stream.rawValue,
                    data: encoding == .text ? String(decoding: data, as: UTF8.self) : data.base64EncodedString(),
                    cursor: cursor.description, timestamp: Int64(date.timeIntervalSince1970 * 1000)))
        }
        nextCursor = cursor.description
    }

    // How many bytes at the end begin a UTF-8 character that needs more of them.
    static func cutCharacter(at data: Data) -> Int {
        for (index, byte) in data.suffix(3).reversed().enumerated() {
            let length =
                switch byte {
                case 0x80...0xBF: 0
                case 0xC2...0xDF: 2
                case 0xE0...0xEF: 3
                case 0xF0...0xF4: 4
                default: 1
                }
            if length > 0 { return length > index + 1 ? index + 1 : 0 }
        }
        return 0
    }
}

// The output as it is written, as server-sent events. The listener asks for the next one once it wrote the last, so a
// slow reader holds nothing back here.
actor SandboxLogStream: HTTPBodySource {
    private static let heartbeat = Duration.seconds(15)
    private static let round = Duration.seconds(5)
    private static let pause = Duration.milliseconds(250)

    private struct Failure: Encodable {
        var cursor: String
        var message: String
    }

    private struct End: Encodable {
        var cursor: String
    }

    private let processes: SandboxProcesses
    private let job: JobID
    private let encoding: SandboxLogPage.Encoding
    private var cursor: SandboxLogCursor
    private var hasBegun = false
    private var hasEnded = false

    init(
        processes: SandboxProcesses, job: JobID, from cursor: SandboxLogCursor, encoding: SandboxLogPage.Encoding
    ) {
        self.processes = processes
        self.job = job
        self.cursor = cursor
        self.encoding = encoding
    }

    func next() async throws -> Data? {
        guard !hasEnded else { return nil }
        do {
            guard hasBegun else {
                hasBegun = true
                return try await state()
            }
            return try await output()
        } catch let error as CancellationError {
            throw error
        } catch {
            hasEnded = true
            return event("error", Failure(cursor: cursor.description, message: SandboxAPIError(error).message))
        }
    }

    private func output() async throws -> Data {
        let quiet = ContinuousClock.now + Self.heartbeat
        while true {
            let page = try await processes.page(of: job, from: cursor, waiting: Self.round, encoding: encoding)
            cursor = page.cursor
            var events = Data()
            for frame in page.frames { events += event("log", frame, id: frame.cursor) }
            if page.eof {
                events += try await state()
                events += event("eof", End(cursor: cursor.description))
                hasEnded = true
            }
            if !events.isEmpty { return events }
            if ContinuousClock.now >= quiet { return Data(":\n\n".utf8) }
            // The wait above ends at once for a character that is cut.
            try await Task.sleep(for: Self.pause)
        }
    }

    private func state() async throws -> Data {
        var record = try await processes.record(of: job)
        record.cursor = cursor.description
        return event("state", record)
    }

    private func event(_ name: String, _ body: some Encodable, id: String? = nil) -> Data {
        Data("event: \(name)\nid: \(id ?? cursor.description)\ndata: ".utf8) + HTTPAnswer.json(200, body).body
            + Data("\n\n".utf8)
    }
}
