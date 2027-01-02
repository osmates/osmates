import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// A running sandbox of one token, whose machine has a fake guest, and the toolbox in front of it.
struct SandboxGuest {
    static let user = "1000:1000"
    static let folder = "/app"

    let id = UUID()
    let guest: FakeGuestAgent
    let toolbox = SandboxToolbox(sandboxes: Sandboxes())
    private let link: Link

    private struct Link: RemoteSessionLink {
        let session: RemoteAgentSession
        let service: any VirtualMachineService
        let jobs: any JobService
        let access: (any AgentAccessService)? = nil
        let policy: (any ManagedPolicySource)? = nil

        func end() async {}
        func close() async {}
    }

    init(_ guest: FakeGuestAgent = FakeGuestAgent()) async throws {
        self.guest = guest
        let store = FakeMachineStore()
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let credential = RemoteCredentialID.token(RemoteTokenID())
        link = Link(
            session: RemoteAgentSession(
                id: RemoteSessionID(), credential: credential, profile: .full, era: .modern, opened: 1),
            service: supervisor,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()))

        let made: MachineConfiguration = try await supervisor.createMachine(
            MachineRequest(
                name: "box", image: "debian-13", cpuCount: 1, memorySize: 1 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
        _ = try await supervisor.startMachine(named: made.name)
        _ = try await supervisor.checkIn(made.id, worker: 7, control: FakeMachineControl(guest: guest))
        try await supervisor.report(.running, detail: nil, for: made.id)
        var machine = try #require(try await store.machine(made.id))
        machine.creator = credential.clientKey
        machine.sandbox = SandboxRecord(id: id)
        machine.source = ImageSource(
            image: MachineTemplate.containerID, location: "docker.io/library/python:3.12-slim",
            container: ContainerDefaults(environment: ["PATH=/usr/bin"], user: Self.user, folder: Self.folder))
        try await store.update(machine)
    }

    // `path` is below the sandbox's id. A body that is read as it comes arrives in pieces of `size`.
    func reply(
        _ method: String, _ path: String, _ body: Data = Data(), fields: [HTTPField] = [], pieces size: Int = 1000
    ) async throws -> HTTPReply {
        let head = HTTPHead(method: method, target: "\(SandboxRequestTarget.prefix)/\(path)", fields: fields)
        let target = try #require(SandboxRequestTarget(head))
        do {
            guard SandboxToolbox.takesStream(head, target) else {
                return try await toolbox.respond(to: head, target, body: body, in: id, for: link)
            }
            return try await toolbox.respond(
                to: head, target, streaming: PiecedBody(body, of: size), in: id, for: link)
        } catch {
            return .answer(SandboxAPIError.answer(for: error, from: .toolbox))
        }
    }

    func send(
        _ method: String, _ path: String, _ body: String = "", fields: [HTTPField] = []
    ) async throws -> SandboxGuestAnswer {
        guard case .answer(let answer) = try await reply(method, path, Data(body.utf8), fields: fields) else {
            throw SandboxAPIError(status: 0, code: "", message: "\(method) \(path) has no whole answer.")
        }
        return SandboxGuestAnswer(answer)
    }

    // A body sent as it is read.
    func content(
        _ method: String, _ path: String, _ body: String = "", fields: [HTTPField] = []
    ) async throws -> (fields: [HTTPField], body: any HTTPBodySource) {
        let reply = try await reply(method, path, Data(body.utf8), fields: fields)
        guard case .content(let fields, let body) = reply else {
            throw SandboxAPIError(status: 0, code: "", message: "\(method) \(path) answered with \(reply).")
        }
        return (fields, body)
    }
}

struct SandboxGuestAnswer {
    let status: Int
    let body: Data
    private let value: Any?

    init(_ answer: HTTPAnswer) {
        status = answer.status
        body = answer.body
        value = try? JSONSerialization.jsonObject(with: answer.body)
    }

    var json: [String: Any] { value as? [String: Any] ?? [:] }
    var list: [[String: Any]] { value as? [[String: Any]] ?? [] }
    var code: String? { json["code"] as? String }
    var message: String { json["message"] as? String ?? "" }
    subscript(name: String) -> String? { json[name] as? String }
}

actor PiecedBody: HTTPBodySource {
    private var rest: Data
    private let size: Int

    init(_ data: Data, of size: Int) {
        rest = data
        self.size = size
    }

    func next() async throws -> Data? {
        guard !rest.isEmpty else { return nil }
        defer { rest = rest.dropFirst(size) }
        return Data(rest.prefix(size))
    }

    static func whole(_ body: any HTTPBodySource) async throws -> Data {
        var data = Data()
        while let piece = try await body.next() { data += piece }
        return data
    }
}
