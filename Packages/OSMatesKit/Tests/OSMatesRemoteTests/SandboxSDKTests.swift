import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesRemote
import OSMatesTesting
import Testing

// A program written with the published SDK against Local's listener and osmatesd's own gate, with a fake guest
// (ADR-0304). `make test-sandbox-sdk` names the Python that has the SDK.
@Suite(.timeLimit(.minutes(2))) struct SandboxSDKTests {
    static let python = ProcessInfo.processInfo.environment["OSMATES_SANDBOX_SDK_PYTHON"]

    @Test(.enabled(if: SandboxSDKTests.python != nil)) func theSDKMakesUsesAndDeletesASandbox() async throws {
        let mac = try await SandboxMac()
        let (server, url) = try await mac.serve()
        defer { Task { await server.close() } }
        let serving = mac.answerLaunches()
        defer { serving.cancel() }

        let (status, output) = try await run(against: url, token: mac.secret.text)

        #expect(status == 0, "\(output)")
        #expect(output.contains("deleted"), "\(output)")
        #expect(try await mac.library.machines().allSatisfy { $0.templateSince != nil })
        #expect(mac.guest.commands.contains { $0.arguments == ["/bin/sh", "-c", "run"] && $0.user == "1000:1000" })
    }

    // The script and the SDK get these variables and no others, in a folder with no file of settings.
    private func run(against url: String, token: String) async throws -> (status: Int32, output: String) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sandbox-sdk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = ReferenceVocabulary.repository(of: #filePath)
        let log = folder.appending(path: "output")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(filePath: try #require(Self.python))
        process.arguments = ["-I", "-B", repository.appending(path: "scripts/test/sandbox-sdk/check.py").path]
        process.currentDirectoryURL = folder
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": folder.path, "DAYTONA_V2_API_URL": url, "DAYTONA_API_KEY": token,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let status = Locked<Int32?>(nil)
        process.terminationHandler = { ended in status.withLock { $0 = ended.terminationStatus } }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await eventually(timeout: .seconds(90)) { status.value != nil }
        return (try #require(status.value), String(decoding: try Data(contentsOf: log), as: UTF8.self))
    }
}

// osmatesd with one token that the person allowed new machines and the image, and the helper's endpoint for it.
struct SandboxMac {
    let secret = RemoteTokenSecret.make()
    let guest: FakeGuestAgent
    let library: MachineLibrary
    private let supervisor: VirtualMachineSupervisor
    private let launcher = FakeWorkerLauncher()
    private let opener: Opener

    init() async throws {
        guest = FakeGuestAgent { command in
            switch command.arguments.last {
            case "run":
                GuestCommandResult(exitCode: 3, standardOutput: Data("out\n".utf8), standardError: Data("no\n".utf8))
            case "ONE": GuestCommandResult(exitCode: 0, standardOutput: Self.line(command.environment["ONE"]))
            case "echo $TOKEN":
                GuestCommandResult(exitCode: 0, standardOutput: Self.line(command.environment["TOKEN"]))
            default: GuestCommandResult(exitCode: 127)
            }
        }
        guest.endless = ["sleep"]
        let store = FakeMachineStore()
        let (processes, files) = (FakeProcessMonitor(), FakeHostFileSystem())
        library = .fake(store: store)
        let access = AgentAccess(
            store: FakePermissionStore(), identities: FakeCodeIdentity(), processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier, home: "/Users/me")
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, access: access, processIdentifier: 1, version: "1")

        let image = try RegistryReference(parsing: "python:3.12-slim")
        var machine: MachineConfiguration = try await supervisor.createMachine(
            MachineRequest(
                name: "python-3-12-slim", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
        machine.source = ImageSource(
            image: MachineTemplate.containerID, location: ContainerTemplate.location(of: image),
            container: ContainerDefaults(environment: ["PATH=/usr/bin"], user: "1000:1000", folder: "/app"))
        try await store.update(machine)
        let template = try await supervisor.makeTemplate(of: machine.name)

        let credential = RemoteCredentialID.token(RemoteTokenID())
        let agent = try await access.openRemoteSession(
            RemoteSessionID(), client: AgentClient(key: credential.clientKey, kind: .remote, name: "ci"),
            profile: .full, transport: .http, origin: RemoteOrigin(address: "127.0.0.1:52144", era: .modern),
            reportedName: nil)
        let person = PersonAccess(access, machines: supervisor)
        for target in [PermissionTarget.newMachines, .machine(template.id)] {
            _ = try await person.grant(
                GrantRequest(client: credential.clientKey, target: target, viewOnly: false, duration: .always))
        }
        let queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
        opener = Opener(
            digest: secret.digest, credential: credential,
            gate: AgentGate(session: agent, supervisor: supervisor, queue: queue, access: access, files: files))
    }

    private static func line(_ text: String?) -> Data { Data("\(text ?? "")\n".utf8) }

    // The server binds a port of its own, which the address the SDK gets then names.
    func serve() async throws -> (RemoteHTTPServer, String) {
        let late = LateEndpoint()
        let server = try await RemoteHTTPServer(host: "127.0.0.1", port: 0, endpoint: late)
        let address = "127.0.0.1:\(server.port)"
        let base = "http://\(address)/sandboxes/v2"
        let mcp = MCPEndpoint(
            rules: MCPEndpointRules(path: "/mcp", hosts: [address], origins: ["http://\(address)"]), opener: opener,
            makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer(), macName: "Studio"))
        late.answer(
            with: LocalEndpoint(
                mcp: mcp,
                sandboxes: SandboxAPIEndpoint(
                    sessions: mcp, sandboxes: Sandboxes(), base: try #require(URL(string: base))),
                hosts: [address], origins: ["http://\(address)"]))
        return (server, base)
    }

    // Each worker checks in, its machine runs, and a power-off ends both.
    func answerLaunches() -> Task<Void, any Error> {
        let (launcher, supervisor, guest) = (launcher, supervisor, guest)
        return Task {
            var served = 0
            while true {
                let launched = launcher.launched
                for id in launched.dropFirst(served) {
                    let worker = launcher.nextWorker
                    launcher.nextWorker += 1
                    let control = FakeMachineControl(guest: guest)
                    control.onPowerOff = {
                        Task {
                            try? await supervisor.report(.stopped, detail: nil, for: id)
                            launcher.exit(worker)
                        }
                    }
                    _ = try await supervisor.checkIn(id, worker: worker, control: control)
                    try await supervisor.report(.running, detail: nil, for: id)
                }
                served = launched.count
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private struct Opener: RemoteSessionOpener {
        let digest: RemoteTokenDigest
        let credential: RemoteCredentialID
        let gate: AgentGate
        private let id = RemoteSessionID()

        init(digest: RemoteTokenDigest, credential: RemoteCredentialID, gate: AgentGate) {
            self.digest = digest
            self.credential = credential
            self.gate = gate
        }

        func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink {
            guard case .token(let token) = hello.credential else { throw ServiceError.remoteTokenRefused }
            try await check(token)
            return Link(
                session: RemoteAgentSession(
                    id: id, credential: credential, profile: .full, era: hello.era, opened: .max), gate: gate)
        }

        func check(_ token: RemoteTokenDigest) async throws {
            guard token.matches(digest) else { throw ServiceError.remoteTokenRefused }
        }
    }

    private struct Link: RemoteSessionLink {
        let session: RemoteAgentSession
        let gate: AgentGate
        var service: any VirtualMachineService { gate }
        var jobs: any JobService { gate }
        var access: (any AgentAccessService)? { gate }
        var policy: (any ManagedPolicySource)? { nil }

        func end() async {}
        func close() async {}
    }
}
