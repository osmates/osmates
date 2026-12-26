import Foundation

// Why something a person asked for failed, inside a ServiceError or a machine's record: the cause itself, which the
// app words in the person's language (ADR-0275).
public indirect enum FailureReason: Codable, Hashable, Sendable {
    // The words of a program, of macOS or of the guest, and reasons only an agent, a script or a malformed request
    // meets: the same on every surface.
    case text(HostText)
    case service(ServiceError)
    case clipboard(ClipboardError)
    case noClipboard(ClipboardAbsence)
    case dragAndDrop(DragAndDropError)
    case appLaunchers(AppLaunchersError)
    case share(SharedFolderError)
    case servedShare(ShareProblem)
    case shortcuts(ShortcutProfileError)
    case tag(MachineTag.Problem)
    case sound(SoundError)
    case camera(CameraError)
    case rosetta(RosettaError)
    case acceleratedGraphics(AcceleratedGraphicsError)
    case display(DisplayResizeFailure)
    case displaySpec(DisplayError)
    case partitionGrowth(PartitionGrowthFailure)
    case workspace(WorkspaceKept)
    case secureBoot(SecureBootError)
    case securityKey(SecurityKeyError)
    case nestedVirtualization(NestedVirtualizationError)
    case limits(ResourceLimitsError)
    case processor(ProcessorModelError)
    case forward(PortForwardError)
    case forwarding(ForwardProblem)
    case credential(CredentialError)
    case interface(NetworkInterfaceRefusal)
    case snapshot(SnapshotError)
    case snapshotPolicy(SnapshotPolicyError)
    case configuration(MachineConfigurationError)
    case specification(VirtualMachineSpecError)
    case request(MachineRequestProblem)
    case disc(DiscDriveError)
    case usbAttach(USBAttachFailure)
    case usbRefused(USBRefusal)
    case diskLayout(DiskLayoutProblem)
    case noGuestAgent(NoGuestAgentError)
    case start(StartFailure)
    // What holds the guest, and the same with when it goes on.
    case paused(PauseReason)
    case hold(PauseReason)
    case ended(MachineEnd)
    case installation(InstallationEnd)
    // A failure in full, with what the person can do.
    case explained(Explanation)
    case guestNetwork(GuestNetworkFailure)
    case hostNetwork(HostNetworkProblem)
    case savedMemory(SavedMemoryRefusal)
    case suspend(SuspendRefusal)
    case isolation(IsolationLeftOn)
    case machine(MachineFailure)
    case creation(CreationFailure)
    case guestAgent(GuestAgentProblem)
    case ssh(SSHFailure)
    case remote(RemoteFailure)
    case storage(StorageFailure)
    case update(UpdateFailure)
    case seamless(SeamlessRefusal)
    case diagnostics(DiagnosticsAbsence)
}

extension FailureReason: ExpressibleByStringInterpolation {
    public init(stringLiteral value: String) {
        self = .text(HostText(host: value))
    }
}

extension FailureReason {
    public init(_ words: String) {
        self = .text(HostText(host: words))
    }

    // An error of a type not here is its own words.
    public init(_ error: any Error) {
        switch error {
        case let error as ServiceError: self = .service(error)
        case let error as ClipboardError: self = .clipboard(error)
        case let error as DragAndDropError: self = .dragAndDrop(error)
        case let error as AppLaunchersError: self = .appLaunchers(error)
        case let error as SharedFolderError: self = .share(error)
        case let error as ShareProblem: self = .servedShare(error)
        case let error as ShortcutProfileError: self = .shortcuts(error)
        case let error as MachineTag.Problem: self = .tag(error)
        case let error as SoundError: self = .sound(error)
        case let error as CameraError: self = .camera(error)
        case let error as RosettaError: self = .rosetta(error)
        case let error as AcceleratedGraphicsError: self = .acceleratedGraphics(error)
        case let error as DisplayError: self = .displaySpec(error)
        case let error as SecureBootError: self = .secureBoot(error)
        case let error as SecurityKeyError: self = .securityKey(error)
        case let error as NestedVirtualizationError: self = .nestedVirtualization(error)
        case let error as ResourceLimitsError: self = .limits(error)
        case let error as ProcessorModelError: self = .processor(error)
        case let error as PortForwardError: self = .forward(error)
        case let error as ForwardProblem: self = .forwarding(error)
        case let error as CredentialError: self = .credential(error)
        case let error as NetworkInterfaceRefusal: self = .interface(error)
        case let error as SnapshotError: self = .snapshot(error)
        case let error as SnapshotPolicyError: self = .snapshotPolicy(error)
        case let error as MachineConfigurationError: self = .configuration(error)
        case let error as VirtualMachineSpecError: self = .specification(error)
        case let error as DiscDriveError: self = .disc(error)
        case let error as USBAttachFailure: self = .usbAttach(error)
        case let error as USBRefusal: self = .usbRefused(error)
        case let error as DiskLayoutProblem: self = .diskLayout(error)
        case let error as NoGuestAgentError: self = .noGuestAgent(error)
        case let error as StartFailure: self = .start(error)
        case let error as IsolationLeftOn: self = .isolation(error)
        case let error as any FailureReasonConvertible: self = error.failureReason
        case let error as any HostTextConvertible: self = .text(error.text)
        default: self = FailureReason(String(describing: error))
        }
    }

    private var worded: (any Worded)? {
        switch self {
        case .text, .service, .paused, .explained, .guestAgent, .ssh: nil
        case .clipboard(let reason): reason
        case .noClipboard(let reason): reason
        case .dragAndDrop(let reason): reason
        case .appLaunchers(let reason): reason
        case .share(let reason): reason
        case .servedShare(let reason): reason
        case .shortcuts(let reason): reason
        case .tag(let reason): reason
        case .sound(let reason): reason
        case .camera(let reason): reason
        case .rosetta(let reason): reason
        case .acceleratedGraphics(let reason): reason
        case .display(let reason): reason
        case .displaySpec(let reason): reason
        case .partitionGrowth(let reason): reason
        case .workspace(let reason): reason
        case .secureBoot(let reason): reason
        case .securityKey(let reason): reason
        case .nestedVirtualization(let reason): reason
        case .limits(let reason): reason
        case .processor(let reason): reason
        case .forward(let reason): reason
        case .forwarding(let reason): reason
        case .credential(let reason): reason
        case .interface(let reason): reason
        case .snapshot(let reason): reason
        case .snapshotPolicy(let reason): reason
        case .configuration(let reason): reason
        case .specification(let reason): reason
        case .request(let reason): reason
        case .disc(let reason): reason
        case .usbAttach(let reason): reason
        case .usbRefused(let reason): reason
        case .diskLayout(let reason): reason
        case .noGuestAgent(let reason): reason
        case .start(let reason): reason
        case .hold(let reason): reason
        case .ended(let reason): reason
        case .installation(let reason): reason
        case .guestNetwork(let reason): reason
        case .hostNetwork(let reason): reason
        case .savedMemory(let reason): reason
        case .suspend(let reason): reason
        case .isolation(let reason): reason
        case .machine(let reason): reason
        case .creation(let reason): reason
        case .remote(let reason): reason
        case .storage(let reason): reason
        case .update(let reason): reason
        case .seamless(let reason): reason
        case .diagnostics(let reason): reason
        }
    }
}

// An adapter's own error that stands for a reason.
public protocol FailureReasonConvertible: Error {
    var failureReason: FailureReason { get }
}

extension FailureReason: Worded, HostTextConvertible {
    public var text: HostText { text(in: .english) }

    // `unknownOrigin` marks words nothing typed as the guest's, whoever wrote them (ADR-0102).
    public func text(in words: Wording, unknownOrigin: Bool = false) -> HostText {
        switch self {
        case .text(let text): unknownOrigin ? HostText(guest: text.unescaped) : text
        case .service(let error): error.explanation(in: words).text
        case .paused(let reason): HostText(host: reason.cause(in: words))
        case .explained(let explanation): explanation.explanation(in: words).text
        case .creation(let failure): failure.text(in: words)
        case .guestAgent(let problem): problem.text(in: words)
        case .ssh(let failure): failure.text(in: words)
        default: worded.map { HostText(host: $0.description(in: words)) } ?? HostText()
        }
    }

    public func description(in words: Wording) -> String {
        text(in: words).description
    }
}

extension Wording {
    // A reason inside a sentence that goes on after it, or puts its own period.
    func clause(_ reason: FailureReason, unknownOrigin: Bool = false) -> String {
        reason.text(in: self, unknownOrigin: unknownOrigin).clause.quoted
    }

    func reason(_ reason: FailureReason, unknownOrigin: Bool = false) -> String {
        reason.text(in: self, unknownOrigin: unknownOrigin).quoted
    }
}
