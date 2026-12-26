import Foundation
import OSMatesDomain

// The files open on both sides of a Windows machine: the Mac's in Windows' apps and the guest's in the Mac's, each
// through a copy whose saves go back into the file itself (ADR-0283).
public actor OpenedFiles {
    public struct Host: Sendable {
        public var files: any HostFileSystem
        public var mac: any OpenedMacFiles
        public var store: any OpenedFileStore
        public var questions: OpenedFileQuestions

        public init(
            files: any HostFileSystem, mac: any OpenedMacFiles, store: any OpenedFileStore,
            questions: OpenedFileQuestions
        ) {
            self.files = files
            self.mac = mac
            self.store = store
            self.questions = questions
        }
    }

    public struct Timing: Sendable {
        public var look: Duration
        // Once no file was opened or saved for `idleAfter`.
        public var idleLook: Duration
        public var idleAfter: TimeInterval
        // After Don't Open.
        public var quiet: TimeInterval
        public var clock: any Clock<Duration>
        public var date: @Sendable () -> Date

        public init(
            look: Duration = .seconds(2), idleLook: Duration = .seconds(15), idleAfter: TimeInterval = 60 * 60,
            quiet: TimeInterval = 30, clock: any Clock<Duration> = SuspendingClock(),
            date: @escaping @Sendable () -> Date = { .now }
        ) {
            self.look = look
            self.idleLook = idleLook
            self.idleAfter = idleAfter
            self.quiet = quiet
            self.clock = clock
            self.date = date
        }
    }

    // A file the person opened with a launcher.
    public struct Handed: Sendable {
        public var file: HandedFile
        public var isWritable: Bool

        public init(file: HandedFile, isWritable: Bool) {
            self.file = file
            self.isWritable = isWritable
        }
    }

    let folder: URL
    let host: Host
    let timing: Timing
    private let agent: @Sendable () async -> (any GuestAgent)?
    private let log: @Sendable (String) -> Void
    private(set) var records = OpenedFileRecords()
    private var handles: [UUID: HandedFile] = [:]
    // What a changed file last looked like: it is taken once it looks the same twice.
    private var changing: [UUID: FileOnBothSides.GuestMark] = [:]
    // The questions and notices on screen, by the file they are about.
    private(set) var asking: [UUID: Task<Void, Never>] = [:]
    private var loop: Task<Void, Never>?
    private var isLooking = false
    private var isAsking = false
    private var quietUntil: Date?

    public init(
        folder: URL, host: Host, timing: Timing = Timing(), log: @escaping @Sendable (String) -> Void = { _ in },
        agent: @escaping @Sendable () async -> (any GuestAgent)?
    ) {
        self.folder = folder
        self.host = host
        self.timing = timing
        self.log = log
        self.agent = agent
    }

    // `revertedAt`: the machine's latest revert, after which the guest's disk is an older one: its copies are no saves.
    public func start(revertedAt: Date?) {
        guard loop == nil else { return }
        if let saved = host.store.load(from: folder), saved.revertedAt == revertedAt {
            records = saved
        } else {
            records = OpenedFileRecords(revertedAt: revertedAt)
        }
        clearLeftovers()
        watch()
    }

    // What an ended worker staged, and the copies whose records went, once unchanged for a week.
    private func clearLeftovers() {
        let folder = folder.path(percentEncoded: false)
        let limit = Int64(timing.date().timeIntervalSince1970 - OpenedFileLimits.kept)
        for name in (try? host.files.contents(of: folder)) ?? [] {
            let path = folder + "/" + name
            if name.hasPrefix(Self.stagedPrefix) {
                try? host.files.remove(path)
            } else if let id = UUID(uuidString: name), !records.files.contains(where: { $0.id == id }),
                ((try? host.files.contents(of: path)) ?? []).allSatisfy({
                    (host.files.status(of: path + "/" + $0)?.modifiedSeconds ?? 0) < limit
                })
            {
                try? host.files.remove(path)
            }
        }
    }

    private static let stagedPrefix = ".staged-"

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    private func watch() {
        guard loop == nil, !records.files.isEmpty else { return }
        loop = Task { [weak self, clock = timing.clock] in
            while !Task.isCancelled {
                guard let pause = await self?.pause else { return }
                try? await clock.sleep(for: pause)
                guard !Task.isCancelled else { return }
                await self?.look()
            }
        }
    }

    // Nil, which ends the loop, once no file is open on both sides.
    private var pause: Duration? {
        guard let used = records.files.map(\.usedAt).max() else {
            loop = nil
            return nil
        }
        return timing.date().timeIntervalSince(used) > timing.idleAfter ? timing.idleLook : timing.look
    }

    // MARK: - The Mac's file in a Windows app

    public func open(
        _ handed: Handed, with app: String, as user: String, shares: SharePaths?, agent: any GuestAgent
    ) async throws {
        let name = handed.file.name
        guard let version = host.mac.version(of: handed.file), let path = host.files.path(of: handed.file) else {
            throw OpenedFileError.noLongerThere(name: name)
        }
        if let (share, inGuest) = shares?.guestPath(of: path),
            host.files.plainPath(path, inside: share.folder.path(percentEncoded: false)) != nil
        {
            return try await agent.openApp(app, file: .path(inGuest))
        }
        guard version.size <= OpenedFileLimits.maximumSize else { throw OpenedFileError.tooLarge(name: name) }
        do {
            let place = try await copy(handed, version: version, path: path, as: user, agent: agent)
            watch()
            try await agent.openApp(app, file: .place(place))
        } catch let refusal as HomeFileRefusal {
            throw OpenedFileError.guestRefused(refusal, name: name)
        }
    }

    private func copy(
        _ handed: Handed, version: MacFileVersion, path: String, as user: String, agent: any GuestAgent
    ) async throws -> HomePlace {
        if let open = records.files.first(where: { record in
            record.home == .mac && record.guest.user == user && record.mac == path
        }) {
            let inGuest = try? await self.version(of: open.guest, agent: agent)
            // A copy the guest changed stays, as its save is still to come.
            if let inGuest, open.macVersion == version || inGuest != open.guestVersion {
                handles[open.id] = handed.file
                update(open.id) {
                    $0.isWritable = handed.isWritable
                    $0.usedAt = timing.date()
                }
                return open.guest
            }
            if inGuest != nil, !open.isUnsaved {
                _ = try? await agent.changeHome(.remove(open.guest, version: open.guestVersion))
            }
            forget(open.id)
        }
        try makeRoom()
        let folder = HomePlace(user: user, folder: .home, path: OpenedFileLimits.folder)
        let name = try WindowsFileName.of(handed.file.name)
        try await agent.changeHome(.folder(folder))
        let (upload, digest) = try await send(
            try host.mac.source(of: handed.file), size: version.size, into: folder, agent: agent)
        let file = try await finish(upload, in: folder, as: name, agent: agent)
        var place = folder
        place.path += "/" + file.name
        let record = FileOnBothSides(
            home: .mac, guest: place, guestVersion: try await self.version(of: place, agent: agent),
            guestMark: .init(size: file.size ?? 0, modified: file.modified), mac: path, macVersion: version,
            digest: digest, isWritable: handed.isWritable, usedAt: timing.date())
        handles[record.id] = handed.file
        records.files.append(record)
        save()
        return place
    }

    // The longest unused of the files that are the same on both sides goes.
    private func makeRoom() throws {
        guard records.files.count >= OpenedFileLimits.maximumFiles else { return }
        guard
            let oldest = records.files.filter({ changing[$0.id] == nil && asking[$0.id] == nil }).min(by: {
                $0.usedAt < $1.usedAt
            })
        else {
            throw OpenedFileError.tooMany(records.files.count)
        }
        forget(oldest.id)
    }

    // MARK: - The guest's file in a Mac app

    // Answers at once: the guest's program does not wait for the person.
    public func openOnMac(
        _ reference: GuestFileReference, as user: String?, machine: String, shares: SharePaths?, agent: any GuestAgent
    ) async -> GuestHostAnswer {
        do {
            guard !isAsking else { throw OpenedFileError.busy }
            if let quietUntil, timing.date() < quietUntil { throw OpenedFileError.justRefused }
            guard host.mac.opensOnMac(reference.name) else { throw OpenedFileError.refusedType(name: reference.name) }
            isAsking = true
            do {
                guard await host.questions.mayAsk() else { throw OpenedFileError.notInFront(machine: machine) }
                let target = try await target(of: reference, as: user, machine: machine, shares: shares, agent: agent)
                Task { await ask(about: target, named: reference.name, agent: agent) }
            } catch {
                isAsking = false
                throw error
            }
            return GuestHostAnswer(.done, "Asked on the Mac.")
        } catch let refusal as HomeFileRefusal {
            return .refused(OpenedFileError.guestRefused(refusal, name: reference.name).description)
        } catch let error as OpenedFileError {
            return .refused(error.description)
        } catch {
            return .refused(FailureReason(error).description)
        }
    }

    private enum Target {
        case mac(path: String)
        case guest(HomePlace)
    }

    private func target(
        of reference: GuestFileReference, as user: String?, machine: String, shares: SharePaths?,
        agent: any GuestAgent
    ) async throws -> Target {
        switch reference {
        case .home(let path):
            guard let user else { throw OpenedFileError.noAccount(machine: machine) }
            let place = HomePlace(user: user, folder: .home, path: path)
            guard
                try await chunk(of: place, offset: 0, length: 1, version: nil, agent: agent).size
                    <= OpenedFileLimits.maximumSize
            else { throw OpenedFileError.tooLarge(name: reference.name) }
            return .guest(place)
        case .path(let path):
            guard let (share, named) = shares?.macPath(of: path),
                let plain = host.files.plainPath(named, inside: share.folder.path(percentEncoded: false))
            else { throw OpenedFileError.outsideHome(name: reference.name) }
            guard host.files.status(of: plain)?.kind == .file else {
                throw OpenedFileError.notAFile(name: reference.name)
            }
            guard host.mac.opensOnMac(at: plain) else { throw OpenedFileError.refusedType(name: reference.name) }
            return .mac(path: plain)
        }
    }

    private func ask(about target: Target, named name: String, agent: any GuestAgent) async {
        defer { isAsking = false }
        guard await host.questions.openOnMac(name) else {
            quietUntil = timing.date().addingTimeInterval(timing.quiet)
            return
        }
        do {
            switch target {
            case .mac(let path): try await host.mac.show(path)
            case .guest(let place): try await show(place, named: name, agent: agent)
            }
        } catch let refusal as HomeFileRefusal {
            await host.questions.tell(.opening, FailureReason(OpenedFileError.guestRefused(refusal, name: name)))
        } catch {
            await host.questions.tell(.opening, FailureReason(error))
        }
    }

    private func show(_ place: HomePlace, named name: String, agent: any GuestAgent) async throws {
        let current = try await version(of: place, agent: agent)
        if let open = records.files.first(where: { $0.home == .guest && $0.guest == place }) {
            if open.guestVersion == current, host.files.status(of: open.mac)?.kind == .file {
                update(open.id) { $0.usedAt = timing.date() }
                return try await host.mac.show(open.mac)
            }
            // Its copy stays where a Mac app may have it open; only its saves end with the record.
            forget(open.id)
        }
        try makeRoom()
        let id = UUID()
        let path = folder.appending(path: id.uuidString).appending(path: LauncherNaming.cleaned(name))
            .path(percentEncoded: false)
        let (version, digest) = try await fetch(
            place, into: try host.files.createFileFromGuest(path), named: name, agent: agent)
        guard let onMac = macVersion(of: path) else { throw OpenedFileError.noLongerThere(name: name) }
        records.files.append(
            FileOnBothSides(
                id: id, home: .guest, guest: place, guestVersion: version, mac: path, macVersion: onMac,
                digest: digest, usedAt: timing.date()))
        save()
        watch()
        try await host.mac.show(path)
    }

    // MARK: - Saves

    func look() async {
        guard !isLooking else { return }
        isLooking = true
        defer { isLooking = false }
        guard let agent = await agent(), agent.isConnected else { return }
        let files = records.files
        for user in Set(files.filter { $0.home == .mac }.map(\.guest.user)) {
            guard let listed = try? await list(as: user, agent: agent) else { continue }
            for file in files where file.home == .mac && file.guest.user == user && asking[file.id] == nil {
                guard let found = listed[file.guest.path.split(separator: "/").last.map(String.init) ?? ""] else {
                    changing[file.id] = nil
                    continue
                }
                let mark = FileOnBothSides.GuestMark(size: found.size ?? 0, modified: found.modified)
                if isSettled(file, was: file.guestMark, is: mark) {
                    await bring(file, mark: mark, agent: agent)
                }
            }
        }
        for file in files where file.home == .guest && asking[file.id] == nil {
            guard let version = macVersion(of: file.mac) else { continue }
            if isSettled(file, was: Self.mark(of: file.macVersion), is: Self.mark(of: version)) {
                await push(file, version: version, agent: agent)
            }
        }
        await clear(agent: agent)
    }

    private static func mark(of version: MacFileVersion) -> FileOnBothSides.GuestMark {
        FileOnBothSides.GuestMark(
            size: version.size,
            modified: Date(
                timeIntervalSince1970: Double(version.modifiedSeconds) + Double(version.modifiedNanoseconds) / 1e9))
    }

    private func isSettled(_ file: FileOnBothSides, was: FileOnBothSides.GuestMark?, is mark: FileOnBothSides.GuestMark)
        -> Bool
    {
        guard mark != was else {
            changing[file.id] = nil
            return false
        }
        defer { changing[file.id] = mark }
        return changing[file.id] == mark
    }

    // What a look read from the guest: its content waits in `staged` until it is in the Mac's file or refused.
    private struct GuestSave: Sendable {
        var staged: String
        var version: String
        var digest: String
        var mark: FileOnBothSides.GuestMark
    }

    // A failure of the connection, or a change while the file was read, waits for the next look.
    private func bring(_ file: FileOnBothSides, mark: FileOnBothSides.GuestMark, agent: any GuestAgent) async {
        let staged = folder.appending(path: Self.stagedPrefix + file.id.uuidString).path(percentEncoded: false)
        let save: GuestSave
        do {
            let (version, digest) = try await fetch(
                file.guest, into: try host.files.createFile(staged), named: file.name, agent: agent)
            save = GuestSave(staged: staged, version: version, digest: digest, mark: mark)
        } catch {
            try? host.files.remove(staged)
            guard let error = error as? OpenedFileError else {
                return log("A save of an open file did not come from the guest: \(error)")
            }
            changing[file.id] = nil
            update(file.id) { $0.guestMark = mark }
            return say(about: file.id) { [host] in await host.questions.tell(.saving, FailureReason(error)) }
        }
        changing[file.id] = nil
        guard save.digest != file.digest else { return end(save, of: file.id, isSaved: !file.isUnsaved) }
        var problem = await problem(of: file, taking: save.digest)
        if problem == nil {
            do {
                try write(save, of: file.id)
                return end(save, of: file.id, isSaved: true)
            } catch {
                problem = .notWritten(FailureReason(error))
            }
        }
        guard let problem else { return }
        say(about: file.id) { await self.choose(save, for: file, problem) }
    }

    // The person's answer may take long: the other files' saves go on meanwhile, and this one's wait.
    private func say(about id: UUID, _ words: @escaping @Sendable () async -> Void) {
        asking[id] = Task {
            await words()
            asking[id] = nil
        }
    }

    private func choose(_ save: GuestSave, for file: FileOnBothSides, _ first: UnsavedFileProblem) async {
        var problem = first
        while true {
            do {
                switch await host.questions.choose(file.name, problem) {
                case .replace:
                    guard handles[file.id] != nil else {
                        problem = .gone
                        continue
                    }
                    try write(save, of: file.id)
                case .saveCopy(let path):
                    let handle = try host.mac.create(path)
                    try host.mac.overwrite(handle, with: save.staged)
                    handles[file.id] = handle
                    update(file.id) {
                        $0.mac = path
                        $0.macVersion = host.mac.version(of: handle) ?? $0.macVersion
                        $0.isWritable = true
                    }
                case .discard:
                    return end(save, of: file.id, isSaved: false)
                case .unanswered:
                    try? host.files.remove(save.staged)
                    return
                }
                return end(save, of: file.id, isSaved: true)
            } catch {
                problem = .notWritten(FailureReason(error))
            }
        }
    }

    private func write(_ save: GuestSave, of id: UUID) throws {
        guard let handle = handles[id] else { throw POSIXError(.ENOENT) }
        try host.mac.overwrite(handle, with: save.staged)
        update(id) { $0.macVersion = host.mac.version(of: handle) ?? $0.macVersion }
    }

    // `isSaved`: false when the person keeps it in the guest alone.
    private func end(_ save: GuestSave, of id: UUID, isSaved: Bool) {
        try? host.files.remove(save.staged)
        update(id) {
            $0.isUnsaved = !isSaved
            $0.guestVersion = save.version
            $0.guestMark = save.mark
            $0.digest = save.digest
            $0.usedAt = timing.date()
        }
    }

    // Nil when the Mac's file is as it was, whatever its date says.
    private func problem(of file: FileOnBothSides, taking digest: String) async -> UnsavedFileProblem? {
        // Mac apps save by a new file in the old one's place, which the launcher's descriptor does not follow.
        if handles[file.id].flatMap({ host.mac.version(of: $0) }) == nil {
            handles[file.id] = nil
            do {
                handles[file.id] = try host.mac.open(file.mac, writing: file.isWritable)
            } catch POSIXError.ENOENT {
                return .gone
            } catch {
                return .notWritten(FailureReason(error))
            }
        }
        guard let handle = handles[file.id], let version = host.mac.version(of: handle) else { return .gone }
        guard file.isWritable else { return .readOnly }
        guard version != file.macVersion else { return nil }
        let now = try? await self.digest(of: handle)
        return now == file.digest || now == digest ? nil : .changedOnMac
    }

    private func digest(of file: HandedFile) async throws -> String {
        let source = try host.mac.source(of: file)
        while try await source.read(upTo: 1 << 20) != nil {}
        return try await source.finish()
    }

    private func push(_ file: FileOnBothSides, version: MacFileVersion, agent: any GuestAgent) async {
        var parent = file.guest
        parent.path = file.guest.path.split(separator: "/").dropLast().joined(separator: "/")
        do {
            guard version.size <= OpenedFileLimits.maximumSize else { throw OpenedFileError.tooLarge(name: file.name) }
            let (upload, digest) = try await send(
                try host.files.openFile(file.mac), size: version.size, into: parent, agent: agent)
            if digest == file.digest {
                _ = try? await agent.homeFiles(.discard(parent, upload: upload))
                changing[file.id] = nil
                return update(file.id) {
                    $0.macVersion = version
                    $0.isUnsaved = false
                }
            }
            var place = file.guest
            let inGuest: String
            do {
                inGuest = try await agent.changeHome(.replace(place, upload: upload, version: file.guestVersion)) ?? ""
            } catch is HomeFileRefusal {
                let name = place.path.split(separator: "/").last.map(String.init) ?? file.name
                let beside = try await finish(upload, in: parent, as: name, agent: agent)
                place.path = parent.path.isEmpty ? beside.name : parent.path + "/" + beside.name
                inGuest = try await self.version(of: place, agent: agent)
                say(about: file.id) { [host] in await host.questions.savedBeside(name, beside.name) }
            }
            changing[file.id] = nil
            update(file.id) {
                $0.guest = place
                $0.guestVersion = inGuest
                $0.macVersion = version
                $0.digest = digest
                $0.isUnsaved = false
                $0.usedAt = timing.date()
            }
        } catch let refusal as HomeFileRefusal where refusal != .notSignedIn {
            giveUp(on: file, version, OpenedFileError.guestRefused(refusal, name: file.name))
        } catch let error as OpenedFileError {
            giveUp(on: file, version, error)
        } catch {
            log("A save of an open file did not reach the guest: \(error)")
        }
    }

    // Said once: the next save is tried again.
    private func giveUp(on file: FileOnBothSides, _ version: MacFileVersion, _ error: OpenedFileError) {
        changing[file.id] = nil
        update(file.id) {
            $0.macVersion = version
            $0.isUnsaved = true
        }
        say(about: file.id) { [host] in await host.questions.tell(.saving, FailureReason(error)) }
    }

    // Copies nobody used for a week go once both sides have the same.
    private func clear(agent: any GuestAgent) async {
        let limit = timing.date().addingTimeInterval(-OpenedFileLimits.kept)
        for file in records.files
        where file.usedAt < limit && changing[file.id] == nil && asking[file.id] == nil && !file.isUnsaved {
            switch file.home {
            case .mac:
                do {
                    try await agent.changeHome(.remove(file.guest, version: file.guestVersion))
                } catch HomeFileRefusal.noSuchFile {
                } catch {
                    continue
                }
            case .guest:
                try? host.files.remove(folder.appending(path: file.id.uuidString).path(percentEncoded: false))
            }
            forget(file.id)
        }
    }

    // MARK: - The guest's files

    private func list(as user: String, agent: any GuestAgent) async throws -> [String: HomeFile] {
        let folder = HomePlace(user: user, folder: .home, path: OpenedFileLimits.folder)
        var found: [String: HomeFile] = [:]
        var after: HomeFilePage.Mark?
        repeat {
            let reply = try await agent.homeFiles(.list(folder, limit: HomeFileRequest.maximumPage, after: after))
            guard case .page(let page) = reply else { throw Self.refusal(reply) }
            for file in page.items where file.kind == .file {
                found[file.name] = file
            }
            after = page.hasMore ? page.items.last.map(HomeFilePage.Mark.init) : nil
        } while after != nil && found.count < 4 * OpenedFileLimits.maximumFiles
        return found
    }

    private func version(of place: HomePlace, agent: any GuestAgent) async throws -> String {
        try await chunk(of: place, offset: 0, length: 1, version: nil, agent: agent).version
    }

    private func chunk(of place: HomePlace, offset: UInt64, length: Int, version: String?, agent: any GuestAgent)
        async throws -> HomeFileChunk
    {
        let reply = try await agent.homeFiles(.read(place, offset: offset, length: length, version: version))
        guard case .chunk(let chunk) = reply else { throw Self.refusal(reply) }
        return chunk
    }

    private func fetch(
        _ place: HomePlace, into sink: any HostByteSink, named name: String, agent: any GuestAgent
    ) async throws -> (version: String, digest: String) {
        do {
            var offset: UInt64 = 0
            var version: String?
            while true {
                let chunk = try await chunk(
                    of: place, offset: offset, length: HomeFileRequest.maximumChunk, version: version, agent: agent)
                guard chunk.size <= OpenedFileLimits.maximumSize else { throw OpenedFileError.tooLarge(name: name) }
                try await sink.write(chunk.data)
                offset += UInt64(chunk.data.count)
                version = chunk.version
                if offset >= chunk.size {
                    return (chunk.version, try await sink.finish())
                }
            }
        } catch {
            await sink.cancel()
            throw error
        }
    }

    private func send(
        _ source: any HostByteSource, size: UInt64, into folder: HomePlace, agent: any GuestAgent
    ) async throws -> (upload: String, digest: String) {
        let upload = UUID().uuidString.replacing("-", with: "").lowercased()
        var offset: UInt64 = 0
        do {
            while let data = try await source.read(upTo: HomeFileRequest.maximumChunk) {
                try await write(data, at: offset, of: size, to: upload, in: folder, agent: agent)
                offset += UInt64(data.count)
                guard offset <= OpenedFileLimits.maximumSize else { throw HomeFileRefusal.changed }
            }
            if offset == 0 {
                try await write(Data(), at: 0, of: size, to: upload, in: folder, agent: agent)
            }
            return (upload, try await source.finish())
        } catch {
            await source.cancel()
            _ = try? await agent.homeFiles(.discard(folder, upload: upload))
            throw error
        }
    }

    private func write(
        _ data: Data, at offset: UInt64, of size: UInt64, to upload: String, in folder: HomePlace,
        agent: any GuestAgent
    ) async throws {
        let reply = try await agent.homeFiles(
            .write(
                folder, upload: upload, offset: offset, data: data, begins: offset == 0,
                size: offset == 0 ? size : nil))
        guard case .done = reply else { throw Self.refusal(reply) }
    }

    private func finish(_ upload: String, in folder: HomePlace, as name: String, agent: any GuestAgent) async throws
        -> HomeFile
    {
        let reply = try await agent.homeFiles(.finish(folder, upload: upload, name: name))
        guard case .file(let file) = reply else {
            _ = try? await agent.homeFiles(.discard(folder, upload: upload))
            throw Self.refusal(reply)
        }
        return file
    }

    private static func refusal(_ reply: HomeFileReply) -> any Error {
        if case .refused(let refusal) = reply { return refusal }
        return ServiceError.guestRequestFailed("The agent answered for another request.")
    }

    // MARK: - The records

    private func macVersion(of path: String) -> MacFileVersion? {
        guard let status = host.files.status(of: path), status.kind == .file else { return nil }
        // Mac apps save by a new file in the old one's place, so a copy is followed by its path.
        return MacFileVersion(
            inode: 0, size: status.size, modifiedSeconds: status.modifiedSeconds,
            modifiedNanoseconds: status.modifiedNanoseconds)
    }

    private func update(_ id: UUID, _ change: (inout FileOnBothSides) -> Void) {
        guard let index = records.files.firstIndex(where: { $0.id == id }) else { return }
        change(&records.files[index])
        save()
    }

    private func forget(_ id: UUID) {
        records.files.removeAll { $0.id == id }
        handles[id] = nil
        changing[id] = nil
        save()
    }

    private func save() {
        do {
            try host.store.save(records, in: folder)
        } catch {
            log("The files open on both sides were not recorded: \(error)")
        }
    }
}
