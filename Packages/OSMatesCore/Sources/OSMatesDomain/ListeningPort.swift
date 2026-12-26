import Foundation

// A TCP socket that listens in the guest, as its agent read it (ADR-0285).
public struct GuestListener: Hashable, Sendable {
    public var address: IPAddress
    public var port: UInt16
    public var program: String?
    public var system: Bool

    public init(address: IPAddress, port: UInt16, program: String? = nil, system: Bool = false) {
        self.address = address
        self.port = port
        self.program = program
        self.system = system
    }

    // Where a forward reaches it; nil for a link-local address, which names no one address of the guest's own.
    public var target: ForwardTarget? {
        if address.isUnspecified || ForwardTarget.address(address).isLocalhost { return .localhost }
        return address.isForwardable ? .address(address) : nil
    }
}

// A port a program in the guest listens on, whichever of its addresses it does so on. Nothing on the Mac opens for it.
public struct ListeningPort: Codable, Hashable, Sendable, Identifiable {
    public struct ID: Hashable, Sendable {
        public var port: UInt16
        public var program: String?
    }

    public var port: UInt16
    // Where a forward reaches it in the guest; nil when none can.
    public var guest: ForwardTarget?
    // The guest's words.
    public var program: String?
    // Part of the guest's operating system, by the guest's word.
    public var system: Bool

    public init(port: UInt16, guest: ForwardTarget? = .localhost, program: String? = nil, system: Bool = false) {
        self.port = port
        self.guest = guest
        self.program = program
        self.system = system
    }

    public var id: ID {
        ID(port: port, program: program)
    }

    public func isReached(by forward: PortForward) -> Bool {
        guard forward.transport == .tcp, forward.guestPort == port, let guest else { return false }
        return forward.guest == guest || (forward.guest.isLocalhost && guest.isLocalhost)
    }
}

extension ForwardTarget {
    // The two addresses a forward to localhost tries.
    fileprivate var isLocalhost: Bool {
        switch self {
        case .localhost: true
        case .address(.ipv4(let address)): address.octets == [127, 0, 0, 1]
        case .address(.ipv6(let address)): address.isLoopback
        }
    }
}

extension IPAddress {
    fileprivate var isUnspecified: Bool {
        switch self {
        case .ipv4(let address): address.value == 0
        case .ipv6(let address): address.isUnspecified
        }
    }
}

public struct ListeningPorts: Codable, Hashable, Sendable {
    // The most sockets an agent's answer holds, and the most characters of a program's name.
    public static let maximumListeners = 256
    public static let maximumProgram = 64

    public var ports: [ListeningPort]
    // More listen in the guest than an answer holds.
    public var truncated: Bool

    public init(ports: [ListeningPort], truncated: Bool = false) {
        self.ports = ports
        self.truncated = truncated
    }

    // One for each port and program, at localhost where one of its addresses is, the system's own last.
    public init(listeners: [GuestListener], truncated: Bool) {
        var found: [ListeningPort.ID: ListeningPort] = [:]
        for listener in listeners {
            let port = ListeningPort(
                port: listener.port, guest: listener.target, program: listener.program, system: listener.system)
            guard let known = found[port.id] else {
                found[port.id] = port
                continue
            }
            if known.guest == nil || (port.guest == .localhost && known.guest != .localhost) {
                found[port.id]?.guest = port.guest
            }
        }
        ports = found.values.sorted {
            ($0.system ? 1 : 0, $0.port, $0.program ?? "") < ($1.system ? 1 : 0, $1.port, $1.program ?? "")
        }
        self.truncated = truncated
    }
}

extension PortForward {
    // The guest's own port number where the Mac's can be the same, 8000 above one only root binds, and otherwise the
    // next this machine doesn't forward. A Mac program may still hold it, which only binding tells.
    public static func suggestedHostPort(
        for guestPort: UInt16, _ transport: ForwardTransport = .tcp, besides forwards: [PortForward]
    ) -> UInt16 {
        let taken = Set(forwards.filter { $0.transport == transport }.map(\.hostPort))
        var port = guestPort < lowestHostPort ? guestPort + 8000 : guestPort
        while taken.contains(port) {
            port = port == .max ? lowestHostPort : port + 1
        }
        return port
    }
}
