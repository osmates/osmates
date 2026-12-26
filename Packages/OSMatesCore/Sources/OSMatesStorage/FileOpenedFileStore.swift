import Foundation
import OSMatesApplication
import OSMatesDomain

// The machine's worker alone writes them, in its bundle beside the copies they name (ADR-0283).
public struct FileOpenedFileStore: OpenedFileStore {
    public static let record = "records.json"

    public init() {}

    // Records nobody can read are as good as none: the copies stay, and only their saves end.
    public func load(from folder: URL) -> OpenedFileRecords? {
        try? file(in: folder).read(OpenedFileRecords.self)
    }

    public func save(_ records: OpenedFileRecords, in folder: URL) throws {
        try file(in: folder).write(records)
    }

    private func file(in folder: URL) -> JSONRecordFile {
        JSONRecordFile(file: folder.appending(path: Self.record), folderPermissions: 0o700)
    }
}
