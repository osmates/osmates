import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A roaming machine's files in its bundle (ADR-0260 points 8, 13 and 18). A checkpoint's snapshot is read where it
// is, which nothing writes once committed, its holes found with SEEK_DATA. A received one is staged in
// `snapshots/.<uuid>.creating` as a stopped machine's snapshot is: each disk cloned from the bundle's, then written in
// place, its chunks of zeros punched out. The index and the mark of a run are `roaming/` in the bundle.
public struct FileRoamingBundleFiles: RoamingBundleFiles {
    private let store: FileMachineStore

    public init(store: FileMachineStore) {
        self.store = store
    }

    static let diskNames = ["disk.img"] + FileMachineStore.dataDiskNumbers.map(MachineBundle.dataDiskName)

    static func checkedDisk(_ name: String) throws -> String {
        guard RoamingManifest.Disk.isName(name), diskNames.contains(name) else {
            throw StorageError.readFailed(name, "it is not a disk a machine has")
        }
        return name
    }

    // MARK: - A checkpoint's snapshot

    public func open(_ snapshot: UUID, of machine: VirtualMachineID) async throws -> any OpenedRoamingSnapshot {
        let bundle = store.bundle(for: machine)
        let files = bundle.snapshot(snapshot)
        guard store.exists(files.manifest) else { throw StorageError.noSnapshot(snapshot) }
        var disks: [RoamingDiskSize] = []
        var handles: [String: FileHandle] = [:]
        for name in Self.diskNames {
            let file = files.url.appending(path: name)
            let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                guard errno == ENOENT else {
                    throw StorageError.readFailed(file.path, String(cString: strerror(errno)))
                }
                continue
            }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let status = try DiskImageFile.status(of: descriptor, name: file.path)
            guard status.st_mode & S_IFMT == S_IFREG else { throw StorageError.readFailed(file.path, "not a file") }
            disks.append(RoamingDiskSize(name: name, size: UInt64(max(status.st_size, 0))))
            handles[name] = handle
        }
        guard handles[bundle.rootDisk.lastPathComponent] != nil else {
            throw StorageError.readFailed(files.rootDisk.path, "the snapshot has no disk")
        }
        var small: [String: Data] = [:]
        for (name, file) in Self.smallFiles(of: files) {
            if let data = try Self.readSmall(file) {
                small[name] = data
            }
        }
        if let identifier = try Self.readSmall(bundle.machineIdentifier) {
            small[RoamingFileName.machineIdentifier] = identifier
        }
        return OpenedSnapshot(disks: disks, files: small, handles: handles)
    }

    // The snapshot's own, by logical name; the machine identifier is the bundle's.
    static func smallFiles(of files: SnapshotFiles) -> [String: URL] {
        [
            RoamingFileName.nvram: files.variableStore,
            RoamingFileName.clock: files.realTimeClock,
            RoamingFileName.firmware: files.firmwareCode,
            RoamingFileName.tpmState: files.tpmState.appending(
                path: TPMStateFile.fileName(TPMStateFile.permanentName)),
        ]
    }

    static func readSmall(_ file: URL) throws -> Data? {
        guard let data = try FileMachineStore.readSmall(file, limit: RoamingFileName.largest) else { return nil }
        guard data.count <= RoamingFileName.largest else {
            throw StorageError.readFailed(file.path, "it is larger than a machine's small file")
        }
        return data
    }

    // Unchecked: the handles are only read with pread, which takes its own offset.
    private struct OpenedSnapshot: OpenedRoamingSnapshot, @unchecked Sendable {
        let disks: [RoamingDiskSize]
        let files: [String: Data]
        let handles: [String: FileHandle]

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            guard let handle = handles[disk] else { throw StorageError.readFailed(disk, "it is not opened") }
            return try FileRoamingBundleFiles.data(handle.fileDescriptor, at: offset, length: length, name: disk)
        }

        func close() async {
            for handle in handles.values {
                try? handle.close()
            }
        }
    }

    // nil for a range that holds a hole or zeros (SEEK_DATA finds its first data, ENXIO none to the file's end).
    static func data(_ descriptor: Int32, at offset: UInt64, length: Int, name: String) throws -> Data? {
        let found = lseek(descriptor, off_t(offset), SEEK_DATA)
        if found < 0, errno == ENXIO { return nil }
        if found >= 0, UInt64(found) >= offset + UInt64(length) { return nil }
        let bytes = try FileMachineImageFiles.read(descriptor, at: offset, length: length, name: name)
        return FileMachineImageFiles.isZero(bytes) ? nil : bytes
    }

    // MARK: - A received snapshot

    public func stage(_ snapshot: UUID, of machine: VirtualMachineID, disks: [RoamingDiskSize]) async throws
        -> any StagedRoamingSnapshot
    {
        let bundle = store.bundle(for: machine)
        guard store.exists(bundle.url) else { throw StorageError.noBundle(machine) }
        let staged = bundle.stagedSnapshot(snapshot)
        do {
            try FileManager.default.createDirectory(at: staged.url, withIntermediateDirectories: true)
            for disk in disks {
                let name = try Self.checkedDisk(disk.name)
                let seed = bundle.url.appending(path: name)
                let copy = staged.url.appending(path: name)
                if DiskImageFile.exists(seed) {
                    try DiskImageFile.copy(seed, to: copy)
                    guard truncate(copy.path, off_t(disk.size)) == 0 else {
                        throw StorageError.writeFailed(copy.path, String(cString: strerror(errno)))
                    }
                } else {
                    try DiskImageFile.create(copy, size: disk.size)
                }
            }
        } catch {
            await store.discardStagedSnapshot(snapshot, of: machine)
            throw (error as? StorageError) ?? StorageError.writeFailed(staged.url.path, error.localizedDescription)
        }
        return StagedSnapshot(
            files: staged, bundle: bundle, sizes: Dictionary(uniqueKeysWithValues: disks.map { ($0.name, $0.size) }))
    }

    private struct StagedSnapshot: StagedRoamingSnapshot {
        let files: SnapshotFiles
        let bundle: MachineBundle
        let sizes: [String: UInt64]

        private func disk(_ name: String) throws -> URL {
            guard sizes[name] != nil else { throw StorageError.writeFailed(name, "the checkpoint has no such disk") }
            return files.url.appending(path: name)
        }

        private func opened(_ name: String, _ flags: Int32) throws -> (Int32, URL) {
            let file = try disk(name)
            let descriptor = Darwin.open(file.path, flags | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
            return (descriptor, file)
        }

        func read(disk name: String, at offset: UInt64, length: Int) async throws -> Data? {
            guard let size = sizes[name], offset + UInt64(length) <= size else { return nil }
            let (descriptor, file) = try opened(name, O_RDONLY)
            defer { close(descriptor) }
            return try FileRoamingBundleFiles.data(descriptor, at: offset, length: length, name: file.path)
        }

        func write(_ data: Data, disk name: String, at offset: UInt64) async throws {
            let (descriptor, file) = try opened(name, O_WRONLY)
            defer { close(descriptor) }
            try FileRoamingBundleFiles.write(data, to: descriptor, at: offset, file: file)
        }

        // The aligned blocks punched out, and zeros written at either end where the range cuts a block.
        func zero(disk name: String, at offset: UInt64, length: Int) async throws {
            let (descriptor, file) = try opened(name, O_RDWR)
            defer { close(descriptor) }
            let status = try DiskImageFile.status(of: descriptor, name: file.path)
            let block = UInt64(max(status.st_blksize, 4096))
            let end = offset + UInt64(length)
            let first = (offset + block - 1) / block * block
            let last = end / block * block
            if first < last {
                var hole = fpunchhole_t(
                    fp_flags: 0, reserved: 0, fp_offset: off_t(first), fp_length: off_t(last - first))
                guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else {
                    throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
                }
                for (start, stop) in [(offset, first), (last, end)] where start < stop {
                    try FileRoamingBundleFiles.write(
                        Data(count: Int(stop - start)), to: descriptor, at: start, file: file)
                }
            } else {
                try FileRoamingBundleFiles.write(Data(count: length), to: descriptor, at: offset, file: file)
            }
        }

        // The machine identifier is the bundle's, the same on every Mac; the settings are the caller's to apply.
        func setFile(_ name: String, _ data: Data) async throws {
            let file: URL
            switch name {
            case RoamingFileName.configuration:
                return
            case RoamingFileName.machineIdentifier:
                guard (try? Data(contentsOf: bundle.machineIdentifier)) != data else { return }
                try DurableFile.replace(bundle.machineIdentifier, with: data)
                return
            case RoamingFileName.tpmState:
                file = files.tpmState.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName))
                do {
                    try FileManager.default.createDirectory(at: files.tpmState, withIntermediateDirectories: true)
                } catch {
                    throw StorageError.writeFailed(files.tpmState.path, error.localizedDescription)
                }
            default:
                guard let small = FileRoamingBundleFiles.smallFiles(of: files)[name] else {
                    throw StorageError.writeFailed(name, "it is not a file a machine carries")
                }
                file = small
            }
            do {
                try data.write(to: file, options: .atomic)
            } catch {
                throw StorageError.writeFailed(file.path, error.localizedDescription)
            }
        }

        func synchronize() async throws {
            let entries = (try? FileManager.default.subpathsOfDirectory(atPath: files.url.path)) ?? []
            for entry in entries {
                let file = files.url.appending(path: entry)
                let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { continue }
                defer { close(descriptor) }
                guard fcntl(descriptor, F_FULLFSYNC) != -1 else {
                    throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
                }
            }
            DurableFile.synchronize(files.url)
        }
    }

    static func write(_ data: Data, to descriptor: Int32, at offset: UInt64, file: URL) throws {
        let failure = data.withUnsafeBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return 0 }
            var done = 0
            while done < buffer.count {
                let count = pwrite(descriptor, base + done, buffer.count - done, off_t(offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return errno }
                done += count
            }
            return 0
        }
        guard failure == 0 else {
            if failure == ENOSPC || failure == EDQUOT {
                throw VolumeFilled(volume: (try? FileMachineStore.freeSpace(holding: file).name) ?? file.path)
            }
            throw StorageError.writeFailed(file.path, String(cString: strerror(failure)))
        }
    }

    // MARK: - A new bundle

    // Staged as a creation is, out of backups when the library is, and renamed into its library whole.
    public func createBundle(_ configuration: MachineConfiguration, disks: [RoamingDiskSize], volume: String?)
        async throws
    {
        let target = try store.folders.library(on: volume, making: true)
        if target == store.library {
            try store.makeStartupLibrary()
        }
        store.folders.place(configuration.id, in: target)
        let bundle = store.bundle(for: configuration.id)
        let staging = store.stagingBundle(for: configuration.id)
        guard !DiskImageFile.exists(bundle.url) else { throw StorageError.bundleExists(bundle.url.path) }
        guard !store.exists(staging.creationRecord) else { throw StorageError.bundleExists(staging.url.path) }
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: false)
            if !store.backsUpMachines() {
                try FileMachineStore.setExcludedFromBackup(true, staging.url)
            }
            for disk in disks {
                try DiskImageFile.create(staging.url.appending(path: try Self.checkedDisk(disk.name)), size: disk.size)
            }
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
            try FileManager.default.moveItem(at: staging.url, to: bundle.url)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            store.folders.forget(configuration.id)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
    }

    // MARK: - Index and run

    public func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
        let file = store.bundle(for: machine).roamingIndex
        guard let data = try FileMachineStore.readSmall(file, limit: Self.largestIndex) else { return nil }
        // An index that doesn't read describes nothing: the next move hashes the disks instead.
        return try? JSONDecoder().decode(RoamingIndex.self, from: data)
    }

    // Chunk IDs of 32 bytes for 4 MiB chunks of disks up to 2 TiB, in JSON's base64, with room to spare.
    static let largestIndex = 64 << 20

    public func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        let file = store.bundle(for: machine).roamingIndex
        guard let index else {
            try Self.remove(file)
            return
        }
        try Self.makeFolder(of: file)
        try DurableFile.replace(file, with: try JSONEncoder().encode(index))
    }

    public func hasRun(_ machine: VirtualMachineID) async -> Bool {
        DiskImageFile.exists(store.bundle(for: machine).roamingRun)
    }

    public func setRun(_ ran: Bool, of machine: VirtualMachineID) async throws {
        let file = store.bundle(for: machine).roamingRun
        guard ran else {
            try Self.remove(file)
            return
        }
        guard !DiskImageFile.exists(file) else { return }
        try Self.makeFolder(of: file)
        _ = try DurableFile.createWhole(Data(), at: file)
    }

    private static func makeFolder(of file: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    private static func remove(_ file: URL) throws {
        guard unlink(file.path) == 0 || errno == ENOENT else {
            throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
        }
        DurableFile.synchronize(file.deletingLastPathComponent())
    }
}
