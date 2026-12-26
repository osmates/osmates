import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// The library window's words and the engine's actions as its menus, toolbar and context menu show them (ADR-0155).
@MainActor
@Suite struct LibraryWordsTests {
    static let items = LibraryFixtures.items()

    func entry(_ name: String) throws -> LibraryEntry {
        try #require(Self.items.first { $0.name == name })
    }

    @Test func aRowSaysThePhaseAndVoiceOverWhatQualifiesIt() throws {
        let ubuntu = try entry("Ubuntu")
        #expect(LibraryWords.status(of: ubuntu) == MachineStatus.Phase.running.title())
        #expect(LibraryWords.accessibilityStatus(of: ubuntu).contains("Claude Code"))
        #expect(LibraryWords.status(of: try entry("Fedora")).hasSuffix("34%"))
    }

    // ADR-0271: the row says what became of a Shut Down instead of Running, once.
    @Test func aRowSaysWhatBecameOfAShutDown() throws {
        var ubuntu = try entry("Ubuntu")
        ubuntu.shutDownRequest = .asked
        #expect(LibraryWords.status(of: ubuntu) == "Shutting Down")
        ubuntu.shutDownRequest = .unanswered
        #expect(LibraryWords.status(of: ubuntu) == "Did Not Shut Down")
        #expect(LibraryWords.accessibilityStatus(of: ubuntu) == "Did Not Shut Down, Claude Code is using it")
    }

    // The search matches "Unknown system", the word of a machine osmatesd does not describe.
    @Test func theSearchMatchesTheRowsWords() throws {
        let words = LibraryWords.rowWords
        let ci = try entry("ci-runner")
        #expect(words.system(ci.system) == "Unknown system")
        #expect(ci.matches("unknown", statusText: words.status, systemText: words.system))
        #expect(
            try entry("Windows 11").matches("windows off", statusText: words.status, systemText: words.system))
        #expect(try entry("Ubuntu").matches("claude", statusText: words.status, systemText: words.system))
        // And the host name (ADR-0235).
        #expect(
            try entry("Máy ảo của tôi").matches("may-ao", statusText: words.status, systemText: words.system))
    }

    @Test func aDiscInTheDriveIsChanged() throws {
        var ubuntu = try entry("Ubuntu")
        ubuntu.configuration?.disc = nil
        #expect(LibraryWords.title(of: .insertDisc, for: ubuntu) == MachineAction.insertDisc.title)
        ubuntu.configuration?.disc = URL(filePath: "/Users/ana/tools.iso")
        #expect(LibraryWords.title(of: .insertDisc, for: ubuntu) != MachineAction.insertDisc.title)
        #expect(LibraryWords.title(of: .delete, for: ubuntu) == MachineAction.delete.title)
    }

    // An ellipsis only where it asks first (ADR-0284).
    @Test func duplicateSaysWhetherItAsks() throws {
        var ubuntu = try entry("Ubuntu")
        #expect(LibraryWords.title(of: .duplicate, for: ubuntu) == "Duplicate…", "it runs")
        ubuntu.state = .stopped
        #expect(LibraryWords.title(of: .duplicate, for: ubuntu) == "Duplicate")
        #expect(LibraryWords.title(of: .duplicate, for: try entry("Windows 11")) == "Duplicate…")
        #expect(LibraryWords.copyName("Dev") == "Dev copy")
        ubuntu.isDuplicating = true
        #expect(LibraryWords.status(of: ubuntu) == "Duplicating…")
    }

    @Test func duplicateSaysWhatTheCopyGets() throws {
        let ubuntu = ConfirmationWords.duplicate(
            machine: "Ubuntu", try #require(DuplicateQuestion(try entry("Ubuntu"))))
        #expect(ubuntu.action == "Duplicate" && ubuntu.alternative == nil)
        #expect(ubuntu.message.contains("starts from off"))
        let windows = ConfirmationWords.duplicate(
            machine: "Windows 11", try #require(DuplicateQuestion(try entry("Windows 11"))))
        #expect(windows.action == "Copy the TPM" && windows.alternative == "New TPM")
        #expect(windows.message.contains("license"))
    }

    @Test func severalMachinesSayHowMany() {
        #expect(SeveralWords.title(of: .start, machines: 2) == "Start 2 Machines")
        #expect(SeveralWords.title(of: .start, machines: 1) == "Start 1 Machine")
        #expect(SeveralWords.title(of: .start, machines: 0) == MachineAction.start.title)
        #expect(SeveralWords.title(of: .takeSnapshot, machines: 1) == "Take 1 Snapshot")
        let progress = TogetherProgress(action: .shutDown, number: 2, total: 3)
        #expect(SeveralWords.progress(progress) == "Shutting down 2 of 3…")
        let words = ConfirmationWords.delete(machines: ["dev", "web"])
        #expect(words.title == "Delete 2 machines?" && words.action == "Delete 2 Machines")
        #expect(words.message.contains("“dev” and “web”"))
    }

    @Test func aFailureOfSeveralNamesTheFirstFive() {
        let failure = TogetherFailure(
            action: .start, total: 9,
            machines: (1...7).map { .init(name: "m\($0)", error: ServiceError.noSuchMachine("m\($0)")) })
        #expect(SeveralWords.title(of: failure) == "7 of 9 machines didn’t start")
        let message = SeveralWords.message(of: failure)
        #expect(message.contains("m5: ") && !message.contains("m6: ") && message.hasSuffix("And 2 more."))
    }

    // While osmatesd does not answer, the Machine menu keeps every item, disabled.
    @Test func handlersLeaveOutWhatTheAppCannotOffer() throws {
        let ubuntu = try entry("Ubuntu")
        var handlers = LibraryHandlers(offers: { action, _ in action != .openVSCode })
        let context = handlers.items(of: ubuntu, in: .libraryContextMenu).joined().map(\.action)
        #expect(context.contains(.openTerminal) && !context.contains(.openVSCode))
        #expect(context.contains(.takeControl) && !context.contains(.start))

        handlers.isAvailable = false
        #expect(handlers.items(of: ubuntu, in: .libraryContextMenu).isEmpty)
        #expect(!handlers.items(of: ubuntu, in: .machineMenu).isEmpty)
    }

    // ⌘R, ⌥⌘R, ⇧⌘R, ⌥⌘, and ⌘⌫, as the library's Machine menu had them.
    @Test func theMachineMenuKeepsItsShortcuts() {
        #expect(MachineAction.start.menuShortcut == KeyboardShortcut("r"))
        #expect(MachineAction.resume.menuShortcut == KeyboardShortcut("r"))
        #expect(
            MachineAction.startWithBasicDisplay.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .option]))
        #expect(MachineAction.startInRecovery.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .option]))
        #expect(MachineAction.shutDown.menuShortcut == KeyboardShortcut("r", modifiers: [.command, .shift]))
        #expect(MachineAction.openSettings.menuShortcut == KeyboardShortcut(",", modifiers: [.command, .option]))
        #expect(MachineAction.delete.menuShortcut == KeyboardShortcut(.delete))
        #expect(MachineAction.pause.menuShortcut == nil)
    }

    @Test func aPairedMacSaysWhetherItAnswers() {
        let macs = LibraryFixtures.macs()
        #expect(RemoteMacWords.summary(of: macs[0]) == "3 machines")
        var one = macs[1]
        #expect(!RemoteMacWords.summary(of: one).contains("1"))
        one.reachable = true
        #expect(RemoteMacWords.summary(of: one) == "1 machine")
    }

    // The creator's template row (ADR-0161).
    @Test func aTemplateCountsTheMachinesMadeFromIt() {
        let made = TemplateMachine.Made(id: VirtualMachineID(), name: "web", current: true)
        var template = TemplateMachine(
            id: VirtualMachineID(), name: "base", operatingSystem: .linux, engine: .virtualization,
            since: .now, diskSize: 64 << 30)
        let system = LibraryWords.system(.linux)
        let disk = Formats.size(64 << 30)
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk")
        template.machines = [made]
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk, 1 machine made from it")
        template.machines = [made, made]
        #expect(CreatorWords.detail(of: template) == "\(system), a \(disk) disk, 2 machines made from it")
    }

    // What a Linux machine's engine changes, as the creator, the info inspector and Settings say it (ADR-0187).
    @Test func anEngineNoteSaysWhatTheChoiceChanges() {
        let devices = ["the Mac’s battery", "back and forward mouse buttons", "sound", "a camera", "a security key"]
            .formatted(.list(type: .and))
        let settings = ["Rosetta", "Secure Boot"].formatted(.list(type: .and))
        let engine = EngineFacts(engine: .hypervisor, system: .linux).distinguishing(for: .linux)
        #expect(LibraryWords.engineNote(engine) == "With \(devices). Without \(settings).")
        let server = EngineFacts(engine: .virtualization, system: .linux, settingsOn: [])
        #expect(LibraryWords.engineNote(server.distinguishing(for: .linux)) == "Without \(devices).")
        let mac = EngineFacts(engine: .virtualization, system: .macOS)
        let macHas = ["sound", "snapshots with memory and suspend"].formatted(.list(type: .and))
        #expect(LibraryWords.engineNote(mac) == "With \(macHas).")
        #expect(LibraryWords.engineNote(mac.distinguishing(for: .macOS)) == nil)
    }

    // Of two drives with one name, the one the machine is on is told by its UUID.
    @Test func theVolumeItIsOnIsToldByItsUUID() {
        var entry = LibraryFixtures.movable(.linux)
        entry.volume = "Samsung T7"
        entry.volumeID = "drive"
        let twin = MachineVolume(id: "twin", name: "Samsung T7")

        #expect(MoveMachineSheet.isCurrent(LibraryFixtures.volumes[1], of: entry))
        #expect(!MoveMachineSheet.isCurrent(twin, of: entry) && MoveMachineSheet.takes(twin, from: entry))
    }
}
