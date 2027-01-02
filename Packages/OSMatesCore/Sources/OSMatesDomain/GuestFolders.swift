import Foundation

// Any folder of the guest, for a program that works in the machine. A person's own files go by `HomeFileRequest`.
public enum GuestFolderRequest: Codable, Hashable, Sendable {
    public static let depths = 1...8
    public static let maximumItems = 1000

    // By path, each folder's entries after it. Depth 1 is the folder alone, and a link leads into no other folder.
    case list(path: String, depth: Int = 1, limit: Int)
    // What a link leads to, or the link itself when that is nowhere.
    case describe(path: String)
    // With the parents it needs, which get the system's mode; the owner is every new folder's. One there already stays as
    // it is.
    case makeFolder(path: String, mode: UInt16? = nil, owner: String? = nil)
    // Without `recursive`, a folder only when it is empty. A link goes itself, and the root is refused.
    case remove(path: String, recursive: Bool)
    // Within one file system; a file there is replaced in one step.
    case move(from: String, to: String)

    public var path: String {
        switch self {
        case .list(let path, _, _), .describe(let path), .makeFolder(let path, _, _), .remove(let path, _),
            .move(let path, _):
            path
        }
    }

    public var isWrite: Bool {
        switch self {
        case .list, .describe: false
        case .makeFolder, .remove, .move: true
        }
    }

    func validate() throws {
        try GuestFile.validate(path: path)
        switch self {
        case .list(_, let depth, let limit):
            guard Self.depths.contains(depth) else { throw GuestRequestError.invalidDepth(depth) }
            guard (1...Self.maximumItems).contains(limit) else { throw GuestRequestError.invalidListLimit(limit) }
        case .describe, .remove: break
        case .makeFolder(_, let mode, let owner):
            if let mode, mode > 0o7777 { throw GuestRequestError.invalidMode(mode) }
            if let owner {
                guard !owner.isEmpty else { throw GuestRequestError.emptyUser }
                guard !owner.contains("\0") else { throw GuestRequestError.nulCharacter(owner) }
            }
        case .move(_, let to): try GuestFile.validate(path: to)
        }
    }
}

public struct GuestFileEntry: Codable, Hashable, Sendable {
    public static let maximumPath = 32 * 1024

    public var name: String
    public var path: String
    public var kind: GuestFileKind
    public var size: UInt64
    // The permission bits, such as 0o755. Windows has neither these nor the ids.
    public var mode: UInt32?
    public var owner: UInt32?
    public var group: UInt32?
    public var modified: Date?

    public init(
        name: String, path: String, kind: GuestFileKind, size: UInt64, mode: UInt32? = nil, owner: UInt32? = nil,
        group: UInt32? = nil, modified: Date? = nil
    ) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.mode = mode
        self.owner = owner
        self.group = group
        self.modified = modified
    }
}

public struct GuestFolderListing: Codable, Hashable, Sendable {
    public var items: [GuestFileEntry]
    // Also below the limit, when longer paths fill the agent's answer.
    public var hasMore: Bool

    public init(items: [GuestFileEntry], hasMore: Bool = false) {
        self.items = items
        self.hasMore = hasMore
    }
}

public enum GuestFolderRefusal: String, Error, Codable, Hashable, Sendable, CaseIterable {
    case noSuchFile, denied, notAFolder, isAFolder, notEmpty, noSpace, badName
}

public enum GuestFolderReply: Codable, Hashable, Sendable {
    case listing(GuestFolderListing)
    case entry(GuestFileEntry)
    case done
    case refused(GuestFolderRefusal)
}
