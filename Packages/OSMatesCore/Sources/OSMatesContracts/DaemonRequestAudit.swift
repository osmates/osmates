import Foundation
import OSMatesApplication
import OSMatesDomain

// Which requests the router records, and what of them (ADR-0098 point 2).
extension DaemonRequest {
    private enum Kind {
        // A change, recorded whoever asks.
        case change
        // A read that names a machine, recorded for an agent's session only.
        case read
        // Waits, reads of events, jobs, approvals, notices and the display's state, listings that name no machine, a
        // worker's plumbing, a guest program's input and output after its start, and the trail itself.
        case none
    }

    var isChange: Bool { kind == .change }

    private var kind: Kind {
        switch self {
        case .start, .stop, .requestShutDown, .suspendMachine, .pause, .resume, .changeSetting, .remountShares,
            .isolate, .attachUSB,
            .detachUSB, .perform,
            .resizeDisplay, .setSeamless, .signIn, .setPassword, .sshEndpoint, .openGuestStream, .changeForwards,
            .cloneMachine, .makeTemplate, .removeTemplate, .startMachine, .restartMachine, .deleteMachine,
            .createSnapshot,
            .snapshotCodeSession, .revertSnapshot, .deleteSnapshot, .editSnapshot,
            .startJob, .cancelJob, .acquireControl, .releaseControl, .personControl, .undoAgentSession,
            .answerApproval, .grant, .revoke, .setMachineBackups, .startAtLogin,
            .changeRemoteSettings, .createRemoteToken, .revokeRemoteToken, .unpairDevice,
            .allowDeviceKey, .renewDeviceKey, .addCredential, .changeCredential, .removeCredential, .grantCredential,
            .revokeCredential, .trustCredentialAuthority, .invitePasskey, .registerPasskey,
            .addCIRunner, .removeCIRunner, .requestCloudConsent,
            .answerCloudConsent, .revokeCloudGrant, .changeAuditExportSchedule, .setImageRepositories,
            .openDeviceWindow, .closeDeviceWindow, .answerDevicePairing, .removePairedDevice, .allowArrivals,
            .finishBrowserSignIn, .beginDeviceCode, .signOutAccount, .removeAccountMac, .importAccountFile,
            .authorizeTPM, .createRecoveryKey:
            .change
        case .roaming(let request):
            request.isChange ? .change : .none
        case .knownMac(let request):
            request.isChange ? .change : .none
        case .info, .screenshot, .thumbnail, .listSnapshots, .snapshotScreen, .resourceLimits, .log, .usbDevices:
            .read
        case .guest(let request, _):
            switch request {
            case .startProcess, .signalProcess, .writeFile, .stageClipboard, .setClipboard, .elementAction: .change
            case .readFile, .fileStatus, .fileDigest, .info, .sessionState, .loginFocus, .clipboardState,
                .readClipboard, .accessibilityTree, .listeningPorts:
                .read
            case .writeInput, .readOutput, .waitForProcess, .releaseProcess: .none
            case .homeFiles(let request): request.isWrite ? .change : .read
            case .folders(let request): request.isWrite ? .change : .read
            }
        case .status, .listVirtualMachines, .displayState, .waitForDisplay, .showWindow, .waitForGuestAgent,
            .listTemplates, .latestRestoreImage, .library, .inspectInstallationFile, .inspectDiskImage,
            .surveyImport, .writePreparationDisc, .offeredChecksum, .storageEstimate, .events, .job, .jobOutput,
            .listJobs, .checkIn, .rejoin, .report,
            .reportProgress, .reportStep, .reportSetUp, .record, .guestAsks, .credentialRoutes, .admitCredentialFlow,
            .startRenderServer, .startNetworkHelper, .tpmKey, .diskChanges, .launcherApps, .launcherIcon, .openLauncher,
            .openAgentSession,
            .machineAccess,
            .approvals,
            .waitForApproval,
            .permissions, .bringBackStatus, .auditRecords, .auditMachines, .verifyAudit, .auditExportSchedule,
            .recordings, .recordingIndex, .daemonLog, .notices, .handleNotice, .remoteHello, .remoteHelperState,
            .endRemoteSession, .checkRemoteToken, .openRemoteAgentSession, .remoteStatus, .remoteTokens,
            .remoteConnections, .remoteDevices, .reportRemoteNetwork, .remoteDialed, .deviceKeyDone, .credentials,
            .edition, .managedPolicy, .reportTailnet,
            .passkeySignedIn, .remoteViewEnded, .remoteViewers, .ciRunners, .reportCloud,
            .recordFunnel, .registerCloudClient, .cloudClient, .cloudToken, .checkCloudToken, .cloudGrants,
            .cloudConsents, .imageRepositories, .organizationImages, .account, .beginBrowserSignIn,
            .deviceCodeOutcome, .cancelSignIn, .accountMacs, .refreshAccount, .teamReport, .dismissRecoveryKeyOffer,
            .pairedDevices, .passkeyQuestions:
            .none
        // osmatesd records each by its device, and of a request what the document says to keep.
        case .deviceCall, .openDeviceScreen, .openDeviceTerminal, .addPushSubscription, .removePushSubscription:
            .none
        }
    }

    // Nil for what this caller's request leaves out of the trail.
    public func auditCall(by caller: DaemonCaller) -> AuditCall? {
        switch kind {
        case .none: return nil
        case .read where caller != .agent: return nil
        case .read, .change: break
        }
        var call = auditSummary
        call.detail = auditDetail
        call.keepsErrorText = keepsErrorText
        if case .startJob(let request, _) = self {
            call.op = request.kind.rawValue
            call.startsJob = true
        }
        return call
    }

    private static func detail(of request: KnownMacRequest) -> [String: AuditValue] {
        switch request {
        case .add(let mac): ["name": AuditValue(mac.name), "fingerprint": AuditValue(mac.fingerprint.hex)]
        case .forget(let name): ["mac": AuditValue(name)]
        case .connect(let dial):
            switch dial {
            case .pair(let address): ["address": AuditValue(address), "route": AuditValue("pair")]
            case .requests(let mac): ["mac": AuditValue(mac), "route": AuditValue("requests")]
            case .screen(let mac, _): ["mac": AuditValue(mac), "route": AuditValue("screen")]
            case .agent(let mac): ["mac": AuditValue(mac), "route": AuditValue("agent")]
            }
        case .list, .update, .keys: [:]
        }
    }

    // The request by its name and machine, for the first request of an agent's tool call and a refused caller.
    public var auditSummary: AuditCall {
        AuditCall(op: name, machine: auditMachine, keepsErrorText: keepsErrorText)
    }

    var name: String {
        if case .guest(let request, _) = self {
            return AuditDetail.guestOp(request)
        }
        if case .roaming(let request) = self {
            return request.operation
        }
        if case .knownMac(let request) = self { return request.name }
        return caseName
    }

    public var caseName: String {
        Mirror(reflecting: self).children.first?.label ?? String(describing: self)
    }

    var auditMachine: AuditMachine? {
        switch self {
        case .start(let spec): AuditMachine(id: spec.id, name: spec.name)
        case .stop(let id, _, _, _), .requestShutDown(let id), .pause(let id), .resume(let id), .screenshot(let id, _),
            .displayState(let id, _),
            .waitForDisplay(let id, _, _, _), .perform(_, let id, _), .showWindow(let id), .guest(_, let id),
            .waitForGuestAgent(let id, _), .thumbnail(let id), .checkIn(let id, _), .report(_, let id),
            .reportProgress(_, let id), .reportStep(_, _, let id), .reportSetUp(_, _, let id), .record(_, let id),
            .guestAsks(_, _, let id), .credentialRoutes(_, _, let id), .admitCredentialFlow(_, _, _, let id),
            .startRenderServer(_, let id), .startNetworkHelper(_, let id), .tpmKey(_, let id), .diskChanges(_, let id),
            .remoteViewEnded(_, _, _, let id),
            .launcherApps(let id, _),
            .launcherIcon(let id, _, _),
            .openLauncher(let id, _):
            AuditMachine(id: id)
        case .rejoin(let assignment, _, _): AuditMachine(id: assignment.spec.id, name: assignment.spec.name)
        case .suspendMachine(let name), .info(let name, _), .changeSetting(_, let name), .remountShares(let name),
            .isolate(let name, _), .usbDevices(let name), .attachUSB(_, let name), .detachUSB(_, let name),
            .resizeDisplay(let name, _, _, _, _), .setSeamless(let name, _),
            .signIn(let name, _), .setPassword(_, let name),
            .sshEndpoint(let name, _, _), .openGuestStream(let name, _), .changeForwards(let name, _, _),
            .startMachine(let name, _), .restartMachine(let name), .deleteMachine(let name),
            .createSnapshot(let name, _, _, _), .snapshotCodeSession(let name, _),
            .listSnapshots(let name, _), .revertSnapshot(let name, _), .deleteSnapshot(let name, _, _),
            .editSnapshot(let name, _, _), .snapshotScreen(let name, _), .resourceLimits(let name),
            .log(_, let name, _), .acquireControl(let name, _, _), .releaseControl(let name),
            .personControl(_, let name), .undoAgentSession(let name, _), .makeTemplate(let name),
            .removeTemplate(let name), .authorizeTPM(let name, _, _),
            .openDeviceScreen(let name, _), .openDeviceTerminal(let name, _, _):
            AuditMachine(name: name)
        case .events(_, let name, _): name.map { AuditMachine(name: $0) }
        case .cloneMachine(let request): AuditMachine(name: request.name)
        case .startJob(let request, _): request.machine.isEmpty ? nil : AuditMachine(name: request.machine)
        case .grantCredential(let request): AuditMachine(name: request.machine)
        case .revokeCredential(_, .machine(let name)): AuditMachine(name: name)
        case .trustCredentialAuthority(let name, _): AuditMachine(name: name)
        case .grant(let request):
            request.target.machine.map { AuditMachine(id: $0) }
        case .revoke(let request):
            request.target?.machine.map { AuditMachine(id: $0) }
        case .status, .listVirtualMachines, .listTemplates, .latestRestoreImage, .library, .inspectInstallationFile,
            .inspectDiskImage, .surveyImport, .writePreparationDisc, .offeredChecksum, .storageEstimate, .job,
            .jobOutput, .cancelJob, .listJobs,
            .openAgentSession, .machineAccess, .approvals, .answerApproval, .waitForApproval, .permissions,
            .bringBackStatus, .auditRecords, .auditMachines, .verifyAudit, .auditExportSchedule,
            .changeAuditExportSchedule, .recordings, .recordingIndex, .daemonLog, .notices, .handleNotice,
            .setMachineBackups, .startAtLogin, .remoteHello,
            .remoteHelperState, .endRemoteSession, .checkRemoteToken, .openRemoteAgentSession, .remoteStatus,
            .changeRemoteSettings, .remoteTokens, .createRemoteToken, .revokeRemoteToken, .remoteConnections,
            .reportRemoteNetwork, .remoteDialed, .remoteDevices, .unpairDevice, .deviceKeyDone, .allowDeviceKey,
            .renewDeviceKey, .credentials, .addCredential, .changeCredential, .removeCredential,
            .revokeCredential(_, .all), .edition, .managedPolicy, .reportTailnet, .registerPasskey, .passkeySignedIn,
            .addPushSubscription, .removePushSubscription, .invitePasskey, .remoteViewers, .ciRunners, .addCIRunner,
            .removeCIRunner, .reportCloud, .recordFunnel, .registerCloudClient, .cloudClient, .requestCloudConsent,
            .cloudToken, .checkCloudToken, .cloudGrants, .revokeCloudGrant, .cloudConsents, .answerCloudConsent,
            .imageRepositories, .setImageRepositories, .organizationImages, .account, .beginBrowserSignIn,
            .finishBrowserSignIn, .beginDeviceCode, .deviceCodeOutcome, .cancelSignIn, .signOutAccount, .accountMacs,
            .removeAccountMac, .refreshAccount, .importAccountFile, .teamReport, .createRecoveryKey,
            .dismissRecoveryKeyOffer, .roaming, .deviceCall, .pairedDevices, .openDeviceWindow,
            .closeDeviceWindow, .passkeyQuestions,
            .answerDevicePairing, .removePairedDevice, .allowArrivals, .knownMac:
            nil
        }
    }

    private var auditDetail: [String: AuditValue] {
        switch self {
        case .start(let spec):
            ["cpu": AuditValue(spec.cpuCount), "memory": AuditValue(spec.memorySize)]
        case .stop(_, let force, let workspace, let discardingMemory):
            [
                "force": AuditValue(force), "workspace": AuditValue(workspace.rawValue),
                "discardMemory": AuditValue(discardingMemory),
            ]
        case .changeSetting(let change, _): AuditDetail.settingChange(change)
        case .perform(let actions, _, let frame): AuditDetail.input(actions, frame: frame)
        case .resizeDisplay(_, let display, let width, let height, let scale):
            ["width": AuditValue(width), "height": AuditValue(height)].merging(
                (scale.map { ["scale": AuditValue($0)] } ?? [:]).merging(
                    display == 0 ? [:] : ["display": AuditValue(display)]
                ) { _, new in new }
            ) { _, new in new }
        case .setSeamless(_, let on): ["on": AuditValue(on)]
        case .guest(let request, _): AuditDetail.guest(request)
        case .signIn(_, let assumingLocked): ["assumingLocked": AuditValue(assumingLocked)]
        case .sshEndpoint(_, let user, let renewHostKey):
            ["renewHostKey": AuditValue(renewHostKey)].merging(user.map { ["user": AuditValue($0)] } ?? [:]) {
                _, new in new
            }
        case .openGuestStream(_, let port): ["port": AuditValue(port)]
        case .isolate(_, let network): ["network": AuditValue(network.rawValue)]
        case .changeForwards(_, let add, let remove): AuditDetail.forwards(adding: add, removing: remove)
        case .attachUSB(let device, _), .detachUSB(let device, _):
            ["device": AuditValue(device.hexID)].merging(device.serial.map { ["serial": AuditValue($0)] } ?? [:]) {
                _, new in new
            }
        case .cloneMachine(let request): AuditDetail.clone(request)
        case .startMachine(_, let options): AuditDetail.start(options)
        case .createSnapshot(_, let name, let memory, let force):
            ["memory": AuditValue(memory)].merging(name.map { ["name": AuditValue($0)] } ?? [:]) { _, new in new }
                .merging(force ? ["force": AuditValue(true)] : [:]) { _, new in new }
        case .snapshotCodeSession(_, let agent): ["agent": AuditValue(agent.rawValue)]
        case .deleteSnapshot(_, let snapshot, let force):
            ["snapshot": AuditValue(snapshot)].merging(force ? ["force": AuditValue(true)] : [:]) { _, new in new }
        case .revertSnapshot(_, let snapshot), .snapshotScreen(_, let snapshot):
            ["snapshot": AuditValue(snapshot)]
        case .editSnapshot(_, let snapshot, let edit):
            ["snapshot": AuditValue(snapshot)].merging(
                [edit.name.map { ("name", AuditValue($0)) }, edit.isKept.map { ("kept", AuditValue($0)) }]
                    .compactMap(\.self)
            ) { _, new in new }
        case .log(let source, _, let limit): ["source": AuditValue(source.rawValue), "limit": AuditValue(limit)]
        case .startJob(let request, _): AuditDetail.job(request)
        case .cancelJob(let id): ["job": AuditValue(id.description)]
        case .setMachineBackups(let included): ["included": AuditValue(included)]
        case .acquireControl(_, let minutes, _): minutes.map { ["minutes": AuditValue($0)] } ?? [:]
        case .personControl(let change, _): ["change": AuditValue(change.rawValue)]
        case .answerApproval(let id, let answer): AuditDetail.answer(id, answer)
        case .grant(let request):
            [
                "client": AuditValue(request.client), "target": .texts(request.target.arguments),
                "duration": AuditValue(request.duration.rawValue),
            ].merging(request.viewOnly ? ["viewOnly": AuditValue(true)] : [:]) { _, new in new }
        case .revoke(let request):
            [
                "client": AuditValue(request.client), "target": .texts(request.target?.arguments ?? ["everything"]),
            ]
        case .changeRemoteSettings(let change):
            Dictionary(
                uniqueKeysWithValues: [
                    change.local.map { ("local", AuditValue($0)) }, change.network.map { ("network", AuditValue($0)) },
                    change.tailnet.map { ("tailnet", AuditValue($0)) },
                    change.cloudClients.map { ("cloudClients", AuditValue($0)) },
                ].compactMap(\.self))
        // The client as the person reads it, never its code challenge (ADR-0194).
        case .requestCloudConsent(let request):
            [
                "client": AuditValue(request.client.name), "redirectHost": AuditValue(request.client.redirectHost),
                "profile": AuditValue(request.profile.rawValue), "passkey": AuditValue(request.passkey.rawValue),
            ].merging(request.client.documentHost.map { ["documentHost": AuditValue($0)] } ?? [:]) { first, _ in
                first
            }
        case .answerCloudConsent(let id, let allow): ["consent": AuditValue(id.rawValue), "allow": AuditValue(allow)]
        case .openDeviceWindow(let method): ["method": AuditValue(method.rawValue)]
        case .answerDevicePairing(_, let allow): ["allow": AuditValue(allow)]
        case .removePairedDevice(let id): ["device": AuditValue(id.rawValue)]
        case .allowArrivals(let id, let mac):
            ["device": AuditValue(id.rawValue), "allow": AuditValue(mac != nil)]
        case .knownMac(let request): Self.detail(of: request)
        case .revokeCloudGrant(let id): ["grant": AuditValue(id.rawValue)]
        // Never the link's code.
        case .registerPasskey(let registration):
            [
                "name": AuditValue(registration.name), "site": AuditValue(registration.site.rawValue),
                "fingerprint": AuditValue(DeviceFingerprint(spki: registration.publicKey).hex),
            ]
        case .undoAgentSession(_, let snapshot): ["snapshot": AuditValue(snapshot.uuidString)]
        case .unpairDevice(let name): ["mac": AuditValue(name)]
        // Never the secret, which only the reply carries (ADR-0150 point 7).
        case .createRemoteToken(let request):
            ["name": AuditValue(request.name), "profile": AuditValue(request.profile.rawValue)].merging(
                request.days.map { ["days": AuditValue($0)] } ?? [:]
            ) { first, _ in first }
        case .revokeRemoteToken(let name): ["token": AuditValue(name)]
        // Names, hosts and places, never a value: none crosses into the trail (ADR-0160).
        case .addCredential(let request, _):
            AuditDetail.credential(name: request.name, uses: request.uses, variable: request.variable)
        case .changeCredential(let name, let change, _):
            AuditDetail.credential(name: name, change: change)
        case .removeCredential(let name): ["credential": AuditValue(name)]
        case .grantCredential(let request): AuditDetail.credential(request)
        case .revokeCredential(let name, let from):
            ["credential": AuditValue(name)].merging(from == .all ? ["all": AuditValue(true)] : [:]) { _, new in new }
        case .trustCredentialAuthority(_, let remove): remove ? ["remove": AuditValue(true)] : [:]
        // The credential by its name, never its value (ADR-0184).
        case .addCIRunner(let pool):
            [
                "runner": AuditValue(pool.name), "source": AuditValue(pool.source), "slots": AuditValue(pool.slots),
                "github": AuditValue(pool.github.description), "api": AuditValue(pool.api.host() ?? ""),
                "credential": AuditValue(pool.credential),
            ]
        case .removeCIRunner(let name): ["runner": AuditValue(name)]
        case .changeAuditExportSchedule(let change):
            Dictionary(
                uniqueKeysWithValues: [
                    change.folder.map { ("folder", AuditValue($0)) }, change.keep.map { ("keep", AuditValue($0)) },
                    change.off ? ("off", AuditValue(true)) : nil,
                ].compactMap(\.self))
        case .setImageRepositories(let repositories): ["repositories": .texts(repositories.map(\.description))]
        // Never the browser's answer, which carries the code, nor an activation file; the router adds the account ID.
        case .signOutAccount(let removeThisMac): ["removeThisMac": AuditValue(removeThisMac)]
        case .removeAccountMac(let id): ["mac": AuditValue(id.rawValue)]
        // Never the recovery key; a new one by the fingerprint of its public key (ADR-0260 point 22).
        case .authorizeTPM(_, let authorization, _): ["authorization": AuditValue(authorization.rawValue)]
        case .createRecoveryKey(let recipient): ["recipient": AuditValue(recipient.kid)]
        case .roaming(let request): AuditDetail.roaming(request)
        case .requestShutDown, .suspendMachine, .pause, .resume, .listVirtualMachines, .info, .remountShares,
            .usbDevices, .screenshot,
            .displayState, .waitForDisplay, .showWindow, .waitForGuestAgent, .setPassword, .listTemplates,
            .latestRestoreImage, .library, .thumbnail, .inspectInstallationFile, .inspectDiskImage, .surveyImport,
            .writePreparationDisc, .offeredChecksum,
            .storageEstimate, .deleteMachine, .restartMachine, .makeTemplate, .removeTemplate, .listSnapshots,
            .resourceLimits, .events, .job,
            .jobOutput, .listJobs,
            .checkIn, .rejoin, .report, .reportProgress, .reportStep, .reportSetUp, .record, .guestAsks,
            .credentialRoutes, .admitCredentialFlow, .startRenderServer, .startNetworkHelper, .tpmKey, .diskChanges,
            .launcherApps,
            .launcherIcon,
            .openLauncher, .openAgentSession, .machineAccess, .releaseControl, .approvals, .waitForApproval,
            .permissions,
            .bringBackStatus,
            .auditRecords, .auditMachines, .verifyAudit, .auditExportSchedule, .recordings, .recordingIndex, .daemonLog,
            .status, .notices,
            .handleNotice, .startAtLogin, .remoteHello, .remoteHelperState, .endRemoteSession, .checkRemoteToken,
            .openRemoteAgentSession, .remoteStatus, .remoteTokens, .remoteConnections, .reportRemoteNetwork,
            .remoteDialed, .remoteDevices, .deviceKeyDone,
            .allowDeviceKey, .renewDeviceKey, .credentials, .edition, .managedPolicy, .reportTailnet, .passkeySignedIn,
            .addPushSubscription, .removePushSubscription, .invitePasskey, .remoteViewEnded,
            .remoteViewers, .ciRunners, .reportCloud,
            .recordFunnel, .registerCloudClient, .cloudClient, .cloudToken, .checkCloudToken, .cloudGrants,
            .cloudConsents, .imageRepositories, .organizationImages, .account, .beginBrowserSignIn,
            .finishBrowserSignIn, .beginDeviceCode, .deviceCodeOutcome, .cancelSignIn, .accountMacs, .refreshAccount,
            .importAccountFile, .teamReport, .dismissRecoveryKeyOffer, .deviceCall, .openDeviceScreen,
            .openDeviceTerminal, .pairedDevices, .closeDeviceWindow, .passkeyQuestions:
            [:]
        }
    }

    // A request that carries a secret keeps its error's case only.
    public var keepsErrorText: Bool {
        switch self {
        case .startJob(let request, _): AuditDetail.keepsErrorText(of: request.kind)
        case .perform, .setPassword, .signIn, .addCredential, .changeCredential, .registerPasskey, .cloudToken,
            .finishBrowserSignIn, .importAccountFile, .authorizeTPM:
            false
        case .changeSetting(.proxy(_, password: _?), _): false
        case .roaming(let request): !request.carriesSecret
        case .guest(let request, _):
            switch request {
            case .startProcess, .writeInput, .writeFile, .stageClipboard, .setClipboard, .readClipboard,
                .elementAction:
                false
            default: true
            }
        default: true
        }
    }

    // Only osmatesd knows the account these act on, so the router names it by the ID it reads before serving them.
    public var actsOnTheAccount: Bool {
        switch self {
        case .signOutAccount, .removeAccountMac: true
        default: false
        }
    }

    // A device code signs in inside osmatesd's flow, so the first answer that reports it is the sign-in.
    public func deviceCodeSignIn(answered reply: DaemonReply) -> AccountFlowID? {
        guard case .deviceCodeOutcome(let flow, _) = self, case .accountDeviceCodeOutcome(.signedIn) = reply else {
            return nil
        }
        return flow
    }
}

extension DaemonReply {
    // How a request ended and what its reply names: the error's case, and its text and detail only when the request
    // carries no secret; a refusal with its operation and reason; a question by its id.
    public func auditOutcome(keepingText: Bool) -> (AuditOutcome, [String: AuditValue]) {
        switch self {
        case .failure(let error):
            (
                Self.outcome(of: error, keepingText: keepingText),
                keepingText ? error.explanation.detail.map { ["failureDetail": AuditValue($0)] } ?? [:] : [:]
            )
        case .rejected(let reason):
            (AuditOutcome(.failed, error: "rejected", text: keepingText ? reason : nil), [:])
        case .job(let status): (.ok, ["job": AuditValue(status.id.description)])
        case .machine(let machine):
            (.ok, ["machineID": AuditValue(machine.id.description), "machineName": AuditValue(machine.name)])
        case .virtualMachine(let status):
            (.ok, ["machineID": AuditValue(status.id.description), "state": AuditValue(status.state.rawValue)])
        case .snapshot(let snapshot): (.ok, ["snapshot": AuditValue(snapshot.id.uuidString)])
        case .reverted(let result):
            (.ok, result.savedBefore.map { ["savedBefore": AuditValue($0.id.uuidString)] } ?? [:])
        case .screenshot(let screenshot): (.ok, AuditDetail.screenshot(screenshot))
        case .screen(let png):
            (.ok, png.map { ["bytes": AuditValue($0.count), "sha256": AuditValue(AuditDigest.sha256Hex($0))] } ?? [:])
        case .guest(let reply): (.ok, Self.detail(of: reply))
        case .verification(let verification): (.ok, ["verification": AuditValue(verification.status.rawValue)])
        case .lease(let lease): (.ok, lease.map { ["holder": AuditValue($0.holder.name)] } ?? [:])
        case .grant(let grant): (.ok, ["grant": AuditValue(grant.id.uuidString)])
        case .remoteTokenCreated(let created): (.ok, ["token": AuditValue(created.token.id.rawValue)])
        case .deviceReference(let device), .knownMac(.forgotten(let device)), .knownMac(.connected(let device?)):
            (.ok, Self.detail(of: device))
        case .devicePairingAnswered(let answer):
            (
                .ok,
                Self.detail(of: answer.device).merging([
                    "method": AuditValue(answer.method.rawValue), "address": AuditValue(answer.address),
                    "keys": .array(answer.keys.map { AuditValue($0) }),
                ]) { $1 }
            )
        case .remoteView(let opened): (.ok, ["view": AuditValue(opened.view.uuidString)])
        // Every device a new key unpaired, as an unpairing names each.
        case .deviceKeyRenewed(let renewal):
            (
                .ok,
                [
                    "fingerprint": AuditValue(renewal.status.fingerprint?.hex ?? ""),
                    "dropped": AuditValue.list(renewal.dropped.map { .object(Self.detail(of: $0)) }),
                ]
            )
        case .count(let count): (.ok, ["count": AuditValue(count)])
        case .log(let text): (.ok, ["bytes": AuditValue(text.utf8.count)])
        case .stopped(let diff): (.ok, diff.map { ["workspaceDiff": AuditValue($0)] } ?? [:])
        // The account by its ID alone, never its address, and why its word may be stale.
        case .account(let status), .accountDeviceCodeOutcome(.signedIn(let status)):
            (
                .ok,
                Dictionary(
                    uniqueKeysWithValues: [
                        status.accountID.map { ("account", AuditValue($0.rawValue)) },
                        status.problem.map { ("problem", AuditValue($0.encodedCase.rawValue)) },
                    ].compactMap(\.self))
            )
        default: (.ok, [:])
        }
    }

    // A paired device by its id, name and fingerprint.
    public static func detail(of device: DeviceReference) -> [String: AuditValue] {
        [
            "mac": AuditValue(device.id.rawValue), "name": AuditValue(device.name),
            "fingerprint": AuditValue(device.fingerprint.hex),
        ]
    }

    private static func outcome(of error: ServiceError, keepingText: Bool) -> AuditOutcome {
        switch error {
        case .notPermitted(let denial):
            AuditOutcome(.refused, error: "notPermitted", operation: denial.operation, reason: reason(denial.reason))
        case .approvalPending(let ticket):
            AuditOutcome(.asked, error: "approvalPending", question: ticket.id.description)
        default:
            AuditOutcome(.failed, error: error.caseName, text: keepingText ? error.description : nil)
        }
    }

    private static func reason(_ reason: PermissionDenial.Reason) -> String {
        switch reason {
        case .profile(let profile): "profile \(profile.rawValue)"
        case .personOnly: "person only"
        case .viewOnly: "view only"
        case .unidentifiedClient: "unidentified client"
        case .sessionEnded: "session ended"
        }
    }

    private static func detail(of reply: GuestReply) -> [String: AuditValue] {
        switch reply {
        case .process(let start): ["process": AuditValue(start.process), "pid": AuditValue(start.pid)]
        case .taken(let bytes): ["taken": AuditValue(bytes)]
        case .output(let chunk): ["bytes": AuditValue(chunk.data.count)]
        case .processState(let state): state.exitCode.map { ["exitCode": AuditValue($0)] } ?? [:]
        case .fileChunk(let chunk): ["bytes": AuditValue(chunk.data.count)]
        case .fileStatus(let status): ["kind": AuditValue(status.kind.rawValue), "size": AuditValue(status.size)]
        case .fileDigest(let digest): ["size": AuditValue(digest.size)]
        case .clipboardChunk(let chunk): ["bytes": AuditValue(chunk.data.count)]
        case .clipboardSequence(let sequence): ["sequence": AuditValue(sequence)]
        case .accessibilityTree(let read): ["read": AuditValue(read.id)]
        case .loginFocus(let focus): ["focus": AuditValue(focus.rawValue)]
        case .listeningPorts(let listening): ["ports": AuditValue(listening.ports.count)]
        case .homeFiles(.chunk(let chunk)): ["bytes": AuditValue(chunk.data.count)]
        case .homeFiles(.refused(let refusal)): ["refused": AuditValue(refusal.rawValue)]
        case .folders(.refused(let refusal)): ["refused": AuditValue(refusal.rawValue)]
        case .folders(.listing(let listing)): ["entries": AuditValue(listing.items.count)]
        case .elementAction, .info, .session, .clipboardState, .homeFiles, .folders, .done: [:]
        }
    }
}
