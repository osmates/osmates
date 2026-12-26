import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct SharedWordsTests {
    // An ellipsis only where the action asks for more before it acts.
    @Test func actionsThatAskEndInAnEllipsis() {
        let asking: Set<MachineAction> = [
            .forceStop, .undoAgentSession, .takeSnapshot, .openSettings, .isolate, .insertDisc, .compactDisk,
            .exportDisk, .moveToVolume, .stopCreating, .delete, .newFromTemplate, .updateMacOS, .rename, .park,
            .moveHere, .startWithoutSaving,
        ]
        for action in MachineAction.allCases {
            #expect(action.title.hasSuffix("…") == asking.contains(action), "\(action)")
            #expect(!action.help.isEmpty, "\(action)")
        }
    }

    static let recoveryActions: [RecoveryAction] = [
        .start(machine: "m", withoutNetwork: false, queue: false),
        .start(machine: "m", withoutNetwork: true, queue: false),
        .start(machine: "m", withoutNetwork: false, queue: true), .startFromDisk(machine: "m"), .shutDown(machine: "m"),
        .resumeCreation(name: "m", file: nil), .resumeCreation(name: "m", file: .iso), .delete(name: "m"),
        .signIn(machine: "m", locked: false), .setPassword(machine: "m"), .renewHostKey(machine: "m"),
        .snapshotWithoutMemory(machine: "m"), .pushWorkspace(machine: "m"), .listImages,
        .openPage(.windowsArm64Download), .openLoginItems, .captureScreen(machine: "m"),
        .changeDiscAnyway(machine: "m", .eject(drive: 1, force: true)),
        .changeDiscAnyway(machine: "m", .insert(URL(filePath: "/a.iso"), drive: 1, force: true)),
        .insertDisc(machine: "m"),
    ]

    @Test(arguments: recoveryActions)
    func everyRecoveryActionHasItsOwnTitle(_ action: RecoveryAction) {
        #expect(!action.title().isEmpty)
    }

    @Test func recoveryTitlesNameTheirResult() {
        let starts = [(false, false), (true, false), (false, true)].map {
            RecoveryAction.start(machine: "m", withoutNetwork: $0.0, queue: $0.1).title()
        }
        #expect(Set(starts).count == starts.count)
        let resume = RecoveryAction.resumeCreation(name: "m", file: .iso)
        #expect(resume.title() != resume.title(needsFile: true))
    }

    @Test func profilesGoFromTheLeastToTheMost() {
        #expect(AgentProfile.ordered == [.readOnly, .operator, .full])
    }

    @Test func outcomesReadAlikeInActivityAndRecordings() {
        for result in AuditOutcome.Result.allCases {
            #expect(result.title == ActivityRow.Outcome(result).title)
            #expect(NSImage(systemSymbolName: result.symbolName, accessibilityDescription: nil) != nil)
        }
        #expect(
            NSImage(systemSymbolName: ActivityRow.Outcome.unreadable.symbolName, accessibilityDescription: nil) != nil)
    }

    @Test func forceStopAsksWithTheMachinesNameInQuotes() {
        let words = ConfirmationWords.forceStop(machine: "ubuntu", warning: .updates)
        #expect(words.title.contains("“ubuntu”"))
        #expect(words.message.contains("Windows"))
    }

    @Test func undoAgentSessionSaysWhatIsLostAndWhatIsSavedFirst() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func words(isRunning: Bool?, savedFirst: SavedBeforeRevert?) -> ConfirmationWords {
            ConfirmationWords.undoAgentSession(
                agent: "Codex", machine: "win11", returnsTo: date, isRunning: isRunning, savedFirst: savedFirst)
        }
        let title = words(isRunning: true, savedFirst: nil).title
        #expect(title.contains("Codex") && title.contains("“win11”"))
        #expect(Set(([true, false, nil] as [Bool?]).map { words(isRunning: $0, savedFirst: nil).message }).count == 3)
        #expect(
            words(isRunning: true, savedFirst: .wholeMachine).message
                != words(isRunning: true, savedFirst: .notAsked).message)
    }

    @Test func soundSaysWhatThisRunDoesAndWhatTheNextStartChanges() {
        let settings = SoundSettings(muted: false, microphone: true)
        let thisRun = FrameworkSound(plays: true, records: false)
        let later = SoundReport(settings: settings, thisRun: thisRun, microphone: .nextStart)
        #expect(SoundWords.lines(later).count == 3)
        let engine = SoundWords.lines(
            SoundReport(settings: settings, microphone: .live, input: "MacBook Pro Microphone"))
        #expect(engine.count == 2 && engine[1].contains("MacBook Pro Microphone"))
        let muted = SoundWords.lines(SoundStatus(settings: SoundSettings(muted: true, microphone: false)))
        #expect(muted.count == 2 && Set(muted).isDisjoint(with: engine))
    }

    @Test func clipboardPhrasesAreWholeAndListTheParts() {
        let locale = Locale(identifier: "en_US")
        let zone = TimeZone(identifier: "UTC") ?? .gmt
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let carry = ClipboardTransfer(
            direction: .toMac, parts: [.text, .image], bytes: 10,
            leftOut: [ClipboardLeftOut(.files, "Too large to copy.")],
            date: date)
        let time = Formats.time(date, locale: locale, timeZone: zone)
        #expect(ClipboardWords.channel(.ready(user: "me"), locale: locale) == "Ready for me")
        #expect(
            ClipboardWords.lastCopy(carry, locale: locale, timeZone: zone) == "Text and image, to the Mac, \(time)")
        #expect(carry.leftOut.map { ClipboardWords.leftOut($0) } == ["Left out: files. Too large to copy."])
        let nothing = ClipboardTransfer(direction: .toGuest, parts: [], bytes: 0, date: date)
        #expect(
            ClipboardWords.lastCopy(nothing, locale: locale, timeZone: zone) == "Nothing, to the machine, \(time)")
        #expect(Set(ClipboardSharing.allCases.map(\.title)).count == ClipboardSharing.allCases.count)
        #expect(
            ClipboardWords.channel(.copying(.toGuest, fraction: 0.5), locale: locale) == "Copying to the machine 50%")
    }

    @Test(.timeLimit(.minutes(1)))
    func aBetaSaysSoInAbout() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "about-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func bundle(_ version: String, channel: String? = nil) throws -> Bundle {
            let app = folder.appending(path: "\(version)-\(channel ?? "none").app/Contents")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleIdentifier": "test.\(version)"]
            info["OSMatesReleaseChannel"] = channel
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appending(path: "Info.plist"))
            return try #require(Bundle(url: app.deletingLastPathComponent()))
        }
        #expect(AboutPanel.version(of: try bundle("0.3.0")) == "Version 0.3.0 beta")
        #expect(AboutPanel.version(of: try bundle("1.2.0")) == "1.2.0")
        #expect(AboutPanel.version(of: try bundle("1.2.0", channel: "beta")) == "Version 1.2.0 beta")
    }
}
