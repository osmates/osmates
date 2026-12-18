import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes it, whole, outside any bundle, in a folder named by this Mac's device ID (ADR-0260 point 6).
public struct FileRoamingRecordStore: RoamingRecordStore {
    struct Record: Codable {
        var stores: [RoamingStoreState]
    }

    public let folder: URL

    public init(folder: URL = URL.applicationSupportDirectory.appending(path: "OSMates/Roaming")) {
        self.folder = folder
    }

    public func stores(device: String) throws -> [RoamingStoreState] {
        try file(device).read(Record.self)?.stores ?? []
    }

    public func save(_ stores: [RoamingStoreState], device: String) throws {
        try file(device).write(Record(stores: stores))
    }

    private func file(_ device: String) throws -> JSONRecordFile {
        guard RoamingIDs.isID(device) else { throw StorageError.writeFailed(device, "not a device ID") }
        return JSONRecordFile(file: folder.appending(path: "\(device)/stores.json"))
    }
}
