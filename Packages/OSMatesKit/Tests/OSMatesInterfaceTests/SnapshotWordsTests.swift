import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// The Snapshots view's words (ADR-0155 point 10).
struct SnapshotWordsTests {
    static let hardware = MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil)
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func record(
        _ name: String = "Fresh install", memory: Bool = false, crashConsistent: Bool = false,
        origin: SnapshotOrigin = .manual, kept: Bool = false
    ) -> SnapshotRecord {
        SnapshotRecord(
            name: name, createdAt: at, includesMemory: memory, isCrashConsistent: crashConsistent, origin: origin,
            hardware: hardware, isKept: kept)
    }

    static let origins: [SnapshotOrigin] = [
        .manual,
        .agentSession(
            AgentSessionMark(
                clientKey: "claude-code", clientName: "Claude Code",
                session: .process(MachineOwner(processIdentifier: 1, startedAt: at)), startedAt: at)),
        .agent(client: "Codex"), .beforeRevert(target: "clean", undoing: nil),
        .beforeRevert(target: "clean", undoing: "Codex"),
        .schedule(.hourly), .schedule(.daily), .schedule(.never),
        .beforeUpdate(from: AppBuild(version: "0.9.1", signature: "a"), to: AppBuild(version: "0.9.2", signature: "b")),
        .beforeDrivers(set: "virtio-win 0.1.302", at: at), .guest(account: "alex"), .beforeGuestRevert(target: "clean"),
        .codeSession(agent: .claude, at: at),
        .beforeMacOSUpdate(MacOSUpdateMark(from: macOS("27.0.1"), to: macOS("27.2"), requested: false)),
        .beforeMacOSUpdate(MacOSUpdateMark(from: macOS("27.0.1"), to: macOS("27.2"), requested: true)),
    ]

    static func macOS(_ text: String) -> MacOSVersion {
        guard let version = MacOSVersion(text) else { preconditionFailure("\(text) is a version") }
        return version
    }

    // Contents names the crash-consistent case, which the row's value and the inspector explain in full.
    @Test func contentsSayWhatTheSnapshotHolds() {
        let crash = SnapshotDetails(record: Self.record(crashConsistent: true), reclaimableBytes: nil, hasScreen: false)
        let contents = [Self.record(memory: true), Self.record(), crash.record].map(SnapshotWords.contents)
        #expect(Set(contents).count == contents.count)
        #expect(SnapshotWords.value(crash) == SnapshotWords.caveat)
        #expect(
            SnapshotWords.value(SnapshotDetails(record: Self.record(), reclaimableBytes: nil, hasScreen: false)) == nil)
    }

    @Test func eachOriginHasASentence() {
        let requested = SnapshotWords.originDetail(Self.origins[14])
        #expect(requested.contains("27.2") && requested != SnapshotWords.originDetail(Self.origins[13]))
        #expect(SnapshotWords.originDetail(.agent(client: "Codex")).contains("Codex"))
        for origin in Self.origins {
            #expect(!SnapshotWords.originDetail(origin).isEmpty, "\(origin)")
        }
    }

    // A row reads its name first, which the UI tests find it by, and Kept when it is.
    @Test func aRowReadsAsOneLine() {
        let plain = SnapshotDetails(record: Self.record(), reclaimableBytes: nil, hasScreen: true)
        let kept = SnapshotDetails(record: Self.record(kept: true), reclaimableBytes: nil, hasScreen: true)
        #expect(SnapshotWords.label(kept).hasPrefix("Fresh install, "))
        #expect(SnapshotWords.label(kept).hasPrefix(SnapshotWords.label(plain) + ", "))
    }

    // Under the name: when, what it holds besides the disk, and what took it when the person didn't.
    @Test func aLineSaysWhatTheSnapshotHoldsAndWhatTookIt() {
        let created = SnapshotWords.created(Self.at)
        #expect(SnapshotWords.line(Self.record()) == created)
        let qualified =
            [Self.record(memory: true), Self.record(crashConsistent: true)]
            + Self.origins.dropFirst().map { Self.record(origin: $0) }
        for record in qualified {
            #expect(SnapshotWords.line(record).hasPrefix("\(created), "), "\(record)")
        }
        #expect(SnapshotWords.line(Self.record(origin: Self.origins[1])).contains("Claude Code"))
    }

    @Test func createdNamesTheDay() {
        let locale = Locale(identifier: "en_US")
        #expect(SnapshotWords.created(.now, locale: locale).hasPrefix("Today"))
        #expect(SnapshotWords.created(Self.at, locale: locale).contains("2027"))
    }

    @Test func revertSaysWhatIsLostAndWhatIsSavedFirst() {
        let target = Self.record(memory: true)
        let plan = SnapshotsModel.RevertPlan(
            machine: "debian", target: target, afterwards: .resumes,
            hardware: .init(
                from: Self.hardware, to: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 1, display: nil)),
            savedFirst: .disk(runningWorkIsLost: true), revertIsDefault: true)

        let words = SnapshotWords.revert(plan)

        #expect(words.title.contains("“debian”") && words.title.contains("“Fresh install”"))
        #expect(words.message.contains("2 processors") && words.message.contains(Formats.size(4 << 30)))
        #expect(words.message.hasSuffix(ConfirmationWords.savedFirst(.disk(runningWorkIsLost: true))))
    }

    @Test func deleteSaysWhatItFreesWhenKnown() {
        let known = SnapshotWords.delete(
            SnapshotDetails(record: Self.record(), reclaimableBytes: 1_200_000_000, hasScreen: false))
        #expect(known.title.contains("“Fresh install”"))
        #expect(known.message.contains(Formats.fileSize(1_200_000_000)))
        let unknown = SnapshotWords.delete(
            SnapshotDetails(record: Self.record(), reclaimableBytes: nil, hasScreen: false))
        #expect(known.message.hasSuffix(unknown.message))
    }

    static func several(_ count: Int, reclaimable: UInt64? = 1 << 30) -> [SnapshotDetails] {
        (1...count).map {
            SnapshotDetails(record: record("s\($0)"), reclaimableBytes: reclaimable, hasScreen: false)
        }
    }

    // ADR-0286: what goes is read by name, with what comes back at least.
    @Test func deletingSeveralNamesThemAndWhatTheyFree() {
        let two = SnapshotWords.delete(Self.several(2))
        #expect(two.title.contains("2") && two.message.contains("“s1”") && two.message.contains("“s2”"))
        #expect(two.message.contains(Formats.fileSize(2 << 30)) && two.action.contains("2"))
        let unknown = SnapshotWords.delete(Self.several(1, reclaimable: nil) + Self.several(2))
        #expect(!unknown.message.contains(Formats.fileSize(2 << 30)), "a part that isn't known gives no figure")
        let many = SnapshotWords.delete(Self.several(8))
        #expect(many.message.contains("“s5”") && !many.message.contains("“s6”") && many.message.contains("3 more"))
        #expect(SnapshotWords.delete(Self.several(1)) == SnapshotWords.delete(Self.several(1)[0]))
    }

    @Test func aFailureOfSeveralNamesEachWithItsReason() {
        let refusals = (1...7).map {
            SnapshotsModel.Together.Refusal(name: "s\($0)", error: ServiceError.noSuchSnapshot("s\($0)"))
        }
        let failure = SnapshotsModel.Failure(
            action: .delete, error: refusals[0].error, together: .init(total: 9, refused: refusals))
        let title = SnapshotWords.failureTitle(failure, machine: "dev")
        #expect(title.contains("7") && title.contains("9"))
        let message = SnapshotWords.failureMessage(failure)
        #expect(message.contains("s1: ") && message.contains("s5: ") && !message.contains("s6"))
        #expect(message.contains("2"))
        let one = SnapshotsModel.Failure(
            action: .delete, error: refusals[0].error, together: .init(total: 1, refused: [refusals[0]]))
        #expect(SnapshotWords.failureTitle(one, machine: "dev") == SnapshotWords.failureTitle(.delete, machine: "dev"))
    }

    @Test func theInspectorSaysWhatARevertDoes() {
        #expect(Set([.resumes, .restarts, .staysStopped].map(SnapshotWords.revertNote)).count == 3)
    }
}
