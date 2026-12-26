import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The agents of the Macs paired with this one, this Mac's key, and the connections to the Macs it reaches (ADR-0279).
@Suite(.timeLimit(.minutes(1))) struct RemoteDeviceSessionsTests {
    let world = AgentWorld()
    static let laptop = device("Laptop")
    static let studio = KnownMacsTests.mac()
    static let claude = AgentClient(
        key: #"identifier "com.anthropic.claude-code""#, kind: .team, name: "claude-code",
        organization: "Anthropic PBC", reportedName: "Claude Code")
    let store = FakeRemoteStore(settings: RemoteSettings(network: true))
    let launcher = FakeRemoteHelperLauncher()
    let devices = FakePairedDeviceStore(PairedDeviceBook(devices: [laptop]))
    let known = KnownMacsTests.Store()
    let api: DeviceAccess
    let macs: KnownMacs

    init() {
        known.book.withLock { $0.add(Self.studio) }
        api = DeviceAccess(
            store: devices, keys: FakeMacRemoteKeyStore(), audit: FakeAuditRecorder(), surroundings: .studio,
            timing: .init(poll: .milliseconds(2)))
        macs = KnownMacs(
            store: known, maker: KnownMacsTests.Maker(), model: "Mac16,10", timing: .init(poll: .milliseconds(5)))
    }

    static func device(_ name: String, kind: PairedDevice.Kind = .mac, fingerprint: DeviceFingerprint? = nil)
        -> PairedDevice
    {
        let key = DeviceTLSKey(P256.Signing.PrivateKey().publicKey)
        return PairedDevice(
            id: key.id, name: name, kind: kind, fingerprint: fingerprint ?? key.fingerprint,
            keys: PairedDeviceKeys(answer: JWK(P256.Signing.PrivateKey().publicKey)),
            pairedAt: Date(timeIntervalSince1970: 0))
    }

    func remote(detached: Duration = .seconds(120), keyRequest: Duration = .seconds(10)) -> RemoteSessions {
        let world = world
        return RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(
                detached: detached, poll: .milliseconds(5), wakePause: .milliseconds(10), keyRequest: keyRequest),
            now: { world.clock.now }, machineNetworks: { [IPRange("10.77.0.0/24")!] },
            sessionEnded: { await world.supervisor.agentSessionEnded($0) }, api: api, knownMacs: macs)
    }

    static func hello(
        _ client: AgentClient = claude, profile: AgentProfile = .operator, resuming: RemoteSessionID? = nil
    ) -> RemoteAgentHello {
        RemoteAgentHello(
            credential: .device(laptop.id, DeviceMCPHello(client: client, profile: profile)), era: .legacy,
            resuming: resuming, address: "192.168.1.20:52160")
    }

    @Test func aPairedMacsCommandIsAnAgentSessionOfItsClientOnThisMac() async throws {
        let remote = remote()
        let (session, info, _) = try await remote.open(Self.hello())
        #expect(session.client.key == #"remote:\#(Self.laptop.id):identifier "com.anthropic.claude-code""#)
        #expect(session.client.name == "claude-code on Laptop" && session.client.kind == .team)
        #expect(session.transport == .device && session.profile == .operator)
        #expect(
            session.remote
                == RemoteOrigin(
                    listener: .device, address: "192.168.1.20:52160", era: .legacy, device: Self.laptop.reference))
        #expect(info.credential == .device(Self.laptop.id, client: Self.claude.key) && info.expiresAt == nil)
        #expect(try await remote.remoteConnections().map(\.client) == ["claude-code on Laptop"])

        // An older client's session is its connection's alone.
        let (other, _, _) = try await remote.open(Self.hello())
        #expect(other.id != session.id)

        let guest = AgentClient.guest(of: VirtualMachineID(), named: "dev")
        await #expect(throws: ServiceError.self) { try await remote.open(Self.hello(guest)) }
        let stranger = RemoteAgentHello(
            credential: .device(.passkey(), DeviceMCPHello(client: Self.claude, profile: .full)), era: .legacy,
            address: "192.168.1.30:1")
        await #expect(throws: ServiceError.deviceNotAllowed("it isn't paired with this Mac")) {
            try await remote.open(stranger)
        }
    }

    @Test func durationsAreNoLongerThanTheClientsKindAllowsOnTheOtherMac() async throws {
        let remote = remote()
        let adHoc = AgentClient(key: "cdhash:00ff", kind: .adHoc, name: "agent")
        let (session, _, _) = try await remote.open(Self.hello(adHoc))
        #expect(session.client.kind.longest == .day)
        #expect(throws: AgentAccessError.self) {
            _ = try PermissionGrant(to: session.client, on: .newMachines, for: .always)
        }
    }

    // As revocation ends a token's: its sessions with their leases, and what the person allowed its clients.
    @Test func unpairingEndsSessionsLeasesAndGrants() async throws {
        let remote = remote()
        await remote.start()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, _) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.allowUse(to: session.client.key, for: .always)
        #expect(try await world.person.permissions().grants.contains { $0.clientKey == session.client.key })

        let gone = try await remote.unpairDevice("Laptop")
        #expect(gone == Self.laptop.reference)
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await !world.person.permissions().grants.contains { $0.clientKey == session.client.key })
        #expect(devices.book.devices.isEmpty)
        await #expect(throws: ServiceError.self) { try await remote.open(Self.hello()) }
    }

    @Test func survivesAHelperRestartFor2Minutes() async throws {
        let remote = remote(detached: .milliseconds(200))
        let (session, _, attachment) = try await remote.open(Self.hello())
        await remote.attachmentEnded(attachment)
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.detached.map(\.id) == [session.id.remote])
        #expect(state.detached.first?.era == .legacy && state.detached.first?.profile == .operator)

        let (back, _, _) = try await remote.open(Self.hello(resuming: session.id.remote))
        #expect(back.id == session.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await world.access.session(session.id) != nil, "taken back before its 2 minutes")
    }

    @Test func aCutSessionNotTakenBackEndsWithItsLease() async throws {
        let remote = remote(detached: .milliseconds(50))
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, attachment) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        await remote.attachmentEnded(attachment)
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
        await #expect(throws: ServiceError.remoteUnavailable(.remote(.sessionEnded))) {
            try await remote.open(Self.hello(resuming: session.id.remote))
        }
    }

    @Test func drainHandsMCPStateOverAndTheNextHelperResumes() async throws {
        let remote = remote()
        let (session, info, attachment) = try await remote.open(Self.hello())
        let handoff = Data(#"{"answered":[],"lines":[],"unread":""}"#.utf8)
        try await remote.handOff([
            RemoteDetachedSession(
                id: info.id, credential: info.credential, era: .legacy, address: "192.168.1.20:52160",
                handoff: handoff, profile: .operator)
        ])
        await remote.attachmentEnded(attachment)
        let kept = try await remote.helperState(after: nil, waiting: .zero).detached
        #expect(kept.first?.handoff == handoff && kept.first?.credential == info.credential)
        let (back, _, _) = try await remote.open(Self.hello(resuming: info.id))
        #expect(back.id == session.id)
    }

    @Test func aHandedSessionOpensInTheNextOsmatesdAsItsClient() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, info, attachment) = try await before.open(Self.hello(profile: .operator))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.allowUse(to: session.client.key, for: .always)
        await before.attachmentEnded(attachment)
        let kept = try #require(try await before.helperState(after: nil, waiting: .zero).detached.first)
        #expect(kept.client == Self.claude && kept.profile == .operator)

        let clock = world.clock
        let access = AgentAccess(
            store: world.permissions, identities: world.identities, processes: world.processes,
            presenter: world.presenter, files: world.files, library: world.library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier, now: { clock.now })
        let supervisor = world.supervisor
        let after = RemoteSessions(
            store: store, access: access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5)), now: { clock.now },
            sessionEnded: { await supervisor.agentSessionEnded($0) }, api: api)
        try await after.handOff([kept])
        let opened = try #require(await access.session(session.id))
        #expect(opened.client == session.client && opened.client.name == "claude-code on Laptop")
        #expect(opened.client.kind == .team && opened.profile == .operator && opened.transport == .device)
        #expect(
            try await PersonAccess(access, machines: world.supervisor).permissions().grants.contains {
                $0.clientKey == opened.client.key
            })
        #expect(try await world.supervisor.info(of: "dev").control != nil, "the lease stays the session's")

        let (back, _, _) = try await after.open(Self.hello(profile: .operator, resuming: info.id))
        #expect(back.id == session.id && back.client == session.client)

        // A hand-over that can't name its client opens nothing as anyone else: the session ends with its lease.
        var nameless = kept
        nameless.client = nil
        let other = RemoteSessions(
            store: store, access: access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5)), now: { clock.now },
            sessionEnded: { await supervisor.agentSessionEnded($0) }, api: api)
        try await after.endRemoteSession(info.id)
        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
        let (again, againInfo, againAttachment) = try await before.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(again), takingSnapshot: false)
        await before.attachmentEnded(againAttachment)
        nameless.id = againInfo.id
        try await other.handOff([nameless])
        #expect(await access.session(again.id) == nil)
        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
    }

    @Test func thisNetworkOffEndsThePairedMacsSessionsAndNoTokens() async throws {
        store.saveSettingsQuietly(RemoteSettings(local: true, network: true))
        let remote = remote()
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (http, _, _) = try await remote.open(
            RemoteAgentHello(
                credential: .token(RemoteTokenDigest(of: token.secret)), era: .modern, address: "127.0.0.1:1"))
        let (device, _, _) = try await remote.open(Self.hello())
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(network: false))
        try await eventually(timeout: .seconds(10)) { await world.access.session(device.id) == nil }
        #expect(await world.access.session(http.id) != nil)
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.api.devices.isEmpty && state.machineNetworks.isEmpty)
    }

    // MARK: - The device key

    func keyRequest(_ remote: RemoteSessions) async throws -> DeviceKeyRequest {
        try await eventually(timeout: .seconds(10)) {
            try await remote.helperState(after: nil, waiting: .zero).keyRequest != nil
        }
        return try #require(try await remote.helperState(after: nil, waiting: .zero).keyRequest)
    }

    @Test func aKeyThatNeedsThePersonIsAllowedWithTheSameKeyAndPairings() async throws {
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        await remote.helperConnected()
        try await remote.reportNetwork(.keyRefused(.needsPermission))
        let refused = try await remote.remoteStatus()
        #expect(refused.deviceKey == .needsPermission && !refused.networkListening)
        #expect(refused.networkProblem?.description == DeviceKeyProblem.needsPermission.reason)

        let asking = Task { try await remote.allowDeviceKey() }
        let again = Task { try await remote.allowDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(request.action == .allow)
        #expect(try await remote.helperState(after: nil, waiting: .zero).thisMac == fingerprint)
        try await remote.deviceKeyDone(request, .ready(fingerprint))
        let allowed = try await asking.value
        _ = try await again.value
        #expect(allowed.deviceKey == nil && allowed.fingerprint == fingerprint)
        #expect(devices.book.devices == [Self.laptop] && known.book.withLock { $0.macs } == [Self.studio])
        #expect(try await remote.helperState(after: nil, waiting: .zero).keyRequest == nil, "one ask, one dialog")

        try await remote.reportNetwork(.listening)
        #expect(try await remote.remoteStatus().networkListening)
    }

    // The listener serves while Bonjour can't announce it; status says so until macOS lets OSMates on the local
    // network, and not once This Network is off (TN3179).
    @Test func statusSaysWhenMacOSKeepsOSMatesOffTheLocalNetwork() async throws {
        let remote = remote()
        await remote.helperConnected()
        try await remote.reportNetwork(.localNetworkDenied)
        let denied = try await remote.remoteStatus()
        #expect(denied.networkListening && denied.localNetworkDenied && denied.networkProblem == nil)

        try await remote.reportNetwork(.listening)
        #expect(try await !remote.remoteStatus().localNetworkDenied)
        try await remote.reportNetwork(.localNetworkDenied)
        let off = try await remote.changeRemoteSettings(RemoteSettingsChange(network: false))
        #expect(!off.networkListening && !off.localNetworkDenied)
    }

    // The old key goes with every pairing, both ways, and the paired Macs' sessions end with their leases and grants.
    @Test func aNewKeyDropsEveryPairingAndThePairedMacsSessions() async throws {
        let remote = remote()
        await remote.start()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, _) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.allowUse(to: session.client.key, for: .always)

        let renewing = Task { try await remote.renewDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(request.action == .renew)
        let made = DeviceFingerprint(spki: Data("new".utf8))
        try await remote.deviceKeyDone(request, .ready(made))
        let renewal = try await renewing.value
        #expect(renewal.dropped.map(\.id) == [Self.laptop.id, Self.studio.id])
        #expect(renewal.status.fingerprint == made)
        #expect(store.devices == RemoteDeviceBook(thisMac: made))
        #expect(devices.book.devices.isEmpty && known.book.withLock { $0.macs.isEmpty })
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await !world.person.permissions().grants.contains { $0.clientKey == session.client.key })
    }

    @Test func aRefusedOrUnansweredAskChangesNothing() async throws {
        let remote = remote(keyRequest: .milliseconds(100))
        let renewing = Task { try await remote.renewDeviceKey() }
        try await remote.deviceKeyDone(try await keyRequest(remote), .refused(.denied))
        await #expect(throws: ServiceError.self) { try await renewing.value }
        #expect(devices.book.devices == [Self.laptop])
        #expect(try await remote.remoteStatus().deviceKey == .denied)

        // The dialog may still be open: the person's answer comes later, and the ask says how it stands now.
        let status = try await remote.allowDeviceKey()
        #expect(status.deviceKey == .denied)
        await #expect(throws: ServiceError.remoteUnavailable(.remote(.keyTooLate))) {
            try await remote.renewDeviceKey()
        }
        #expect(devices.book.devices == [Self.laptop])
    }

    @Test func aMacThatOnlyConnectsOutRecoversItsKeyWithThisNetworkOff() async throws {
        store.saveSettingsQuietly(RemoteSettings())
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        await remote.helperConnected()
        func dial(_ outcome: RemoteDialOutcome) async throws -> RemoteDialOutcome {
            let asking = Task { await remote.dial(RemoteDial(to: .requests(Self.studio)), within: .seconds(30)) }
            let dial = try await waitingDial(remote)
            try await remote.dialed(dial.id, outcome, socket: nil)
            return await asking.value.outcome
        }

        #expect(try await dial(.keyRefused(.needsPermission)) == .keyRefused(.needsPermission))
        let waiting = try await remote.remoteStatus()
        #expect(!waiting.settings.network && waiting.deviceKey == .needsPermission)
        #expect(waiting.networkProblem == nil && !waiting.networkListening)

        let asking = Task { try await remote.allowDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(try await !remote.helperState(after: nil, waiting: .zero).settings.network)
        try await remote.deviceKeyDone(request, .ready(fingerprint))
        let allowed = try await asking.value
        #expect(allowed.deviceKey == nil && !allowed.settings.network && allowed.fingerprint == fingerprint)

        let denying = Task { try await remote.allowDeviceKey() }
        try await remote.deviceKeyDone(try await keyRequest(remote), .refused(.denied))
        #expect(try await denying.value.deviceKey == .denied)
        #expect(try await dial(.connected) == .connected)
        #expect(try await remote.remoteStatus().deviceKey == nil, "the key served the dial")
        #expect(devices.book.devices == [Self.laptop] && known.book.withLock { $0.macs } == [Self.studio])
    }

    @Test func aPairedMacsProfileBoundsItsSessions() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, info, attachment) = try await remote.open(Self.hello(profile: .readOnly))
        try await world.allowUse(to: session.client.key, for: .always)
        func refusal(_ gate: AgentGate) async -> PermissionDenial.Reason? {
            do {
                _ = try await gate.guest(
                    .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), in: machine.id)
            } catch ServiceError.notPermitted(let denial) {
                return denial.reason
            } catch {
                Issue.record("not a denial: \(error)")
            }
            return nil
        }

        _ = try await world.gate(session).info(of: "dev")
        #expect(await refusal(world.gate(session)) == .profile(.readOnly))

        await remote.attachmentEnded(attachment)
        let (back, _, _) = try await remote.open(Self.hello(profile: .readOnly, resuming: info.id))
        #expect(back.id == session.id && back.client.key == session.client.key)
        _ = try await world.gate(back).info(of: "dev")
        #expect(await refusal(world.gate(back)) == .profile(.readOnly), "taken back, still read only")
    }

    // MARK: - Unpairing

    // Two Macs that use each other are each a device and a known Mac under one key.
    @Test func unpairingAMacRemovesBothWays() async throws {
        let studio = Self.device("Studio", fingerprint: Self.studio.fingerprint)
        try devices.save(PairedDeviceBook(devices: [Self.laptop, studio]))
        let remote = remote()
        let listed = try await remote.remoteDevices()
        #expect(listed.paired.map(\.name) == ["Laptop", "Studio"] && listed.reached.map(\.name) == ["Studio"])

        _ = try await remote.unpairDevice("Studio")
        #expect(devices.book.devices == [Self.laptop] && known.book.withLock { $0.macs.isEmpty })
        await #expect(throws: ServiceError.invalidInput(FailureReason(RemoteDeviceProblem.noSuchMac("Studio")))) {
            try await remote.unpairDevice("Studio")
        }
    }

    @Test func aNameOfTwoDevicesNeedsTheID() async throws {
        let other = Self.device("Studio")
        try devices.save(PairedDeviceBook(devices: [other]))
        let remote = remote()
        await #expect(throws: ServiceError.invalidInput(FailureReason(RemoteDeviceProblem.ambiguous("Studio")))) {
            try await remote.unpairDevice("Studio")
        }
        #expect(try await remote.unpairDevice(other.id.rawValue) == other.reference)
        #expect(devices.book.devices.isEmpty && known.book.withLock { $0.macs } == [Self.studio])
        #expect(try await remote.unpairDevice(Self.studio.id.rawValue) == Self.studio.reference)
    }

    // MARK: - Dials

    func waitingDial(_ remote: RemoteSessions) async throws -> RemoteDial {
        try await eventually(timeout: .seconds(10)) {
            try await !remote.helperState(after: nil, waiting: .zero).dials.isEmpty
        }
        return try #require(try await remote.helperState(after: nil, waiting: .zero).dials.first)
    }

    @Test func aDialHandsTheHelpersSocketToWhoAsked() async throws {
        let remote = remote()
        let asking = Task { await remote.dial(RemoteDial(to: .requests(Self.studio)), within: .seconds(30)) }
        let dial = try await waitingDial(remote)
        #expect(dial.to == .requests(Self.studio))
        #expect(launcher.wakes == 1, "a dial starts the helper")

        try await remote.dialed(dial.id, .connected, socket: Pipe().fileHandleForReading)
        let answer = await asking.value
        #expect(answer.outcome == .connected && answer.socket != nil)
        #expect(try await remote.helperState(after: nil, waiting: .zero).dials.isEmpty)
    }

    // The helper closes what it made when its late answer is refused.
    @Test func aDialNobodyAnswersEnds() async throws {
        let remote = remote()
        let asking = Task { await remote.dial(RemoteDial(to: .requests(Self.studio)), within: .milliseconds(300)) }
        let abandoned = try await waitingDial(remote)
        #expect(await asking.value.outcome == .failed("osmates-remoted didn't reach the other Mac in time"))
        #expect(try await remote.helperState(after: nil, waiting: .zero).dials.isEmpty)
        await #expect(throws: ServiceError.remoteUnavailable("osmatesd no longer waits for this connection")) {
            try await remote.dialed(abandoned.id, .connected, socket: Pipe().fileHandleForReading)
        }
    }

    @Test func theHelpersHelloRecordsThisMacsKey() async throws {
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        #expect(store.devices?.thisMac == fingerprint)
        try await remote.reportNetwork(.failed("port 7331 is held"))
        await remote.helperConnected()
        let status = try await remote.remoteStatus()
        #expect(status.fingerprint == fingerprint && status.networkProblem == "port 7331 is held")
        #expect(status.pairedDevices == 1 && status.reachedMacs == 1 && !status.networkListening)
        try await remote.reportNetwork(.listening)
        #expect(try await remote.remoteStatus().networkListening)
    }

    // With no helper it waits for nothing: a helper that starts takes the state that names it.
    @Test func aNewMachineNetworkWaitsUntilTheRunningHelperClosesItOut() async throws {
        let remote = remote()
        try await remote.machineNetworksChanged()

        await remote.helperConnected()
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: nil))
        let done = Locked(false)
        let changed = Task {
            try await remote.machineNetworksChanged()
            done.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!done.value, "a helper that is still starting its listener holds the machine too")
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.machineNetworks == [IPRange("10.77.0.0/24")!])
        try await remote.reportNetwork(.listening)
        _ = try await remote.helperState(after: state.sequence, waiting: .zero)
        try await changed.value
    }

    // Its listener may still take the network's peers, so the start fails rather than goes on.
    @Test func aHelperThatNeverFollowsFailsTheStart() async throws {
        let unanswered = RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5), closeOut: .milliseconds(100)))
        await unanswered.helperConnected()
        try await unanswered.reportNetwork(.listening)
        let started = ContinuousClock.now
        await #expect(throws: ServiceError.self) { try await unanswered.machineNetworksChanged() }
        #expect(ContinuousClock.now - started < .seconds(5), "it holds a start 100 ms")

        _ = try await unanswered.changeRemoteSettings(RemoteSettingsChange(network: false))
        try await unanswered.machineNetworksChanged()
    }
}
