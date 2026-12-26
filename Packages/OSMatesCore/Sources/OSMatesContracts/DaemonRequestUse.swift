import OSMatesDomain

extension DaemonRequest {
    // The machine a person uses with this request, by its name or identifier, which ends an agent's time limit on it
    // (ADR-0289). Lists, a machine's description, events, logs and pictures of its screen are no use of it.
    public var usedMachine: String? {
        switch self {
        case .deleteMachine, .releaseControl, .grant, .revoke, .grantCredential, .revokeCredential,
            .trustCredentialAuthority:
            nil
        case .cloneMachine(let request): request.source
        case .startJob(let request, _): request.usedMachine
        case .guest(let request, _): request.isUse ? auditMachine.flatMap(Self.reference) : nil
        // Without a change it lists them.
        case .changeForwards(let machine, let adding, let removing):
            adding.isEmpty && removing.isEmpty ? nil : machine
        case .showWindow, .screenshot, .displayState, .waitForDisplay, .waitForGuestAgent, .openDeviceScreen,
            .openDeviceTerminal:
            auditMachine.flatMap(Self.reference)
        default: isChange ? auditMachine.flatMap(Self.reference) : nil
        }
    }

    private static func reference(_ machine: AuditMachine) -> String? {
        machine.id?.description ?? machine.name
    }
}

extension JobRequest {
    fileprivate var usedMachine: String? {
        switch self {
        case .createMachine, .deleteMachine, .pullTemplate, .moveImageCache: nil
        case .resumeCreation(let name): name
        case .cloneMachine(let request): request.source
        case .run(let request): request.source
        default: machine.isEmpty ? nil : machine
        }
    }
}
