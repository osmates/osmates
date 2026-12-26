import Foundation

// What osmatesd keeps for the person until the app tells them, by a stable id: a repeat replaces it (ADR-0110).
public struct NoticeID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func ready(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "ready-\(machine)") }
    public static func creation(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "creation-\(machine)") }
    public static func hang(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "hang-\(machine)") }
    public static func login(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "login-\(machine)") }
    public static func memory(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "memory-\(machine)") }
    public static func watchdog(_ machine: VirtualMachineID) -> NoticeID {
        NoticeID(rawValue: "watchdog-\(machine)")
    }
    public static func timeLimit(_ machine: VirtualMachineID) -> NoticeID {
        NoticeID(rawValue: "time-limit-\(machine)")
    }
    // Once for each version Software Update offers the machine (ADR-0133).
    public static func macOSSave(_ machine: VirtualMachineID, offered: MacOSVersion?) -> NoticeID {
        NoticeID(rawValue: "macos-save-\(machine)-\(offered?.description ?? "update")")
    }
    // A roaming machine's fork, rollback and failed checkpoint at shutdown, each told again in place of the last
    // (ADR-0260 points 6, 9 and 11).
    public static func movedAway(_ machine: VirtualMachineID) -> NoticeID {
        NoticeID(rawValue: "moved-away-\(machine)")
    }
    public static func rollback(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "rollback-\(machine)") }
    public static func checkpoint(_ machine: VirtualMachineID) -> NoticeID {
        NoticeID(rawValue: "checkpoint-\(machine)")
    }
    // A machine that another Mac sent here.
    public static func arrived(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "arrived-\(machine)") }
    public static let room = NoticeID(rawValue: "room")
    // The Mac's memory, one notice whatever the machines (ADR-0170).
    public static let hostMemory = NoticeID(rawValue: "host-memory")
    // A newer release of OSMates; a newer one still takes its place (ADR-0240).
    public static let update = NoticeID(rawValue: "update")
    // Event sequences start again with each osmatesd, and a diff's notification outlives it.
    public static func diff(_ sequence: UInt64, startedAt: Date) -> NoticeID {
        NoticeID(rawValue: "diff-\(Int64(startedAt.timeIntervalSince1970 * 1000))-\(sequence)")
    }
    // Each comparison's own, kept as a diff's is (ADR-0168).
    public static func returnPaths(_ sequence: UInt64, startedAt: Date) -> NoticeID {
        NoticeID(rawValue: "paths-\(Int64(startedAt.timeIntervalSince1970 * 1000))-\(sequence)")
    }

    public var isHang: Bool { rawValue.hasPrefix("hang-") }
    public var isMacOSSave: Bool { rawValue.hasPrefix("macos-save-") }

    public var description: String { rawValue }

    // A diff's and a share's changed files stay; the others go with what they say.
    public var isWithdrawable: Bool {
        self == .room || self == .hostMemory || self == .update
            || [
                "ready-", "creation-", "hang-", "login-", "memory-", "watchdog-", "macos-save-", "moved-away-",
                "rollback-", "checkpoint-", "arrived-", "time-limit-",
            ].contains {
                rawValue.hasPrefix($0)
            }
    }
}

// How a new machine came to be, which its ready notice says (ADR-0110, ADR-0117).
public enum CreationKind: Codable, Hashable, Sendable {
    case installed(GuestOperatingSystem)
    // A Linux machine from its image.
    case downloaded
    // Another app's machine, whose disk was converted.
    case imported
}

// Structured notice details let clients localize the text; osmatesd supplies the default wording (ADR-0104).
public enum NoticeSubject: Codable, Hashable, Sendable {
    case ready(machine: VirtualMachineID, name: String, kind: CreationKind)
    case creationStopped(machine: VirtualMachineID, name: String, explanation: Explanation)
    // `worker` is the machine's worker process, which the app compares with the app in front.
    case notResponding(machine: VirtualMachineID, name: String, hasDisplay: Bool, worker: Int32?)
    case roomRunningLow(volume: String, free: UInt64)
    // `resumesAt` is nil when a machine waits at a full volume, which continues once there is room.
    case pausedForRoom(volume: String, names: [String], full: Bool, resumesAt: UInt64?)
    case diffTaken(machine: VirtualMachineID, name: String, path: String, changes: Int, returnPaths: Int)
    // A machine set to start at login that osmatesd left out or that did not run (ADR-0123).
    case notStartedAtLogin(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A person's creation that asked to start its machine once ready, which osmatesd could not start (ADR-0233).
    case notStartedWhenReady(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A running machine's worker stayed over its memory budget (ADR-0149).
    case overMemoryBudget(machine: VirtualMachineID, name: String, memory: MachineMemory)
    // macOS stayed critically short of memory while these library machines ran, largest first (ADR-0170).
    case macLowOnMemory(machines: [MemoryHolder])
    // A machine its watchdog left stopped, the fourth time in an hour or after a start that failed (ADR-0158).
    case stoppedByWatchdog(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A machine an agent made is off as its time limit is over, and is deleted a day later when `isDeleted` (ADR-0289).
    case timeLimitReached(machine: VirtualMachineID, name: String, hours: Int, isDeleted: Bool)
    // A running macOS machine OSMates could not save while Software Update offered it an update (ADR-0133).
    case macOSUpdateNotSaved(machine: VirtualMachineID, name: String, offered: MacOSVersion?, reason: FailureReason)
    // Files the Mac can run that programs in the machine changed in its writable shares: the first
    // `Notice.shownReturnPaths` of `count` (ADR-0168).
    case returnPathsChanged(machine: VirtualMachineID, name: String, changes: [ReturnPathChange], count: Int)
    // osmatesd's check of the appcast found a newer release (ADR-0240).
    case updateAvailable(ReleaseOffer)
    // A forced move took a roaming machine that runs here to another Mac, named by its name or device ID (ADR-0260
    // point 11).
    case roamingMovedAway(machine: VirtualMachineID, name: String, to: String?)
    // Someone with the store's credential put back checkpoint `found` over `held`; this Mac wrote its own again when
    // `answered`, else it refused it (ADR-0260 point 6).
    case roamingRollback(
        machine: VirtualMachineID, name: String, store: String, held: UInt64, found: UInt64, answered: Bool)
    // A roaming machine's checkpoint at shutdown failed (ADR-0260 point 9).
    case roamingCheckpointFailed(machine: VirtualMachineID, name: String, explanation: Explanation)
    // Another Mac that a person here let send machines moved this one to this Mac.
    case arrived(machine: VirtualMachineID, name: String, from: String)
}

public struct Notice: Codable, Hashable, Sendable, Identifiable {
    public var id: NoticeID
    // osmatesd's order of changes, which the app's poll follows.
    public var sequence: UInt64
    public var subject: NoticeSubject
    public var date: Date
    // The app posted it or chose not to, and never posts it again.
    public var isHandled: Bool
    public var isWithdrawn: Bool

    public init(
        id: NoticeID, sequence: UInt64, subject: NoticeSubject, date: Date = .now, isHandled: Bool = false,
        isWithdrawn: Bool = false
    ) {
        self.id = id
        self.sequence = sequence
        self.subject = subject
        self.date = date
        self.isHandled = isHandled
        self.isWithdrawn = isWithdrawn
    }

    // A creation that took this long is one the person may have left.
    public static let longCreation = Duration.seconds(120)
    // After the worker's `guestUnresponsive`, which comes 30 seconds into a silence with a still screen: about two
    // minutes since the agent last answered.
    public static let hangWait = Duration.seconds(90)
    public static let repeatAfter = Duration.seconds(30 * 60)
    // How long macOS stays critically short of memory before the person hears which machines hold it (ADR-0170).
    public static let pressureWait = Duration.seconds(30)
    // For an app that comes late.
    public static let withdrawnKept = Duration.seconds(10 * 60)
    public static let kept = 100
    // An app that asked this recently follows notices, as an app follows questions (ADR-0077 point 7).
    public static let appFollows = Duration.seconds(40)
    public static let openAgain = Duration.seconds(10 * 60)
    public static let longestWait = Duration.seconds(30)

    public static let diffCategory = "workspace-diff"
    // Show in Finder, as a diff's (ADR-0168).
    public static let returnPathsCategory = "share-return-paths"
    // The files a share's notice carries, which Show in Finder selects.
    public static let shownReturnPaths = 20
    // Registered as a set when the app starts: the center replaces its categories whole.
    public static let actionSets: [[NoticeAction]] = [
        [], [.start], [.resume], [.resumeFile], [.page], [.resume, .page], [.resumeFile, .page], [.snapshots],
    ]
    public static let categories = actionSets.map(category(of:))

    public static func category(of actions: [NoticeAction]) -> String {
        (["notice"] + actions.map(\.rawValue)).joined(separator: ".")
    }

    public var machine: VirtualMachineID? {
        switch subject {
        case .ready(let machine, _, _), .creationStopped(let machine, _, _), .notResponding(let machine, _, _, _),
            .diffTaken(let machine, _, _, _, _), .notStartedAtLogin(let machine, _, _),
            .notStartedWhenReady(let machine, _, _),
            .overMemoryBudget(let machine, _, _), .stoppedByWatchdog(let machine, _, _),
            .macOSUpdateNotSaved(let machine, _, _, _),
            .returnPathsChanged(let machine, _, _, _), .roamingMovedAway(let machine, _, _),
            .roamingRollback(let machine, _, _, _, _, _), .roamingCheckpointFailed(let machine, _, _),
            .arrived(let machine, _, _), .timeLimitReached(let machine, _, _, _):
            machine
        case .roomRunningLow, .pausedForRoom, .macLowOnMemory, .updateAvailable:
            nil
        }
    }

    public var thread: String {
        if case .macLowOnMemory = subject { return "memory" }
        if case .updateAvailable = subject { return "update" }
        return machine.map { "machine-\($0)" } ?? "volume"
    }

    public var isWithdrawable: Bool {
        id.isWithdrawable
    }

    public var makesSound: Bool {
        switch subject {
        case .roomRunningLow, .pausedForRoom: true
        default: false
        }
    }

    // The event with the machine's name, in sentence case without ending punctuation, as the app's notifications word
    // themselves (ADR-0155 point 16).
    public var title: String { title(in: .english) }

    public func title(in words: Wording) -> String {
        switch subject {
        case .ready(_, let name, _): words("\(name) is ready")
        case .creationStopped(_, let name, _): words("Creating \(name) stopped")
        case .notResponding(_, let name, _, _): words("\(name) isn’t responding")
        case .roomRunningLow(let volume, _): words("\(volume) is almost full")
        case .pausedForRoom(_, let names, _, _):
            names.count == 1
                ? words("\(names[0]) paused for disk space") : words("\(names.count) machines paused for disk space")
        case .diffTaken(_, let name, _, _, _): name
        case .notStartedAtLogin(_, let name, _): words("\(name) didn’t start at login")
        case .notStartedWhenReady(_, let name, _): words("\(name) is ready but didn’t start")
        case .overMemoryBudget(_, let name, _): words("\(name) uses too much memory")
        case .macLowOnMemory: words("Your Mac is low on memory")
        case .stoppedByWatchdog(_, let name, _): words("\(name) stopped responding")
        case .timeLimitReached(_, let name, _, _): words("\(name) reached its time limit")
        case .macOSUpdateNotSaved(_, let name, let offered?, _):
            words("\(name) wasn’t saved before macOS \(offered.description)")
        case .macOSUpdateNotSaved(_, let name, nil, _): words("\(name) wasn’t saved before a macOS update")
        case .returnPathsChanged(_, let name, _, _): words("\(name) changed files this Mac can run")
        case .updateAvailable: words("Update available")
        case .roamingMovedAway(_, let name, let to?): words("“\(name)” moved to “\(to)”")
        case .roamingMovedAway(_, let name, nil): words("“\(name)” moved to another Mac")
        case .roamingRollback(_, let name, _, _, _, _): words("“\(name)”’s store went back to an older checkpoint")
        case .roamingCheckpointFailed(_, let name, _): words("“\(name)” could not take a checkpoint")
        case .arrived(_, let name, _): words("“\(name)” is on this Mac now")
        }
    }

    public var body: String { body(in: .english) }

    // A guest's piece of a creation's explanation shows escaped and cut, as in the library's alerts (ADR-0102).
    public func body(in words: Wording) -> String {
        switch subject {
        case .ready(_, _, .installed(.windows)): words("Windows finished installing.")
        case .ready(_, _, .installed(.macOS)): words("macOS finished installing.")
        case .ready(_, _, .installed(.linux)), .ready(_, _, .installed(.freeBSD)), .ready(_, _, .downloaded):
            words("Its disk image finished downloading.")
        case .ready(_, _, .imported): words("Its disk finished converting.")
        case .creationStopped(_, _, let explanation), .notStartedAtLogin(_, _, let explanation),
            .notStartedWhenReady(_, _, let explanation), .stoppedByWatchdog(_, _, let explanation),
            .roamingCheckpointFailed(_, _, let explanation):
            explanation.explanation(in: words).description
        case .notResponding(_, _, true, _):
            words("Its guest agent has not answered for 2 minutes and its screen has not changed.")
        case .notResponding(_, _, false, _): words("Its guest agent has not answered for 2 minutes.")
        case .roomRunningLow(_, let free):
            words(
                """
                \(words.fileSize(free)) free, not counting purgeable space. Running machines pause if it runs out.
                """)
        case .pausedForRoom(let volume, let names, let full, let resumesAt):
            Self.paused(volume: volume, names: names, full: full, resumesAt: resumesAt, in: words)
        case .diffTaken(_, _, _, let changes, let returnPaths):
            Self.diff(changes: changes, returnPaths: returnPaths, in: words)
        case .overMemoryBudget(_, _, let memory): memory.noticeBody(in: words)
        case .macLowOnMemory(let machines): Self.lowOnMemory(machines, in: words)
        case .macOSUpdateNotSaved(_, _, _, let reason):
            words(
                """
                \(words.clause(reason)). OSMates tries again in 30 minutes. Until then, installing the update has no way \
                back.
                """)
        case .returnPathsChanged(_, _, let changes, let count): Self.returnPaths(changes, count: count, in: words)
        case .updateAvailable(let offer): words("OSMates \(offer.shown) is available.")
        case .timeLimitReached(_, _, let hours, true):
            words(
                """
                An agent made it for \(words.duration(.seconds(hours * 60 * 60))). OSMates turned it off and deletes it \
                after this Mac was awake for 24 more hours. To keep it, start it or change its settings.
                """)
        case .timeLimitReached(_, _, let hours, false):
            words(
                """
                An agent made it for \(words.duration(.seconds(hours * 60 * 60))). OSMates turned it off and keeps it \
                until you delete it.
                """)
        case .roamingMovedAway: words("A forced move took it. This copy no longer sends checkpoints.")
        case .roamingRollback(_, _, let store, let held, let found, true):
            words(
                """
                Someone with “\(store)”’s credential put back checkpoint \(String(found)) over checkpoint \
                \(String(held)). This Mac wrote its own again, so the machine stays here.
                """)
        case .roamingRollback(_, _, let store, let held, let found, false):
            words(
                """
                Someone with “\(store)”’s credential put back checkpoint \(String(found)) over checkpoint \
                \(String(held)). This Mac refused it and keeps checkpoint \(String(held)) as the newest.
                """)
        case .arrived(_, _, let mac): words("“\(mac)” moved it here.")
        }
    }

    private static func diff(changes: Int, returnPaths: Int, in words: Wording) -> String {
        switch (changes, returnPaths) {
        case (1, 1): words("1 file changed, 1 of them a return path. The diff was taken as the machine stopped.")
        case (1, _):
            words("1 file changed, \(returnPaths) of them return paths. The diff was taken as the machine stopped.")
        case (_, 1):
            words("\(changes) files changed, 1 of them a return path. The diff was taken as the machine stopped.")
        default:
            words(
                """
                \(changes) files changed, \(returnPaths) of them return paths. The diff was taken as the machine stopped.
                """)
        }
    }

    // The guest named the files: their names show escaped (ADR-0102).
    private static func returnPaths(_ changes: [ReturnPathChange], count: Int, in words: Wording) -> String {
        let shares = Set(changes.map(\.share))
        let names = changes.prefix(3).map { change in
            GuestText.escaped(shares.count > 1 ? "\(change.share)/\(change.path)" : change.path)
        }
        let list = listed(names, of: count, in: words)
        guard shares.count == 1, let share = shares.first else {
            return words(
                """
                \(list) changed in its shared folders. Check them before git or an editor on this Mac runs them.
                """)
        }
        return words(
            "\(list) changed in shared folder \(share). Check them before git or an editor on this Mac runs them.")
    }

    // In Activity Monitor's units, as a machine's budget is worded (ADR-0149 point 5).
    private static func lowOnMemory(_ machines: [MemoryHolder], in words: Wording) -> String {
        let shown = machines.prefix(3).enumerated().map { index, holder in
            let memory = MachineMemory.spoken(holder.memory, in: words)
            return index == 0 ? words("\(holder.name) runs with \(memory)") : words("\(holder.name) with \(memory)")
        }
        let list = listed(shown, of: machines.count, in: words)
        return machines.count == 1
            ? words("\(list). Shut it down or suspend it to give its memory back.")
            : words("\(list). Shut one down or suspend it to give its memory back.")
    }

    private static func paused(
        volume: String, names: [String], full: Bool, resumesAt: UInt64?, in words: Wording
    ) -> String {
        let mark = full ? nil : resumesAt.map { words.fileSize($0) }
        guard names.count > 1 else {
            return switch (full, mark) {
            case (true, _): words("\(volume) is full. It continues by itself once there is room.")
            case (false, nil): words("\(volume) is nearly full. It continues by itself once there is room.")
            case (false, let mark?):
                words(
                    """
                    \(volume) is nearly full. It continues by itself once \(volume) has \(mark) free, not counting \
                    purgeable space.
                    """)
            }
        }
        let list = listed(names, in: words)
        return switch (full, mark) {
        case (true, _):
            words("\(list) paused. \(volume) is full; they continue by themselves once there is room.")
        case (false, nil):
            words("\(list) paused. \(volume) is nearly full; they continue by themselves once there is room.")
        case (false, let mark?):
            words(
                """
                \(list) paused. \(volume) is nearly full; they continue by themselves once it has \(mark) free, not \
                counting purgeable space.
                """)
        }
    }

    static func listed(_ names: [String], of count: Int? = nil, in words: Wording = .english) -> String {
        let shown = Array(names.prefix(3))
        let more = (count ?? names.count) - shown.count
        return words.list(more > 0 ? shown + [words("\(more) more")] : shown)
    }

    // In the order the categories name them: Start, Resume, the download page.
    public var actions: [RecoveryAction] {
        let offered: [RecoveryAction] =
            switch subject {
            case .ready(_, let name, _): [.start(machine: name, withoutNetwork: false, queue: false)]
            case .creationStopped(_, _, let explanation), .notStartedAtLogin(_, _, let explanation),
                .notStartedWhenReady(_, _, let explanation),
                .stoppedByWatchdog(_, _, let explanation), .roamingCheckpointFailed(_, _, let explanation):
                explanation.actions
            default: []
            }
        let ranked = offered.compactMap { action in
            NoticeAction(action).flatMap(NoticeAction.allCases.firstIndex(of:)).map { (action, $0) }
        }
        return Array(ranked.sorted { $0.1 < $1.1 }.map(\.0).prefix(Explanation.maximumActions))
    }

    public var category: String {
        if case .diffTaken = subject { return Self.diffCategory }
        if case .macOSUpdateNotSaved = subject { return Self.category(of: [.snapshots]) }
        if case .returnPathsChanged = subject { return Self.returnPathsCategory }
        return Self.category(of: actions.compactMap { NoticeAction($0) })
    }
}

// An action a notification offers, by its identifier in the notification's category: what the library performs and
// discards nothing. Deleting and a start from the disk stay in the app, which asks again.
public enum NoticeAction: String, CaseIterable, Sendable {
    case start
    case resume
    case resumeFile = "resume-file"
    case page
    // The machine's Snapshots view, which no recovery action names.
    case snapshots

    public init?(_ action: RecoveryAction) {
        switch action {
        case .start(_, false, false): self = .start
        case .resumeCreation(_, nil): self = .resume
        case .resumeCreation(_, .some): self = .resumeFile
        case .openPage: self = .page
        default: return nil
        }
    }
}

// What osmatesd holds for the app, with its start: notices do not outlive it.
public struct NoticePage: Codable, Hashable, Sendable {
    public var startedAt: Date
    public var notices: [Notice]

    public init(startedAt: Date, notices: [Notice]) {
        self.startedAt = startedAt
        self.notices = notices
    }
}
