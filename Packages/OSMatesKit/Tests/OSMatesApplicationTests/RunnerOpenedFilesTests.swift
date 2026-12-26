import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker opens files on the other side for a library machine alone, under the switch of drag and drop, and answers
// Open on Mac itself (ADR-0283).
@Suite(.timeLimit(.minutes(1))) struct RunnerOpenedFilesTests {
    struct MacFiles: OpenedMacFiles {
        func version(of file: HandedFile) -> MacFileVersion? { nil }
        func source(of file: HandedFile) throws -> any HostByteSource { throw CocoaError(.fileNoSuchFile) }
        func overwrite(_ file: HandedFile, with staged: String) throws {}
        func open(_ path: String, writing: Bool) throws -> HandedFile { throw CocoaError(.fileNoSuchFile) }
        func create(_ path: String) throws -> HandedFile { throw CocoaError(.fileNoSuchFile) }
        func opensOnMac(_ name: String) -> Bool { name.hasSuffix(".txt") }
        func opensOnMac(at path: String) -> Bool { opensOnMac(path) }
        func show(_ path: String) async throws {}
    }

    struct Store: OpenedFileStore {
        func load(from folder: URL) -> OpenedFileRecords? { nil }
        func save(_ records: OpenedFileRecords, in folder: URL) throws {}
    }

    let engine = FakeEngine()
    let asked = Locked<[String]>([])
    let coordinator: FakeWorkerCoordinator
    let assignment: MachineAssignment
    let runner: VirtualMachineRunner

    init() {
        let world = RunnerWorld(windows: true)
        self.init(spec: world.spec, lock: URL(filePath: "/library/win.osmate/worker.lock"))
    }

    init(spec: VirtualMachineSpec, lock: URL?) {
        assignment = MachineAssignment(spec: spec, lock: lock)
        coordinator = FakeWorkerCoordinator(assignment: assignment)
        let asked = asked
        runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork([]),
            retryDelays: [.milliseconds(1)], timing: RunnerWorld.timing(),
            guestAgents: .success(FakeGuestAgent.packages), screenReader: FakeTextRecognizer(),
            openedFiles: OpenedFiles.Host(
                files: FakeHostFileSystem(), mac: MacFiles(), store: Store(),
                questions: OpenedFileQuestions(
                    mayAsk: { true },
                    openOnMac: { name in
                        asked.withLock { $0.append(name) }
                        return false
                    }, choose: { _, _ in .discard }, savedBeside: { _, _ in }, tell: { _, _ in })))
    }

    static func spec(dragAndDrop: Bool? = nil) -> VirtualMachineSpec {
        var spec = RunnerWorld(windows: true).spec
        spec.dragAndDrop = dragAndDrop
        return spec
    }

    func running(user: String? = "me") async throws -> Task<Void, Never> {
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: .windows)
            guest.session = GuestSessionState(isGraphical: user != nil, user: user)
            guest.home = FakeHome(["home/a.txt": Data("a".utf8)])
        }
        let run = Task { [runner, assignment] in await runner.run(assignment) }
        _ = try await eventually(timeout: .seconds(20)) { await runner.desktopAgentAnswers }
        return run
    }

    func stop(_ run: Task<Void, Never>) async throws {
        engine.machines.last?.finish(with: .stopped)
        try await value(of: run)
    }

    static func call(_ file: GuestFileReference) -> GuestHostCall {
        GuestHostCall(
            id: GuestHostCallID(String(repeating: "0a", count: 16))!, action: .open(file),
            caller: GuestCaller(account: "me", accountID: "1", processID: 1, image: "a", isAdministrator: false))
    }

    static let handed = OpenedFiles.Handed(file: HandedFile(handle: .nullDevice, name: "a.txt"), isWritable: true)

    @Test func theWorkerAnswersOpenOnMac() async throws {
        let run = try await running()
        let answer = await runner.relay(Self.call(.home("a.txt")))
        #expect(answer?.status == .done, "\(String(describing: answer))")
        try await eventually(timeout: .seconds(20)) { asked.value == ["a.txt"] }
        #expect(coordinator.guestCalls.withLock { $0.isEmpty }, "osmatesd has no part in it")
        #expect(await runner.relay(Self.call(.home("a.command")))?.status == .refused)
        try await stop(run)
    }

    @Test func aFileThatIsGoneIsSaidByItsName() async throws {
        let run = try await running()
        let problems = try await runner.openGuestFiles([Self.handed, Self.handed], with: "Word")
        #expect(problems == [FailureReason(OpenedFileError.noLongerThere(name: "a.txt"))], "once")
        try await stop(run)
    }

    @Test func nobodySignedInOpensNothing() async throws {
        let run = try await running(user: nil)
        await #expect(throws: ServiceError.self) {
            _ = try await runner.openGuestFiles([Self.handed], with: "Word")
        }
        #expect(await runner.relay(Self.call(.home("a.txt")))?.status == .refused)
        #expect(asked.value.isEmpty)
        try await stop(run)
    }

    @Test(arguments: [false, true]) func dragAndDropOffOrNoLibraryOpensNothing(_ hasLock: Bool) async throws {
        let test = Self(
            spec: Self.spec(dragAndDrop: hasLock ? false : nil),
            lock: hasLock ? URL(filePath: "/library/win.osmate/worker.lock") : nil)
        let run = try await test.running()
        #expect(!(await test.runner.launchersOpenFiles))
        await #expect(throws: ServiceError.self) {
            _ = try await test.runner.openGuestFiles([Self.handed], with: "Word")
        }
        #expect(await test.runner.relay(Self.call(.home("a.txt")))?.status == .refused)
        #expect(test.asked.value.isEmpty)
        let catalog = FakeLauncherCatalog(answers: [])
        var list = FakeGuestDesktop.apps([])
        list.types = [GuestFileType(name: "txt", apps: [])]
        _ = try await test.runner.launchers(for: list, with: catalog)
        #expect(catalog.types.value == [[]], "its launchers claim no types")
        try await test.stop(run)
    }

    @Test func theLaunchersClaimTheListsTypes() async throws {
        let run = try await running()
        #expect(await runner.launchersOpenFiles)
        let catalog = FakeLauncherCatalog(answers: [])
        var list = FakeGuestDesktop.apps([])
        list.types = [GuestFileType(name: "txt", apps: [])]
        _ = try await runner.launchers(for: list, with: catalog)
        #expect(catalog.types.value == [list.types])
        try await stop(run)
    }
}
