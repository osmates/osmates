import Foundation
import OSMatesApplication
import OSMatesDomain

// osmatesd alone writes it, whole, beside its other records; not in a bundle's config.json (ADR-0289).
public struct FileTimeLimitStore: TimeLimitStore {
    public let file: URL

    public init(file: URL = Self.defaultFile) {
        self.file = file
    }

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/\(MachineTimeLimit.record)")
    }

    public func load() throws -> TimeLimitCounts {
        try JSONRecordFile(file: file).read(TimeLimitCounts.self) ?? TimeLimitCounts()
    }

    public func save(_ counts: TimeLimitCounts) throws {
        try JSONRecordFile(file: file).write(counts)
    }
}
