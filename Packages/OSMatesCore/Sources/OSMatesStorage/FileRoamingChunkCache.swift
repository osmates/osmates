import Foundation
import OSMatesApplication
import OSMatesDomain

// In osmatesd's caches, which the system may empty and Time Machine leaves out: a move fetches from the store what is
// gone (ADR-0260 point 8). A folder for each roamingID, a file for each chunk, named by its ID.
public struct FileRoamingChunkCache: RoamingChunkCache {
    public let folder: URL

    public init(folder: URL = URL.cachesDirectory.appending(path: "OSMates/Roaming", directoryHint: .isDirectory)) {
        self.folder = folder
    }

    public func held(of roamingID: String) throws -> [ChunkID: Int] {
        let machine = try self.machine(roamingID)
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: machine, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return [:]
        } catch {
            throw StorageError.readFailed(machine.path, error.localizedDescription)
        }
        var held: [ChunkID: Int] = [:]
        for file in files {
            guard let id = ChunkID(hex: file.lastPathComponent),
                let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { continue }
            held[id] = size
        }
        return held
    }

    public func chunk(_ id: ChunkID, of roamingID: String, limit: Int) throws -> Data? {
        let file = try machine(roamingID).appending(path: id.description)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit else { return nil }
        do {
            return try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    public func keep(_ object: Data, as id: ChunkID, of roamingID: String) throws {
        let machine = try self.machine(roamingID)
        let file = machine.appending(path: id.description)
        do {
            try FileManager.default.createDirectory(at: machine, withIntermediateDirectories: true)
            try object.write(to: file, options: .atomic)
        } catch {
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    public func discard(_ ids: Set<ChunkID>, of roamingID: String) throws {
        let machine = try self.machine(roamingID)
        for id in ids {
            try remove(machine.appending(path: id.description))
        }
    }

    public func discardAll(of roamingID: String) throws {
        try remove(try machine(roamingID))
    }

    public func volume() throws -> LibraryVolume {
        do {
            return try FileMachineStore.volume(holding: folder)
        } catch {
            throw StorageError.readFailed(folder.path, error.localizedDescription)
        }
    }

    private func machine(_ roamingID: String) throws -> URL {
        guard RoamingIDs.isID(roamingID) else { throw StorageError.writeFailed(roamingID, "not a roamingID") }
        return folder.appending(path: roamingID, directoryHint: .isDirectory)
    }

    private func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return
        } catch {
            throw StorageError.writeFailed(url.path, error.localizedDescription)
        }
    }
}
