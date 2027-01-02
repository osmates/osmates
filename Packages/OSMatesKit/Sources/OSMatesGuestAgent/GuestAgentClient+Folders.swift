import Foundation
import OSMatesDomain

// folder/list, describe, make, remove and move (ADR-0032).
extension GuestAgentClient {
    public func folders(_ request: GuestFolderRequest) async throws -> GuestFolderReply {
        switch request {
        case .list(let path, let depth, let limit):
            let answer: RefusableAnswer<FolderListReply> = try await channel.call(
                "folder/list", FolderListParams(path: path, depth: depth, limit: limit))
            guard case .result(let reply) = answer else { return try refusal(answer) }
            guard reply.items.count <= limit else {
                throw channel.violation("The agent listed \(reply.items.count) files where it was asked for \(limit).")
            }
            return .listing(
                GuestFolderListing(
                    items: try reply.items.map { try entry($0, below: path, depth: depth) }, hasMore: reply.more))
        case .describe(let path):
            let answer: RefusableAnswer<FolderEntry> = try await channel.call(
                "folder/describe", FolderPathParams(path: path))
            guard case .result(let reply) = answer else { return try refusal(answer) }
            let name = GuestFile.lastComponent(of: path)
            return .entry(try entry(reply, name: name.isEmpty ? path : name, path: path))
        case .makeFolder(let path, let mode, let owner):
            return try done(
                try await channel.call("folder/make", FolderMakeParams(path: path, mode: mode, owner: owner)))
        case .remove(let path, let recursive):
            return try done(
                try await channel.call(
                    "folder/remove", FolderRemoveParams(path: path, recursive: recursive),
                    timeout: GuestRequest.digestDeadline))
        case .move(let from, let to):
            return try done(try await channel.call("folder/move", FolderMoveParams(from: from, to: to)))
        }
    }

    private func done(_ answer: RefusableAnswer<FolderDone>) throws -> GuestFolderReply {
        guard case .result = answer else { return try refusal(answer) }
        return .done
    }

    private func refusal<Reply>(_ answer: RefusableAnswer<Reply>) throws -> GuestFolderReply {
        guard case .refused(let word) = answer, let refusal = GuestFolderRefusal(rawValue: word) else {
            throw channel.violation("The agent refused a folder in a word the host does not know.")
        }
        return .refused(refusal)
    }

    // The agent names an entry from the folder it listed, so none can be outside it. By scalar, since a separator
    // before a combining mark is no character of its own.
    private func entry(_ entry: FolderEntry, below folder: String, depth: Int) throws -> GuestFileEntry {
        let names = entry.path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let windows = GuestFile.isWindowsPath(folder)
        guard let name = names.last, names.count <= depth, entry.path.utf8.count <= GuestFileEntry.maximumPath,
            names.allSatisfy({ name in
                !name.isEmpty && name != "." && name != ".."
                    && !name.unicodeScalars.contains { $0 == "\0" || (windows && $0 == "\\") }
            })
        else { throw channel.violation("The agent named a file \(GuestText.quoted(entry.path)).") }
        let path = names.reduce(folder) { GuestFile.appending($1, to: $0) }
        return try self.entry(entry, name: name, path: path)
    }

    private func entry(_ entry: FolderEntry, name: String, path: String) throws -> GuestFileEntry {
        guard let kind = GuestFileKind(rawValue: entry.kind), entry.mode ?? 0 <= 0o7777 else {
            throw channel.violation("The agent described a file as nothing the host knows.")
        }
        return GuestFileEntry(
            name: name, path: path, kind: kind, size: entry.size, mode: entry.mode, owner: entry.owner,
            group: entry.group, modified: Self.date(entry.modified))
    }
}

private struct FolderPathParams: Encodable {
    var path: String
}

private struct FolderListParams: Encodable {
    var path: String
    var depth: Int
    var limit: Int
}

private struct FolderMakeParams: Encodable {
    var path: String
    var mode: UInt16?
    var owner: String?
}

private struct FolderRemoveParams: Encodable {
    var path: String
    var recursive: Bool
}

private struct FolderMoveParams: Encodable {
    var from: String
    var to: String
}

private struct FolderEntry: Decodable, Sendable {
    var path: String
    var kind: String
    var size: UInt64
    var mode: UInt32?
    var owner: UInt32?
    var group: UInt32?
    var modified: Int64?
}

private struct FolderListReply: Decodable, Sendable {
    var items: [FolderEntry]
    var more: Bool
}

private struct FolderDone: Decodable, Sendable {}
