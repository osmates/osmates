import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication
@testable import OSMatesPlatform

// The files open on both sides, with real files on the Mac and a fake home in the guest (ADR-0283).
@Suite(.timeLimit(.minutes(1))) struct OpenedFilesTests {
    // The person at the Mac: what they answer, and what they were asked and told.
    final class Person: Sendable {
        let isInFront = Mutex(true)
        let opens = Mutex(true)
        let choice = Mutex(OpenedFileChoice.discard)
        let asked = Mutex<[String]>([])
        let problems = Mutex<[UnsavedFileProblem]>([])
        let told = Mutex<[String]>([])
        let shown = Mutex<[String]>([])
        // How often the Mac was asked whether a window is in front, and for how many looks that waits for a second.
        let arrived = Mutex(0)
        let waitsForOthers = Mutex(0)
        // Held, a question stays on screen.
        let isAway = Mutex(false)

        var questions: OpenedFileQuestions {
            OpenedFileQuestions(
                mayAsk: {
                    self.arrived.withLock { $0 += 1 }
                    for _ in 0..<self.waitsForOthers.withLock({ $0 }) where self.arrived.withLock({ $0 }) < 2 {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    return self.isInFront.withLock { $0 }
                },
                openOnMac: { name in
                    self.asked.withLock { $0.append(name) }
                    return self.opens.withLock { $0 }
                },
                choose: { _, problem in
                    self.problems.withLock { $0.append(problem) }
                    while self.isAway.withLock({ $0 }), !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    return self.choice.withLock { $0 }
                },
                savedBeside: { name, newName in self.told.withLock { $0.append("\(name) beside as \(newName)") } },
                tell: { step, reason in self.told.withLock { $0.append("\(step): \(reason)") } })
        }
    }

    // The Mac's files as they are, without opening an app.
    struct MacFiles: OpenedMacFiles {
        let system = SystemOpenedMacFiles()
        let person: Person

        func version(of file: HandedFile) -> MacFileVersion? { system.version(of: file) }
        func source(of file: HandedFile) throws -> any HostByteSource { try system.source(of: file) }
        func overwrite(_ file: HandedFile, with staged: String) throws { try system.overwrite(file, with: staged) }
        func open(_ path: String, writing: Bool) throws -> HandedFile { try system.open(path, writing: writing) }
        func create(_ path: String) throws -> HandedFile { try system.create(path) }
        func opensOnMac(_ name: String) -> Bool { system.opensOnMac(name) }
        func opensOnMac(at path: String) -> Bool { system.opensOnMac(at: path) }
        func show(_ path: String) async throws { person.shown.withLock { $0.append(path) } }
    }

    final class Store: OpenedFileStore {
        let records = Mutex<OpenedFileRecords?>(nil)
        func load(from folder: URL) -> OpenedFileRecords? { records.withLock { $0 } }
        func save(_ records: OpenedFileRecords, in folder: URL) throws { self.records.withLock { $0 = records } }
    }

    final class World: @unchecked Sendable {
        let folder: URL
        let person = Person()
        let store = Store()
        let agent = FakeGuestAgent()
        let now = Locked(Date(timeIntervalSince1970: 1_800_000_000))
        lazy var opened = make()

        init() throws {
            let temporary = FileManager.default.temporaryDirectory.appending(path: "opened-files-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            folder = temporary.resolvingSymlinksInPath().standardizedFileURL
            agent.desktop.apps = FakeGuestDesktop.apps([
                GuestApp(id: "Word", name: "Word", icon: String(repeating: "a", count: 64))
            ])
            agent.home = FakeHome(["home/Documents/": Data(), "home/Documents/plan.txt": Data("guest".utf8)])
        }

        deinit {
            try? FileManager.default.removeItem(at: folder)
        }

        func make() -> OpenedFiles {
            let agent = agent
            return OpenedFiles(
                folder: bundle,
                host: OpenedFiles.Host(
                    files: HostFiles(), mac: MacFiles(person: person), store: store, questions: person.questions),
                timing: OpenedFiles.Timing(
                    look: .seconds(3600), idleLook: .seconds(3600), date: { [now] in now.value }),
                agent: { agent })
        }

        // The machine's folder: HostFiles writes along no link, which /var is.
        var bundle: URL { URL(filePath: realFolder).appending(path: "opened-files") }
        var realFolder: String {
            guard let real = realpath(folder.path(percentEncoded: false), nil) else { return folder.path }
            defer { free(real) }
            return String(cString: real)
        }

        func file(_ name: String, _ text: String) throws -> String {
            let path = realFolder + "/" + name
            try Data(text.utf8).write(to: URL(filePath: path))
            return path
        }

        func text(_ path: String) throws -> String {
            String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self)
        }

        func open(_ path: String, writing: Bool = true, shares: SharePaths? = nil) async throws {
            try await opened.open(
                OpenedFiles.Handed(file: SystemOpenedMacFiles().open(path, writing: writing), isWritable: writing),
                with: "Word", as: "person", shares: shares, agent: agent)
        }

        func openOnMac(_ file: GuestFileReference, shares: SharePaths? = nil) async -> GuestHostAnswer {
            await opened.openOnMac(file, as: "person", machine: "Windows", shares: shares, agent: agent)
        }

        func guestSaves(_ name: String, _ text: String) {
            agent.home.files["home/Opened from Mac/" + name] = Data(text.utf8)
        }

        // A change is taken once it looks the same twice.
        func look() async {
            await opened.look()
            await opened.look()
            for question in await opened.asking.values { await question.value }
        }
    }

    // MARK: - The Mac's file in a Windows app

    @Test func aMacFileOpensThroughACopyWhoseSavesComeBack() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        let inode = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
        try await world.open(path)
        #expect(world.agent.home.files["home/Opened from Mac/report.docx"] == Data("first".utf8))
        #expect(
            world.agent.desktop.openedFiles == [
                .place(HomePlace(user: "person", folder: .home, path: "Opened from Mac/report.docx"))
            ])
        world.guestSaves("report.docx", "second, longer")
        await world.opened.look()
        #expect(try world.text(path) == "first", "a file still being written waits")
        await world.opened.look()
        #expect(try world.text(path) == "second, longer")
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int == inode)
        #expect(world.person.problems.withLock { $0 }.isEmpty)
        world.guestSaves("report.docx", "3")
        await world.look()
        #expect(try world.text(path) == "3")
    }

    @Test func aSharedFileOpensWhereItIs() async throws {
        let world = try World()
        let path = try world.file("shared.txt", "shared")
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: world.realFolder))], guestRoot: "Z:\\")
        try await world.open(path, shares: shares)
        let inGuest = try #require(shares.guestPath(of: path)?.path)
        #expect(world.agent.desktop.openedFiles == [.path(inGuest)])
        #expect(world.agent.home.files["home/Opened from Mac/shared.txt"] == nil)
    }

    @Test func openingItAgainKeepsTheOneCopy() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        try await world.open(path)
        try await world.open(path)
        #expect(world.agent.desktop.openedFiles.count == 2)
        #expect(await world.opened.records.files.count == 1)
        try Data("changed on the Mac".utf8).write(to: URL(filePath: path))
        try await world.open(path)
        #expect(await world.opened.records.files.count == 1)
        #expect(world.agent.home.files["home/Opened from Mac/report.docx"] == Data("changed on the Mac".utf8))
    }

    @Test func aFileChangedOnBothSidesAsks() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        try await world.open(path)
        try Data("the Mac's own".utf8).write(to: URL(filePath: path))
        world.guestSaves("report.docx", "the guest's")
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.changedOnMac])
        #expect(try world.text(path) == "the Mac's own", "Don't Save leaves it")
        world.person.choice.withLock { $0 = .replace }
        world.guestSaves("report.docx", "the guest's, again")
        await world.look()
        #expect(world.person.problems.withLock { $0 }.count == 2)
        #expect(try world.text(path) == "the guest's, again")
    }

    // As TextEdit and most Mac apps save: a new file takes the old one's place.
    @Test func aFileAMacAppSavedByReplacingItIsFollowed() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        try await world.open(path)
        try Data("first".utf8).write(to: URL(filePath: path), options: .atomic)
        world.guestSaves("report.docx", "the guest's")
        await world.look()
        #expect(world.person.problems.withLock { $0 }.isEmpty, "the same content")
        #expect(try world.text(path) == "the guest's")

        try Data("the Mac's own".utf8).write(to: URL(filePath: path), options: .atomic)
        world.guestSaves("report.docx", "the guest's, again")
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.changedOnMac])
        #expect(try world.text(path) == "the Mac's own")

        try await world.open(path)
        #expect(await world.opened.records.files.count == 1)
        #expect(world.agent.home.files["home/Opened from Mac/report.docx"] == Data("the guest's, again".utf8))
        #expect(world.agent.home.files["home/Opened from Mac/report 2.docx"] == Data("the Mac's own".utf8))
    }

    @Test func aReadOnlyFileIsSavedAsACopyTheNextSavesFollow() async throws {
        let world = try World()
        let path = try world.file("theirs.txt", "first")
        let copy = world.realFolder + "/copy.txt"
        world.person.choice.withLock { $0 = .saveCopy(path: copy) }
        try await world.open(path, writing: false)
        world.guestSaves("theirs.txt", "changed")
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.readOnly])
        #expect(try world.text(path) == "first")
        #expect(try world.text(copy) == "changed")
        world.guestSaves("theirs.txt", "changed twice")
        await world.look()
        #expect(world.person.problems.withLock { $0 }.count == 1)
        #expect(try world.text(copy) == "changed twice")
    }

    @Test func aDeletedFileIsNotBroughtBackUnasked() async throws {
        let world = try World()
        let path = try world.file("gone.txt", "first")
        try await world.open(path)
        try FileManager.default.removeItem(atPath: path)
        world.guestSaves("gone.txt", "changed")
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.gone])
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    // A worker that starts again has no descriptor of the launcher's, and opens the file by its path.
    @Test func aSaveMadeWhileNoWorkerRanComesBack() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        try await world.open(path)
        await world.opened.stop()
        world.guestSaves("report.docx", "while it was away")
        world.opened = world.make()
        await world.opened.start(revertedAt: nil)
        await world.look()
        #expect(try world.text(path) == "while it was away")
        await world.opened.stop()
    }

    // The guest's older copy after a revert is no save.
    @Test func aRevertEndsWhatWasOpen() async throws {
        let world = try World()
        let path = try world.file("report.docx", "first")
        try await world.open(path)
        await world.opened.stop()
        world.guestSaves("report.docx", "older")
        world.opened = world.make()
        await world.opened.start(revertedAt: Date(timeIntervalSince1970: 1_800_000_100))
        await world.look()
        #expect(try world.text(path) == "first")
        #expect(await world.opened.records.files.isEmpty)
    }

    @Test func aCopyNobodyUsedForAWeekGoes() async throws {
        let world = try World()
        try await world.open(try world.file("report.docx", "first"))
        world.now.withLock { $0 += OpenedFileLimits.kept + 1 }
        await world.opened.look()
        #expect(world.agent.home.files["home/Opened from Mac/report.docx"] == nil)
        #expect(await world.opened.records.files.isEmpty)
    }

    @Test func leftoversGoWhenTheWorkerStarts() async throws {
        let world = try World()
        let (old, recent) = (
            world.bundle.appending(path: UUID().uuidString), world.bundle.appending(path: UUID().uuidString)
        )
        let staged = world.bundle.appending(path: ".staged-" + UUID().uuidString)
        for (folder, age) in [(old, OpenedFileLimits.kept + 60), (recent, 60)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: "plan.txt").path(percentEncoded: false)
            try Data("copy".utf8).write(to: URL(filePath: copy))
            let modified = world.now.withLock { $0 }.addingTimeInterval(-age)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy)
        }
        try Data("staged".utf8).write(to: staged)
        await world.opened.start(revertedAt: nil)
        let left = [old, recent, staged].map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        #expect(left == [false, true, false])
    }

    @Test func otherFilesAreSavedWhileAQuestionWaits() async throws {
        let world = try World()
        let (asked, other) = (try world.file("asked.txt", "first"), try world.file("other.txt", "first"))
        try await world.open(asked, writing: false)
        try await world.open(other)
        world.person.isAway.withLock { $0 = true }
        world.guestSaves("asked.txt", "changed")
        await world.opened.look()
        await world.opened.look()
        world.guestSaves("other.txt", "changed too")
        await world.opened.look()
        await world.opened.look()
        #expect(try world.text(other) == "changed too")
        #expect(await world.opened.asking.count == 1)
        world.person.isAway.withLock { $0 = false }
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.readOnly], "asked once")
    }

    @Test func aQuestionNobodyAnsweredIsAskedAgain() async throws {
        let world = try World()
        let path = try world.file("theirs.txt", "first")
        try await world.open(path, writing: false)
        world.person.choice.withLock { $0 = .unanswered }
        world.guestSaves("theirs.txt", "changed")
        await world.look()
        let copy = world.realFolder + "/copy.txt"
        world.person.choice.withLock { $0 = .saveCopy(path: copy) }
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.readOnly, .readOnly])
        #expect(try world.text(copy) == "changed")
    }

    // Don't Save says the changes stay in Windows.
    @Test func whatThePersonDidNotSaveStaysInTheGuest() async throws {
        let world = try World()
        let path = try world.file("theirs.txt", "first")
        try await world.open(path, writing: false)
        world.guestSaves("theirs.txt", "changed")
        await world.look()
        #expect(world.person.problems.withLock { $0 } == [.readOnly])
        world.now.withLock { $0 += OpenedFileLimits.kept + 1 }
        await world.look()
        #expect(world.agent.home.files["home/Opened from Mac/theirs.txt"] == Data("changed".utf8))
    }

    @Test func aFileLargerThanTheLimitIsRefused() async throws {
        let world = try World()
        let path = try world.file("large.bin", "")
        #expect(truncate(path, off_t(OpenedFileLimits.maximumSize) + 1) == 0)
        await #expect(throws: OpenedFileError.tooLarge(name: "large.bin")) { try await world.open(path) }
        #expect(world.agent.home.parts.isEmpty)
    }

    // MARK: - The guest's file in a Mac app

    static let plan = GuestFileReference.home("Documents/plan.txt")

    func shown(_ world: World) async throws -> String {
        try await eventually(timeout: .seconds(20)) { world.person.shown.withLock { !$0.isEmpty } }
        return try #require(world.person.shown.withLock { $0.last })
    }

    @Test func aGuestFileOpensOnTheMacQuarantinedAndItsSavesGoBack() async throws {
        let world = try World()
        #expect(await world.openOnMac(Self.plan).status == .done)
        let path = try await shown(world)
        #expect(world.person.asked.withLock { $0 } == ["plan.txt"])
        #expect(path.hasPrefix(world.bundle.path(percentEncoded: false)) && path.hasSuffix("/plan.txt"))
        #expect(try world.text(path) == "guest")
        #expect(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) > 0)

        try Data("from the Mac".utf8).write(to: URL(filePath: path), options: .atomic)
        await world.look()
        #expect(world.agent.home.files["home/Documents/plan.txt"] == Data("from the Mac".utf8))
        #expect(world.person.told.withLock { $0 }.isEmpty)
    }

    @Test func aGuestFileThatChangedMeanwhileKeepsBoth() async throws {
        let world = try World()
        _ = await world.openOnMac(Self.plan)
        let path = try await shown(world)
        world.agent.home.files["home/Documents/plan.txt"] = Data("the guest went on".utf8)
        try Data("from the Mac".utf8).write(to: URL(filePath: path))
        await world.look()
        #expect(world.agent.home.files["home/Documents/plan.txt"] == Data("the guest went on".utf8))
        #expect(world.agent.home.files["home/Documents/plan 2.txt"] == Data("from the Mac".utf8))
        #expect(world.person.told.withLock { $0 } == ["plan.txt beside as plan 2.txt"])
    }

    @Test func aSharedGuestFileOpensAsTheMacsOwn() async throws {
        let world = try World()
        let path = try world.file("shared.txt", "shared")
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: world.realFolder))], guestRoot: "Z:\\")
        let inGuest = try #require(shares.guestPath(of: path)?.path)
        #expect(await world.openOnMac(.path(inGuest), shares: shares).status == .done)
        #expect(try await shown(world) == path)
    }

    @Test func theGuestOpensNothingByItself() async throws {
        let world = try World()
        for name in ["run.command", "setup.pkg", "disk.dmg", "link.webloc", "Trick.APP", "profile.mobileconfig"] {
            #expect(await world.openOnMac(.home("Documents/" + name)).status == .refused, "\(name)")
        }
        world.person.isInFront.withLock { $0 = false }
        #expect(await world.openOnMac(Self.plan).status == .refused)
        world.person.isInFront.withLock { $0 = true }
        #expect(await world.openOnMac(.path("C:\\Windows\\win.ini")).status == .refused)
        #expect(await world.openOnMac(.home("Documents/none.txt")).status == .refused)
        #expect(world.person.asked.withLock { $0 }.isEmpty && world.person.shown.withLock { $0 }.isEmpty)
    }

    // A program that asks again and again is refused for a while after one Don't Open.
    @Test func requestsAtOnceShowOneQuestion() async throws {
        let world = try World()
        world.person.waitsForOthers.withLock { $0 = 50 }
        let (opened, agent) = (world.opened, world.agent)
        let ask = { @Sendable in
            await opened.openOnMac(Self.plan, as: "person", machine: "Windows", shares: nil, agent: agent).status
        }
        async let first = ask()
        async let second = ask()
        let answers = await [first, second]
        #expect(answers.filter { $0 == .done }.count == 1 && answers.filter { $0 == .refused }.count == 1)
        try await eventually(timeout: .seconds(20)) { world.person.asked.withLock { $0.count } == 1 }
    }

    @Test func dontOpenQuietsTheNextQuestions() async throws {
        let world = try World()
        world.person.opens.withLock { $0 = false }
        #expect(await world.openOnMac(Self.plan).status == .done)
        try await eventually(timeout: .seconds(20)) { world.person.asked.withLock { $0.count } == 1 }
        try await eventually(timeout: .seconds(20)) { await world.openOnMac(Self.plan).status == .refused }
        #expect(world.person.shown.withLock { $0 }.isEmpty)
        world.now.withLock { $0 += 31 }
        world.person.opens.withLock { $0 = true }
        #expect(await world.openOnMac(Self.plan).status == .done)
        _ = try await shown(world)
    }
}

@Suite struct SystemOpenedMacFilesTests {
    @Test func namesTheMacWouldRunStayInTheGuest() {
        let files = SystemOpenedMacFiles()
        for name in ["a.txt", "report.docx", "photo.jpeg", "table.csv", "README", "movie.mp4", "page.pages"] {
            #expect(files.opensOnMac(name), "\(name)")
        }
        for name in ["a.sh", "a.Command", "a.terminal", "a.app", "a.iso", "a.dmg", "a.url", "a.txt.\u{200B}command"] {
            #expect(!files.opensOnMac(name), "\(name)")
        }
    }

    // The guest sets the permissions of what it writes into a share, and Terminal runs a program without an extension.
    @Test func aProgramInAShareStaysClosed() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = SystemOpenedMacFiles()
        func opens(_ name: String, _ mode: mode_t) throws -> Bool {
            let path = folder.appending(path: name).path(percentEncoded: false)
            try Data("#!/bin/sh\n".utf8).write(to: URL(filePath: path))
            #expect(chmod(path, mode) == 0)
            return files.opensOnMac(at: path)
        }
        #expect(try opens("README", 0o644))
        #expect(try !opens("notes", 0o755))
        #expect(try !opens("notes.osmatesunknown", 0o755))
        #expect(try opens("notes.txt", 0o755), "TextEdit opens it by its name")
        #expect(try !opens("notes.command", 0o644))
    }

    @Test func aFileInTheTrashIsGone() {
        #expect(SystemOpenedMacFiles.isInTrash("/Users/person/.Trash/a.txt"))
        #expect(SystemOpenedMacFiles.isInTrash("/Volumes/Work/.Trashes/501/a.txt"))
        #expect(!SystemOpenedMacFiles.isInTrash("/Users/person/Trash/a.txt"))
    }

    // Its tags and permissions are the person's.
    @Test func overwritingKeepsTheFileItself() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (path, staged) = (folder.appending(path: "a.txt").path, folder.appending(path: "staged").path)
        try Data("a longer text".utf8).write(to: URL(filePath: path))
        try Data("short".utf8).write(to: URL(filePath: staged))
        #expect(chmod(path, 0o600) == 0 && setxattr(path, "com.osmates.test", "x", 1, 0, 0) == 0)
        let files = SystemOpenedMacFiles()
        let file = try files.open(path, writing: true)
        let before = try #require(files.version(of: file))
        try files.overwrite(file, with: staged)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "short")
        #expect(files.version(of: file)?.inode == before.inode)
        #expect(getxattr(path, "com.osmates.test", nil, 0, 0, 0) == 1)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: (any Error).self) { try files.overwrite(try files.open(path, writing: false), with: staged) }
    }
}
