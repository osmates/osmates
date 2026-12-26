import Foundation

// The person's own files in a machine, which a device lists, sends and gets (ADR-0276).
public enum HomeFolder: String, Codable, Hashable, Sendable, CaseIterable {
    case downloads, desktop, documents, home
}

// A folder or a file below one of the person's folders, which the agent keeps within their home.
public struct HomePlace: Codable, Hashable, Sendable {
    public static let maximumPath = 4096

    // The account whose home it is, which the host names.
    public var user: String
    public var folder: HomeFolder
    // From `folder`, with `/` between its parts whatever the guest's system; empty for the folder itself.
    public var path: String

    public init(user: String, folder: HomeFolder, path: String = "") {
        self.user = user
        self.folder = folder
        self.path = path
    }

    func validate() throws {
        guard !user.isEmpty, user.utf8.count <= 256, !GuestText.hasControlCharacters(user) else {
            throw GuestRequestError.invalidPath(user)
        }
        guard Self.isPath(path) else { throw GuestRequestError.invalidPath(path) }
    }

    public static func isPath(_ path: String) -> Bool {
        path.utf8.count <= maximumPath && !path.unicodeScalars.contains("\0")
    }
}

public struct HomeFile: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case folder, file, link
    }

    public static let maximumName = 1024

    public var name: String
    public var kind: Kind
    public var size: UInt64?
    public var modified: Date?

    public init(name: String, kind: Kind, size: UInt64? = nil, modified: Date? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
    }
}

public struct HomeFilePage: Codable, Hashable, Sendable {
    // Folders come first, then everything else, each by name.
    public struct Mark: Codable, Hashable, Sendable {
        public var isFolder: Bool
        public var name: String

        public init(isFolder: Bool, name: String) {
            self.isFolder = isFolder
            self.name = name
        }

        public init(_ file: HomeFile) {
            self.init(isFolder: file.kind == .folder, name: file.name)
        }
    }

    public var items: [HomeFile]
    public var hasMore: Bool

    public init(items: [HomeFile], hasMore: Bool = false) {
        self.items = items
        self.hasMore = hasMore
    }
}

public struct HomeFileChunk: Codable, Hashable, Sendable {
    public var data: Data
    public var size: UInt64
    // Changes when the file does.
    public var version: String

    public init(data: Data, size: UInt64, version: String) {
        self.data = data
        self.size = size
        self.version = version
    }
}

public enum HomeFileRequest: Codable, Hashable, Sendable {
    public static let maximumPage = 200
    public static let maximumChunk = 512 * 1024
    public static let uploadLength = 32

    case list(HomePlace, limit: Int, after: HomeFilePage.Mark?)
    // Refused as `changed` when the file isn't the `version` any more.
    case read(HomePlace, offset: UInt64, length: Int, version: String?)
    // Into a hidden file of the folder, which `finish` gives its name. `begins` makes it.
    case write(HomePlace, upload: String, offset: UInt64, data: Data, begins: Bool, size: UInt64?)
    case finish(HomePlace, upload: String, name: String)
    case discard(HomePlace, upload: String)

    public var place: HomePlace {
        switch self {
        case .list(let place, _, _), .read(let place, _, _, _), .write(let place, _, _, _, _, _),
            .finish(let place, _, _), .discard(let place, _):
            place
        }
    }

    public var isWrite: Bool {
        switch self {
        case .list, .read: false
        case .write, .finish, .discard: true
        }
    }

    func validate() throws {
        try place.validate()
        switch self {
        case .list(_, let limit, let mark):
            guard (1...Self.maximumPage).contains(limit) else { throw GuestRequestError.invalidReadLength(limit) }
            if let mark, mark.name.isEmpty || mark.name.utf8.count > HomeFile.maximumName {
                throw GuestRequestError.invalidPath(mark.name)
            }
        case .read(_, _, let length, _):
            guard (1...Self.maximumChunk).contains(length) else { throw GuestRequestError.invalidReadLength(length) }
        case .write(_, let upload, let offset, let data, _, _):
            try Self.check(upload)
            guard data.count <= Self.maximumChunk else { throw GuestRequestError.chunkTooLarge(data.count) }
            guard !offset.addingReportingOverflow(UInt64(data.count)).overflow else {
                throw GuestRequestError.invalidOffset(offset)
            }
        case .finish(_, let upload, let name):
            try Self.check(upload)
            guard !name.isEmpty, name.utf8.count <= HomeFile.maximumName else {
                throw GuestRequestError.invalidPath(name)
            }
        case .discard(_, let upload):
            try Self.check(upload)
        }
    }

    static func check(_ upload: String) throws {
        guard upload.isASCIIHex(count: uploadLength, allowingUppercase: false) else {
            throw GuestRequestError.invalidProcess(upload)
        }
    }
}

public enum HomeFileRefusal: String, Error, Codable, Hashable, Sendable, CaseIterable {
    case notSignedIn, noSuchFile, outsideHome, noSpace, denied, badName, changed
}

public enum HomeFileReply: Codable, Hashable, Sendable {
    case page(HomeFilePage)
    case chunk(HomeFileChunk)
    case file(HomeFile)
    case done
    case refused(HomeFileRefusal)
}
