import Foundation

// The interface the Mac reaches an address through, from its routing table.
public struct HostRoute: Codable, Hashable, Sendable, CustomStringConvertible {
    public var interface: String
    // A point-to-point interface, as a VPN's tunnel is.
    public var isTunnel: Bool

    public init(interface: String, isTunnel: Bool) {
        self.interface = interface
        self.isTunnel = isTunnel
    }

    public var description: String {
        isTunnel ? "\(interface), a tunnel such as a VPN" : interface
    }
}

// Why the host could not give a machine its network (ADR-0078).
public struct HostNetworkProblem: Codable, Hashable, Sendable, Worded {
    public enum Step: String, Codable, Hashable, Sendable {
        // osmatesd making a shared or host-only network that machines in several workers join.
        case sharedNetwork
        case createNetwork
        // A worker making the network osmatesd shared from its serialisation.
        case rebuildNetwork
        case startInterface
        // Virtualization.framework starts the machine's network as it starts the machine.
        case startMachine
        // The worker reads the Mac's addresses, which its filter keeps the guest from, before a filtered run's link.
        case readHostAddresses
    }

    public enum Cause: Codable, Hashable, Sendable {
        case noAnswer(afterMilliseconds: Int)
        // An earlier call in the process has not answered for this long, so this one was not made.
        case pending(waitedMilliseconds: Int)
        case refused(status: UInt32, meaning: String)
        // Virtualization.framework disconnected the machine's NAT attachment as the machine started, in its words.
        case disconnected(String)
        // A socket of the worker's own failed, as the socket pair a filtered run's frames take: errno and its text.
        case socket(code: Int32, meaning: String)
    }

    public enum InternetRoute: Codable, Hashable, Sendable {
        case through(HostRoute)
        case noRoute
    }

    public var step: Step
    public var cause: Cause
    // What socketfilterfw printed of the firewall's state, as printed, or how its run failed.
    public var firewall: [String]
    // Nil until the host looked it up.
    public var internet: InternetRoute?
    // osmatesd adds it: a worker does not know when a machine last had its network (ADR-0104).
    public var systemChange: HostSystemChange?

    public init(
        step: Step, cause: Cause, firewall: [String] = [], internet: InternetRoute? = nil,
        systemChange: HostSystemChange? = nil
    ) {
        self.step = step
        self.cause = cause
        self.firewall = firewall
        self.internet = internet
        self.systemChange = systemChange
    }

    // vmnet.h's VMNET_MEM_FAILURE, VMNET_INVALID_ACCESS, VMNET_SHARING_SERVICE_BUSY and VMNET_NOT_AUTHORIZED.
    public static let memoryFailure: UInt32 = 1002
    public static let invalidAccess: UInt32 = 1005
    public static let sharingServiceBusy: UInt32 = 1009
    public static let notAuthorized: UInt32 = 1010

    public var isUnanswered: Bool {
        switch cause {
        case .noAnswer, .pending: true
        case .refused, .disconnected, .socket: false
        }
    }

    // socketfilterfw(8) does not document its output; these read the lines it printed on macOS 27.0, as "Firewall is
    // disabled. (State = 0)" and "Firewall stealth mode is off". Nil when it printed no such line.
    public var isFirewallOn: Bool? {
        firewall.first { $0.localizedCaseInsensitiveContains("firewall is") }.map { !Self.saysOff($0) }
    }

    public var isStealthModeOn: Bool? {
        firewall.first { $0.localizedCaseInsensitiveContains("stealth mode") }.map { !Self.saysOff($0) }
    }

    private static func saysOff(_ line: String) -> Bool {
        line.localizedCaseInsensitiveContains("off") || line.localizedCaseInsensitiveContains("disabled")
    }

    public func description(in words: Wording) -> String {
        explanation(machine: nil, in: words).description
    }

    // A machine of the library can start once without its network device, which is the action, never the words.
    public func explanation(machine: String?, in words: Wording = .english) -> Explanation {
        var sentences = [what(in: words)]
        if !firewall.isEmpty {
            let lines = firewall.joined(separator: "; ")
            sentences.append(words("The Mac's firewall: \(lines.clause)."))
        }
        switch internet {
        case .through(let route)? where route.isTunnel:
            sentences.append(
                words("The Mac reaches the internet through \(route.interface), a tunnel such as a VPN."))
        case .through(let route)?: sentences.append(words("The Mac reaches the internet through \(route.interface)."))
        case .noRoute?: sentences.append(words("The Mac has no route to the internet."))
        case nil: break
        }
        if let change = systemChange {
            sentences.append(
                words(
                    """
                    macOS changed from \(change.from.description) to \(change.to.description) since a machine last had its network.
                    """))
        }
        return words.explanation(
            stating: HostText(host: sentences.joined(separator: " ")), suggestion: advice,
            actions: machine.map { [.start(machine: $0, withoutNetwork: true, queue: false)] } ?? [])
    }

    private func what(in words: Wording) -> String {
        switch cause {
        case .noAnswer(let limit): noAnswer(within: Self.seconds(limit, in: words), in: words)
        case .pending(let waited): notTried(after: Self.seconds(waited, in: words), in: words)
        case .refused(let status, let meaning): refused("\(meaning) (\(String(status)))", in: words)
        case .disconnected(let reason):
            words(
                """
                The network could not start: Apple Virtualization disconnected the machine's network as it started: \
                \(reason.clause).
                """)
        case .socket(let code, let meaning) where step == .readHostAddresses:
            words(
                """
                The network could not start: OSMates could not read this Mac's addresses, which its filter keeps the \
                machine from: \(meaning) (errno \(code)).
                """)
        case .socket(let code, let meaning):
            words(
                """
                The network could not start: macOS refused the socket pair that carries the machine's frames to \
                OSMates: \(meaning) (errno \(code)).
                """)
        }
    }

    private func noAnswer(within limit: String, in words: Wording) -> String {
        switch step {
        case .sharedNetwork:
            words(
                """
                The network could not start: macOS's network sharing service did not answer within \(limit) while \
                osmatesd made the network machines join.
                """)
        case .createNetwork:
            words(
                """
                The network could not start: macOS's network sharing service did not answer within \(limit) while \
                making the machine's network.
                """)
        case .rebuildNetwork:
            words(
                """
                The network could not start: macOS's network sharing service did not answer within \(limit) while \
                joining the network osmatesd made.
                """)
        case .startInterface:
            words(
                """
                The network could not start: macOS's network sharing service did not answer within \(limit) while \
                starting the machine's network interface.
                """)
        case .startMachine:
            words(
                """
                The network could not start: the machine did not finish starting within \(limit), and Apple \
                Virtualization starts its network through macOS's network sharing service then.
                """)
        case .readHostAddresses:
            words(
                """
                The network could not start: macOS's network sharing service did not answer within \(limit) while \
                reading this Mac's addresses.
                """)
        }
    }

    private func notTried(after waited: String, in words: Wording) -> String {
        switch step {
        case .sharedNetwork:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so making the network machines join was not tried.
                """)
        case .createNetwork:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so making the machine's network was not tried.
                """)
        case .rebuildNetwork:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so joining the network osmatesd made was not tried.
                """)
        case .startInterface:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so starting the machine's network interface was not tried.
                """)
        case .startMachine:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so starting the machine was not tried.
                """)
        case .readHostAddresses:
            words(
                """
                The network could not start: macOS's network sharing service has not answered an earlier request for \
                \(waited), so reading this Mac's addresses was not tried.
                """)
        }
    }

    // vmnet's own words and number.
    private func refused(_ reason: String, in words: Wording) -> String {
        switch step {
        case .sharedNetwork:
            words(
                """
                The network could not start: vmnet refused making the network machines join: \(reason).
                """)
        case .createNetwork:
            words(
                """
                The network could not start: vmnet refused making the machine's network: \(reason).
                """)
        case .rebuildNetwork:
            words(
                """
                The network could not start: vmnet refused joining the network osmatesd made: \(reason).
                """)
        case .startInterface:
            words(
                """
                The network could not start: vmnet refused starting the machine's network interface: \(reason).
                """)
        case .startMachine:
            words(
                """
                The network could not start: vmnet refused starting the machine: \(reason).
                """)
        case .readHostAddresses:
            words(
                """
                The network could not start: vmnet refused reading this Mac's addresses: \(reason).
                """)
        }
    }

    // Nothing holding pf hangs macOS 27.0's sharing service: pfctl -E holds pf until a restart, stealth mode for good.
    private var advice: String.LocalizationValue {
        if case .socket = cause {
            return "Quit apps to free memory, then start the machine again."
        }
        if case .refused(let status, _) = cause {
            return switch status {
            case Self.sharingServiceBusy:
                "Turn off Internet Sharing in System Settings > General > Sharing, or any other app's network sharing."
            case Self.notAuthorized:
                """
                vmnet says OSMates is missing authorization. Restart the Mac and start the machine again.
                """
            case Self.invalidAccess: "vmnet denied OSMates permission. Restart the Mac and start the machine again."
            case Self.memoryFailure: "Quit apps to free memory, then start the machine again."
            default: "Start the machine again."
            }
        }
        return switch (isFirewallOn, isStealthModeOn) {
        case (true?, true?):
            """
            A busy Mac can answer late, so start the machine again. If its network fails the same way, restart the Mac.
            """
        case (false?, _):
            """
            On macOS 27.0, the network sharing service stops answering unless the firewall's stealth mode is on. Until \
            the Mac restarts, run sudo pfctl -E in Terminal, which loads no filter rules, then start the machine again. \
            To fix it for good, turn the firewall on in System Settings > Network > Firewall, turn on Enable stealth \
            mode in its Options, then restart the Mac.
            """
        case (_, false?):
            """
            On macOS 27.0, the network sharing service stops answering unless the firewall's stealth mode is on. Until \
            the Mac restarts, run sudo pfctl -E in Terminal, which loads no filter rules, then start the machine again. \
            To fix it for good, turn on Enable stealth mode in System Settings > Network > Firewall > Options, then \
            restart the Mac.
            """
        default:
            """
            If the firewall or its stealth mode is off, the network sharing service of macOS 27.0 stops answering. \
            Until the Mac restarts, run sudo pfctl -E in Terminal, which loads no filter rules, then start the machine \
            again. To fix it for good, turn the firewall on in System Settings > Network > Firewall, turn on Enable \
            stealth mode in its Options, then restart the Mac. Otherwise, restart the Mac and start the machine again.
            """
        }
    }

    public static func seconds(_ milliseconds: Int, in words: Wording = .english) -> String {
        Duration.milliseconds(milliseconds).formatted(
            .units(allowed: [.seconds], width: .wide, fractionalPart: .init(lengthLimits: 0...1)).locale(words.locale))
    }
}

// The guest's network as its agent saw it once it answered (ADR-0078).
public enum GuestNetwork: Codable, Hashable, Sendable, Worded {
    case connected
    case noAddress
    case noDNS(reason: FailureReason)
    case isolated(reason: FailureReason)
    case tunnelUnchecked(interface: String)
    case lost(reason: FailureReason)
    // The machine runs without its network device.
    case off
    case unchecked(reason: FailureReason)
    // A filtered run in allowlist or blocked, which runs no network/check: its filter would answer the probes
    // (ADR-0086 decision 14).
    case restricted(mode: EgressMode)
    // A direct run whose attachment was taken off for an allowlist, until OSMates restarts it.
    case detached
    // A guest with an address on a host-only network, which reaches the Mac and that network's machines only
    // (ADR-0148).
    case hostOnly(network: String)

    // Shown in the window, the library and the warnings of runs.
    public var warns: Bool {
        switch self {
        case .noAddress, .noDNS, .isolated, .tunnelUnchecked, .lost, .detached: true
        case .restricted(let mode): mode == .blocked
        case .connected, .off, .unchecked, .hostOnly: false
        }
    }

    public func description(in words: Wording) -> String {
        switch self {
        case .connected: words("connected")
        case .noAddress: words("no address: the guest has no IPv4 address from the network")
        case .noDNS(let reason): words("no name service: \(words.reason(reason))")
        case .isolated(let reason): words("no internet: \(words.reason(reason))")
        case .tunnelUnchecked(let interface):
            words(
                """
                unchecked: the Mac reaches the internet through \(interface), a tunnel such as a VPN, and none of \
                its name servers is behind it to check
                """)
        case .lost(let reason): words("lost: \(words.reason(reason))")
        case .off: words("off: the machine runs without its network device")
        case .unchecked(let reason): words("unchecked: \(words.reason(reason))")
        case .restricted(.blocked): words("blocked: its network access lets nothing out")
        case .restricted(let mode): words("restricted: \(mode.rawValue)")
        case .detached: words("off until OSMates restarts it, which applies its allowlist")
        case .hostOnly(let network):
            words("host-only on \(network): reaches this Mac and the machines on that network, not the internet")
        }
    }
}

// The guest's clock once the worker set it and read it back (ADR-0078). The reason is OSMates'; the agent's error
// when the set failed stays apart (ADR-0102).
public enum GuestClock: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    // Guest time minus the Mac's, within the tolerance and what the round trip leaves uncertain.
    case synced(offset: Milliseconds)
    case drifted(offset: Milliseconds?, reason: String, setError: String? = nil)
    case unchecked(reason: String)

    public static let tolerance = Duration.seconds(1)

    public var isSynced: Bool {
        if case .synced = self { true } else { false }
    }

    public var text: HostText {
        switch self {
        case .synced(let offset): "set; it is \(host: Self.spoken(offset)) off"
        case .drifted(let offset, let reason, let setError):
            (offset.map { "\(host: Self.spoken($0)) off: " } ?? "not set: ") + "\(host: reason)"
                + (setError.map { ": \(guest: $0)" } ?? "")
        case .unchecked(let reason): "unchecked: \(host: reason)"
        }
    }

    public var description: String {
        text.description
    }

    private static func spoken(_ offset: Milliseconds) -> String {
        let milliseconds = abs(offset.count)
        return milliseconds < 1000 ? "\(milliseconds) ms" : String(format: "%.1f s", Double(milliseconds) / 1000)
    }
}

public struct GuestReadiness: Codable, Hashable, Sendable {
    public var network: GuestNetwork
    public var clock: GuestClock
    public var checkedAt: Date

    public init(network: GuestNetwork, clock: GuestClock, checkedAt: Date = .now) {
        self.network = network
        self.clock = clock
        self.checkedAt = checkedAt
    }

    // One line for runs, nil when nothing warns.
    public var warning: HostText? {
        var parts: [HostText] = []
        if network.warns {
            parts.append("the guest's network: \(host: network.description)")
        }
        if case .drifted = clock {
            parts.append("the guest's clock: \(clock)")
        }
        guard !parts.isEmpty else { return nil }
        return "Warning: " + parts.joined(separator: "; ") + "."
    }
}

// A TCP connection from the guest to a target, closed without data.
public struct NetworkProbe: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Hashable, Sendable {
        case connected, refused, timedOut, unreachable
    }

    public var target: String
    public var outcome: Outcome
    public var error: String?

    public init(target: String, outcome: Outcome, error: String? = nil) {
        self.target = target
        self.outcome = outcome
        self.error = error
    }
}

// A query for the root zone's name servers to one of the guest's own name servers (RFC 1035).
public struct NameLookup: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Hashable, Sendable {
        // NOERROR.
        case answered
        // Any other response code, in `rcode`.
        case failed
        case timedOut, unreachable
    }

    public var server: String
    public var outcome: Outcome
    public var rcode: Int?

    public init(server: String, outcome: Outcome, rcode: Int? = nil) {
        self.server = server
        self.outcome = outcome
        self.rcode = rcode
    }
}

// What the agent's network/check found, probes in the order asked.
public struct NetworkCheck: Codable, Hashable, Sendable {
    public var probes: [NetworkProbe]
    public var lookups: [NameLookup]

    public init(probes: [NetworkProbe], lookups: [NameLookup]) {
        self.probes = probes
        self.lookups = lookups
    }
}

extension GuestClock: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case synced, drifted, unchecked
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .synced: .synced
        case .drifted: .drifted
        case .unchecked: .unchecked
        }
    }
}

extension GuestNetwork: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case connected, noAddress, noDNS, isolated, tunnelUnchecked, lost, off, unchecked, restricted, detached
        case hostOnly
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .connected: .connected
        case .noAddress: .noAddress
        case .noDNS: .noDNS
        case .isolated: .isolated
        case .tunnelUnchecked: .tunnelUnchecked
        case .lost: .lost
        case .off: .off
        case .unchecked: .unchecked
        case .restricted: .restricted
        case .detached: .detached
        case .hostOnly: .hostOnly
        }
    }
}

extension GuestNetwork {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .connected: self = .connected
        case .noAddress: self = .noAddress
        case .noDNS: self = .noDNS(reason: try coded.reason("reason"))
        case .isolated: self = .isolated(reason: try coded.reason("reason"))
        case .tunnelUnchecked: self = .tunnelUnchecked(interface: try coded.value("interface"))
        case .lost: self = .lost(reason: try coded.reason("reason"))
        case .off: self = .off
        case .unchecked: self = .unchecked(reason: try coded.reason("reason"))
        case .restricted: self = .restricted(mode: try coded.value("mode"))
        case .detached: self = .detached
        case .hostOnly: self = .hostOnly(network: try coded.value("network"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .connected, .noAddress, .off, .detached: try CaseEncoder.name(encodedCase, to: encoder)
        case .noDNS(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason: reason, "reason")
        case .isolated(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason: reason, "reason")
        case .tunnelUnchecked(let interface):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(interface, "interface")
        case .lost(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason: reason, "reason")
        case .unchecked(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason: reason, "reason")
        case .restricted(let mode):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(mode, "mode")
        case .hostOnly(let network):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(network, "network")
        }
    }
}
