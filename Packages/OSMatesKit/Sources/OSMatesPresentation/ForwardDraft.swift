import OSMatesDomain

// A forward as the sheet's fields hold it; an empty address is the machine's localhost.
public struct ForwardDraft: Hashable, Sendable {
    public var hostPort: String
    public var transport: ForwardTransport
    public var guestPort: String
    public var guest: String

    public init(
        hostPort: String = "", transport: ForwardTransport = .tcp, guestPort: String = "",
        guest: ForwardTarget? = nil
    ) {
        self.hostPort = hostPort
        self.transport = transport
        self.guestPort = guestPort
        self.guest = guest.flatMap { $0 == .localhost ? nil : $0.description } ?? ""
    }

    public init(_ forward: PortForward) {
        self.init(
            hostPort: String(forward.hostPort), transport: forward.transport, guestPort: String(forward.guestPort),
            guest: forward.guest)
    }
}

// What the fields are: not filled yet, a forward, or why they are none.
public enum ForwardCheck: Hashable, Sendable {
    case blank
    case forward(PortForward)
    case refused(PortForwardError)

    public var forward: PortForward? {
        if case .forward(let forward) = self { forward } else { nil }
    }
}
