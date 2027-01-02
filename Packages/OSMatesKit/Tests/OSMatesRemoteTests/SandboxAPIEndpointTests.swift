import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesRemote

// The sandbox API's own routes without sockets: who may ask, what a create becomes, and what a program is told
// (ADR-0304). The toolbox's are in tests of their own.
@Suite(.timeLimit(.minutes(1))) struct SandboxAPIEndpointTests {
    let mac = SandboxAPIMac()
    let endpoint: SandboxAPIEndpoint

    init() throws {
        let base = try #require(URL(string: "http://127.0.0.1:7330/sandboxes/v2"))
        endpoint = SandboxAPIEndpoint(sessions: mac, sandboxes: Sandboxes(), base: base)
    }

    func send(
        _ method: String, _ path: String, _ body: String = "", token: RemoteTokenSecret? = nil,
        fields: [HTTPField] = [], to other: SandboxAPIEndpoint? = nil
    ) async throws -> (status: Int, json: [String: Any], answer: HTTPAnswer) {
        let secret = token ?? mac.secret
        let head = HTTPHead(
            method: method, target: "/sandboxes/v2" + path,
            fields: [HTTPField("Authorization", "Bearer \(secret.text)"), HTTPField("User-Agent", "sdk-python/2.24.0")]
                + fields)
        let reply = await (other ?? endpoint).respond(to: head, body: Data(body.utf8), peer: "127.0.0.1")
        guard case .answer(let answer) = reply else {
            Issue.record("It answered with \(reply).")
            return (0, [:], HTTPAnswer(status: 0))
        }
        let json = try JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        return (answer.status, json ?? [:], answer)
    }

    static func sandboxes(_ json: [String: Any]) -> [[String: Any]] { json["sandboxes"] as? [[String: Any]] ?? [] }

    func search(_ query: String = "", token: RemoteTokenSecret? = nil) async throws -> [String] {
        Self.ids(try await send("GET", "/sandboxes/search" + query, token: token).json)
    }

    static func ids(_ json: [String: Any]) -> [String] { sandboxes(json).compactMap { $0["id"] as? String } }

    // MARK: - Who asks

    @Test(arguments: ["", "Bearer", "Bearer osm_short", "Basic abc"])
    func aRequestWithoutATokenReadsNoBody(field: String) throws {
        let fields = field.isEmpty ? [] : [HTTPField("Authorization", field)]
        let api = try #require(
            endpoint.screen(HTTPHead(method: "GET", target: "/sandboxes/v2/sandboxes/search", fields: fields)))
        #expect(api.status == 401 && String(decoding: api.body, as: UTF8.self).contains("DAYTONA_API"))
        #expect(api.fields.contains { $0.name == "WWW-Authenticate" })
        let toolbox = try #require(
            endpoint.screen(HTTPHead(method: "GET", target: "/sandboxes/v2/toolbox/x/files", fields: fields)))
        #expect(toolbox.status == 401 && String(decoding: toolbox.body, as: UTF8.self).contains("DAYTONA_DAEMON"))
    }

    @Test func eachHalfTakesOnlyItsOwnToken() async throws {
        let id = try await mac.machine("one")
        let token = endpoint.tokens.make(for: id, owner: mac.secret.digest).secret
        #expect(try await send("GET", "/sandboxes/search", token: token).status == 401)
        #expect(try await send("GET", "/toolbox/\(id.wireID)/files").status == 401)
        #expect(try await send("GET", "/toolbox/\(UUID().wireID)/files", token: token).status == 401)
        #expect(try await send("GET", "/toolbox/\(id.wireID)/nothing", token: token).status != 401)
    }

    @Test func aTokenOSMatesDoesNotKnowIsRefused() async throws {
        let (status, json, _) = try await send("GET", "/sandboxes/search", token: .make())
        #expect(status == 401 && json["code"] as? String == "UNAUTHORIZED")
    }

    @Test func thePersonSeesTheProgramsName() async throws {
        _ = try await send("GET", "/sandboxes/search")
        #expect(mac.names == ["sdk-python"])
    }

    @Test func whatIsNotServedSaysSo() async throws {
        let id = try await mac.machine("one")
        for (method, path) in [
            ("GET", "/sandboxes"), ("POST", "/sandboxes/\(id.wireID)/pause"), ("GET", "/images/search"),
            ("PUT", "/sandboxes/\(id.wireID)"), ("POST", "/sandboxes/search"),
        ] {
            let (status, json, _) = try await send(method, path)
            #expect(status == 501 && json["code"] as? String == "NOT_IMPLEMENTED", "\(method) \(path)")
        }
        #expect(try await send("POST", "/events/_/ticket", "{}").status == 404)
        #expect(endpoint.screen(HTTPHead(method: "GET", target: "/elsewhere", fields: []))?.status == 404)
    }

    // MARK: - Create

    @Test func aCreateBecomesATemporaryCloneOfTheImage() async throws {
        let (status, json, _) = try await send(
            "POST", "/sandboxes",
            #"{"image":"python:3.12-slim","name":"two","env":{"A":"1"},"cores_max":1,"wait_seconds":0}"#,
            fields: [HTTPField("Idempotency-Key", "name:two")])

        #expect(status == 202 && json["name"] as? String == "two" && json["region_id"] as? String == "local")
        #expect(json["status"] as? String == "pending" && json["wait_cap_seconds"] as? Int == 60)
        #expect(json["toolbox_proxy_url"] as? String == "http://127.0.0.1:7330/sandboxes/v2/toolbox")
        let token = try #require((json["access_token"] as? String).flatMap { RemoteTokenSecret($0, prefix: "osb_") })
        let id = try #require((json["id"] as? String).flatMap(UUID.init(uuidString:)))
        #expect(endpoint.tokens.access(token)?.sandbox == id)

        guard case .cloneMachine(let clone)? = await mac.jobs.first() else {
            Issue.record("No clone was asked for.")
            return
        }
        #expect(clone.isEphemeral && clone.preset == .agentSandbox && clone.name == "two")
        #expect(clone.containerImage?.description == "docker.io/library/python:3.12-slim")
        #expect(clone.sandbox?.cpuCount == 2 && clone.sandbox?.record.environment == ["A": "1"])
        #expect(clone.sandbox?.record.id == id)
    }

    @Test func oneKeyMakesOneSandbox() async throws {
        let key = [HTTPField("Idempotency-Key", "k")]
        let first = try await send("POST", "/sandboxes", #"{"image":"python","wait_seconds":0}"#, fields: key)
        let again = try await send("POST", "/sandboxes", #"{"wait_seconds":0,"image":"python"}"#, fields: key)
        #expect(first.json["id"] as? String == again.json["id"] as? String)

        let other = try await send("POST", "/sandboxes", #"{"image":"node","wait_seconds":0}"#, fields: key)
        #expect(other.status == 409 && other.json["code"] as? String == "IDEMPOTENCY_KEY_REUSED")
        let another = try await send(
            "POST", "/sandboxes", #"{"image":"node","wait_seconds":0}"#, token: mac.otherSecret, fields: key)
        #expect(another.status == 202, "a key is its token's")
    }

    @Test func aCreateThatFailsSaysWhy() async throws {
        await mac.jobs.refuse(with: .noSuchMachine("python"))
        let (status, json, _) = try await send("POST", "/sandboxes", #"{"image":"python","wait_seconds":60}"#)
        #expect(status == 202 && json["status"] as? String == "failed" && json["access_token"] == nil)
        #expect((json["error"] as? String)?.contains("python") == true)
        let id = try #require(json["id"] as? String)
        let read = try await send("GET", "/sandboxes/\(id)?wait=running&timeout_ms=60000")
        #expect(read.json["status"] as? String == "failed" && read.json["error"] as? String == json["error"] as? String)
        #expect(try await send("POST", "/sandboxes/\(id)/access-token", "{}").status == 409)
    }

    @Test func aBodyThatAsksTooMuchMakesNothing() async throws {
        let (status, json, _) = try await send("POST", "/sandboxes", #"{"image":"python","gpu":1}"#)
        #expect(status == 400 && (json["message"] as? String)?.contains("gpu") == true)
        let elsewhere = try await send(
            "POST", "/sandboxes", #"{"image":"python"}"#, fields: [HTTPField("x-daytona-region", "eu")])
        #expect(elsewhere.status == 400)
        #expect(await mac.jobs.requests.isEmpty)
    }

    // MARK: - Get, wait and delete

    @Test func aSandboxReadsAsTheContractSays() async throws {
        let id = try await mac.machine("one", labels: ["k": "v"])
        let (status, json, _) = try await send("GET", "/sandboxes/\(id.wireID)")

        #expect(status == 200)
        for field in [
            "id", "name", "status", "cpu", "memory_mib", "disk_mib", "cores_max", "port_map", "region_id", "class",
        ] {
            #expect(json[field] != nil, "\(field)")
        }
        #expect(json["class"] as? String == "linux" && json["cpu"] as? Double == 1)
        #expect(json["memory_mib"] as? Int == 1024)
        #expect(json["disk_mib"] as? Int == 65_536 && json["labels"] as? [String: String] == ["k": "v"])
        #expect(json["image_ref"] as? String == "docker.io/library/python:3.12-slim" && json["env"] == nil)
        let lifecycle = json["lifecycle_policy"] as? [String: Any]
        #expect(lifecycle?["idle_expiry_seconds"] as? Int == 900 && lifecycle?["wake_on_request"] as? Bool == false)
    }

    @Test func aTokenSeesOnlyItsOwnSandboxes() async throws {
        let id = try await mac.machine("one")
        #expect(try await send("GET", "/sandboxes/\(id.wireID)", token: mac.otherSecret).status == 404)
        #expect(try await send("DELETE", "/sandboxes/\(id.wireID)", token: mac.otherSecret).status == 404)
        let mint = try await send("POST", "/sandboxes/\(id.wireID)/access-token", "{}", token: mac.otherSecret)
        #expect(mint.status == 404)
        #expect(try await search(token: mac.otherSecret).isEmpty)
        #expect(try await send("GET", "/sandboxes/two").status == 404)
    }

    @Test func aWaitEndsForOneThatIsThereOrGone() async throws {
        let id = try await mac.machine("one")
        let gone = UUID()
        let found = try await send(
            "GET", "/sandboxes/batch-wait?ids=\(id.wireID),\(gone.wireID)&wait_exact=deleted&timeout_ms=60000")
        #expect(found.status == 200 && Self.ids(found.json) == [id.wireID], "one left out is gone")
        let plain = try await send("GET", "/sandboxes/batch-wait?ids=\(id.wireID)")
        #expect(Self.ids(plain.json) == [id.wireID])
        #expect(try await send("GET", "/sandboxes/batch-wait?ids=").status == 400)
        #expect(try await send("GET", "/sandboxes/batch-wait?ids=\(id.wireID),two").status == 400)
        #expect(try await send("GET", "/sandboxes/batch-wait?ids=\(id.wireID)&wait=happy").status == 400)
        let both = try await send("GET", "/sandboxes/\(id.wireID)?wait=running&wait_exact=running")
        #expect(both.status == 400)
        let many = Array(repeating: id.wireID, count: 201).joined(separator: ",")
        #expect(try await send("GET", "/sandboxes/batch-wait?ids=\(many)").status == 400)
    }

    @Test func aDeleteEndsItsTokens() async throws {
        let id = try await mac.machine("one")
        let machine = try #require(await mac.store.configurations.keys.first)
        let token = endpoint.tokens.make(for: id, owner: mac.secret.digest).secret
        let (status, json, _) = try await send("DELETE", "/sandboxes/\(id.wireID)")
        #expect(status == 202 && json["status"] as? String == "deleting" && json["id"] as? String == id.wireID)
        #expect(await mac.jobs.requests == [.deleteMachine(machine.description)])
        #expect(endpoint.tokens.access(token) == nil)
    }

    // MARK: - Its tokens

    @Test func aSandboxTokenLastsAnHourInMemory() throws {
        let time = TestTime()
        let tokens = SandboxTokens(now: { time.now })
        let owner = RemoteTokenSecret.make().digest
        let id = UUID()
        let made = tokens.make(for: id, owner: owner)
        let short = tokens.make(for: id, owner: owner, lasting: 60)

        #expect(tokens.access(made.secret)?.sandbox == id && tokens.access(made.secret)?.owner == owner)
        #expect(tokens.access(.make(prefix: SandboxTokens.prefix)) == nil)
        time.pass(60)
        #expect(tokens.access(short.secret) == nil && tokens.access(made.secret) != nil)
        tokens.forget(id, of: RemoteTokenSecret.make().digest)
        #expect(tokens.access(made.secret) != nil, "another token's owner ends nothing")
        time.pass(3600)
        #expect(tokens.access(made.secret) == nil && tokens.count == 0)
    }

    @Test func theTokensAreBounded() {
        let tokens = SandboxTokens(now: { .now })
        let owner = RemoteTokenSecret.make().digest
        for _ in 0..<(SandboxTokens.most + 8) { _ = tokens.make(for: UUID(), owner: owner) }
        #expect(tokens.count == SandboxTokens.most)
    }

    @Test(arguments: [
        ("", 201), ("{}", 201), (#"{"operations":["toolbox"],"ttl_seconds":60}"#, 201), (#"{"ttl_seconds":3601}"#, 400),
        (#"{"operations":["toolbox:fs"]}"#, 400), (#"{"ports":[80]}"#, 400), (#"{"more":1}"#, 400),
    ])
    func aTokenIsForTheWholeToolbox(body: String, status: Int) async throws {
        let made = try await send("POST", "/sandboxes", #"{"image":"python","wait_seconds":0}"#)
        let id = try #require(made.json["id"] as? String)
        let (answered, json, _) = try await send("POST", "/sandboxes/\(id)/access-token", body)
        #expect(answered == status, "\(json)")
        guard status == 201 else { return }
        #expect(json["token_type"] as? String == "Bearer" && json["operations"] as? [String] == ["toolbox"])
        #expect((json["expires_at"] as? String)?.hasSuffix("Z") == true)
    }

    // MARK: - Search

    @Test func aSearchFiltersAndPages() async throws {
        let first = try await mac.machine("web-1", labels: ["name": "web 1", "team": "a"], at: 1)
        let second = try await mac.machine("web-2", labels: ["team": "a"], at: 2)
        let third = try await mac.machine("job", labels: ["team": "b"], at: 3)
        try await mac.personsMachine("mine")

        #expect(try await search() == [third, second, first].map(\.wireID))
        // As Python and JavaScript encode it: a space is a plus.
        let named = try await send("GET", "/sandboxes/search?labels=%7B%22name%22%3A%22web+1%22%7D&limit=100")
        #expect(Self.ids(named.json) == [first.wireID] && named.json["total"] as? Int == 1)
        #expect(try await search("?name_prefix=web").count == 2)
        #expect(try await search("?status=running,booting").isEmpty)

        let page = try await send("GET", "/sandboxes/search?limit=2")
        #expect(Self.ids(page.json) == [third, second].map(\.wireID) && page.json["total"] as? Int == 3)
        #expect(page.json["total_relation"] as? String == "eq")
        #expect(Self.sandboxes(page.json).allSatisfy { $0["cursor"] is String })
        let cursor = try #require(page.json["next_cursor"] as? String)
        // The sandbox the cursor names may be gone by then.
        await mac.forget(second)
        let rest = try await send("GET", "/sandboxes/search?limit=2&cursor=\(cursor)")
        #expect(Self.ids(rest.json) == [first.wireID] && rest.json["next_cursor"] == nil)
    }

    @Test(arguments: [
        "q=web", "persistent=true", "status=happy", "labels=web", "cursor=web", "limit=web", "order=asc", "sort=name",
        "region_ids=eu",
    ])
    func aSearchRefusesWhatItDoesNotDo(query: String) async throws {
        #expect(try await send("GET", "/sandboxes/search?\(query)").status == 400)
    }

    // MARK: - On the wire

    @Test func eachStateHasTheApisName() {
        let names: [(Sandbox.State, SandboxStatusName)] = [
            (.waiting, .queued), (.preparing, .pending), (.starting, .booting), (.running, .running),
            (.stopping, .deleting), (.stopped, .deleting), (.failed(Explanation(problem: "No.")), .failed),
        ]
        for (state, name) in names { #expect(SandboxStatusName(state) == name) }
    }

    @Test func aRefusalHasTheApisCode() {
        let refusals: [(any Error, Int, String)] = [
            (SandboxError.noSuchProcess("job-1"), 404, "NOT_FOUND"), (RemoteSessionRefusal.busy, 429, "RATE_LIMITED"),
            (RemoteSessionRefusal.draining, 503, "SERVICE_UNAVAILABLE"),
            (SandboxRecordError.labels, 400, "BAD_REQUEST"), (GuestRequestError.emptyUser, 400, "BAD_REQUEST"),
            (CancellationError(), 500, "INTERNAL_SERVER_ERROR"),
        ]
        for (error, status, code) in refusals {
            let refusal = SandboxAPIError(error)
            #expect(refusal.status == status && refusal.code == code)
        }
        let busy = SandboxAPIError(RemoteSessionRefusal.busy).answer(from: .api)
        #expect(busy.fields.contains { $0.name == "Retry-After" })
    }
}

private final class TestTime: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

    var now: Date { time.withLock { $0 } }

    func pass(_ seconds: TimeInterval) {
        time.withLock { $0 += seconds }
    }
}

// Two tokens of the person's, whose sessions reach one library and a job service that keeps what it is asked.
final class SandboxAPIMac: RemoteTokenSessions {
    let secret = RemoteTokenSecret.make()
    let otherSecret = RemoteTokenSecret.make()
    let jobs = SandboxAPIJobs()
    private let credentials = [RemoteCredentialID.token(RemoteTokenID()), .token(RemoteTokenID())]
    let store = FakeMachineStore()
    private let supervisor: VirtualMachineSupervisor
    private let reported = Mutex<[String?]>([])

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [99]), processIdentifier: 1,
            version: "1")
    }

    var names: [String?] { reported.withLock { $0 } }

    func link(
        for token: RemoteTokenDigest, peer: String, reportedName: String?
    ) async throws -> any RemoteSessionLink {
        guard let index = [secret, otherSecret].firstIndex(where: { $0.digest == token }) else {
            throw ServiceError.remoteTokenRefused
        }
        reported.withLock { $0.append(reportedName) }
        let session = RemoteAgentSession(
            id: RemoteSessionID(), credential: credentials[index], profile: .operator, era: .modern, opened: 1)
        return Link(session: session, service: supervisor, jobs: jobs)
    }

    // A sandbox of the first token's, off as a library machine without a worker is.
    func machine(_ name: String, labels: [String: String] = [:], at time: TimeInterval = 0) async throws -> UUID {
        let record = SandboxRecord(labels: labels, environment: ["SECRET": "1"])
        var machine = Self.configuration(name, at: time)
        machine.creator = credentials[0].clientKey
        machine.sandbox = record
        try await store.update(machine)
        return record.id
    }

    func personsMachine(_ name: String) async throws {
        try await store.update(Self.configuration(name, at: 9))
    }

    func forget(_ sandbox: UUID) async {
        guard let id = await store.configurations.values.first(where: { $0.sandbox?.id == sandbox })?.id else { return }
        try? await store.delete(id)
    }

    private static func configuration(_ name: String, at time: TimeInterval) -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 1 << 30, diskSize: 64 << 30, network: nil,
            source: ImageSource(
                image: "container", location: "docker.io/library/python:3.12-slim", container: ContainerDefaults()),
            account: GuestAccount(user: "root"), createdAt: Date(timeIntervalSince1970: 1_800_000_000 + time),
            isEphemeral: true)
    }

    private struct Link: RemoteSessionLink {
        let session: RemoteAgentSession
        let service: any VirtualMachineService
        let jobs: any JobService
        var access: (any AgentAccessService)? { nil }
        var policy: (any ManagedPolicySource)? { nil }

        func end() async {}
        func close() async {}
    }
}

// A clone never ends until it is cancelled, so a sandbox being made stays so for the test; a delete is done at once.
actor SandboxAPIJobs: JobService {
    private(set) var requests: [JobRequest] = []
    private var statuses: [JobID: JobStatus] = [:]
    private var refusal: ServiceError?

    func refuse(with error: ServiceError) {
        refusal = error
    }

    // The first request, which a create's own task makes.
    func first() async -> JobRequest? {
        while requests.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        return requests.first
    }

    func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        if let refusal { throw refusal }
        requests.append(request)
        var status = JobStatus(id: JobID(), kind: .cloneMachine, summary: "", machine: request.machine)
        if case .deleteMachine = request {
            status.kind = .deleteMachine
            status.state = .succeeded
        }
        statuses[status.id] = status
        return status
    }

    func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        guard let status = statuses[id] else { throw ServiceError.noSuchJob(id.description) }
        if !status.state.isFinal { try await Task.sleep(for: wait) }
        return statuses[id] ?? status
    }

    func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        GuestOutputChunk(data: Data(), offset: offset, isEnd: true)
    }

    func cancelJob(_ id: JobID) async throws {
        statuses[id]?.state = .cancelled
    }

    func jobs() async throws -> [JobStatus] { Array(statuses.values) }
}
