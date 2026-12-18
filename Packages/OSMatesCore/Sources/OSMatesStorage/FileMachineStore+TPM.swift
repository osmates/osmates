import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A bundle's TPM state and its key protector (ADR-0260 points 16 and 17): the files in its tpm folder and its
// snapshots', and the volatile state in its saved memory's machine.plist.
extension FileMachineStore {
    static let largestKeyProtector = 1 << 20

    public func keyProtector(in bundle: MachineBundle) async throws -> Data? {
        try Self.readSmall(bundle.keyProtector, limit: Self.largestKeyProtector)
    }

    public func writeKeyProtector(_ json: Data, in bundle: MachineBundle) async throws {
        try DurableFile.replace(bundle.keyProtector, with: json)
    }

    public func createKeyProtector(_ json: Data, in bundle: MachineBundle) async throws -> Bool {
        try DurableFile.createWhole(json, at: bundle.keyProtector)
    }

    public func replacedKeyProtector(in bundle: MachineBundle) async throws -> Data? {
        try Self.readSmall(bundle.replacedKeyProtector, limit: Self.largestKeyProtector)
    }

    // The first one replaced stays: its keys sealed the oldest snapshots' states.
    public func keepReplacedKeyProtector(_ json: Data, in bundle: MachineBundle) async throws {
        _ = try DurableFile.createWhole(json, at: bundle.replacedKeyProtector)
    }

    public func removeReplacedKeyProtector(in bundle: MachineBundle) async throws {
        try Self.remove(bundle.replacedKeyProtector)
    }

    public func removeKeyProtectors(in bundle: MachineBundle) async throws {
        try Self.remove(bundle.keyProtector)
        try Self.remove(bundle.replacedKeyProtector)
    }

    public func permanentTPMState(in bundle: MachineBundle) async throws -> Data? {
        try Self.readSmall(TPMStatePlaces.permanent(in: bundle.tpmState), limit: TPMStateFile.maximumSize)
    }

    public func tpmFiles(in bundle: MachineBundle) async throws -> TPMFiles {
        var found = TPMFiles(
            hasPermanentState: FileManager.default.fileExists(
                atPath: TPMStatePlaces.permanent(in: bundle.tpmState).path))
        for folder in TPMStatePlaces.folders(of: bundle) {
            for file in TPMStatePlaces.stateFiles(in: folder) {
                guard let data = try Self.readSmall(file, limit: TPMStateFile.maximumSize) else { continue }
                switch TPMStateFile.version(of: data) {
                case 2?: found.hasSealedState = true
                case 1?: found.plain += 1
                default: break
                }
            }
        }
        for plist in TPMStatePlaces.savedStates(of: bundle) {
            guard let data = try? Data(contentsOf: plist),
                let tree = try? PropertyListSerialization.propertyList(from: data, format: nil)
            else { continue }
            let states = TPMStateFile.volatileStates(in: tree)
            found.plain += states.plain
            found.hasSealedState = found.hasSealedState || states.sealed > 0
        }
        return found
    }

    // Each plain file is sealed in its place and each plain volatile state in its machine.plist; a file that isn't a
    // whole earlier state stays as it is, for the start's checks to refuse.
    public func sealPlainTPMState(in bundle: MachineBundle, with seal: TPMSeal) async throws {
        for folder in TPMStatePlaces.folders(of: bundle) {
            for file in TPMStatePlaces.stateFiles(in: folder) {
                guard let data = try Self.readSmall(file, limit: TPMStateFile.maximumSize),
                    TPMStateFile.version(of: data) == 1,
                    let name = TPMStateFile.logicalName(ofFile: file.lastPathComponent),
                    let blob = try? TPMStateFile.plain(data)
                else { continue }
                try TPMStatePlaces.write(TPMStateFile.sealed(blob, named: name, with: seal), to: file)
            }
        }
        for plist in TPMStatePlaces.savedStates(of: bundle) {
            guard let data = try? Data(contentsOf: plist) else { continue }
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let tree = try? PropertyListSerialization.propertyList(from: data, format: &format),
                TPMStateFile.volatileStates(in: tree).plain > 0
            else { continue }
            let sealed = try TPMStateFile.mappingVolatileStates(in: tree) { state in
                guard TPMStateFile.version(of: state) != 2 else { return nil }
                return try TPMStateFile.sealed(state, named: TPMStateFile.volatileName, with: seal)
            }
            try DurableFile.replace(
                plist, with: PropertyListSerialization.data(fromPropertyList: sealed, format: format, options: 0))
        }
    }

    // Each sealed file and volatile state that `old` opens, sealed with `new` in its place; the others stay.
    public func resealTPMState(in bundle: MachineBundle, from old: TPMSeal, to new: TPMSeal) async throws -> Int {
        var resealed = 0
        for folder in TPMStatePlaces.folders(of: bundle) {
            for file in TPMStatePlaces.stateFiles(in: folder) {
                guard let data = try Self.readSmall(file, limit: TPMStateFile.maximumSize),
                    let name = TPMStateFile.logicalName(ofFile: file.lastPathComponent),
                    let blob = try? TPMStateFile.opened(data, named: name, with: old)
                else { continue }
                try TPMStatePlaces.write(TPMStateFile.sealed(blob, named: name, with: new), to: file)
                resealed += 1
            }
        }
        for plist in TPMStatePlaces.savedStates(of: bundle) {
            guard let data = try? Data(contentsOf: plist) else { continue }
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let tree = try? PropertyListSerialization.propertyList(from: data, format: &format) else { continue }
            var opened = 0
            let mapped = try TPMStateFile.mappingVolatileStates(in: tree) { state in
                guard let blob = try? TPMStateFile.opened(state, named: TPMStateFile.volatileName, with: old) else {
                    return nil
                }
                opened += 1
                return try TPMStateFile.sealed(blob, named: TPMStateFile.volatileName, with: new)
            }
            guard opened > 0 else { continue }
            try DurableFile.replace(
                plist, with: PropertyListSerialization.data(fromPropertyList: mapped, format: format, options: 0))
            resealed += opened
        }
        return resealed
    }

    public func removeTPMState(in bundle: MachineBundle, everything: Bool) async throws {
        var gone = [bundle.tpmState]
        if everything {
            gone += TPMStatePlaces.folders(of: bundle).dropFirst() + [bundle.keyProtector, bundle.replacedKeyProtector]
        }
        for item in gone {
            try Self.remove(item)
        }
    }

    private static func remove(_ item: URL) throws {
        guard FileManager.default.fileExists(atPath: item.path) else { return }
        do {
            try FileManager.default.removeItem(at: item)
        } catch {
            throw StorageError.writeFailed(item.path, error.localizedDescription)
        }
    }

    // Nil when there is no such file; at most one byte more than `limit`, which the reader refuses.
    static func readSmall(_ file: URL, limit: Int) throws -> Data? {
        guard let handle = FileHandle(forReadingAtPath: file.path) else {
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            throw StorageError.readFailed(file.path, String(cString: strerror(errno)))
        }
        defer { try? handle.close() }
        do {
            return try handle.read(upToCount: limit + 1) ?? Data()
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    // Opened with the source's seal, or read plain, and sealed with the clone's: the identifier is in the associated
    // data, so every copy is sealed again.
    static func copyTPMState(from source: URL, to destination: URL, _ copy: TPMCopy) throws {
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        for file in TPMStatePlaces.stateFiles(in: source) {
            guard let name = TPMStateFile.logicalName(ofFile: file.lastPathComponent),
                let data = try readSmall(file, limit: TPMStateFile.maximumSize)
            else { continue }
            let blob: Data
            do throws(TPMStateFile.Problem) {
                if TPMStateFile.version(of: data) == 1 {
                    blob = try TPMStateFile.plain(data)
                } else if let seal = copy.source {
                    blob = try TPMStateFile.opened(data, named: name, with: seal)
                } else {
                    throw .unopened
                }
            } catch {
                throw StorageError.readFailed(file.path, error.reason)
            }
            try TPMStatePlaces.write(
                TPMStateFile.sealed(blob, named: name, with: copy.clone),
                to: destination.appending(path: file.lastPathComponent))
        }
    }
}

enum TPMStatePlaces {
    static func permanent(in folder: URL) -> URL {
        folder.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName))
    }

    // The bundle's, then each snapshot's; a spec file's folder alone.
    static func folders(of bundle: MachineBundle) -> [URL] {
        guard bundle.tpmFolder == nil else { return [bundle.tpmState] }
        let snapshots =
            (try? FileManager.default.contentsOfDirectory(at: bundle.snapshots, includingPropertiesForKeys: nil)) ?? []
        return [bundle.tpmState]
            + snapshots.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
            .map { SnapshotFiles(url: $0).tpmState }
    }

    // The saved memory's machine.plist of the suspension and of each memory snapshot.
    static func savedStates(of bundle: MachineBundle) -> [URL] {
        guard bundle.tpmFolder == nil else { return [] }
        let snapshots =
            (try? FileManager.default.contentsOfDirectory(at: bundle.snapshots, includingPropertiesForKeys: nil)) ?? []
        return
            ([bundle.suspension.savedState.machineState]
            + snapshots.filter { !$0.lastPathComponent.hasPrefix(".") }.map {
                SnapshotFiles(url: $0).savedState.machineState
            })
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func stateFiles(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { TPMStateFile.logicalName(ofFile: $0) != nil }.sorted().map { folder.appending(path: $0) }
    }

    // A TPM state file is written as the TPM writes it: `<name>.new`, F_FULLFSYNC, a rename.
    static func write(_ data: Data, to file: URL) throws {
        try DurableFile.replace(file, with: data, through: URL(filePath: file.path + ".new"))
    }
}
