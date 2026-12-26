import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesStorage
import OSMatesTesting
import Testing

// ADR-0286 on real files: what a run without saving changes writes goes to its copy, and the machine's own bundle is
// the same byte for byte during the run and after each end.
@Suite(.timeLimit(.minutes(1))) final class WithoutSavingFilesTests {
    let root: URL
    let store: FileMachineStore
    let launcher = FakeWorkerLauncher()
    let library: MachineLibrary

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-without-saving-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = FileMachineStore(
            library: root.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: root.appending(path: "SSH/config"))
        library = .fake(store: store)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func supervisor() -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), workerExit: .milliseconds(200)))
    }

    func machine() async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        let staging = try await store.stage(machine)
        try FileHandle(forWritingTo: staging.rootDisk).truncate(atOffset: 4 << 20)
        try await store.commitStaged(machine.id)
        let bundle = store.bundle(for: machine.id)
        try write("the machine's disk", to: bundle.rootDisk)
        try Data("nvram".utf8).write(to: bundle.variableStore)
        try Data("firmware".utf8).write(to: bundle.firmwareCode)
        return machine
    }

    func write(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
    }

    // Every file of the bundle by its path, with what it holds and when it was written.
    func contents(of machine: MachineConfiguration) throws -> [String: String] {
        let folder = store.bundle(for: machine.id).url
        var found: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let file = folder.appending(path: path)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values.isRegularFile == true else { continue }
            let digest = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
            found[path] = "\(digest) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return found
    }

    enum Ending: CaseIterable { case shutDown, crash, osmatesdRestart }

    @Test(arguments: Ending.allCases) func theMachinesOwnFilesStayAsTheyWere(ending: Ending) async throws {
        let machine = try await machine()
        let before = try contents(of: machine)
        #expect(before.count >= 4)
        let supervisor = supervisor()

        let started = try await supervisor.startMachine(named: "win", options: StartOptions(discardsChanges: true))
        _ = try await supervisor.checkIn(started.id, worker: 8, control: FakeMachineControl())
        try await supervisor.report(.running, detail: nil, for: started.id)
        let copy = store.bundle(for: started.id)
        #expect(try Data(contentsOf: copy.rootDisk).prefix(18) == Data("the machine's disk".utf8))
        try write("ransomware was here", to: copy.rootDisk)
        try write("other", to: copy.variableStore)
        #expect(try contents(of: machine) == before)

        switch ending {
        case .shutDown:
            try await supervisor.report(.stopped, detail: nil, for: started.id)
            launcher.exit(8)
        case .crash: launcher.exit(8)
        case .osmatesdRestart: await self.supervisor().resume()
        }

        try await eventually { !FileManager.default.fileExists(atPath: copy.url.path) }
        #expect(try contents(of: machine) == before)
        #expect(try await store.machines().map(\.id) == [machine.id])
    }

    // With the records, the copy's saves would go into the Mac's files the machine has open (ADR-0283).
    @Test func theCopyHasNoRecordsOfFilesOpenOnTheMac() async throws {
        let machine = try await machine()
        let opened = store.bundle(for: machine.id).openedFiles
        try FileManager.default.createDirectory(at: opened, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: opened.appending(path: "records.json"))
        let before = try contents(of: machine)
        let supervisor = supervisor()

        let started = try await supervisor.startMachine(named: "win", options: StartOptions(discardsChanges: true))

        #expect(!FileManager.default.fileExists(atPath: store.bundle(for: started.id).openedFiles.path))
        #expect(try contents(of: machine) == before)
    }
}
