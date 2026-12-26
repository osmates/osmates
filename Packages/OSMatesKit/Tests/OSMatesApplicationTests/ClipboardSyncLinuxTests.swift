import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Linux guest's clipboard follows the same setting, limits and marks as the others' (ADR-0290).
extension ClipboardSyncTests {
    static let linuxFolder = "/home/me/.cache/OSMates Clipboard"

    @Test func linuxTakesTheTextAndImageOfAPaste() async throws {
        let sync = await makeSync(system: .linux)
        let content = ClipboardContent(text: "Xin chào\nViệt Nam", image: try Self.image())

        await sync.paste(pasted(content))

        #expect(guest.clipboardSets.map(\.content) == [content], "with LF")
        #expect(pressed == [1])
        let carry = await sync.status.lastCarry
        #expect(carry?.parts == [.text, .image] && carry?.leftOut.isEmpty == true)
    }

    @Test func linuxPastesFilesAfterTheyArrive() async throws {
        guest.clipboardStagingFolder = Self.linuxFolder
        files[file: "/Users/me/Ảnh.png"] = Data("pixels".utf8)
        let sync = await makeSync(system: .linux)

        await sync.paste(pasted(ClipboardContent(text: "Ảnh.png", files: ["/Users/me/Ảnh.png"])))

        let sets = guest.clipboardSets
        #expect(sets.count == 2 && sets.first?.content == ClipboardContent())
        let paths = try #require(sets.last?.content.files)
        #expect(paths.count == 1 && paths[0].hasPrefix(Self.linuxFolder + "/") && paths[0].hasSuffix("/Ảnh.png"))
        let tar = try #require(guest.commands.last)
        #expect(tar.arguments == ["osmates-agent", "archive", "extract", Self.linuxFolder] && tar.runsOnDesktop)
        #expect(pressed == [2])
    }

    // A share's file goes to the guest as its path; one from the guest is copied, as nothing a program there offers may
    // name a place on the Mac.
    @Test func linuxFilesInAShareAreCopiedToTheMac() async throws {
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))], guestRoot: "/mnt/osmates")
        files[file: "/Users/me/work/a.txt"] = Data("a".utf8)
        guest.clipboardStagingFolder = Self.linuxFolder
        let sync = ClipboardSync(
            sharing: .both, host: ClipboardHost(pasteboard: pasteboard, files: files, folder: folder),
            guest: { [guest] in AgentGuestClipboard(agent: guest, system: .linux) }, pressPaste: {},
            shares: { _ in shares }, timing: ClipboardSync.Timing(watch: .milliseconds(20), retry: .milliseconds(5)))
        await sync.observe(agentIsReady: true, user: "me")

        await sync.paste(pasted(ClipboardContent(files: ["/Users/me/work/a.txt"])))
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent(files: ["/mnt/osmates/work/a.txt"])])
        #expect(guest.commands.isEmpty)

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["/mnt/osmates/work/a.txt"]), fileBytes: 1)
        try await settle()
        #expect(pasteboard.writes.isEmpty)
        await sync.windowResignedKey()
        try await eventually(every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        let paths = try #require(pasteboard.writes.first?.content.files)
        #expect(paths.count == 1 && paths[0].hasPrefix(folder + "/") && paths[0].hasSuffix("/a.txt"))
        #expect(
            guest.commands.last?.arguments
                == ["osmates-agent", "archive", "create", "-C", "/mnt/osmates/work", "a.txt"])
    }

    @Test func linuxCarriesTextToTheMacWhileKey() async throws {
        let sync = await makeSync(system: .linux)
        await sync.windowBecameKey()
        try await settle()

        guest.copyInGuest(ClipboardContent(text: "one\ntwo\r\n"))

        try await eventually(every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "one\ntwo\r\n"), "as the guest has it")
        #expect(await sync.status.lastCarry?.direction == .toMac)
    }

    @Test func linuxCarriesAnImageToTheMac() async throws {
        let sync = await makeSync(system: .linux)
        await sync.windowBecameKey()
        try await settle()
        let content = ClipboardContent(text: "caption", image: try Self.image())

        guest.copyInGuest(content)

        try await eventually(every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == content)
        #expect(await sync.status.lastCarry?.leftOut.isEmpty == true)
    }

    // Names go as the Mac has them, a decomposed one too, and two that differ only in case don't go.
    @Test(arguments: ["/home/me/.cache/OSMates Clipboard", "/private/tmp/OSMates Clipboard"])
    func unixNamesAreTheMacsOwn(staging: String) throws {
        let decomposed = "e\u{301}.txt"
        let names = try ClipboardFiles.names(of: ["/a/\(decomposed)", "/a/a:b?.txt"], in: staging)
        #expect(names.map { Array($0.utf8) } == [Array(decomposed.utf8), Array("a:b?.txt".utf8)])
        #expect(throws: ServiceError.self) {
            _ = try ClipboardFiles.names(of: ["/a/Makefile", "/b/makefile"], in: staging)
        }
        #expect(throws: ServiceError.self) { _ = try ClipboardFiles.names(of: ["/a/b\nc"], in: staging) }
    }

    // Two files that differ only in case would be one on the Mac.
    @Test func linuxNamesThatDifferInCaseAreLeftOutWithBoth() async throws {
        guest.clipboardStagingFolder = Self.linuxFolder
        let sync = await makeSync(system: .linux)
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["/home/me/Makefile", "/home/me/makefile"]), fileBytes: 2)
        try await settle()
        await sync.windowResignedKey()

        try await eventually(every: .milliseconds(5)) { await sync.status.lastCarry?.leftOut.isEmpty == false }
        let reason = try #require(await sync.status.lastCarry?.leftOut.first?.reason.description)
        #expect(reason.contains("Makefile") && reason.contains("makefile") && reason.contains("tell case apart"))
        #expect(pasteboard.writes.isEmpty && guest.commands.isEmpty)
    }

    @Test func linuxMarksConcealedContent() async throws {
        let sync = await makeSync(system: .linux)
        await sync.paste(pasted(ClipboardContent(text: "hunter2"), concealed: true))
        #expect(guest.clipboardSets.last?.concealed == true)

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "a token"), concealed: true)
        try await eventually(every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.concealed == true)
    }

    @Test func linuxFollowsEachDirection() async throws {
        let toGuest = await makeSync(.toGuest, system: .linux)
        await toGuest.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "stays in the guest"))
        try await settle()
        #expect(pasteboard.writes.isEmpty && guest.clipboardWatches == 0)

        let toMac = await makeSync(.toMac, system: .linux)
        await toMac.paste(pasted(ClipboardContent(text: "stays on the Mac")))
        #expect(guest.clipboardSets.isEmpty)
        #expect(await toMac.status.takesMacPaste == false)
    }

    // A desktop that lets no program share its clipboard says so, and ⌘V goes back to the guest.
    @Test func aLinuxDesktopWithoutAClipboardLeavesThePasteToTheGuest() async throws {
        let sync = await makeSync(system: .linux)
        #expect(await sync.status.takesMacPaste)
        guest.clipboardRefusal = .guestFeatureUnavailable("no clipboard")

        await sync.windowBecameKey()

        try await eventually(every: .milliseconds(5)) {
            await sync.status.channel == .unavailable("no clipboard")
        }
        #expect(await sync.status.takesMacPaste == false)
    }
}
