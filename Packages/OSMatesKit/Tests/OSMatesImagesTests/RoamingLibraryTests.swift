import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesImages

// Two Macs, each with its machine library on disk, its supervisor and its keychain, over one bucket in the test
// process: a Windows machine's enable, checkpoint and park, its move to the other Mac with its sealed TPM, a forced move
// back, the Mac that slept finding its copy a fork, a checkpoint at shutdown and history (ADR-0260 points 8 to 12, 16
// and 25).
@Suite(.timeLimit(.minutes(1))) final class RoamingLibraryTests {
    typealias Mac = RoamingTests.Mac

    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-roaming-library-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // One Mac's library, the supervisor over it and its roaming, whose bundles are the library's.
    struct Place {
        let store: FileMachineStore
        let library: MachineLibrary
        let supervisor: VirtualMachineSupervisor
        let mac: Mac

        var roaming: Roaming { mac.roaming }

        func machine(_ name: String) async throws -> MachineConfiguration {
            try await library.machine(named: name)
        }

        func bundle(_ name: String) async throws -> MachineBundle {
            store.bundle(for: try await machine(name).id)
        }
    }

    func place(_ name: String, keptCheckpoints: Int = 7) async -> Place {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        let store = FileMachineStore(
            library: folder.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: folder.appending(path: "SSH/config"))
        let keys = FakeDeviceKeyStore()
        let library = MachineLibrary.fake(store: store, deviceKeys: keys)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let mac = Mac(
            name, keptCheckpoints: keptCheckpoints, keys: keys,
            bundles: LibraryRoamingBundles(
                supervisor: supervisor, files: FileRoamingBundleFiles(store: store), libtpmsProfile: "default-v1"))
        await supervisor.followRoaming(with: mac.roaming)
        return Place(store: store, library: library, supervisor: supervisor, mac: mac)
    }

    static let chunk = RoamingMachineTests.chunk
    static let blob = Data("libtpms permanent state".utf8)

    // A Windows machine on the engine, its disk 16 chunks with two written, and a TPM state an earlier build left plain.
    func windows(_ name: String, on place: Place) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        let staging = try await place.store.stage(machine)
        try FileHandle(forWritingTo: staging.rootDisk).truncate(atOffset: UInt64(16 * Self.chunk))
        try await place.store.commitStaged(machine.id)
        let bundle = place.store.bundle(for: machine.id)
        try write(Data(repeating: 1, count: Self.chunk), to: bundle.rootDisk, at: 0)
        try write(Data(repeating: 2, count: Self.chunk), to: bundle.rootDisk, at: UInt64(5 * Self.chunk))
        try Data("nvram".utf8).write(to: bundle.variableStore)
        try Data("firmware".utf8).write(to: bundle.firmwareCode)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try TPMStateFile.plainFile(Self.blob).write(to: Self.tpmFile(bundle))
        return machine
    }

    static func tpmFile(_ bundle: MachineBundle) -> URL {
        bundle.tpmState.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName))
    }

    func write(_ data: Data, to file: URL, at offset: UInt64) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: data)
    }

    // The TPM's state as this Mac's key protector opens it, nil when either is missing or doesn't open.
    static func openedState(in bundle: MachineBundle, of id: VirtualMachineID, by mac: Mac) throws -> Data? {
        guard let json = try? Data(contentsOf: bundle.keyProtector),
            let state = try? Data(contentsOf: tpmFile(bundle))
        else { return nil }
        let device = try mac.device
        let keys = try KeyProtector(json: json).keys(kid: device.recipient.kid, key: device.agreementKey)
        return try? TPMStateFile.opened(
            state, named: TPMStateFile.permanentName, with: TPMSeal(keys.newest, machine: id))
    }

    static func problem(_ body: () async throws -> some Any) async -> RoamingProblem? {
        await RoamingMachineTests.problem(body)
    }

    static func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    // Roaming's gate, with a start held after it noted its run until `release`, where the start's awaits before its
    // record can leave it.
    final class HeldStart: RoamingRuns {
        let roaming: Roaming
        let reached = Mutex(false)
        private let released: AsyncStream<Void>
        private let releasing: AsyncStream<Void>.Continuation

        init(_ roaming: Roaming) {
            self.roaming = roaming
            (released, releasing) = AsyncStream.makeStream()
        }

        func release() {
            releasing.finish()
        }

        func allowStart(_ machine: MachineConfiguration) async throws {
            try await roaming.allowStart(machine)
        }

        func noteRun(of machine: MachineConfiguration) async throws {
            try await roaming.noteRun(of: machine)
            reached.withLock { $0 = true }
            for await _ in released {}
        }

        func kept(_ machine: MachineConfiguration) async -> RoamingMachineStatus? {
            await roaming.kept(machine)
        }
    }

    func held(_ place: Place, starting name: String) async throws -> (HeldStart, Task<VirtualMachineStatus, any Error>)
    {
        let held = HeldStart(place.roaming)
        await place.supervisor.followRoaming(with: held)
        let start = Task { try await place.supervisor.startMachine(named: name) }
        try await Self.eventually { held.reached.withLock { $0 } }
        return (held, start)
    }

    @Test func aWindowsMachineMovesWithItsSealedTPMAndItsParkedCopyIsRefused() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        let fake = try await RoamingMachineTests.store(a.mac, b.mac)
        let machine = try await windows("win", on: a)
        let aBundle = a.store.bundle(for: machine.id)

        let enabled = try await a.mac.enable("win")

        #expect(enabled.place == .thisMac && enabled.sequence == 1)
        #expect(try TPMStateFile.version(of: Data(contentsOf: Self.tpmFile(aBundle))) == 2, "sealed before it went")
        #expect(try Self.openedState(in: aBundle, of: machine.id, by: a.mac) == Self.blob)
        #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
        try await a.roaming.noteRun(of: try await a.machine("win"))
        try write(Data(repeating: 3, count: Self.chunk), to: aBundle.rootDisk, at: UInt64(9 * Self.chunk))

        let parked = try await a.mac.park("win")

        #expect(parked.place == .parked && parked.sequence == 3)
        #expect(!FileManager.default.fileExists(atPath: aBundle.tpmState.path))
        #expect(!FileManager.default.fileExists(atPath: aBundle.keyProtector.path))
        let left = try await a.machine("win")
        #expect(left.roaming?.mac == nil && left.sealedTPM == true)
        let snapshots = try await a.library.snapshots(of: left).map(\.origin)
        #expect(snapshots == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])
        await #expect(throws: ServiceError.roaming(.parked(machine: "win"))) {
            _ = try await a.supervisor.createSnapshot(of: "win", named: nil, includingMemory: false, force: false)
        }
        await #expect(throws: ServiceError.roaming(.parked(machine: "win"))) {
            _ = try await a.supervisor.startMachine(named: "win")
        }

        let moved = try await b.mac.moveHere(enabled.roamingID)

        #expect(moved.place == .thisMac && moved.sequence == 4 && moved.machine == "win")
        let arrived = try await b.machine("win")
        let bBundle = b.store.bundle(for: machine.id)
        let bMe = try b.mac.me
        #expect(arrived.id == machine.id && arrived.roaming?.mac == bMe && arrived.sealedTPM == true)
        #expect(arrived.generation != nil && arrived.generation?.value != left.generation?.value)
        #expect(try Data(contentsOf: bBundle.rootDisk) == Data(contentsOf: aBundle.rootDisk))
        #expect(try Data(contentsOf: bBundle.variableStore) == Data("nvram".utf8))
        #expect(try Data(contentsOf: bBundle.firmwareCode) == Data("firmware".utf8))
        #expect(try Self.openedState(in: bBundle, of: machine.id, by: b.mac) == Self.blob)
        #expect(try await b.library.snapshots(of: arrived).map(\.origin) == [.received(sequence: 2)])
        #expect(!FileManager.default.fileExists(atPath: bBundle.roamingRun.path), "the received state is its index's")
        try await b.roaming.allowStart(arrived)
        let kept = try #require(await b.roaming.kept(arrived))
        #expect(kept.place == .thisMac && kept.sequence == 4 && kept.macName == "Air")
        #expect(await a.roaming.kept(left)?.place == .parked, "as A last read it")
        #expect(try await a.mac.status().map(\.place) == [.anotherMac])
        let seen = try #require(await a.roaming.kept(left))
        #expect(seen.place == .anotherMac && seen.macName == "Air" && seen.sequence == 4)
        #expect(try RoamingMachineTests.pointer(fake, enabled.roamingID).mac == (try b.mac.me))
    }

    @Test func aForcedMoveTakesTheMachineBackAndTheMacThatSleptFindsAFork() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        _ = try await RoamingMachineTests.store(a.mac, b.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.park("win")
        let moved = try await b.mac.moveHere(roamingID)
        await b.roaming.historiesEnded()
        let bMac = try b.mac.me

        let forced = try await a.mac.moveHere(
            roamingID, force: RoamingPointer.Force(mac: bMac, sequence: try #require(moved.sequence)))

        #expect(forced.place == .thisMac && forced.sequence == 5)
        let back = try await a.machine("win")
        #expect(back.roaming?.mac == (try a.mac.me))
        let aBundle = a.store.bundle(for: machine.id)
        #expect(try Self.openedState(in: aBundle, of: machine.id, by: a.mac) == Self.blob)
        let origins = try await a.library.snapshots(of: back).map(\.origin)
        #expect(origins == [.checkpoint(sequence: 1), .checkpoint(sequence: 2), .received(sequence: 2)], "\(origins)")
        try await a.roaming.allowStart(back)

        let woke = try await b.machine("win")
        try await b.roaming.noteRun(of: woke)
        let movedAway = await Self.problem { try await b.mac.checkpoint("win") }
        #expect(movedAway == .movedAway(store: "home", machine: "win", to: "Studio"))
        let run = b.store.bundle(for: machine.id).roamingRun
        #expect(FileManager.default.fileExists(atPath: run.path), "its index no longer describes its disks")
        let refused = await Self.problem { try await b.supervisor.startMachine(named: "win") }
        #expect(refused == .movedAway(store: "home", machine: "win", to: nil))
        #expect(try await b.mac.status().map(\.place) == [.fork])
        #expect(await b.roaming.kept(woke)?.place == .fork)
    }

    // A park that begins while a start is between its gate and its run refuses before it writes anything (ADR-0260
    // point 12).
    @Test func aParkRacingAStartLeavesThePointerNamingTheMacThatRunsIt() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let (held, start) = try await held(a, starting: "win")
        let ended = Mutex(false)

        let park = Task {
            defer { ended.withLock { $0 = true } }
            return try await a.mac.park("win")
        }
        try await Self.eventually {
            ended.withLock { $0 } || (try? RoamingMachineTests.pointer(fake, roamingID).sequence) == 3
        }
        held.release()

        _ = try await start.value
        let parked = await park.result
        #expect(throws: ServiceError.invalidInput("Shut down win before parking it.")) { try parked.get() }
        #expect(try RoamingMachineTests.pointer(fake, roamingID).mac == (try a.mac.me))
        #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
    }

    // A checkpoint taken while a start is between its note and its run leaves the mark: the run changes the disks the
    // checkpoint's index describes (ADR-0260 point 18).
    @Test func aCheckpointRacingAStartKeepsTheMarkOfItsRun() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        _ = try await a.mac.enable("win")
        await a.roaming.historiesEnded()
        let run = a.store.bundle(for: machine.id).roamingRun
        #expect(!FileManager.default.fileExists(atPath: run.path))
        let (held, start) = try await held(a, starting: "win")

        _ = try await a.mac.checkpoint("win")

        held.release()
        _ = try await start.value
        #expect(FileManager.default.fileExists(atPath: run.path))
    }

    // A move that fails before its commit takes away the bundle it made, so that no empty parked machine stays.
    @Test func aMoveThatFailsTakesAwayTheBundleItMade() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        let fake = try await RoamingMachineTests.store(a.mac, b.mac)
        _ = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.park("win")
        for key in RoamingMachineTests.objects(fake, "chunks") {
            fake.delete(at: key)
        }

        _ = await Self.problem { try await b.mac.moveHere(roamingID) }

        #expect(try await b.library.machines().isEmpty)
        #expect(try RoamingMachineTests.pointer(fake, roamingID).mac == nil, "parked again")
    }

    @Test func aShutdownTakesACheckpointAndAForcedTurnOffNone() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let following = Task { await a.roaming.followRuns() }
        defer { following.cancel() }
        func state(_ state: VirtualMachineState, _ detail: String?, _ sequence: UInt64) {
            a.roaming.note(
                VirtualMachineEvent(
                    sequence: sequence, machine: machine.id, name: "win", kind: .state(state, detail: detail)))
        }

        state(.running, nil, 1)
        state(.stopped, "Turned off by force.", 2)
        state(.running, nil, 3)
        state(.stopped, nil, 4)

        try await Self.eventually { (try? RoamingMachineTests.pointer(fake, roamingID).sequence) == 2 }
        #expect(try await a.library.snapshots(of: try await a.machine("win")).count == 2)
        a.mac.settings.setCheckpointsAtShutdown(false)
        state(.running, nil, 5)
        state(.stopped, nil, 6)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try RoamingMachineTests.pointer(fake, roamingID).sequence == 2)
    }

    @Test func historyKeepsTheNewestCheckpointsOfARealDisk() async throws {
        let a = await place("Studio", keptCheckpoints: 2)
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let bundle = a.store.bundle(for: machine.id)
        _ = try await a.mac.enable("win")
        for fill: UInt8 in [4, 5, 6] {
            await a.roaming.historiesEnded()
            try write(Data(repeating: fill, count: Self.chunk), to: bundle.rootDisk, at: 0)
            _ = try await a.mac.checkpoint("win")
        }
        await a.roaming.historiesEnded()

        #expect(RoamingMachineTests.objects(fake, "manifests").count == 2)
        #expect(RoamingMachineTests.objects(fake, "chunks").count == 3, "chunk 5 and the last two fills")
    }
}
