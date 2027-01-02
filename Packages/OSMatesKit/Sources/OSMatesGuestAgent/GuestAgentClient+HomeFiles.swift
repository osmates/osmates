import Foundation
import OSMatesDomain

// home/list, read, write, finish and discard (ADR-0276), and home/folder, remove and replace (ADR-0283).
extension GuestAgentClient {
    public func homeFiles(_ request: HomeFileRequest) async throws -> HomeFileReply {
        let place = HomePlaceParams(request.place)
        switch request {
        case .list(_, let limit, let mark):
            let params = HomeListParams(
                place: place, limit: limit, after: mark.map { .init(folder: $0.isFolder, name: $0.name) })
            let answer: RefusableAnswer<HomeListReply> = try await channel.call("home/list", params)
            guard case .result(let reply) = answer else { return try refusal(answer) }
            guard reply.items.count <= limit else {
                throw channel.violation("The agent listed \(reply.items.count) files where it was asked for \(limit).")
            }
            return .page(HomeFilePage(items: try reply.items.map(file), hasMore: reply.more))
        case .read(_, let offset, let length, let version):
            let params = HomeReadParams(place: place, offset: offset, length: length, version: version)
            let (answer, data): (RefusableAnswer<HomeReadReply>, Data) = try await channel.exchange("home/read", params)
            guard case .result(let reply) = answer else { return try refusal(answer) }
            // Only the file's end makes a chunk short.
            let expected = offset < reply.size ? min(UInt64(length), reply.size - offset) : 0
            guard UInt64(data.count) == expected, version == nil || version == reply.version,
                Self.isVersion(reply.version)
            else { throw channel.violation("The agent sent a chunk of a file that does not fit its request.") }
            return .chunk(HomeFileChunk(data: data, size: reply.size, version: reply.version))
        case .write(_, let upload, let offset, let data, let begins, let size):
            let params = HomeWriteParams(place: place, upload: upload, offset: offset, begins: begins, size: size)
            let answer: RefusableAnswer<HomeDone> = try await channel.call("home/write", params, data: data)
            return try done(answer)
        case .finish(_, let upload, let name):
            let answer: RefusableAnswer<HomeEntry> = try await channel.call(
                "home/finish", HomeFinishParams(place: place, upload: upload, name: name))
            guard case .result(let entry) = answer else { return try refusal(answer) }
            return .file(try file(entry))
        case .discard(_, let upload):
            let answer: RefusableAnswer<HomeDone> = try await channel.call(
                "home/discard", HomeDiscardParams(place: place, upload: upload))
            return try done(answer)
        }
    }

    @discardableResult
    public func changeHome(_ change: HomeFileChange) async throws -> String? {
        try change.validate()
        switch change {
        case .folder(let place):
            let answer: RefusableAnswer<HomeDone> = try await channel.call(
                "home/folder", HomeFolderParams(place: HomePlaceParams(place)))
            return try made(answer)
        case .remove(let place, let version):
            let answer: RefusableAnswer<HomeDone> = try await channel.call(
                "home/remove", HomeRemoveParams(place: HomePlaceParams(place), version: version))
            return try made(answer)
        case .replace(let place, let upload, let version):
            let answer: RefusableAnswer<HomeReadReply> = try await channel.call(
                "home/replace",
                HomeReplaceParams(place: HomePlaceParams(place), upload: upload, version: version))
            guard case .result(let reply) = answer else {
                _ = try made(answer)
                return nil
            }
            guard Self.isVersion(reply.version) else {
                throw channel.violation("The agent named a version no file has.")
            }
            return reply.version
        }
    }

    private func made<Reply>(_ answer: RefusableAnswer<Reply>) throws -> String? {
        if case .refused = answer, case .refused(let refusal) = try refusal(answer) {
            throw refusal
        }
        return nil
    }

    static let longestVersion = 64

    private static func isVersion(_ version: String) -> Bool {
        version.utf8.count <= longestVersion && version.utf8.allSatisfy(isVersionByte)
    }

    // It goes into an ETag as it is.
    private static func isVersionByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"):
            true
        default: false
        }
    }

    private func done(_ answer: RefusableAnswer<HomeDone>) throws -> HomeFileReply {
        guard case .result = answer else { return try refusal(answer) }
        return .done
    }

    private func refusal<Reply>(_ answer: RefusableAnswer<Reply>) throws -> HomeFileReply {
        guard case .refused(let word) = answer, let refusal = HomeFileRefusal(rawValue: word) else {
            throw channel.violation("The agent refused a file in a word the host does not know.")
        }
        return .refused(refusal)
    }

    private func file(_ entry: HomeEntry) throws -> HomeFile {
        guard let kind = HomeFile.Kind(rawValue: entry.kind), !entry.name.isEmpty,
            entry.name.utf8.count <= HomeFile.maximumName, entry.name != ".", entry.name != "..",
            !entry.name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" })
        else { throw channel.violation("The agent named a file \(GuestText.quoted(entry.name)).") }
        return HomeFile(
            name: entry.name, kind: kind, size: kind == .file ? entry.size : nil,
            modified: Self.date(entry.modified))
    }

    // A file's own date can be any; one no calendar shows is left out.
    static func date(_ milliseconds: Int64?) -> Date? {
        milliseconds.flatMap { dates.contains($0) ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
    }

    // The years 1601 to 9999, in milliseconds since 1970.
    private static let dates: ClosedRange<Int64> = -11_644_473_600_000...253_402_300_799_000
}

struct HomePlaceParams: Encodable {
    var user: String
    var folder: String
    var path: String

    init(_ place: HomePlace) {
        user = place.user
        folder = place.folder.rawValue
        path = place.path
    }
}

private struct HomeListParams: Encodable {
    struct After: Encodable {
        var folder: Bool
        var name: String
    }

    var place: HomePlaceParams
    var limit: Int
    var after: After?
}

private struct HomeReadParams: Encodable {
    var place: HomePlaceParams
    var offset: UInt64
    var length: Int
    var version: String?
}

private struct HomeWriteParams: Encodable {
    var place: HomePlaceParams
    var upload: String
    var offset: UInt64
    var begins: Bool
    var size: UInt64?
}

private struct HomeFinishParams: Encodable {
    var place: HomePlaceParams
    var upload: String
    var name: String
}

private struct HomeDiscardParams: Encodable {
    var place: HomePlaceParams
    var upload: String
}

private struct HomeFolderParams: Encodable {
    var place: HomePlaceParams
}

private struct HomeRemoveParams: Encodable {
    var place: HomePlaceParams
    var version: String
}

private struct HomeReplaceParams: Encodable {
    var place: HomePlaceParams
    var upload: String
    var version: String
}

private struct HomeEntry: Decodable, Sendable {
    var name: String
    var kind: String
    var size: UInt64?
    var modified: Int64?
}

private struct HomeListReply: Decodable, Sendable {
    var items: [HomeEntry]
    var more: Bool
}

private struct HomeReadReply: Decodable, Sendable {
    var size: UInt64
    var version: String
}

private struct HomeDone: Decodable, Sendable {}

// What was asked for, or the word of a refusal beside which there is nothing.
enum RefusableAnswer<Reply: Decodable & Sendable>: Decodable, Sendable {
    case result(Reply)
    case refused(String)

    private enum Key: String, CodingKey { case refused }

    init(from decoder: any Decoder) throws {
        if let word = try decoder.container(keyedBy: Key.self).decodeIfPresent(String.self, forKey: .refused) {
            self = .refused(word)
        } else {
            self = .result(try Reply(from: decoder))
        }
    }
}
