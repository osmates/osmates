import Foundation
import OSMatesDomain

// The folders a fake guest has beside its files, by absolute POSIX paths. A file's folders are there with it.
public struct FakeFolders: Sendable {
    public static let modified = Date(timeIntervalSince1970: 1_800_000_000)

    public var refusal: GuestFolderRefusal?
    public private(set) var requests: [GuestFolderRequest] = []
    private var made: [String: UInt32] = [:]

    public init() {}

    mutating func answer(_ request: GuestFolderRequest, files: inout [String: Data]) -> GuestFolderReply {
        requests.append(request)
        if let refusal { return .refused(refusal) }
        switch request {
        case .list(let path, let depth, let limit):
            let folder = Self.normal(path)
            guard files[folder] == nil else { return .refused(.notAFolder) }
            let all = paths(with: files)
            guard all.contains(folder) else { return .refused(.noSuchFile) }
            let above = Self.names(folder)
            let items = all.map(Self.names).filter {
                $0.starts(with: above) && (1...depth).contains($0.count - above.count)
            }
            .sorted { $0.lexicographicallyPrecedes($1) }
            .compactMap { entry("/" + $0.joined(separator: "/"), files) }
            return .listing(GuestFolderListing(items: Array(items.prefix(limit)), hasMore: items.count > limit))
        case .describe(let path):
            return entry(Self.normal(path), files).map(GuestFolderReply.entry) ?? .refused(.noSuchFile)
        case .makeFolder(let path, let mode, _):
            var folder = Self.normal(path)
            let there = paths(with: files)
            guard !there.contains(folder) || files[folder] != nil else { return .done }
            var new: [String: UInt32] = [:]
            while !there.contains(folder) {
                new[folder] = new.isEmpty ? mode.map { UInt32($0) } ?? 0o755 : 0o755
                folder = GuestFile.parent(of: folder)
            }
            guard files[folder] == nil else { return .refused(.notAFolder) }
            made.merge(new) { $1 }
            return .done
        case .remove(let path, let recursive):
            let path = Self.normal(path)
            guard path != "/" else { return .refused(.denied) }
            guard files.removeValue(forKey: path) == nil else { return .done }
            let all = paths(with: files)
            guard all.contains(path) else { return .refused(.noSuchFile) }
            guard recursive || !all.contains(where: { $0.hasPrefix(path + "/") }) else { return .refused(.notEmpty) }
            files = files.filter { !$0.key.hasPrefix(path + "/") }
            made = made.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
            return .done
        case .move(let from, let to):
            let (from, to) = (Self.normal(from), Self.normal(to))
            let all = paths(with: files)
            guard all.contains(from), all.contains(GuestFile.parent(of: to)) else { return .refused(.noSuchFile) }
            if let contents = files[from] {
                guard files[to] != nil || !all.contains(to) else { return .refused(.isAFolder) }
                files[from] = nil
                files[to] = contents
                return .done
            }
            guard files[to] == nil else { return .refused(.notAFolder) }
            guard !all.contains(where: { $0.hasPrefix(to + "/") }) else { return .refused(.notEmpty) }
            func moved(_ path: String) -> String {
                path == from || path.hasPrefix(from + "/") ? to + path.dropFirst(from.count) : path
            }
            files = Dictionary(uniqueKeysWithValues: files.map { (moved($0.key), $0.value) })
            made[from] = made[from] ?? 0o755
            made = Dictionary(made.map { (moved($0.key), $0.value) }) { $1 }
            return .done
        }
    }

    private func entry(_ path: String, _ files: [String: Data]) -> GuestFileEntry? {
        let name = GuestFile.lastComponent(of: path)
        if let contents = files[path] {
            return GuestFileEntry(
                name: name, path: path, kind: .file, size: UInt64(contents.count), mode: 0o644, owner: 0, group: 0,
                modified: Self.modified)
        }
        guard paths(with: files).contains(path) else { return nil }
        return GuestFileEntry(
            name: name.isEmpty ? path : name, path: path, kind: .directory, size: 4096, mode: made[path] ?? 0o755,
            owner: 0, group: 0, modified: Self.modified)
    }

    private func paths(with files: [String: Data]) -> Set<String> {
        var paths: Set = ["/"]
        for var path in Array(files.keys) + made.keys {
            while paths.insert(path).inserted { path = GuestFile.parent(of: path) }
        }
        return paths
    }

    private static func names(_ path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    private static func normal(_ path: String) -> String {
        "/" + names(path).joined(separator: "/")
    }
}
