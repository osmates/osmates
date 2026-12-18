import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// A roaming machine's files on real disks (ADR-0260 points 8, 13 and 18): a checkpoint's snapshot read with its holes,
// a received one staged from the bundle's clone, a new bundle made whole, and what a crash at each step leaves.
extension FileMachineStoreTests {
    var roaming: FileRoamingBundleFiles { FileRoamingBundleFiles(store: store) }

    static let chunk = 64 << 10

    func write(_ text: String, to disk: URL, at offset: UInt64) throws {
        let handle = try FileHandle(forWritingTo: disk)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data(text.utf8))
    }

    func allocated(_ file: URL) throws -> Int64 {
        var status = stat()
        guard stat(file.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        return Int64(status.st_blocks) * 512
    }

    @Test func opensACheckpointWithItsHolesAndSmallFiles() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try write("DATA", to: bundle.rootDisk, at: 3 << 20)
        try Data("nvram".utf8).write(to: bundle.variableStore)
        try Data("id".utf8).write(to: bundle.machineIdentifier)
        let record = try await snapshot("Checkpoint 1", of: configuration)

        let opened = try await roaming.open(record.id, of: configuration.id)
        defer { Task { await opened.close() } }

        let size = try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)[.size] as? UInt64
        #expect(opened.disks == [RoamingDiskSize(name: "disk.img", size: try #require(size))])
        let first = try #require(try await opened.read(disk: "disk.img", at: 0, length: Self.chunk))
        #expect(first.prefix(4) == Data("BOOT".utf8))
        let written = try #require(try await opened.read(disk: "disk.img", at: 3 << 20, length: Self.chunk))
        #expect(written.prefix(4) == Data("DATA".utf8))
        #expect(try await opened.read(disk: "disk.img", at: 2 << 20, length: Self.chunk) == nil, "a hole")
        #expect(try await opened.read(disk: "disk.img", at: 64 << 10, length: Self.chunk) == nil, "zeros")
        #expect(opened.files[RoamingFileName.nvram] == Data("nvram".utf8))
        #expect(opened.files[RoamingFileName.machineIdentifier] == Data("id".utf8))
        #expect(opened.files[RoamingFileName.tpmState] == nil)
    }

    @Test func aCheckpointNeedsItsCommittedSnapshot() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        await #expect(throws: StorageError.self) {
            _ = try await roaming.open(UUID(), of: configuration.id)
        }
    }

    // The bundle's disk is the seed: its clone shares its blocks until the move writes what the checkpoint changed.
    @Test func stagesAReceivedSnapshotFromTheBundlesClone() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(
            name: "Checkpoint 2 received", includesMemory: false, origin: .received(sequence: 2), hardware: .test)
        let size = UInt64(4 << 20)

        let staged = try await roaming.stage(
            record.id, of: configuration.id, disks: [RoamingDiskSize(name: "disk.img", size: size)])
        let seed = try #require(try await staged.read(disk: "disk.img", at: 0, length: Self.chunk))
        #expect(seed.prefix(4) == Data("BOOT".utf8))
        #expect(try await staged.read(disk: "disk.img", at: size, length: Self.chunk) == nil, "past its end")
        try await staged.write(Data(repeating: 7, count: Self.chunk), disk: "disk.img", at: 2 << 20)
        try await staged.zero(disk: "disk.img", at: 0, length: Self.chunk)
        try await staged.setFile(RoamingFileName.nvram, Data("nvram".utf8))
        try await staged.setFile(RoamingFileName.clock, Data("clock".utf8))
        try await staged.setFile(RoamingFileName.firmware, Data("firmware".utf8))
        try await staged.setFile(RoamingFileName.tpmState, Data("tpm".utf8))
        try await staged.setFile(RoamingFileName.configuration, Data("{}".utf8))
        try await staged.synchronize()

        let files = bundle.stagedSnapshot(record.id)
        #expect(try await staged.read(disk: "disk.img", at: 0, length: Self.chunk) == nil)
        let written = try await staged.read(disk: "disk.img", at: 2 << 20, length: Self.chunk)
        #expect(written == Data(repeating: 7, count: Self.chunk))
        let disk = try FileManager.default.attributesOfItem(atPath: files.rootDisk.path)
        #expect(disk[.size] as? UInt64 == size)
        #expect(try Data(contentsOf: files.variableStore) == Data("nvram".utf8))
        #expect(try Data(contentsOf: files.realTimeClock) == Data("clock".utf8))
        #expect(try Data(contentsOf: files.firmwareCode) == Data("firmware".utf8))
        #expect(
            try Data(contentsOf: files.tpmState.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName)))
                == Data("tpm".utf8))
        #expect(!FileManager.default.fileExists(atPath: files.url.appending(path: "config.json").path))
        let base = try Data(contentsOf: bundle.rootDisk)
        #expect(base.prefix(4) == Data("BOOT".utf8), "the bundle's disk stays until the revert")

        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id).map(\.id) == [record.id])
    }

    // Only the aligned blocks are punched; the range's ends are written as zeros.
    @Test func zeroesARangeAsHolesAndItsEnds() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "received", includesMemory: false, hardware: .test)
        let staged = try await roaming.stage(
            record.id, of: configuration.id, disks: [RoamingDiskSize(name: "disk.img", size: 8 << 20)])
        try await staged.write(Data(repeating: 1, count: 4 << 20), disk: "disk.img", at: 0)
        try await staged.synchronize()
        let file = store.bundle(for: configuration.id).stagedSnapshot(record.id).rootDisk
        let before = try allocated(file)

        try await staged.zero(disk: "disk.img", at: 100, length: 3 << 20)
        try await staged.synchronize()

        let start = try #require(try await staged.read(disk: "disk.img", at: 0, length: 4096))
        #expect(start.prefix(100) == Data(repeating: 1, count: 100))
        #expect(start.dropFirst(100).allSatisfy { $0 == 0 })
        #expect(try await staged.read(disk: "disk.img", at: 1 << 20, length: 1 << 20) == nil)
        let end = try #require(try await staged.read(disk: "disk.img", at: (3 << 20) + 100 - 4, length: 8))
        #expect(end == Data([0, 0, 0, 0, 1, 1, 1, 1]))
        #expect(try allocated(file) < before - (2 << 20), "the blocks went back to the volume")
    }

    @Test func aDiskTheBundleLacksStartsEmptyAndSparse() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "received", includesMemory: false, hardware: .test)
        let staged = try await roaming.stage(
            record.id, of: configuration.id,
            disks: [
                RoamingDiskSize(name: "disk.img", size: 1 << 20),
                RoamingDiskSize(name: MachineBundle.dataDiskName(2), size: 1 << 30),
            ])
        #expect(try await staged.read(disk: MachineBundle.dataDiskName(2), at: 0, length: Self.chunk) == nil)
        let file = store.bundle(for: configuration.id).stagedSnapshot(record.id).url.appending(
            path: MachineBundle.dataDiskName(2))
        #expect(try allocated(file) < 1 << 20)
        await #expect(throws: StorageError.self) {
            try await staged.write(Data([1]), disk: MachineBundle.dataDiskName(3), at: 0)
        }
    }

    @Test func refusesANameThatIsNotAMachinesDiskOrFile() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "received", includesMemory: false, hardware: .test)
        for name in ["../disk.img", "disk-1.img", "data.img"] {
            await #expect(throws: StorageError.self) {
                _ = try await roaming.stage(
                    record.id, of: configuration.id, disks: [RoamingDiskSize(name: name, size: 1 << 20)])
            }
        }
        #expect(!FileManager.default.fileExists(atPath: bundle.stagedSnapshot(record.id).url.path))
        let staged = try await roaming.stage(
            record.id, of: configuration.id, disks: [RoamingDiskSize(name: "disk.img", size: 1 << 20)])
        await #expect(throws: StorageError.self) {
            try await staged.setFile("ssh/id_ed25519", Data("key".utf8))
        }
    }

    // The machine identifier is the bundle's: the same on every Mac, written in place only when it differs.
    @Test func theMachineIdentifierGoesToTheBundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "received", includesMemory: false, hardware: .test)
        let staged = try await roaming.stage(
            record.id, of: configuration.id, disks: [RoamingDiskSize(name: "disk.img", size: 1 << 20)])

        try await staged.setFile(RoamingFileName.machineIdentifier, Data("travelled".utf8))

        #expect(try Data(contentsOf: bundle.machineIdentifier) == Data("travelled".utf8))
    }

    // A crash before the commit leaves `snapshots/.<uuid>.creating`, which the next osmatesd takes up; the move then
    // starts again from what the store has.
    @Test func aCrashBeforeTheCommitLeavesNothingTheLibraryKeeps() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let record = SnapshotRecord(name: "received", includesMemory: false, hardware: .test)
        let staged = try await roaming.stage(
            record.id, of: configuration.id, disks: [RoamingDiskSize(name: "disk.img", size: 1 << 20)])
        try await staged.write(Data(repeating: 9, count: Self.chunk), disk: "disk.img", at: 0)

        let next = FileMachineStore(library: library, sshConfiguration: root.appending(path: "SSH/config"))
        await next.reclaim(leftBefore: .distantFuture)
        await next.trash.settle()

        #expect(!FileManager.default.fileExists(atPath: bundle.stagedSnapshot(record.id).url.path))
        #expect(try await next.snapshots(of: configuration.id).isEmpty)
        #expect(try Data(contentsOf: bundle.rootDisk).prefix(4) == Data("BOOT".utf8))
    }

    // A move's new bundle: its settings and empty disks, renamed into the library whole.
    @Test func createsANewBundleWhole() async throws {
        var configuration = configuration(name: "roamer")
        configuration.roaming = MachineRoaming(store: "home", roamingID: "r1", mac: nil)
        let disks = [RoamingDiskSize(name: "disk.img", size: 8 << 30)]

        try await roaming.createBundle(configuration, disks: disks, volume: nil)

        let bundle = store.bundle(for: configuration.id)
        #expect(try await store.machines().map(\.id) == [configuration.id])
        #expect(try await store.machines().first?.roaming == configuration.roaming)
        let disk = try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)
        #expect(disk[.size] as? UInt64 == 8 << 30)
        #expect(try allocated(bundle.rootDisk) < 1 << 20)
        #expect(!FileManager.default.fileExists(atPath: store.stagingBundle(for: configuration.id).url.path))
        await #expect(throws: StorageError.self) {
            try await roaming.createBundle(configuration, disks: disks, volume: nil)
        }
    }

    // A crash while it is made leaves `.<identifier>.creating` without a creation record, which the next osmatesd takes
    // up, as it does a creation's that never wrote one.
    @Test func aCrashWhileTheBundleIsMadeLeavesNoMachine() async throws {
        let configuration = configuration(name: "roamer")
        let staging = store.stagingBundle(for: configuration.id)
        try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
        try configuration.encoded().write(to: staging.configuration)

        await store.reclaim(leftBefore: .distantFuture)
        await store.trash.settle()

        #expect(!FileManager.default.fileExists(atPath: staging.url.path))
        #expect(try await store.machines().isEmpty)
        try await roaming.createBundle(
            configuration, disks: [RoamingDiskSize(name: "disk.img", size: 1 << 20)], volume: nil)
        #expect(try await store.machines().map(\.id) == [configuration.id])
    }

    @Test func keepsTheIndexAndTheMarkOfARun() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let index = RoamingIndex(
            device: "aa", epoch: 1, sequence: 3, manifest: "m", chunkSize: Self.chunk,
            disks: [RoamingManifest.Disk(name: "disk.img", size: 1 << 20, chunks: [.zero])])

        #expect(try await roaming.index(of: configuration.id) == nil)
        try await roaming.setIndex(index, of: configuration.id)
        #expect(try await roaming.index(of: configuration.id) == index)
        try Data("not json".utf8).write(to: bundle.roamingIndex)
        #expect(try await roaming.index(of: configuration.id) == nil, "it describes nothing")
        try await roaming.setIndex(nil, of: configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.roamingIndex.path))

        #expect(await !roaming.hasRun(configuration.id))
        try await roaming.setRun(true, of: configuration.id)
        try await roaming.setRun(true, of: configuration.id)
        #expect(await roaming.hasRun(configuration.id))
        try await roaming.setRun(false, of: configuration.id)
        #expect(await !roaming.hasRun(configuration.id))
    }
}
