import Foundation
import OSMatesDomain

// A home folder as the guest agent serves it, by paths such as "downloads/Work/Notes.txt". A folder is a path that
// ends in "/".
public struct FakeHome: Sendable {
    public var files: [String: Data]
    // Hidden files of uploads that go on, by their folder and ID.
    public private(set) var parts: [String: Data] = [:]
    public var refusal: HomeFileRefusal?
    // Refuses writes once a part is this long.
    public var room = Int.max
    public private(set) var requests: [HomeFileRequest] = []
    public private(set) var changes: [HomeFileChange] = []

    public static let modified = Date(timeIntervalSince1970: 1_800_000_000)

    public init(_ files: [String: Data] = ["downloads/": Data(), "desktop/": Data(), "documents/": Data()]) {
        self.files = files
    }

    mutating func answer(_ request: HomeFileRequest) -> HomeFileReply {
        requests.append(request)
        if let refusal { return .refused(refusal) }
        let place = request.place
        guard !place.path.split(separator: "/").contains("..") else { return .refused(.outsideHome) }
        let path = Self.path(of: place)
        switch request {
        case .list(_, let limit, let mark):
            guard let items = items(of: path) else { return .refused(.noSuchFile) }
            let rest =
                mark.map { mark in
                    items.drop { Self.isBefore($0, mark) || HomeFilePage.Mark($0) == mark }
                } ?? items[...]
            return .page(HomeFilePage(items: Array(rest.prefix(limit)), hasMore: rest.count > limit))
        case .read(_, let offset, let length, let version):
            guard let data = files[path] else { return .refused(.noSuchFile) }
            let current = Self.version(of: data)
            guard version == nil || version == current else { return .refused(.changed) }
            let start = min(Int(clamping: offset), data.count)
            return .chunk(
                HomeFileChunk(
                    data: Data(data.dropFirst(start).prefix(length)), size: UInt64(data.count), version: current))
        case .write(_, let upload, let offset, let data, let begins, let size):
            guard items(of: path) != nil else { return .refused(.noSuchFile) }
            let part = path + "/" + upload
            if begins {
                guard Int(clamping: size ?? 0) <= room else { return .refused(.noSpace) }
                parts[part] = Data()
            }
            guard let held = parts[part], held.count == Int(clamping: offset) else { return .refused(.changed) }
            guard held.count + data.count <= room else { return .refused(.noSpace) }
            parts[part] = held + data
            return .done
        case .finish(_, let upload, let name):
            guard let data = parts.removeValue(forKey: path + "/" + upload) else { return .refused(.changed) }
            var free = name
            var number = 2
            while files[path + "/" + free] != nil {
                let url = URL(filePath: name)
                let ending = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
                free = "\(url.deletingPathExtension().lastPathComponent) \(number)\(ending)"
                number += 1
            }
            files[path + "/" + free] = data
            return .file(HomeFile(name: free, kind: .file, size: UInt64(data.count), modified: Self.modified))
        case .discard(_, let upload):
            parts[path + "/" + upload] = nil
            return .done
        }
    }

    mutating func change(_ change: HomeFileChange) throws -> String? {
        changes.append(change)
        if let refusal { throw refusal }
        switch change {
        case .folder(let place):
            files[Self.path(of: place) + "/"] = Data()
            return nil
        case .remove(let place, let version):
            let path = Self.path(of: place)
            guard let data = files[path] else { throw HomeFileRefusal.noSuchFile }
            guard Self.version(of: data) == version else { throw HomeFileRefusal.changed }
            files[path] = nil
            return nil
        case .replace(let place, let upload, let version):
            let path = Self.path(of: place)
            let folder = path.split(separator: "/").dropLast().joined(separator: "/")
            guard let data = files[path] else { throw HomeFileRefusal.noSuchFile }
            guard Self.version(of: data) == version, let part = parts[folder + "/" + upload] else {
                throw HomeFileRefusal.changed
            }
            parts[folder + "/" + upload] = nil
            files[path] = part
            return Self.version(of: part)
        }
    }

    public static func version(of data: Data) -> String {
        "v\(data.hashValue.magnitude)"
    }

    private static func path(of place: HomePlace) -> String {
        ([place.folder == .home ? "home" : place.folder.rawValue]
            + place.path.split(separator: "/").map(String.init)).joined(separator: "/")
    }

    private static func isBefore(_ file: HomeFile, _ mark: HomeFilePage.Mark) -> Bool {
        let isFolder = file.kind == .folder
        return isFolder == mark.isFolder ? file.name < mark.name : isFolder
    }

    private func items(of path: String) -> [HomeFile]? {
        let folder = path + "/"
        let below = files.filter { $0.key.hasPrefix(folder) }
        guard !below.isEmpty else { return nil }
        var found: [String: HomeFile] = [:]
        for (key, data) in below {
            let rest = key.dropFirst(folder.count)
            guard let name = rest.split(separator: "/").first.map(String.init) else { continue }
            found[name] =
                rest.contains("/")
                ? HomeFile(name: name, kind: .folder, modified: Self.modified)
                : HomeFile(name: name, kind: .file, size: UInt64(data.count), modified: Self.modified)
        }
        return found.values.sorted { Self.isBefore($0, HomeFilePage.Mark($1)) }
    }
}
