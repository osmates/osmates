// osmates-remoted: Local, This Network, the browser at the tailnet name, cloud clients at its Funnel name and osmatesd's
// dials; exits 0 when nothing is on (ADR-0150, ADR-0174, ADR-0194, ADR-0263).

import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesMacClient
import OSMatesMobileClient
import OSMatesMobileDevice
import OSMatesMobileDomain
import OSMatesPlatform
import OSMatesRemote
import OSMatesVision
import OSMatesXPC
import SystemConfiguration
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

// One replaced before it started has nothing to serve: launchd starts the new build's (ADR-0093 point 1).
guard let executable = Bundle.main.executableURL else {
    logger.fault("osmates-remoted cannot locate its own executable")
    exit(EXIT_FAILURE)
}
let launchPath = AppSignature.launchPath(executable: executable)
guard let build = AppSignature.ownBuild(launchedFrom: launchPath).build else {
    logger.notice("OSMates was replaced before osmates-remoted started")
    exit(EXIT_SUCCESS)
}

// launchd starts the helper for osmatesd's message on this service, which needs no other answer.
let wake: RemoteHelperWakeListener
do {
    wake = try RemoteHelperWakeListener()
} catch {
    logger.error("osmates-remoted takes no wake: \(String(describing: error), privacy: .public)")
    exit(EXIT_FAILURE)
}

let daemon = XPCVirtualMachineService(connection: .remoteHelper(build: build.signature))
let activity = NetworkClientActivity()
let opener = XPCRemoteSessionOpener(build: build.signature, helper: daemon, cloud: daemon)
// The computer name macOS already announces on the network, which the other Mac shows.
let macName = DeviceName.own(
    SCDynamicStoreCopyComputerName(nil, nil) as String? ?? Host.current().localizedName ?? "Mac")
let makeServer = MCPEndpoint.sessionServer(
    version: Bundle.main.releaseVersion, recognizer: VisionTextRecognizer(), macName: macName)
let agentEndpoint = MCPEndpoint(
    rules: .local, opener: opener, activity: { activity.clientActed() }, makeServer: makeServer)
guard let sandboxURL = URL(string: "http://\(LocalListener.host):\(LocalListener.port)/sandboxes/v2") else {
    logger.fault("Local has no address")
    exit(EXIT_FAILURE)
}
// A token's sandbox requests and its MCP requests are one agent session (ADR-0304).
let endpoint = LocalEndpoint(
    mcp: agentEndpoint,
    sandboxes: SandboxAPIEndpoint(sessions: agentEndpoint, sandboxes: Sandboxes(), base: sandboxURL))

// One osmatesd pairs with itself when a Debug build is told so: its dials use a second identity and name
// (`defaults write com.osmates.OSMates.Remote OSMATES_REMOTE_TEST_OUTGOING_IDENTITY <label>`), compiled out of Release.
#if DEBUG
    let outgoingLabel =
        UserDefaults.standard.string(forKey: "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY") ?? KeychainIdentities.label
    let outgoingName =
        UserDefaults.standard.string(forKey: "OSMATES_REMOTE_TEST_OUTGOING_NAME").map(DeviceName.own)
        ?? macName
#else
    let outgoingLabel = KeychainIdentities.label
    let outgoingName = macName
#endif

// The keychain's dialogs are off from here on: the helper never waits on one in the background.
let keychain = DeviceKeychain()

// Never made again in place of the key the paired devices pin.
@Sendable func deviceIdentity(_ label: String, expected: DeviceFingerprint?) async throws -> DeviceIdentity {
    let own = label == KeychainIdentities.label
    let identity = try KeychainIdentities.device(label: label, expected: own ? expected : nil, keychain: keychain)
    if own, identity.fingerprint != expected {
        _ = try? await daemon.helperHello(RemoteHelperHello(fingerprint: identity.fingerprint))
    }
    return identity
}

// The person's ask, which waits on the keychain's dialog off Swift's threads.
@Sendable func deviceKey(_ request: DeviceKeyRequest, expected: DeviceFingerprint?) async -> DeviceKeyOutcome {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let identity =
                    switch request.action {
                    case .allow: try KeychainIdentities.allow(expected: expected, keychain: keychain)
                    case .renew: try KeychainIdentities.renew(keychain: keychain)
                    }
                continuation.resume(returning: .ready(identity.fingerprint))
            } catch let failure as DeviceKeyFailure {
                continuation.resume(returning: .refused(failure.problem))
            } catch {
                logger.error("The device key: \(String(describing: error), privacy: .public)")
                continuation.resume(returning: .refused(.unreadable))
            }
        }
    }
}

// The remote API's `/mcp`, which the programs of paired Macs reach.
let deviceEndpoint = MCPEndpoint(
    rules: .devices, opener: opener, activity: { activity.clientActed() }, makeServer: makeServer)

// This Mac as a client of others' remote API (ADR-0279).
@Sendable func macDialing(_ identity: DeviceIdentity) throws(KeyFailure) -> MacDialing {
    let system = ProcessInfo.processInfo.operatingSystemVersion
    let agent = UserAgent(
        appVersion: Bundle.main.releaseVersion, model: SystemHostFacts().facts().model,
        system: "macOS \(system.majorVersion).\(system.minorVersion)")
    return MacDialing(
        relay: MacRelay(identity: try TLSIdentity(identity.identity), agent: agent), name: outgoingName,
        lines: { LineSocket($0, limit: $1) }, screen: { SocketPairs.screen($0) },
        answer: { try await daemon.dialed($0, $1, socket: $2) })
}

let network = RemoteHelper.Network(
    service: daemon,
    listen: { state in
        try await RemoteAPIListener(
            identity: try await deviceIdentity(KeychainIdentities.label, expected: state.thisMac), state: state,
            service: daemon, agents: deviceEndpoint, advertises: true, screen: { SocketPairs.screen($0) },
            terminal: { try SocketPairs.stream($0) })
    },
    dial: { dial, thisMac, answering in
        do {
            let identity = try await deviceIdentity(outgoingLabel, expected: thisMac)
            await (try macDialing(identity)).dial(dial, answering: answering)
        } catch let failure as DeviceKeyFailure where outgoingLabel == KeychainIdentities.label {
            // osmatesd shows it with Allow… and New Device Key…, whether or not This Network is on.
            try? await daemon.dialed(dial.id, .keyRefused(failure.problem), socket: nil)
        } catch is KeyFailure {
            try? await daemon.dialed(dial.id, .keyRefused(.unreadable), socket: nil)
        } catch {
            let reason = (error as? DeviceKeyFailure)?.problem.reason ?? String(describing: error)
            try? await daemon.dialed(
                dial.id, .failed("this Mac's device identity is unavailable: \(reason)"), socket: nil)
        }
    },
    key: { request, thisMac in await deviceKey(request, expected: thisMac) },
    agents: deviceEndpoint, nearby: BonjourNearbyMacs())

// Cloud clients reach MCP through the person's own Funnel, with TLS ending here under the tailnet's certificate; each
// name has one MCP endpoint, whose sessions a renewed certificate keeps.
let cloud = CloudService(
    funnel: TailscaleCommand(), service: daemon, macName: macName,
    makeMCP: { name in
        MCPEndpoint(rules: .cloud(name), opener: opener, activity: { activity.clientActed() }, makeServer: makeServer)
    },
    listen: { identity, endpoint in try await CloudWebListener(security: .tls(identity), endpoint: endpoint) })
let clientDocuments = URLSessionClientDocuments()

// The browsers' sessions outlive a listener that reloads Tailscale's renewed certificate.
let browserSessions = BrowserSessions(service: daemon, screen: { SocketPairs.screen($0) })
let pushSigner = KeychainPushSigner(keychain: keychain)
let tailnet = TailnetService(
    source: TailscaleCommand(), service: daemon,
    listen: { found, identity, machineNetworks in
        try await BrowserListener(
            found, identity: identity, macName: macName, service: daemon, sessions: browserSessions, push: pushSigner,
            authorizer: CloudAuthorizer(
                site: found.name, service: daemon, documents: clientDocuments, enabled: { await cloud.isOn }),
            machineNetworks: machineNetworks, activity: { activity.clientActed() })
    },
    sessions: browserSessions,
    push: WebPushSender(macName: macName, service: daemon, signer: pushSigner), cloud: cloud)

// The listeners and the helper's life meet the MCP endpoints here (ADR-0004 rule 2).
let helper = RemoteHelper(
    daemon: daemon, endpoint: endpoint,
    listen: { host in try await RemoteHTTPServer(host: host, port: Int(LocalListener.port), endpoint: endpoint) },
    network: network, tailnet: tailnet, cloud: cloud)

// launchd's SIGTERM at a logout, an unregister or an update: the sessions go to osmatesd for the next helper.
let termination = TerminationSignal(bound: .seconds(15)) {
    await helper.drain()
}

Task {
    let ended = await helper.run()
    wake.cancel()
    exit(ended.status)
}

withExtendedLifetime((wake, termination)) {
    dispatchMain()
}
