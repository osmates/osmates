import Foundation

// osmatesd suspends a machine nothing used for this many minutes: off for a person's machine, 30 for one an agent makes
// (ADR-0289).
public enum IdleSuspend {
    public static let minutes = 5...1440
    public static let agentMinutes = 30
    // The app's choices.
    public static let offered = [15, 30, 60, 120, 240, 480]

    public static let temporaryRefusal = temporaryRefusal(in: .english)

    public static func temporaryRefusal(in words: Wording) -> String {
        words("A temporary machine has no place for its memory, so it can't be suspended when it's idle.")
    }

    // Nil for never, which a request says as 0.
    public static func setting(_ requested: Int) throws -> Int? {
        guard requested != 0 else { return nil }
        guard minutes.contains(requested) else {
            throw ServiceError.invalidInput(
                "A machine suspends after \(minutes.lowerBound) to \(minutes.upperBound) idle minutes, or never with 0."
            )
        }
        return requested
    }
}

// Set as an agent makes a machine and never later: osmatesd stops the machine once it ran out, and deletes it a day
// after. Any use by a person takes it away (ADR-0289).
public struct MachineTimeLimit: Codable, Hashable, Sendable {
    public static let hours = 1...720
    // How long a machine past its limit stays off before it is deleted, counted while the Mac is awake.
    public static let grace = Duration.seconds(24 * 60 * 60)
    // osmatesd's count of each limited machine's time, in ~/Library/Application Support/OSMates.
    public static let record = "time-limits.json"

    public var hours: Int
    public var reachedAt: Date?
    // A run started whose worker has not said yet that nobody used its window.
    public var runUnaccounted: Bool?

    public init(hours: Int, reachedAt: Date? = nil, runUnaccounted: Bool? = nil) {
        self.hours = hours
        self.reachedAt = reachedAt
        self.runUnaccounted = runUnaccounted
    }

    public var duration: Duration { .seconds(hours * 60 * 60) }

    public static func validate(_ hours: Int) throws {
        guard Self.hours.contains(hours) else {
            throw ServiceError.invalidInput(
                "A machine's time limit is \(Self.hours.lowerBound) to \(Self.hours.upperBound) hours.")
        }
    }
}

// What becomes of a machine whose time limit is over (ADR-0289).
public enum TimeLimitDeletion: String, Codable, Hashable, Sendable, CaseIterable {
    // A temporary machine goes as it stops.
    case atStop
    case afterADayOff
    // It stays off until the person decides.
    case never

    var clause: String {
        switch self {
        case .atStop: "; a temporary machine is deleted as it stops"
        case .afterADayOff:
            "; OSMates turned it off, and deletes it once this Mac was awake for 24 more hours, unless the person uses it"
        case .never: "; OSMates turned it off and keeps it"
        }
    }
}

extension MachineConfiguration {
    // The rules a machine past its limit has to meet to be deleted, besides being off: an agent made it with the limit,
    // no person used it since, and it is no template and no roaming machine (ADR-0289).
    public var mayBeDeletedAtTimeLimit: Bool {
        guard let timeLimit, timeLimit.reachedAt != nil, timeLimit.runUnaccounted != true else { return false }
        return creator != nil && !isTemplate && roaming == nil && workspace == nil
    }

    public var timeLimitDeletion: TimeLimitDeletion {
        isEphemeral ? .atStop : mayBeDeletedAtTimeLimit ? .afterADayOff : .never
    }
}

// What the Mac's clocks read, which no change of its date moves; both start again as it does.
public struct HostUptime: Codable, Hashable, Sendable {
    // Without and with the time the Mac slept.
    public var awake: Milliseconds
    public var total: Milliseconds

    public init(awake: Duration, total: Duration) {
        self.awake = Milliseconds(awake)
        self.total = Milliseconds(total)
    }

    // What passed since `earlier`. A clock behind it means the Mac started again: only the time since then counts, so
    // time it was off never does.
    public func since(_ earlier: HostUptime) -> HostUptime {
        guard total.duration >= earlier.total.duration, awake.duration >= earlier.awake.duration else { return self }
        return HostUptime(
            awake: awake.duration - earlier.awake.duration, total: total.duration - earlier.total.duration)
    }
}

// How long osmatesd has counted for each machine with a time limit, as of `at`.
public struct TimeLimitCounts: Codable, Hashable, Sendable {
    public struct Count: Codable, Hashable, Sendable {
        // Since osmatesd first saw the machine, the Mac's sleep included.
        public var lived: Milliseconds
        // Off past its limit, while the Mac was awake, since its event told of it.
        public var off: Milliseconds
        public var isTold: Bool

        public init(lived: Duration = .zero, off: Duration = .zero, isTold: Bool = false) {
            self.lived = Milliseconds(lived)
            self.off = Milliseconds(off)
            self.isTold = isTold
        }
    }

    public var at: HostUptime?
    public var machines: [VirtualMachineID: Count]

    public init(at: HostUptime? = nil, machines: [VirtualMachineID: Count] = [:]) {
        self.at = at
        self.machines = machines
    }
}

// How the machine's window stands, as its worker sees it.
public struct WindowUse: Codable, Hashable, Sendable {
    public var isOpen: Bool
    // Some of it shows on a screen.
    public var isVisible: Bool
    // The person clicked, typed or scrolled in it, or opened it again, in this run.
    public var wasUsed: Bool

    public init(isOpen: Bool = false, isVisible: Bool = false, wasUsed: Bool = false) {
        self.isOpen = isOpen
        self.isVisible = isVisible
        self.wasUsed = wasUsed
    }
}

// What keeps a machine from being idle, as its worker sees it (ADR-0289).
public struct WorkerUse: Codable, Hashable, Sendable {
    public var window: WindowUse
    // Open connections of its forwards and of ssh.
    public var connections: Int
    // A program started through OSMates still runs in the guest.
    public var runsProgram: Bool
    // The guest records from the Mac's microphone or camera.
    public var isRecording: Bool

    public init(
        window: WindowUse = WindowUse(), connections: Int = 0, runsProgram: Bool = false, isRecording: Bool = false
    ) {
        self.window = window
        self.connections = connections
        self.runsProgram = runsProgram
        self.isRecording = isRecording
    }
}
