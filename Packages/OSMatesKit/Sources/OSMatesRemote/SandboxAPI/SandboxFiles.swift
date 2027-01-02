import Foundation
import OSMatesApplication
import OSMatesDomain

// A sandbox's files and folders, by absolute paths.
struct SandboxFiles: Sendable {
    static let uploads: Set<[String]> = [["files", "upload"], ["files", "bulk-upload"]]
    private static let depths = 1...32

    let sandboxes: Sandboxes
    let sandbox: UUID
    let link: any RemoteSessionLink

    // The machine as one request found it.
    private struct Place {
        var machine: VirtualMachineID
        var user: String?
        var folder: String?
    }

    private func place() async throws -> Place {
        let running = try await sandboxes.running(sandbox, link)
        return Place(machine: running.machine, user: running.sandbox.user, folder: running.sandbox.folder)
    }

    func respond(to head: HTTPHead, _ target: SandboxRequestTarget, body: Data) async throws -> HTTPReply {
        switch (head.method, target.path.dropFirst().first, target.path.count) {
        case ("GET", nil, _): return .answer(try await list(target))
        case ("DELETE", nil, _): return .answer(try await remove(target))
        case ("GET", "info", 2): return .answer(try await info(target))
        case ("GET", "download", 2): return try await download(target)
        case ("POST", "folder", 2): return .answer(try await makeFolder(target))
        case ("POST", "move", 2): return .answer(try await move(target))
        case ("POST", "bulk-download", 2): return try await bulkDownload(body)
        default: throw SandboxAPIError.notImplemented(head)
        }
    }

    // MARK: - Folders

    private func list(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let place = try await place()
        let path = try target["path"].map(Self.absolute) ?? place.folder ?? "/"
        let depth = try target.number("depth", in: Self.depths) ?? 1
        guard GuestFolderRequest.depths.contains(depth) else {
            throw SandboxAPIError.badRequest("A folder is listed at most \(GuestFolderRequest.depths.upperBound) deep.")
        }
        let request = GuestFolderRequest.list(path: path, depth: depth, limit: GuestFolderRequest.maximumItems)
        guard case .listing(let listing) = try await ask(request, in: place.machine) else {
            throw SandboxAPIError.unexpected(path)
        }
        // A list cut short would look whole.
        guard !listing.hasMore else {
            throw SandboxAPIError.badRequest("\(path) has more than \(listing.items.count) entries at this depth.")
        }
        return .json(200, listing.items.map(SandboxFileInfo.init))
    }

    private func info(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let path = try Self.path("path", of: target)
        return .json(200, SandboxFileInfo(try await entry(path, in: try await place().machine)))
    }

    private func makeFolder(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let path = try Self.path("path", of: target)
        let mode = try target["mode"].map { text in
            guard let mode = UInt16(text, radix: 8), mode <= 0o7777 else {
                throw SandboxAPIError.badRequest("mode is octal, such as 0755, not \(text).")
            }
            return mode
        }
        let place = try await place()
        _ = try await ask(.makeFolder(path: path, mode: mode, owner: place.user), in: place.machine)
        return HTTPAnswer(status: 201)
    }

    private func remove(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let path = try Self.path("path", of: target)
        let recursive = try target["recursive"] == "1" || target.flag("recursive")
        _ = try await ask(.remove(path: path, recursive: recursive), in: try await place().machine)
        return HTTPAnswer(status: 204)
    }

    private func move(_ target: SandboxRequestTarget) async throws -> HTTPAnswer {
        let source = try Self.path("source", of: target)
        let destination = try Self.path("destination", of: target)
        let machine = try await place().machine
        // The guest's own move replaces a file there.
        if try await existing(destination, in: machine) != nil {
            throw SandboxAPIError(status: 409, code: "CONFLICT", message: "\(destination) exists.")
        }
        _ = try await ask(.move(from: source, to: destination), in: machine)
        return HTTPAnswer(status: 200)
    }

    // MARK: - Downloads

    private func download(_ target: SandboxRequestTarget) async throws -> HTTPReply {
        let path = try Self.path("path", of: target)
        let machine = try await place().machine
        let file = try await regularFile(path, in: machine)
        let name = SandboxBulkDownload.filename(GuestFile.lastComponent(of: path))
        var fields = [
            HTTPField("Content-Type", "application/octet-stream"),
            HTTPField("Content-Disposition", "attachment; \(name)"),
        ]
        // The files of /proc say they are empty and are not.
        if file.size > 0 { fields.append(HTTPField("Content-Length", String(file.size))) }
        return .content(fields, SandboxFileSource(service: link.service, machine: machine, file: file, path: path))
    }

    private func bulkDownload(_ body: Data) async throws -> HTTPReply {
        let request = try SandboxToolboxBody.read(SandboxBulkDownloadRequest.self, from: body)
        let machine = try await place().machine
        var items: [SandboxBulkDownload.Item] = []
        for path in request.paths {
            do {
                let file = try await regularFile(path, in: machine)
                items.append(
                    .file(path, SandboxFileSource(service: link.service, machine: machine, file: file, path: path)))
            } catch let error as SandboxAPIError where error.code == SandboxAPIError.fileNotFound {
                items.append(.failure(path, error))
            }
        }
        let download = SandboxBulkDownload(items)
        return .content([HTTPField("Content-Type", download.contentType)], download)
    }

    private func regularFile(_ path: String, in machine: VirtualMachineID) async throws -> GuestFileEntry {
        let entry = try await entry(try Self.absolute(path), in: machine)
        guard entry.kind == .file else { throw SandboxAPIError.notRegular(path) }
        return entry
    }

    // MARK: - Uploads

    func upload(
        _ head: HTTPHead, _ target: SandboxRequestTarget, _ body: any HTTPBodySource
    ) async throws -> HTTPAnswer {
        let atomic = try target.flag("atomic")
        do {
            let reader = try MultipartReader(body, contentType: head.value("Content-Type"))
            guard target.path.last == "upload" else { return try await bulkUpload(reader, atomic: atomic) }
            return try await upload(reader, to: try Self.path("path", of: target), atomic: atomic)
        } catch let error as MultipartError {
            throw SandboxAPIError.badRequest(error.description)
        }
    }

    private func upload(_ reader: MultipartReader, to path: String, atomic: Bool) async throws -> HTTPAnswer {
        let place = try await place()
        while let name = try await reader.nextPart() {
            guard name == "file" else { continue }
            _ = try await store(reader, at: path, atomic: atomic, in: place)
            while try await reader.nextPart() != nil {}
            return HTTPAnswer(status: 200)
        }
        throw SandboxAPIError.badRequest("The form has no part named file.")
    }

    private struct BulkUpload: Encodable {
        struct File: Encodable {
            var path: String
            var bytes: UInt64
        }

        var files: [File] = []
        var errors: [String] = []
    }

    // Each file's path comes right before it. What one file can't do is its entry in `errors`; a path that no file may
    // have refuses the request.
    private func bulkUpload(_ reader: MultipartReader, atomic: Bool) async throws -> HTTPAnswer {
        let place = try await place()
        var result = BulkUpload()
        var next: (index: Int, path: String)?
        var isForm = false
        do {
            while let name = try await reader.nextPart() {
                guard let (index, field) = Self.bulkField(name) else { continue }
                isForm = true
                guard field == "file" else {
                    let path = try await reader.text(of: name, atMost: GuestFileEntry.maximumPath)
                    next = (index, try Self.absolute(path))
                    continue
                }
                guard let (owner, path) = next, owner == index else {
                    result.errors.append("files[\(index)]: its path did not come before it")
                    continue
                }
                next = nil
                do {
                    let bytes = try await store(reader, at: path, atomic: atomic, in: place)
                    result.files.append(BulkUpload.File(path: path, bytes: bytes))
                } catch let error as SandboxAPIError where !SandboxAPIError.refusesUploads.contains(error.code) {
                    result.errors.append("\(path): \(error.message)")
                }
            }
        } catch let error as MultipartError {
            result.errors.append(error.description)
            return .json(200, result)
        }
        guard isForm else { throw SandboxAPIError.badRequest("The form has no files[i].path and files[i].file.") }
        return .json(200, result)
    }

    // `files[3].path` is (3, "path").
    private static func bulkField(_ name: String) -> (index: Int, field: String)? {
        guard let match = name.wholeMatch(of: /files\[([0-9]{1,9})\]\.(path|file)/), let index = Int(match.1) else {
            return nil
        }
        return (index, String(match.2))
    }

    // A file there keeps its mode and its owner; a new one and its folders are the sandbox's user's. An atomic one is
    // written beside its place and takes it once it is whole.
    private func store(
        _ reader: MultipartReader, at path: String, atomic: Bool, in place: Place
    ) async throws -> UInt64 {
        let there = try await existing(path, in: place.machine)
        guard there.map({ $0.kind == .file }) ?? !GuestFile.isFolder(path) else {
            throw SandboxAPIError.notRegular(path)
        }
        let folder = GuestFile.parent(of: path)
        if there == nil { _ = try await ask(.makeFolder(path: folder, owner: place.user), in: place.machine) }
        let mode = there?.mode.map { UInt16($0 & 0o7777) }
        guard atomic else {
            let owner = there == nil ? place.user : nil
            return try await write(reader, to: path, mode: mode, owner: owner, in: place.machine)
        }
        let ids = there.flatMap { file in file.owner.map { "\($0):\(file.group ?? $0)" } }
        let temporary = GuestFile.appending(".osmates-\(UUID().uuidString.lowercased())", to: folder)
        do {
            let bytes = try await write(
                reader, to: temporary, mode: mode, owner: ids ?? place.user, in: place.machine)
            _ = try await ask(.move(from: temporary, to: path), in: place.machine)
            return bytes
        } catch {
            // Also when the client went, which cancels this task.
            let (service, machine) = (link.service, place.machine)
            await Task { _ = try? await service.folders(.remove(path: temporary, recursive: false), in: machine) }.value
            throw error
        }
    }

    private func write(
        _ reader: MultipartReader, to path: String, mode: UInt16?, owner: String?, in machine: VirtualMachineID
    ) async throws -> UInt64 {
        do {
            return try await link.service.writeFile(path, mode: mode, owner: owner, in: machine) {
                // As much as one message to the guest takes, however small the pieces came.
                var chunk = Data()
                while chunk.count < GuestFile.maximumChunk, let piece = try await reader.content() { chunk += piece }
                return chunk.isEmpty ? nil : chunk
            }
        } catch ServiceError.guestRequestFailed(let reason) {
            throw SandboxAPIError(
                status: 500, code: "INTERNAL_SERVER_ERROR", message: "\(path) could not be written: \(reason)")
        }
    }

    // MARK: - The guest

    private func existing(_ path: String, in machine: VirtualMachineID) async throws -> GuestFileEntry? {
        do {
            return try await entry(path, in: machine)
        } catch let error as SandboxAPIError where error.code == SandboxAPIError.fileNotFound {
            return nil
        }
    }

    private func entry(_ path: String, in machine: VirtualMachineID) async throws -> GuestFileEntry {
        guard case .entry(let entry) = try await ask(.describe(path: path), in: machine) else {
            throw SandboxAPIError.unexpected(path)
        }
        return entry
    }

    private func ask(_ request: GuestFolderRequest, in machine: VirtualMachineID) async throws -> GuestFolderReply {
        let reply = try await link.service.folders(request, in: machine)
        if case .refused(let refusal) = reply { throw SandboxAPIError(refusal, request) }
        return reply
    }

    private static func path(_ name: String, of target: SandboxRequestTarget) throws -> String {
        guard let path = target[name] else { throw SandboxAPIError.badRequest("\(name) is required.") }
        return try absolute(path)
    }

    static func absolute(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw SandboxAPIError(
                status: 400, code: SandboxAPIError.invalidPath, message: "\(path): not an absolute path")
        }
        return path
    }
}

extension SandboxAPIError {
    static let fileNotFound = "FILE_NOT_FOUND"
    static let fileDenied = "FILE_ACCESS_DENIED"
    static let invalidPath = "INVALID_FILE_PATH"
    // What ends a bulk upload; anything else is one file's.
    static let refusesUploads: Set<String> = [fileDenied, invalidPath]

    static func notRegular(_ path: String) -> SandboxAPIError {
        SandboxAPIError(status: 400, code: invalidPath, message: "\(path): not a regular file")
    }

    static func unexpected(_ path: String) -> SandboxAPIError {
        SandboxAPIError(
            status: 500, code: "INTERNAL_SERVER_ERROR", message: "The sandbox gave another answer about \(path).")
    }

    init(_ refusal: GuestFolderRefusal, _ request: GuestFolderRequest) {
        let path = request.path
        switch refusal {
        case .noSuchFile:
            var message = "\(path): no such file or folder"
            if case .move(_, let to) = request { message += ", or none to hold \(to)" }
            self.init(status: 404, code: Self.fileNotFound, message: message)
        case .denied: self.init(status: 403, code: Self.fileDenied, message: "\(path): permission denied")
        case .badName: self.init(status: 400, code: Self.invalidPath, message: "\(path): not a name this system takes")
        case .notAFolder: self = .badRequest("\(path): not a folder")
        case .isAFolder: self = .badRequest("\(path): a folder")
        case .notEmpty: self = .badRequest("\(path): a folder with files in it, which goes only with recursive=true")
        case .noSpace:
            self.init(status: 500, code: "INTERNAL_SERVER_ERROR", message: "\(path): no space left in the sandbox")
        }
    }
}

struct SandboxFileInfo: Encodable, Hashable {
    var name: String
    var path: String
    var isDir: Bool
    var size: UInt64
    // `-rw-r--r--` and `0644`.
    var mode: String
    var permissions: String
    var owner: String
    var group: String
    var modTime: Date
    var modifiedAt: Date

    init(_ entry: GuestFileEntry) {
        let bits = entry.mode ?? 0
        name = entry.name
        path = entry.path
        isDir = entry.kind == .directory
        size = entry.size
        mode = Self.letter(of: entry.kind) + Self.letters(of: bits)
        permissions = String(format: "%04o", bits & 0o7777)
        owner = entry.owner.map(String.init) ?? ""
        group = entry.group.map(String.init) ?? ""
        modTime = entry.modified ?? Date(timeIntervalSince1970: 0)
        modifiedAt = modTime
    }

    private static func letter(of kind: GuestFileKind) -> String {
        switch kind {
        case .file: "-"
        case .directory: "d"
        case .symlink: "l"
        case .other: "?"
        }
    }

    private static func letters(of bits: UInt32) -> String {
        String("rwxrwxrwx".enumerated().map { index, letter in bits & (0o400 >> UInt32(index)) == 0 ? "-" : letter })
    }
}

struct SandboxBulkDownloadRequest: Decodable, Hashable {
    // Each once: the SDK takes one answer for a path.
    var paths: [String]

    private enum Field: String, CodingKey, CaseIterable {
        case paths
    }

    init(from decoder: any Decoder) throws {
        try SandboxToolboxBody.refuseFields(of: decoder, besides: Field.self)
        var seen: Set<String> = []
        paths = try decoder.container(keyedBy: Field.self).decode([String].self, forKey: .paths)
            .filter { seen.insert($0).inserted }
        guard !paths.isEmpty else { throw SandboxAPIError.badRequest("paths is empty.") }
        for path in paths { _ = try SandboxFiles.absolute(path) }
    }
}

// One file of the guest, read as it is asked for, at the length it had at first.
actor SandboxFileSource: HTTPBodySource {
    private static let window = UInt64(GuestFile.maximumChunk * GuestFile.transferDepth)

    private let service: any VirtualMachineService
    private let machine: VirtualMachineID
    private let path: String
    // Nil for one that says it is empty, which is read to its end.
    private let size: UInt64?
    private var offset: UInt64 = 0
    private var isAtEnd = false

    init(service: any VirtualMachineService, machine: VirtualMachineID, file: GuestFileEntry, path: String) {
        self.service = service
        self.machine = machine
        self.path = path
        size = file.size > 0 ? file.size : nil
    }

    func next() async throws -> Data? {
        guard !isAtEnd, offset < size ?? .max else { return nil }
        let limit = min(Self.window, (size ?? .max) - offset)
        do {
            let (data, reachedEnd) = try await Self.read(path, from: offset, limit: limit, in: machine, with: service)
            offset += UInt64(data.count)
            isAtEnd = reachedEnd
            if let size, reachedEnd, offset < size { throw failure("it became shorter while it was read") }
            return data.isEmpty ? nil : data
        } catch ServiceError.guestRequestFailed(let reason) {
            throw failure(String(describing: reason))
        }
    }

    private func failure(_ reason: String) -> SandboxAPIError {
        SandboxAPIError(status: 500, code: "FILE_READ_FAILED", message: "\(path) could not be read: \(reason)")
    }

    private static func read(
        _ path: String, from offset: UInt64, limit: UInt64, in machine: VirtualMachineID,
        with service: any VirtualMachineService
    ) async throws -> (Data, reachedEnd: Bool) {
        var data = Data()
        let reachedEnd = try await service.readFile(path, in: machine, from: offset, limit: limit) { data += $0 }
        return (data, reachedEnd)
    }
}

// Files as the parts of one multipart body. A file that failed on the way is followed by an error for its path.
actor SandboxBulkDownload: HTTPBodySource {
    enum Item: Sendable {
        case file(String, SandboxFileSource)
        case failure(String, SandboxAPIError)
    }

    private struct Failure: Encodable {
        var path: String
        var message: String
        var code: String
        var source = SandboxAPIError.Source.toolbox
    }

    // No file can know it, so none can end its part early.
    private let boundary = "osmates-\(UUID().uuidString.lowercased())"
    private var items: ArraySlice<Item>
    private var reading: (path: String, source: SandboxFileSource)?
    private var hasBegun = false
    private var hasEnded = false

    init(_ items: [Item]) {
        self.items = items[...]
    }

    nonisolated var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    func next() async throws -> Data? {
        if let (path, source) = reading {
            do {
                if let data = try await source.next() { return data }
                reading = nil
            } catch let error as CancellationError {
                throw error
            } catch {
                reading = nil
                return part(path, SandboxAPIError(error))
            }
        }
        switch items.popFirst() {
        case .file(let path, let source):
            reading = (path, source)
            return header("file", type: "application/octet-stream", "; \(Self.filename(path))")
        case .failure(let path, let error): return part(path, error)
        case nil:
            guard !hasEnded else { return nil }
            hasEnded = true
            return Data("\r\n--\(boundary)--\r\n".utf8)
        }
    }

    private func part(_ path: String, _ error: SandboxAPIError) -> Data {
        header("error", type: "application/json", "")
            + HTTPAnswer.json(error.status, Failure(path: path, message: error.message, code: error.code)).body
    }

    private func header(_ name: String, type: String, _ parameters: String) -> Data {
        defer { hasBegun = true }
        return Data(
            """
            \(hasBegun ? "\r\n" : "")--\(boundary)\r
            Content-Disposition: form-data; name="\(name)"\(parameters)\r
            Content-Type: \(type)\r
            \r

            """.utf8)
    }

    // RFC 6266's filename, and RFC 8187's where a quoted one can't hold it.
    static func filename(_ path: String) -> String {
        let isPlain = path.utf8.allSatisfy { (0x20...0x7E).contains($0) && $0 != 0x22 && $0 != 0x5C }
        guard !isPlain else { return "filename=\"\(path)\"" }
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return "filename*=UTF-8''\(path.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
    }
}
