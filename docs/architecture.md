# OSMates architecture

OSMates runs macOS, Linux and Windows virtual machines on Apple silicon Macs. People use the app or command line. AI
agents use MCP or `osmates agent`, directly or through the SDKs. All clients reach the same machine services through
`osmatesd`, and each running machine has its own worker process.

This page explains where code belongs and how a request crosses the system. The [ADRs](adr/README.md) record each
subsystem's decisions and contracts. The [threat model](threat-model.md) identifies untrusted inputs and their controls.
Start with the [development docs](development/index.md) for build instructions and contributor conventions.

OSMates requires macOS 26.4 or later, the current macOS and the previous one, and uses public Apple APIs and open
standards ([ADR-0002](adr/0002-public-apis-only.md), [ADR-0221](adr/0221-current-and-previous-macos.md)). What macOS 27
adds sits behind availability gates that osmatesd's `HostMacOS` and `#available` decide. Host processes run in the
person's login session. There is no root daemon or privileged host helper; the guest service has privileges inside its own guest.

## Process map

The library app and command line are clients of a supervising LaunchAgent. The daemon manages machines and shared
services, while each worker runs one machine and its window. Closing the library app leaves machines running. A worker
crash affects that machine, and workers reconnect when the daemon restarts ([ADR-0005](adr/0005-process-model.md),
[ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)).

```text
OSMates.app       osmates / osmates mcp       osmates-remoted
     |                     |                       |
     +---------------------+-----------------------+
                           | authenticated XPC
                        osmatesd
                           | launches and assigns
                  OSMatesWorker.app (one per machine) ---- launchers (one per Windows app,
                           | selected engine                     in the apps-only view)
             +-------------+----------------+
             |                              |
    Virtualization.framework       Hypervisor.framework
    Apple's VM service             devices in the worker
             |                              |
             +-------------+----------------+
                           | guest transport
                      osmates-agent
```

Virtualization.framework provides the normal macOS and Linux engines. The Hypervisor.framework engine implements its own
devices and runs Windows, Linux and FreeBSD. Both implement the same application ports, so the supervisor and clients do not need
engine-specific request paths ([ADR-0017](adr/0017-macos-machines.md), [ADR-0018](adr/0018-hypervisor-engine.md)).
Engine capabilities still differ: a common port does not imply that every guest supports every operation.

## Module map

Shared Swift code lives in two local packages. [`Packages/OSMatesCore`](../Packages/OSMatesCore/Package.swift) holds
the modules that `osmatesd`, `osmates` or `osmates-remoted` share with another program. Its one product is
`OSMatesCore.framework`, which the app embeds once in `Contents/Frameworks` and all five programs load
([ADR-0220](adr/0220-shared-framework-and-arm64e-helpers.md)).
[`Packages/OSMatesKit`](../Packages/OSMatesKit/Package.swift) holds every other module, linked statically into the
programs that use it, and the tests of both packages. Domain values and application ports form the core. Adapters
implement the ports, and executable entry points connect them. Package targets make these source dependencies explicit
([ADR-0004](adr/0004-layered-architecture.md)).

| Layer or job | In OSMatesCore | In OSMatesKit |
|---|---|---|
| Values and validation | `OSMatesDomain`, `CMuslCrypt` | |
| Ports and use cases | `OSMatesApplication` | |
| Process messages and transport | `OSMatesContracts`, `OSMatesXPC` | |
| Engines | | `OSMatesVirtualization`, `OSMatesHypervisor` |
| Accelerated graphics | | `OSMatesGPU`, `OSMatesScanout`, `OSMatesVirgl`, `OSMatesVirglBridge` |
| Device support | | `OSMatesTPM`, `OSMatesFUSE`, `OSMatesAccessories`, `OSMatesSecurityKey`, `OSMatesPrinting` |
| Networking | `OSMatesVmnet` | `OSMatesEgress`, `OSMatesCredentialProxy`, `OSMatesHTTP` |
| Bundles and images | `OSMatesStorage` | `OSMatesImages`, `OSMatesAndroidDisks` |
| Host and guest services | `OSMatesPlatform`, `OSMatesProcess`, `OSMatesSSH` | `OSMatesGuestAgent`, `OSMatesADB` |
| Agent tools and API | `OSMatesMCP`, `OSMatesClients`, `OSMatesAPI` | `OSMatesACP` |
| Presentation | `OSMatesVision` | `OSMatesPresentation`, `OSMatesInterface`, `OSMatesLanguageModel` |
| App windows and launchers | | `OSMatesSeamlessWire`, `OSMatesSeamlessHost`, `OSMatesLaunchers` |
| Sound and video | | `OSMatesAudio`, `OSMatesAudioRealtime`, `OSMatesVideo`, `OSMatesScreen` |
| Remote access and reports | | `OSMatesRemote`, `OSMatesMacClient`, `OSMatesReports` |
| Notices and build metadata | | `OSMatesSBOM`, `OSMatesThirdParty` |
| Test support | | `OSMatesTesting`, `OSMatesExpectations`, `OSMatesIntegrationSupport` |

A module is in OSMatesCore when a helper and at least one other program link it and no ADR keeps it to fewer programs;
the others stay in the programs that use them, so Reports stays in the app, SwiftNIO in the remote helper and the
engines' modules in the worker. The [layers](#layers) section describes each module and its permitted dependencies.
OSMatesKit also contains the `CLibTPMS` and `CVirgl` binary targets and three small test executables. A third local
package, `Packages/OSMatesEdition`, holds the official app's edition, which only `osmatesd` links
([OSMatesEdition](#osmatesedition)). A fourth, `Packages/OSMatesIntegration`, holds only the integration suites, which
depend on OSMatesKit by path, so that no unit test build compiles them. A fifth, `Packages/OSMatesRemoteAPI`, holds
the contract of the remote API that the iPhone and iPad app shares with the Mac ([OSMatesRemoteAPI](#osmatesremoteapi));
of the Mac's programs the app, the command line and the remote helper link it. A sixth, `Packages/OSMatesMobile`,
holds the iPhone and iPad app's modules, whose client a Mac uses too ([OSMatesMobile](#osmatesmobile)). The main app, daemon, worker, command line and remote helper are Xcode
targets, each with its own composition root, and so is the launcher template, which links only `OSMatesSeamlessHost` and
`OSMatesSeamlessWire`.

## Request flow

### Starting a machine

1. The app or command line calls `startMachine(named:options:)` through `XPCVirtualMachineService`. A person's command
   may instead call `start(_:)` with a `VirtualMachineSpec`.
2. `VirtualMachineSupervisor` reads the library configuration, validates the spec and checks whether the machine can
   start. It records `starting` and uses `WorkerLauncher` to launch a worker with `--machine <identifier>`.
3. The worker checks in through `XPCWorkerCoordinator`. It receives a `MachineAssignment`, including the spec, network
   attachment and folders that shares must not expose.
4. `VirtualMachineRunner` uses `EngineRouter` to select `VirtualizationEngine` or `HypervisorEngine`. The engine opens
   the machine's devices and disks, then boots it or restores saved state.
5. The worker reports state and events to the supervisor. Clients receive those through their services. If the worker
   exits without a final state, the supervisor marks that machine failed.

A library machine's configuration and identity persist in its bundle. Its running worker keeps the bundle locked. Shared
and host-only networks remain with the daemon while machines use them ([ADR-0014](adr/0014-machine-bundles.md),
[ADR-0008](adr/0008-vmnet-network-ownership.md)). Starting a machine therefore crosses both a process boundary and a
storage boundary; a client should never reconstruct the launch from a bundle's files on its own.

### Serving an agent call

1. `MCPServer` parses a client's message and dispatches the tool to `VirtualMachineToolbox`. The stdio server runs in
   `osmates mcp`; HTTP sessions run in `osmates-remoted`. `osmates agent` calls the same toolbox.
2. The toolbox validates arguments and calls application ports through `XPCVirtualMachineService`. Each agent session
   has its own identity. The daemon checks the caller's signing identity at the XPC boundary.
3. `DaemonListener` routes the request through `AgentGate`. The gate checks the session's profile, the person's grants
   ([ADR-0282](adr/0282-one-yes-for-each-machine.md)) and the machine lease before calling `VirtualMachineSupervisor` or `JobQueue`.
4. The supervisor sends machine work to its worker. Screen and input calls reach the selected engine. Guest program and
   file calls reach `GuestAgentClient` and the Rust guest service through the worker's transport.
5. Replies return through the same services. Long operations return a job identifier for bounded waits. The daemon
   records agent calls and results in the audit trail; a call it cannot record is refused.
6. Tool results mark and bound guest text with `GuestMarkup` and `GuestData`. Host explanations use `HostText` to
   distinguish the host's words from guest content.

The daemon enforces access independently of the tools a client advertises. Adding a tool means using the same
permission, lease and audit path as existing tools ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md),
[ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)). A remote connection changes how requests reach that path,
not the authority of the agent making them.

## Source map

These entry points connect the modules. They are useful places to trace a request before following it into a port or use
case:

- [`OSMates/OSMatesApp.swift`](../OSMates/OSMatesApp.swift): app composition and scenes.
- [`OSMatesDaemon/main.swift`](../OSMatesDaemon/main.swift): daemon services and request routing.
- [`OSMatesWorker/WorkerAppDelegate.swift`](../OSMatesWorker/WorkerAppDelegate.swift): engines and machine windows.
- [`OSMatesCLI/OSMatesCommand.swift`](../OSMatesCLI/OSMatesCommand.swift): command-line entry point.
- [`OSMatesCLI/MCPCommand.swift`](../OSMatesCLI/MCPCommand.swift): stdio MCP composition.
- [`OSMatesRemoteHelper/main.swift`](../OSMatesRemoteHelper/main.swift): remote listeners and sessions.
- [`Ports`](../Packages/OSMatesCore/Sources/OSMatesApplication/Ports): interfaces between use cases and adapters.
- [`UseCases`](../Packages/OSMatesCore/Sources/OSMatesApplication/UseCases): supervisor, runner, library, jobs and
  access.
- [`osmates-agent/src`](../osmates-agent/src): Rust guest services and session helpers.
- [`sdk`](../sdk) and [`integrations`](../integrations): SDKs and other tools' plugins, which drive the command line
  from outside the app.
- [`OSMatesSBOMTool`](../OSMatesSBOMTool): build-time dependency notices.

Package sources are grouped by module under OSMatesCore's [`Sources`](../Packages/OSMatesCore/Sources) and
OSMatesKit's [`Sources`](../Packages/OSMatesKit/Sources); the tests of both are under OSMatesKit's
[`Tests`](../Packages/OSMatesKit/Tests). See [Repository layout](development/layout.md) for the rest of the tree. The
[API reference](reference/api.json) describes the published command and tool outputs; it is not the private XPC
contract.

## Processes

### `OSMates.app`

The app owns the library, creator, settings, agent approvals, notifications and updates. It connects presentation models
to daemon services over XPC and registers the LaunchAgents. It runs no machine. Its menu bar extra can keep it present
without an open window. The app also collects optional crash and usage reports; other shipped processes do not send
those reports. Machine windows belong to workers, so their lifetime is independent of the library window. The app
also shows a paired Mac's machine in a remote window, which the remote API's viewer plays
([ADR-0047](adr/0047-library-window-and-machine-creator.md), [ADR-0111](adr/0111-running-machines-in-menu-bar.md),
[ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md), [ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)). Its
App Intents, which Shortcuts, Spotlight and Siri run in the app's process, start, stop, suspend and snapshot library
machines through the same connection, as the person, and open no OSMates window
([ADR-0180](adr/0180-app-intents-for-library-machines.md)). Its Agent windows run the person's own coding agent as a
child process over ACP; the agent gets the app's `osmates mcp` and reaches machines as any agent does
([ADR-0200](adr/0200-the-persons-own-agent-over-acp.md)). Its creator can draft a machine from the person's words with
Apple's on-device model, which fills the form and creates nothing
([ADR-0201](adr/0201-setup-assistant-on-apples-on-device-model.md)).

### `osmatesd`

The per-user LaunchAgent owns the machine library, worker records, shared networks, jobs, permissions, audit trail and
recording indexes. `VirtualMachineSupervisor`, `MachineLibrary` and `JobQueue` coordinate these services. It
authenticates clients and workers over XPC and sends machine operations to the assigned worker. Live worker records are
in memory; persistent bundles and worker check-ins let a new daemon recover the running machines. A daemon whose app was
replaced stops launching work and coordinates the update transition ([ADR-0005](adr/0005-process-model.md),
[ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md), [ADR-0031](adr/0031-long-operations-run-as-jobs.md),
[ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)). It alone holds credential values, read from the
Keychain for running machines with active grants, and listens on 127.0.0.1 for their credential proxy
([ADR-0160](adr/0160-proxy-credentials.md)). It decides the Mac's edition, which its clients read
([ADR-0164](adr/0164-free-pro-and-team-editions.md)), and in the official app it alone signs in to the person's
account and holds its tokens ([Account](#account)). It keeps the person's GitHub Actions runner pools filled with
throwaway clones, and sends a pool's token only to GitHub's API ([ADR-0184](adr/0184-ci-jobs-in-throwaway-clones.md)).
Each minute it suspends machines nothing used for the time their setting names, and turns off and later deletes agents'
machines whose time limit is over; the worker says what it sees using a machine
([ADR-0289](adr/0289-idle-suspend-and-time-limits.md)).
It pushes templates to and pulls them from the OCI registries the person names, with the login the command hands it
for that job alone ([ADR-0186](adr/0186-templates-through-oci-registries.md)).

### `osmatesd --login`, the login job

A separate LaunchAgent runs the daemon executable in login mode. It records the login session, reads which machines are
configured to start at login, asks the main daemon to start them and exits. The main daemon starts those machines in
sequence without opening their windows. Keeping this request separate from ordinary daemon startup prevents an XPC
request from being mistaken for a new login ([ADR-0123](adr/0123-machine-start-at-login.md)).

### Daemon child processes

The daemon also starts one-shot children of its own executable for restore-image lookup, disk-image unpacking, Windows
media inspection, Android image inspection and machine import. Each serves one operation and returns its result through pipes or inherited
descriptors. These separate lifetimes contain a stuck framework operation or parser failure, but they do not create a
sandbox: the children still run as the person. The reason for each boundary is in
[ADR-0068](adr/0068-restore-image-lookup-process.md), [ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md),
[ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md) and
[ADR-0147](adr/0147-importing-machines-and-exporting-disks.md); the [threat model](threat-model.md#processes) records
their inputs and privileges.

### `OSMatesWorker.app`

A worker owns one machine's engine, window, display, input, guest connection, shares, sound and port forwards.
`VirtualMachineRunner` coordinates the engine and reports state to the daemon. The worker keeps the machine bundle
locked while it runs, and its window may remain after the machine stops. Creation workers instead end with their
creation. Workers share a bundle identity and Dock name; their icons and window titles distinguish machines. They
reconnect to the daemon through XPC, while guest traffic stays on that machine's transport
([ADR-0009](adr/0009-per-vm-dock-identity.md), [ADR-0048](adr/0048-the-machine-window.md),
[ADR-0063](adr/0063-creation-workers-end-with-creation.md),
[ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)).

The worker of a machine with 3D acceleration, on either engine, runs vrend, virglrenderer's OpenGL renderer, on its GPU
thread, and asks `osmatesd` to start virglrenderer's render server, `virgl_render_server`, from the worker's
`Contents/Helpers/RenderServer.app`, as macOS would give one the worker started the worker's privacy grants. The server
runs each Venus context's Vulkan driver, KosmicKrisp, in a process of its own, and for a Windows guest each Direct3D
context's replay on DXMT, Direct3D 11 and 12 on Metal, in one too. The server and those processes run in App Sandbox,
without the network or the person's documents, on shared memory the worker makes and bounds, and the worker ends them
with the machine. `osmatesd` starts the server through one of the bundle's 16 slots, each with a container of its own,
and keeps one slot for each machine, so that a machine's shader caches are its own. It empties a slot for another
machine, a revert or a delete, and a slot holds 4 GiB at most ([ADR-0157](adr/0157-accelerated-linux-graphics.md),
[ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md), [ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md),
[ADR-0254](adr/0254-app-sandbox-for-the-render-server.md), [ADR-0255](adr/0255-render-server-slots-and-limits.md)).

In the apps-only view a Windows machine's worker hides its window and shows each window of the guest's apps as a Mac
window of its own. It keeps the machine, the guest's window list and the display's frames, which it hands as
IOSurfaces to each window host: its own, for apps without a launcher, and each app's launcher, which reaches it on an
endpoint osmatesd hands over. Every host draws its windows' crops and sends back the person's pointer, keys and window
actions, which the worker maps through the desktop's layout to the machine's input and the agent's window methods
([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)). Force Quit asks the person in the host that shows the app, and
the agent then ends the app's programs ([ADR-0288](adr/0288-console-float-screens-and-force-quit.md)).

### Launchers

Each app of a Windows machine's Start menu has a launcher in `~/Applications/OSMates/<machine>`, a copy of the
template `OSMates App.app` that osmatesd writes, names, gives the app's icon and signs ad hoc. LaunchServices starts
it from the Dock, Spotlight or the Apps view, and osmatesd starts it when its app's window shows. It asks osmatesd's
launcher service for its machine's worker, which starts the machine if it is off, then owns its app's Dock tile, menu
bar, app switcher entry and Mac windows, and quits when the app's last window closes. osmatesd knows each launcher by
its code directory hash
([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).

A launcher claims its app's file types without becoming a default, and hands the descriptors of the files the person
opens with it to the worker. `OpenedFiles` in Application copies each into the guest, unless the machine shares it, and
writes what the Windows app saves back into the Mac's file. The other way, Explorer's Open on Mac asks through the
agent, and the worker asks the person before it opens a quarantined copy in a Mac app. Both follow Drag and Drop
([ADR-0283](adr/0283-files-open-on-both-sides-of-a-windows-machine.md)).

### `osmates`

The command-line executable is a daemon client with several lifetimes: one ordinary command, a stdio MCP session, an
agent command, or an SSH proxy connection. Ordinary commands act for the person. `osmates mcp` and `osmates agent` use
agent sessions and the same restricted toolbox. Agent commands can join the session associated with their parent client
process. `osmates code` takes its steps through the daemon's requests and jobs, then runs ssh as its child for the
session's terminal. `osmates matrix` runs Application's `TestMatrix` here: a run job of osmatesd for each machine, as
many at once as `MatrixLimits` allows, and the JUnit report from their steps
([ADR-0185](adr/0185-test-matrix-with-junit-reports.md)). `osmates trajectory run` runs Application's
`TrajectoryBatch` here: throwaway clones it owns, the person's agent program on the Mac against each, and a trajectory
entry of each clone's recording ([ADR-0203](adr/0203-agent-trajectories-for-training.md)). The command line does not manage a parallel machine library
or run a VM itself ([ADR-0012](adr/0012-mcp-server.md), [ADR-0056](adr/0056-ssh.md),
[ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md),
[ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md),
[ADR-0163](adr/0163-coding-agent-machines.md)).

### `osmates-remoted`, Remote's helper

The remote LaunchAgent owns authenticated HTTP MCP and the sandbox API on port 7330 of `127.0.0.1` and `::1`, the
[remote API](remote-protocol.md) for the person's Macs, iPhones and iPads on port 7331 and for browsers at the Mac's
tailnet name on port 7332, cloud clients that the person's Tailscale Funnel forwards to `127.0.0.1:7333`, and outgoing
remote connections, Web Push included. It translates those transports into daemon requests, opening a separate XPC
session for each agent session. Local access uses bearer tokens; paired devices use authenticated TLS and pinned keys;
browsers use passkeys under the certificate Tailscale issues; cloud clients use OAuth access tokens, whose grants
osmatesd keeps and decides. The helper alone links the remote networking libraries. This keeps HTTP, WebAuthn, OAuth and
remote protocol parsing out of the daemon and the machine workers
([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md), [ADR-0174](adr/0174-remote-view-and-control.md),
[ADR-0194](adr/0194-cloud-clients-through-tailscale-funnel.md), [ADR-0263](adr/0263-the-remote-apis-server.md)).

On port 7330 `LocalEndpoint` checks Host and Origin and sends `/mcp` to `MCPEndpoint` and `/sandboxes/v2` to
`SandboxAPIEndpoint`, whose requests run in the token's same agent session. The adapter in `OSMatesRemote/SandboxAPI`
holds all there is of the SDK's protocol. `Sandboxes` in Application makes, finds and runs the sandboxes, and knows no
HTTP ([ADR-0304](adr/0304-sandbox-sdks-run-against-this-mac.md)).

Of the [remote API](remote-protocol.md) the helper carries requests and `osmatesd` decides
([ADR-0266](adr/0266-osmatesd-decides-for-the-remote-api.md)). `DeviceAccess` in Application holds the devices, the
keys this Mac signs with, the pairing window and its question, the confirmations' nonces and the kept answers, and
writes the audit trail. The helper has the TLS key and sends a `DeviceCall` for each thing it asks or tells.
`DeviceCalls` answers them: `DeviceAccess` those about devices, `DeviceMachines` the reads and orders about machines,
and `DeviceEventLog` what changed. `DeviceMachines` calls the same `VirtualMachineSupervisor` and `JobQueue` as the
app does, takes what a machine allows from `MachineActions`, and gives each refusal its code from the document. An order
runs only under the admitted request of the same operation and machine. `DeviceFiles` lists, sends and gets the files of
a machine's account through the guest agent, and `DeviceTerminals` opens the stream to a machine's SSH server, which the
helper's `TerminalSocket` carries without reading it
([ADR-0276](adr/0276-terminal-and-files-of-a-machine-on-the-phone.md)). `MachineMoves` keeps the moves to other Macs in
`moves.json` ([ADR-0272](adr/0272-a-move-is-written-down-and-comes-back.md)).

An agent's questions reach a person's devices through `DeviceAccess` too
([ADR-0273](adr/0273-questions-on-a-persons-devices.md)). `AgentAccess` asks and takes the first answer.
`QuestionLedger` in Domain gives each question its words, its risk and a signed token for each device, and judges the
sealed answers, whichever way they came. `CloudQuestions` in Application writes the sealed copies to the person's iCloud
and reads the answers there, through the port `QuestionCloud`, which `CloudKitQuestions` in Platform implements for a
build that is signed for the container.

### `osmates-agent`

The Rust executable inside each guest runs as root on Linux and macOS, or LocalSystem on Windows. It serves the worker
over vsock or USB serial and provides programs, files, clipboard, accessibility and other guest services. Desktop
operations use helpers in the signed-in user's session. The host must treat every reply as untrusted, even though the
guest service is installed by OSMates. The [guest agent](#guest-agent) section explains the transport and session
boundary ([ADR-0016](adr/0016-guest-agent.md), [ADR-0019](adr/0019-macos-guest-agent.md),
[ADR-0028](adr/0028-windows-guest-agent.md)).

## Layers

Dependencies point toward the core. Domain values describe machines and requests; application use cases coordinate them
through ports. Adapters supply files, frameworks and transports. Composition roots pass these implementations through
initializers and closures, without a dependency container. A port's types stay independent of its adapter's framework.

The package manifests enforce which targets can depend on one another. OSMatesCore's manifest does so among the shared
modules. OSMatesKit's targets and the programs reach the shared modules through OSMatesCore's one product, which would
let a target import any of them. `SharedModuleImportsTests` keeps the surfaces (API and MCP) to the command line, the
remote helper, OSMatesACP and OSMatesTesting, the transport (Clients, Contracts and XPC) to the programs, the edition to
Domain and Application, and the app launcher to its own wire and host
([ADR-0220](adr/0220-shared-framework-and-arm64e-helpers.md)). Domain depends only on `CMuslCrypt`; Application depends
only on Domain. Most adapters depend on those two modules. Contracts is an additional dependency of XPC, API of MCP,
Process of the adapters that run the Mac's programs, and the support dependencies listed below are explicit exceptions.
External networking products belong to Remote. The architectural rules also forbid Domain and Application from importing
Virtualization, vmnet, XPC, AppKit, SwiftUI or ServiceManagement ([ADR-0004](adr/0004-layered-architecture.md)).

An adapter covers a technology area, and composition roots connect separate adapters. For example, the worker's
`NetworkBinder` supplies engine networking through closures rather than an engine importing the vmnet adapter. A port
needs at least two implementations, including a test fake; a system API used once can remain behind a plain adapter
type. Shared logic belongs in package modules, while executable targets connect services and manage process lifetime
([ADR-0004](adr/0004-layered-architecture.md), [ADR-0011](adr/0011-display-capture-and-input.md)).

The dependency lists below name local package targets. Platform frameworks are named only where they explain a boundary.

### `OSMatesDomain`

Domain contains values, validation and common errors, including `VirtualMachineID`, `VirtualMachineSpec`,
`MachineConfiguration` and `VirtualMachineState`. These types carry machine identity, configuration and state between
processes without depending on an engine. A machine's names live here too: `MachineName` normalizes and checks the
name people choose, `HostName` the DNS label ssh and the guest use and the one made from a name, `MachineNameIndex`
holds the library's one namespace, and `MachineReference` resolves what a command, a tool or a request names, so
osmatesd and every client agree on them ([ADR-0235](adr/0235-machine-names-and-host-names.md)). Its one local target
dependency is `CMuslCrypt`. It uses Foundation,
Compression and CryptoKit for pure data operations, bounded compression and digests. Keep framework objects and live
services outside this layer ([ADR-0004](adr/0004-layered-architecture.md), [ADR-0014](adr/0014-machine-bundles.md),
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)).

### `CMuslCrypt`

CMuslCrypt is musl 1.2.5's `src/crypt/crypt_sha512.c`, carried unchanged as a C target. Domain's `SHA512Crypt` calls it
for the SHA-512-crypt hashes of an installer's accounts, which macOS has no API or tool to write. It has no target
dependencies, and only Domain imports it. `ThirdParty/musl` records the file's SHA-256 and license
([ADR-0156](adr/0156-omarchy-installs-from-its-signed-iso.md), [ADR-0087](adr/0087-open-source-notices-and-sbom.md)).

### `OSMatesApplication`

Application contains ports and the use cases that coordinate them. Its main types include `VirtualMachineSupervisor`,
`VirtualMachineRunner`, `MachineLibrary`, `JobQueue` and `AgentGate`; `VirtualMachineEngine` and `RunningMachine`
describe the common engine interface. It depends only on Domain. Decisions about machine lifetime, access and long
operations belong here so the app, command line and remote clients share them
([ADR-0004](adr/0004-layered-architecture.md), [ADR-0005](adr/0005-process-model.md),
[ADR-0031](adr/0031-long-operations-run-as-jobs.md), [ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)).
`CredentialLibrary` checks the person's credentials before the `CredentialStore` port keeps them, and the supervisor
grants them to machines on the settings path; no reply carries a value. `CredentialBroker` serves each running machine's
grants through the `CredentialProxy` port, with values for active grants only, and the supervisor sends the routes to
the worker before it records a change. The supervisor puts active grants' placeholders and the authority's file in the
environment of programs it starts, and the runner has the agent trust the authority while the machine has routes
([ADR-0160](adr/0160-proxy-credentials.md)). `EditionSource` says what the Mac may run: `Editions` reads osmatesd's
source at each check and gives Free once the account's word ran out or no year of updates covers the build's date;
`EditionSources` takes the official app's account wherever the build carries it, on any version and channel, and
otherwise `BetaEdition` before 1.0.0 or `FreeEdition` from it. The edition sets no limit on machines: the supervisor's
`StartLine` holds only macOS starts past the framework's two macOS places, and each Pro feature's gate asks
`Entitlement.allows` where the feature runs ([ADR-0164](adr/0164-free-pro-and-team-editions.md),
[ADR-0238](adr/0238-free-for-every-use.md)). In the app,
`AccountModel` reads the same port for Settings > Account and the controls the edition leaves out, and gives
`SoftwareUpdater` the years of updates; no check runs before osmatesd answers. `UpdateCoverage`, a Domain rule,
decides which release Sparkle's delegate offers and which one osmatesd's `ReleaseCheck` tells of once a day, reading
the appcast and Sparkle's keys through the `ReleaseCheckSource` port, which Platform's `AppReleaseCheckSource`
implements. `SoftwareUpdater` shows the update Sparkle's gentle reminders hold, else the release of osmatesd's
notice past the app's own build, both by the `UpdatePreferences` rule osmatesd tells by
([ADR-0240](adr/0240-osmatesd-finds-newer-releases.md)).
`CIRunnerPools` fills each runner pool's slots through the `CIRunnerMachines` port,
which `SupervisorCIRunnerMachines` serves with throwaway runs, and registers and removes GitHub's runners through
`GitHubRunnerRegistry`, which Platform's `URLSessionGitHubRunners` implements; Storage's `FileCIRunnerStore` keeps the
pools and the runners still registered. `GitLabExecutor` runs GitLab Runner's custom executor stages in the command
line through `GitLabJobMachines` ([ADR-0184](adr/0184-ci-jobs-in-throwaway-clones.md)). `MachineImages` pushes and
pulls templates as jobs: it reaches a registry through the `ImageRegistry` and `ImageRegistries` ports, which Images'
`OCIRegistries` implements, and a template's files through `MachineImageFiles`, which Storage's
`FileMachineImageFiles` implements; the command line reads the person's registry login through
`RegistryCredentialSource`, Platform's `DockerCredentials` ([ADR-0186](adr/0186-templates-through-oci-registries.md)).
`Roaming` serves the person's roaming stores and their Macs: it reaches a store through the `RoamingStoreConnector`
and `RoamingStore` ports, which Images' `S3RoamingStores` implements, keeps each store's access key through
`RoamingCredentialStore`, Platform's `KeychainRoamingCredentials`, and what it verified of each store through
`RoamingRecordStore`, Storage's `FileRoamingRecordStore`, under the Mac's device ID. It moves machines through the
`RoamingBundles` port, which `LibraryRoamingBundles` implements over the supervisor, so that each change to a bundle
takes the machine's turn, and the bundle's files through `RoamingBundleFiles`, Storage's `FileRoamingBundleFiles`:
a checkpoint's snapshot read past its holes, a received one staged as a clone of the bundle's disks and committed as
any snapshot. A prefetch keeps a move's chunks through `RoamingChunkCache`, Storage's `FileRoamingChunkCache`. It
reads its settings and a store's recovery key that waits for the person through `RoamingSettings`, Platform's
`DefaultsLibrarySettings`, keeps the Mac awake through `IdleSleepPrevention`, Platform's
`ActivityIdleSleepPrevention`, and serves the supervisor's `RoamingRuns`, which gates each start of a roaming machine
and hears its state changes for the checkpoint at shutdown ([ADR-0260](adr/0260-one-machine-on-several-macs.md)).
`OrganizationPolicy` reads the `ManagedPolicySource` port at each check: osmatesd's and the worker's source is
Platform's `ManagedPreferences`, the forced values of the app's preference domain an MDM's profile sets, and the
app's, the command line's and MCP's ask osmatesd. The supervisor applies the keys at every start and refuses a change
they forbid, Remote serves within them, the runner refuses a drop they forbid, and osmatesd hands a changed policy to
running machines ([ADR-0195](adr/0195-organization-policy-through-managed-preferences.md)).
`AuditExporter` writes a range of the trail, read through `AuditService` as `audit show` reads it, into an export
through the `AuditExportFiles` port, which Platform's `FileAuditExportFiles` implements, with Domain's
`AuditChainCheck` checking the range's chain as it reads; the command line runs it for `audit export`, and osmatesd's
`AuditExportScheduler` each day into the folder the person or a managed key names, keeping its progress through
`AuditExportSettings` ([ADR-0196](adr/0196-audit-export-for-organizations.md)).
`MachineImages` also lists an organization's images for the creator and `template list --remote` through the same
ports, with the person's repositories through `ImageRepositorySettings`, and Domain's `CosignSignature` checks an
image's cosign bundle against the organization's keys before a pull writes anything
([ADR-0197](adr/0197-organization-images-and-their-signatures.md)).
`TeamMacReporter` builds a Mac's daily report to its team with Domain's `TeamMacReport.make` from the records
`TeamMacReportSources` reads in osmatesd (the team `OrganizationTeam` names, the library's machines, the policy, the
audit export's schedule, the edition and the Mac), keeps the last report, the state and each team's HMAC key through
the `TeamMacReportStore` port, which Platform's `FileTeamMacReportStore` implements, answers the app and the command
line through `TeamMacReportReading`, and reaches the official account as `AccountContext.teamReports`, so the private
package only carries the report ([ADR-0239](adr/0239-macs-report-to-their-team.md)).

### `OSMatesEdition`

The third local package's one module returns the official app's account, which is also its edition source, from the
private package that only the official build's checkout has at `Packages/OSMatesEdition/Pro`, and nil without it. It
depends on Application and Domain, through OSMatesCore's product, and on that package's `OSMatesPro` when the manifest
finds it. The account carries a Mac's daily report to its team, which MIT code builds and keeps and
`AccountContext.teamReports` hands it, so the private package holds only the report's transport. Only `osmatesd`
links it, statically; the release checks that no other program and not the shared framework carry `OSMatesPro`
([ADR-0164](adr/0164-free-pro-and-team-editions.md), [ADR-0212](adr/0212-account-sign-in-and-entitlements.md),
[ADR-0239](adr/0239-macs-report-to-their-team.md)).

### `OSMatesRemoteAPI`

The fifth local package builds for macOS, iOS and watchOS, and has no dependency on another local package. It is the
contract: `OSMatesRemote` has the Mac's server ([OSMatesRemote](#osmatesremote)), and
[OSMatesMobile](#osmatesmobile) has its client, for a Mac too ([OSMatesMacClient](#osmatesmacclient)). The
[remote protocol](remote-protocol.md) says what goes over the wire
([ADR-0262](adr/0262-one-remote-api-from-an-openapi-document.md)).

- `OSMatesRemoteAPI` holds the types, the client and the server's interface that Apple's OpenAPI generator writes from
  `openapi.yaml`, and `OperationRule`, which says who may call each operation and whether it needs a confirmation. A
  server that conforms to `UnimplementedOperations` declares only the operations it has, and the others answer
  `noSuchOperation`. The generated code is in the repository. It depends on the generator's runtime and Apple's HTTP
  types.
- `OSMatesRemoteProtocol` holds what both sides have to work out alike: confirmation signatures, the signed and sealed
  tokens of questions, answers and closings with their iCloud records, the six digits of a pairing, the QR code's link,
  which request takes an Idempotency-Key, the agent behind another Mac, how long a body may be, and a refusal as the
  server writes it and as a call fails with it. It depends on `OSMatesRemoteAPI` and Apple's
  structured header fields. `osmatesd` doesn't link it, so Domain works the digits and the link out too, and
  `PairingAgreementTests` holds the two against each other.
- `OSMatesScreenWire` holds the messages of the screen's socket, their limits, and `InputClock`, the age of a late
  input. It depends on no other module, so a process that serves or shows a screen links none of the OpenAPI code, which
  `SharedModuleImportsTests` checks. `Browser/app/screen-wire.js` is the same for a page, and `Vectors/screen.txt` what the
  tests of both read ([ADR-0265](adr/0265-the-screens-messages-are-a-format-of-our-own.md)).
- `OSMatesScreenViewer` shows a machine's screen on iOS and macOS and sends input to it: `ScreenViewer` with the state a
  view shows, `ScreenLayer` with the picture, `SoundPlayer`, and `WebSocketChannel`. It depends on `OSMatesScreenWire`
  ([ADR-0268](adr/0268-one-viewer-module-for-ios-and-macos.md)).
- `OSMatesBrowserPage` is the page at the tailnet name: `Browser/app`, plain ES modules, embedded in the code by SwiftPM,
  and which path each file has ([ADR-0278](adr/0278-the-browsers-page-is-a-client-of-the-remote-api.md)).
- `OSMatesFakeMac` answers the generated client in one process by the document's rules and streams its machines' screens,
  for tests and the iPhone and iPad app's demo. No program of the Mac links it, which `SharedModuleImportsTests` checks.
- `OSMatesRemoteContract` has `MachineContract`, what a Mac does with the operations about machines. `OSMatesFakeMacTests`
  runs it against the fake Mac and `OSMatesRemoteTests` against `osmatesd`'s own use cases. Only tests link it.

`Packages/OSMatesRemoteAPI/Tools` is a package of its own with the generator, the rules the document follows and their
build plugin. Nothing that ships depends on it.

### `OSMatesMobile`

The sixth local package has what the iPhone, iPad and Apple Watch apps and their extensions are made of below their views,
for iOS, watchOS and macOS. A Mac that is another's client links Domain, Application, Questions, Device and Client
([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)). It depends on `Packages/OSMatesRemoteAPI` and on nothing of the
Mac ([ADR-0264](adr/0264-iphone-and-ipad-app-in-this-repository.md)).

- `OSMatesMobileDomain` holds a paired Mac, its addresses, machines, an agent's question and why a Mac can't be used. It
  depends on nothing.
- `OSMatesMobileApplication` holds the ports, `MacLibrary` with the Macs of the device, `MacKeeper`, which keeps one of
  them connected while the app is in front, `MacPairing`, and `QuestionDesk`, which takes an answer to its Mac or to
  iCloud and keeps it until the Mac says how the question ended. `WatchPairing` keeps the Watch's Macs as each Mac lists
  them. It depends on Domain.
- `OSMatesMobileDevice` has the port for the device's keys and writes the list of Macs and the `Glance` the widgets show.
  `BuildFeatures` says whether the build has iCloud and an app group.
- `OSMatesMobileKeys` keeps the keys in the Secure Enclave and makes the TLS certificate with swift-asn1, which no
  other module here needs. `MemoryKeys` takes the place of the keys in tests.
- `OSMatesMobileQuestions` checks and opens the Mac's question tokens, signs answers, carries both through CloudKit
  behind the port `QuestionRecords`, and fills notifications. The notification extension links it
  ([ADR-0274](adr/0274-questions-and-notifications-on-the-phone.md)).
- `OSMatesMobileClient` is the generated client over `URLSession`, with the Mac's key pinned and this device's shown,
  the search over a Mac's addresses, the pairing, and the signature for what the Mac wants confirmed. `WatchSession` and
  `PhoneSession` are the two ends of the way between an iPhone and its Watch.
- `OSMatesMobileTerminal` is the SSH client under a terminal's socket, over swift-nio-ssh, with the device's own key. It
  takes only the host keys the Mac named ([ADR-0276](adr/0276-terminal-and-files-of-a-machine-on-the-phone.md)).
- `OSMatesMobileDemo` answers the same client with the fake Mac and its example machines, and has an SSH server for their
  terminals.
- `OSMatesMobilePresentation` holds the models and `Navigation`, where a window is. `ScreenModel` puts control, keys and
  the clipboard on top of `ScreenViewer`, and `PictureLayout` says where the picture stands and which pixel is under a
  finger. `FileTransfers` has the files under way, whichever page is open, and `TerminalModel` one shell. It depends on
  Application, Domain, the viewer and the wire.

The `OSMatesMobile` target has the views, their words and `Composition`, the one place that names the adapters.
`OSMatesMobileNotifications` is its notification service extension, which opens the sealed question a push names.
`OSMatesMobileWidgets` draws the last `Glance` the app wrote into the app group and asks no Mac. `OSMatesWatch` is the
Apple Watch app inside it, with its own `WatchComposition` and `WatchAppModel`, and `OSMatesWatchWidgets` its
complications. `OSMatesMobileShared` has the words the apps, widgets and notifications share, and `OSMatesMobileGlances` the
timelines of the widgets and complications ([ADR-0277](adr/0277-widgets-watch-and-recordings.md)).
`PlacesView` shows the cases of `AppTab` as a tab bar in a compact width, and in a regular one as rows above the machines
of a single sidebar. Both show the same pages and read the same `Navigation`, so a window that changes width keeps its
machine, page and search.

`Screen/` has a machine's screen. `ScreenCanvas` is UIKit, since it needs a scroll view's zoom, each finger and a real
keyboard's keys. `ScreenPage` puts it over the whole window, in the column beside the list or in a window of its own.
`Terminal/` shows a shell with SwiftTerm. `TerminalShelf` keeps the shells of a window until the person closes them, so a
change of page or width ends none. `Files/` has a machine's folders and the transfers. `ProblemWords` words what can go
wrong on both by the Mac's code.

`Recordings/` plays a recording's videos, one after the other, with `AVPlayerViewController`. AVFoundation can't show
the device's certificate, so `RecordingLoader` reads the pieces the player asks for over the app's own connection.

`SharedModuleImportsTests` checks the inner layers and that no module imports SwiftUI or UIKit.

### `OSMatesContracts`

Contracts defines the private language between host processes: `DaemonRequest`, `DaemonReply`, `PeerRole` and
`UpdateBootstrap`. It depends on Application and Domain, with no XPC transport dependency. Messages contain values and
describe which caller may make a request; the adapter carries them. The update bootstrap stays readable across builds so
mismatched processes can coordinate their transition without interpreting an incompatible request body
([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md), [ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)).

### `OSMatesXPC`

XPC implements host IPC through `DaemonConnection`, `DaemonListener`, `XPCVirtualMachineService` and
`XPCWorkerCoordinator`. It depends on Application, Contracts and Domain and supplies the transport behind their ports.
It checks peer identity, encodes envelopes, attaches descriptors where allowed and routes replies. Keep wire handling
here and service decisions in application use cases, so an authenticated connection does not bypass per-request access
checks ([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md),
[ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)).

### `OSMatesVmnet`

Vmnet adapts Apple's network API through `VmnetNetworkProvider`, `VmnetNetwork` and `VmnetInterface`. It depends on
Application and Domain. The daemon uses it to manage shared network lifetimes; workers use interfaces for machine
traffic. `VmnetCalls` puts deadlines around framework calls so a nonresponsive host network service cannot leave every
later operation waiting. Network policy belongs to the separate egress adapter
([ADR-0008](adr/0008-vmnet-network-ownership.md), [ADR-0078](adr/0078-network-start-and-readiness.md),
[ADR-0148](adr/0148-named-host-only-and-shared-networks.md)). A VPN Compatible machine's network is not vmnet's:
`BundledNetworkHelperLauncher` in `OSMatesPlatform` starts its helper for `osmatesd`, and `HelperNetwork` is the
worker's side of it ([ADR-0300](adr/0300-vpn-compatible-network.md)). Its password for the machine's proxy comes from
`SecretStore` through `osmatesd` ([ADR-0301](adr/0301-proxy-per-machine.md)).

### `OSMatesEgress`

Egress implements the worker's frame filter through `EgressFilter` and related protocol readers. It depends on
Application and Domain and uses host networking APIs for permitted DNS, HTTP and connection handling. The worker
connects it between the engine and vmnet or the network helper. It enforces destination policy and protects host loopback on filtered runs; it
is independent of whether the guest cooperates with the guest service
([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md),
[ADR-0153](adr/0153-guest-isolation-from-host-loopback.md)). While the machine has credential routes, it hands TLS
flows to a granted host to osmatesd's listener on 127.0.0.1 by their ClientHello, refuses UDP to that host's port so
that HTTP/3 falls back to TCP, and serves the authority's revocation list on the gateway's port 49152
([ADR-0160](adr/0160-proxy-credentials.md)).

### `OSMatesCredentialProxy`

The credential proxy implements `CredentialProxy` with `NetworkCredentialProxy` and its authority, `KeychainAuthority`.
It depends on Application and Domain, Network and Security for TLS, and swift-certificates and swift-asn1 for the
authority's certificates and revocation list. Only `osmatesd` links it. Each machine with grants gets a TLS listener on
127.0.0.1 that admits only connections its worker named, reads requests strictly as HTTP/1.1, puts each value in its
placeholder's place and turns values in responses back into placeholders; the service's connection follows the
machine's address rules ([ADR-0160](adr/0160-proxy-credentials.md)).

### `OSMatesHTTP`

HTTP reads HTTP/1.1 messages strictly from bytes that arrive in pieces: request and response heads, the framing of a
body and its chunks. It depends on nothing and opens no connection. The credential proxy and `OSMatesPrinting` link it.

### `OSMatesVirtualization`

Virtualization wraps Apple's VM framework in `VirtualizationEngine` and `VirtualizationMachine`. It depends on
Application, Domain, GPU and Scanout. It builds the VM configuration and implements display, input, saved state and
guest connections through public APIs. `SecureBootStore` makes a Linux machine's variable store match its Secure Boot
setting at each cold start, with the framework's default keys
([ADR-0167](adr/0167-secure-boot-for-signed-linux-loaders.md)). A Linux machine with nested virtualization gets the
generic platform's nested mode where `FrameworkNestedVirtualization`, its `NestedVirtualizationSupport`, says the Mac
offers it ([ADR-0205](adr/0205-nested-virtualization-at-el2.md)). The worker supplies networking, guest-client
construction and other adapter connections through closures. Framework machines run on the main actor, while Apple's
service executes their virtual devices ([ADR-0011](adr/0011-display-capture-and-input.md),
[ADR-0017](adr/0017-macos-machines.md), [ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)).

### `OSMatesHypervisor`

Hypervisor implements `HypervisorEngine` and `HypervisorMachine`, including the Arm machine, virtual CPUs, device models
and saved state. It depends on Application, Domain, GPU, Scanout and TPM. A Linux guest's agent answers on
`VirtioSocket`, a virtio socket device whose connections' host ends are socket pairs, and Windows' on `USBSerialPort`
([ADR-0187](adr/0187-linux-on-the-engine.md)). A run with 3D acceleration has `AcceleratedVirtioGPU`, GPU's virgl device
on the engine's PCI transport, whose blobs reach the guest through a BAR in a 64-bit window above RAM
([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)). `USBVideoDevice` is a machine's camera on root hub port 11
while its setting is on, and `MachineCamera` feeds it the Mac's camera by `CameraPolicy`
([ADR-0198](adr/0198-usb-camera-on-the-engine.md)). A machine with nested virtualization runs its vCPUs at EL2, and the
worker supplies `HypervisorNestedVirtualization` as its `NestedVirtualizationSupport`
([ADR-0205](adr/0205-nested-virtualization-at-el2.md)) and `MetalLinearTextures` as its `LinearTextureSupport`. A Linux
guest reports its free memory to `VirtioBalloon`, and `GuestRAM` gives it back to the Mac by replacing 2 MiB blocks in
place, which the vCPUs' aborts wait for ([ADR-0294](adr/0294-idle-memory-of-a-linux-guest-goes-back.md)).
`VirtioTouchscreen`, `VirtioKeyboard` and `VirtioSound` are for systems that take no USB input or sound, and
`TouchInput` turns the Mac's pointer into fingers ([ADR-0295](adr/0295-touch-keyboard-and-sound-over-virtio.md)). The
worker supplies networking, file service, host sound, the Mac's cameras, display connections, the GPU's renderer and the
Mac's USB devices, keeping those adapters out of the engine's dependency graph. Device registers and guest memory are
untrusted parser inputs, not ordinary application values ([ADR-0018](adr/0018-hypervisor-engine.md),
[ADR-0020](adr/0020-hypervisor-devices.md), [ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)).

### `OSMatesGPU`

GPU holds the virtio GPU's protocol and the virgl device. `GPURequest` decodes a request from bytes copied out of guest
memory, bounds first; the engine's 2D `VirtioGPU` reads requests through it too ([ADR-0030](adr/0030-virtio-gpu.md)).
`VirglGPU` runs `VirglDevice`, the virtio GPU with the virgl capability sets and a scanout for each display, on a
renderer thread of its own; the device checks `GPULimits` before the renderer allocates. The renderer sits behind the
`GPURenderer` protocol, which Virgl's `VirglRenderer` and the tests' `FakeGPURenderer` implement, and the host-visible
region behind `GPUSharedMemory`, which each engine implements for its device: Virtualization's `AcceleratedGPU` on the
framework's custom virtio device and Hypervisor's `AcceleratedVirtioGPU` on its PCI transport. `EDID` describes each
display's sizes, rates and HDR. It depends only on Domain and uses Metal. It never imports virglrenderer: the worker
hands each engine the renderer through a closure ([ADR-0157](adr/0157-accelerated-linux-graphics.md),
[ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md), [ADR-0188](adr/0188-several-displays-on-the-engine.md),
[ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md), [ADR-0206](adr/0206-retina-and-hdr-displays-for-windows.md)).

### `OSMatesScanout`

Scanout shows a machine's displays on either engine. `ScanoutPresenter` has an accelerated GPU's renderer draw a
scanout into a `CAMetalLayer`'s drawable and presents it on a shared event, `ScanoutView` holds that layer at the
window's pixels, and `ScanoutStream` reads the scanout at a size for streams and captures; it depends on GPU alone,
through `ScanoutSource`, which `VirglGPU` and its scanouts are. Virtualization's window refreshes its view at the
screen's rate; Hypervisor's window ticks the presenter from its own paced link and shows the ramfb as an image until the
guest's driver takes over. `DisplayWindowSource` is a display after the first as its own window shows it, with the hooks
that make the machine's windows one desktop. `GuestCursorShapes` keeps the guest's cursor shape that every display's
view puts on the Mac's pointer, and `GuestCursor` says how a view shows it and when the frames draw it in
([ADR-0157](adr/0157-accelerated-linux-graphics.md), [ADR-0189](adr/0189-120-hz-on-the-engine.md),
[ADR-0226](adr/0226-displays-extend-one-desktop.md)).

### `OSMatesVirgl`

Virgl implements `GPURenderer` with `VirglRenderer`: virglrenderer's vrend on ANGLE's OpenGL ES on Metal, with limits on
the objects, sub-contexts and shader text vrend holds for all contexts and for each. One renderer runs in a process, as
virglrenderer keeps its state there. It says why Venus cannot run on a Mac, and `RenderServerProcess` watches the render
server `osmatesd` started and ends it with its contexts' processes. It depends on Application, Platform, GPU and
VirglBridge. Only the worker links it, and it loads ANGLE's libraries only for a machine with 3D acceleration
([ADR-0157](adr/0157-accelerated-linux-graphics.md), [ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md),
[ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md), [ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)).

### `OSMatesVirglBridge`

VirglBridge is the C between virglrenderer and Virgl. It opens EGL on ANGLE's Metal back end, with robust access and
robust resource initialization where ANGLE offers them, so a guest's shaders read nothing past its buffers and its
textures show nothing the Mac's memory held. It answers virglrenderer's context, fence, log and render-server
callbacks. It draws a scanout into a Metal texture for the window, signalled on a shared event, with the guest's cursor
unless the Mac's pointer wears it, and reads a scanout into pixels for streams and a cursor's resource for the pointer's
shape. It depends only on the `CVirgl` binary target, which supplies virglrenderer and libepoxy, and only Virgl
imports it ([ADR-0157](adr/0157-accelerated-linux-graphics.md),
[ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md), [ADR-0226](adr/0226-displays-extend-one-desktop.md)).

### `OSMatesPlatform`

Platform implements host services such as `WorkspaceWorkerLauncher`, `LaunchAgentRegistration`, `SystemCodeIdentity` and
`HostFiles`. It depends on Application, Domain and Process and uses the relevant macOS frameworks. This is where app
launching, signing checks, Keychain access, host file operations and other OS-specific mechanisms meet application
ports. It supplies mechanisms to the composition roots; the supervisor and access use cases decide when to use them
([ADR-0005](adr/0005-process-model.md), [ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)). `KeychainCredentialStore` keeps each credential as
one generic password in the login keychain, found by its attributes and read, changed or deleted by reference
([ADR-0160](adr/0160-proxy-credentials.md)). `KeychainMacRemoteKeyStore` keeps the keys this Mac shows the remote API's
devices as one more, which is read or added and never changed ([ADR-0266](adr/0266-osmatesd-decides-for-the-remote-api.md)).
`SystemHostXcode` checks that the Mac's Xcode is Apple's before the
template for Xcode work copies it into a machine ([ADR-0179](adr/0179-macos-template-for-xcode-work.md)).
`HypervisorNestedVirtualization` asks Hypervisor.framework whether this Mac gives a VM EL2, for osmatesd's limits and
the worker's engine ([ADR-0205](adr/0205-nested-virtualization-at-el2.md)), and `MetalLinearTextures` asks Metal how the
GPU aligns a Windows guest's surfaces, which a Windows machine's 3D needs
([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)). `RenderServer` finds the render server's bundle, checks that
the server and its slots are signed for App Sandbox, starts the server in a slot and empties a slot. osmatesd does it
through `BundledRenderServerLauncher` for a machine's worker, with `RenderServerSlots` keeping which machine has which
slot ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md), [ADR-0255](adr/0255-render-server-slots-and-limits.md)).
`FileTeamMacReportStore` keeps a Mac's report to its team, its state and each team's key as the person's files, 0600 in
a 0700 folder ([ADR-0239](adr/0239-macs-report-to-their-team.md)).

### `OSMatesProcess`

Process holds `ChildProcess`, the one runner of a program of the Mac that host code waits for. `ChildProcess.run` holds
no Swift concurrency thread while the program runs, writes its output and errors to files without a name, which never
fill as a pipe would, and ends a program past its limit, or one whose caller was cancelled, with SIGTERM and then
SIGKILL 2 seconds later. `ToolFailure` is a program that could not start, ran past its limit, exited with a status other
than 0 or was ended by a signal, with its command and what it said; `ChildProcess.succeeding` throws one for any of
these, and callers map only the failures their rules recognize
([ADR-0244](adr/0244-system-tool-failures-keep-their-words.md)). It has no target dependencies. Platform, Storage,
Images, Clients and Remote depend on it; [Where code goes](development/conventions.md#where-code-goes) has the rule.

### `OSMatesStorage`

Storage implements persistent stores, led by `FileMachineStore`, plus audit, permission, job-output and recording
storage. It depends on Application, Domain and Process. It creates and updates machine bundles, manages clones and
snapshots, and applies storage rules without making clients understand directory layouts. Runtime state remains with
the supervisor and worker; a stored configuration is the input to a launch, not evidence that the machine is running
([ADR-0014](adr/0014-machine-bundles.md), [ADR-0053](adr/0053-disk-image-cloning-and-compaction.md),
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)).

### `OSMatesImages`

Images provides `ImageCache`, `ImageUnpacker` and `RestoreImages` for acquiring and preparing installation media. It
depends on Application, Domain and Process, and on swift-asn1 and swift-certificates for a Linux loader's signatures.
Downloads, signature checks, image conversion and bounded image parsers live here, `Authenticode` among them, which
names the db certificates a loader's signatures reach ([ADR-0167](adr/0167-secure-boot-for-signed-linux-loaders.md));
an Android zip becomes one checked system disk
([ADR-0298](adr/0298-an-android-image-is-checked-against-its-own-boot-data.md));
the daemon composes the child-process boundaries. Cache entries can be shared by multiple creations, while each
resulting machine gets its own disk. The cache asks for its folder at each use that begins while nothing else uses
it: the folder the person chose, which Application's `ImageCacheLocation` finds again on its own volume and moves as a
job, with Storage's `FileImageCacheFiles` copying its items. Imported images remain untrusted throughout inspection and
conversion ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md),
[ADR-0068](adr/0068-restore-image-lookup-process.md), [ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md),
[ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)). `OCIRegistries` speaks the OCI distribution spec
over URLSession for template pushes and pulls, with Docker's token and Basic sign-in, and plain HTTP only to a
registry on this Mac ([ADR-0186](adr/0186-templates-through-oci-registries.md)). `S3Client` speaks S3 over
URLSession for roaming stores, signed with Signature Version 4, never past a redirect, and plain HTTP only to this Mac
([ADR-0260](adr/0260-one-machine-on-several-macs.md)).

### `OSMatesAndroidDisks`

AndroidDisks writes the partition tables and images of an Android machine's disks, over Domain alone. Images makes the
system disk with it in `osmatesd`, and Hypervisor the settings disk and the data disk's partitions in the worker
([ADR-0299](adr/0299-an-android-machine-has-three-disks-and-is-updated-from-a-zip.md)).

### `OSMatesFUSE`

FUSE implements `FUSEServer`, the file service for shares used by the Hypervisor.framework engine. It depends only on
Domain and uses descriptor-based host file access. A share exposes its selected folder under a read-only root, with path
and request validation at the boundary. The worker passes this service into the engine through closures.
Virtualization.framework shares use the module's folder checks too ([ADR-0043](adr/0043-shared-folders.md),
[ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)).

### `OSMatesAccessories`

Accessories implements `USBAccessories` with `AccessoryAccessDevices`, the USB devices the person gives OSMates in
macOS's Virtual Machine Accessories menu. It depends on Application and Domain and uses AccessoryAccess, IOKit and
IOUSBHost. Only the worker links it: a running machine's worker registers one listener, reads each device's descriptors
and strings into a `HostUSBDevice`, and hands Virtualization.framework the framework's object by its registry ID through
a closure the worker composes. For the engine, `open` gives the worker the device alone as a `USBHostConnection`, an
IOUSBHost adapter whose requests, interfaces and pipes the engine's xHCI passes through to the guest
([ADR-0192](adr/0192-usb-devices-of-the-mac-on-the-engine.md)), isochronous ones by transaction lists at the Mac's
frames ([ADR-0208](adr/0208-isochronous-usb-devices-on-the-engine.md)). The runner decides what goes in: a
remembered device, an attach osmatesd sent, a refusal by the machine's policy
([ADR-0191](adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)).

### `OSMatesSecurityKey`

SecurityKey is a machine's FIDO2 security key: `CTAPHIDDevice` frames CTAPHID over the engine's HID reports, and
`SecurityKeyAuthenticator` answers CTAP 2.1 with the canonical CBOR of `CBORDecoder` and `CBOREncoder`. It depends on
Application and Domain and only the worker links it. Each use asks the person through the `SecurityKeyConsent` port,
which the worker's sheet and LocalAuthentication implement. Credentials are Secure Enclave keys behind
`SecureEnclaveKeys`, which Platform's `SystemSecureEnclave` implements with CryptoKit; their records are sealed by a
Secure Enclave key agreement key in the bundle's `security-key.json`, which Storage's `FileSecurityKeyStorage` reads
and writes. The engine's `USBSecurityKey` reaches it through the `SecurityKeyLink` port
([ADR-0199](adr/0199-fido-security-key-on-the-engine.md)).

### `OSMatesPrinting`

Printing is the Mac's printer as a Windows guest sees it: `MacPrinter` implements the `GuestPrinting` port, answering IPP
over HTTP/1.1 on the connections it is given and keeping each document in a private file. It asks the `PrintDesk` port
about each, which the worker implements with the Mac's print panel, and never opens the PDF. It depends on Application,
Domain and `OSMatesHTTP`, and only the worker links it. The connections come through the guest agent as tunnels, and
`RunnerPrinter` in Application adds the printer to Windows and takes it out
([ADR-0293](adr/0293-print-from-windows-to-the-macs-printers.md)).

### `OSMatesTPM`

TPM wraps libtpms in `TPM`, which opens and seals its persisted state with Domain's `TPMStateFile` under the machine's
`tpmKey` ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 16). It depends on Domain and on the `CLibTPMS`
binary target, which supplies libtpms and libcrypto. The module manages the TPM's state and command
interface; the Hypervisor module exposes it as a guest device. TPM state must remain consistent with snapshots and saved
memory, so it is part of the machine's persistence boundary ([ADR-0022](adr/0022-hypervisor-tpm.md),
[ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md), [ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)).

### `OSMatesAudio`

Audio supplies `CoreAudioSound`, `CoreAudioOutput` and `CoreAudioInput` for the Mac's sound devices and microphone
permission. It depends on Domain and AudioRealtime. The worker passes its sound interfaces into the selected engine.
Device changes, conversion and stream management stay here, while the application and engine decide which guest streams
are enabled. Virtualization.framework sound configuration is fixed when that machine starts
([ADR-0099](adr/0099-engine-uses-usb-audio.md), [ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)).

### `OSMatesAudioRealtime`

AudioRealtime is the small Objective-C target for Core Audio callbacks. `OSMSampleRing` moves samples between one
producer and one consumer, and the source and sink blocks only copy samples. It has no local target dependencies and
links AVFAudio. The package treats function-effect warnings as errors here, keeping work that cannot safely run on a
real-time thread outside these callbacks ([ADR-0099](adr/0099-engine-uses-usb-audio.md)).

### `OSMatesVideo`

Video implements `HEVCVideoWriter` and `DisplayVideo`, which record machine displays through the Mac's hardware encoder.
It depends on Application and Domain and wraps the AVFoundation video APIs. The worker supplies the same recording
facility to either engine. Frames, duration and output size are bounded; application recording policy and indexes remain
separate from the encoder that writes the video file ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md),
[ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)). For viewers of a machine,
`GuestScreenSource` and `EngineViewSource` serve `CanvasSource`: one canvas a machine (`ViewCanvasBuffer`), shared by all
of its viewers, filled from the guest's capture connection through the `CaptureChannel` port that `GuestScreenCapture`
serves, or from the engine's framebuffer images. `ViewColor` names the one colour every step uses, sRGB with BT.709's
primaries and matrix. The worker's composition root gives each engine its maker, so neither engine nor this module
imports the other's adapter
([ADR-0174](adr/0174-remote-view-and-control.md)). `AVFoundationCamera` runs one of the Mac's cameras on an
`AVCaptureSession` for an engine machine's camera, and `CameraFrameConverter` turns its frames into the guest's stream,
YUY2 through `VTPixelTransferSession` or MJPEG through the JPEG encoder; the worker's composition root hands them to the
engine as its camera host, and the app lists the cameras through `AVFoundationCameraList`, Application's `MacCameraList`
port ([ADR-0198](adr/0198-usb-camera-on-the-engine.md)).

### `OSMatesScreen`

Screen is a viewer's screen, sound and input in the worker, which speak the messages of
[the screen's socket](remote-protocol.md#51-the-screen-v1screenosmatescom). It depends on Application, Domain, Video for
the machine's canvas, and `OSMatesScreenWire`. Only the worker links it
([ADR-0267](adr/0267-the-macs-end-of-a-machines-screen.md)).

- `ScreenHost` serves Application's `ScreenHosting`. A `ScreenSession` reads each `ScreenLink` from `osmates-remoted`,
  hands the machine one input at a time, and ends the view.
- `ScreenInputs` holds what comes before the machine: an input's age, what waits, the size a press was aimed at, and
  what is held down. `InputSteps` turns the rest into what the engine takes.
- `PictureSender` turns canvases into frames. `Pacer` says when, `PictureChange` what is new in one, `Quantizer` how
  coarse, and `ScreenEncoder` is the hardware behind them. All but the last are pure, and tests give the sender an
  encoder of their own.
- `SoundSender` makes Opus of the machine's `MachineSoundFeed`, and `LinkWriter` writes it all without waiting.

### `OSMatesGuestAgent`

GuestAgent is the host-side protocol adapter, with `GuestAgentChannel` for framing and bootstrap and `GuestAgentClient`
for requests and checked replies. It depends on Application and Domain. Engines supply a connection; the adapter does
not choose the machine's engine or manage its network. This Swift module is distinct from the Rust executable inside the
guest. Both must agree on bootstrap and protocol contracts ([ADR-0016](adr/0016-guest-agent.md),
[ADR-0032](adr/0032-agent-protocol-2.md), [ADR-0040](adr/0040-guest-agent-updates-itself.md)). `trust/set` carries the
credential authority's certificate as bytes, and its answer is only the guest's claim
([ADR-0160](adr/0160-proxy-credentials.md)). `GuestScreenCapture` opens a capture connection with
`capture/open`, and `CaptureMessage` and `CaptureStream` read it and close it on anything outside their bounds
([ADR-0174](adr/0174-remote-view-and-control.md)). `GuestInputConnection` opens the input connection with `input/open`
behind the `GuestInputChannel` port, and `GuestInputLights` reads the keyboard's lights and closes it on anything else
([ADR-0175](adr/0175-accelerated-linux-input-through-the-agent.md)). `GuestDNSConnection` opens the DNS connection
with `dns/open` behind the `GuestDNSChannel` port, and `GuestDNSFrames` reads the agent's queries and closes it on
anything else ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)).

### `OSMatesADB`

ADB is the guest channel of an Android machine: a client of the adb protocol over one connection to the image's own
adbd, with nothing of OSMates in the guest. `ADBConnection` carries the streams within bounds, `ADBShellReader` and
`ADBSync` read shell v2 and file status, and `UIDump` reads `uiautomator`'s XML. `AndroidGuest` puts Application's
`GuestAgent` port on them and answers that a feature is unavailable where Android has none. It depends on Application
and Domain, and only the worker links it, which picks it by the machine's system
([ADR-0297](adr/0297-androids-adbd-is-the-guest-channel.md)).

### `OSMatesVision`

Vision implements `VisionTextRecognizer`, which returns text and bounding boxes from an image through Apple's Vision
framework. It depends on Application and Domain. The command-line and remote composition roots supply it to the toolbox
as a text-recognition port, so MCP does not import Vision. Recognition has a deadline, and its output describes the
captured guest image rather than trusted host instructions ([ADR-0036](adr/0036-mcp-surface.md),
[ADR-0060](adr/0060-stops-wait-for-windows-servicing.md), [ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)).

### `OSMatesLanguageModel`

LanguageModel adapts Apple's Foundation Models framework for the creator's setup assistant. `SystemLanguageModelDrafter`
implements Application's `MachineDrafter` port with `SystemLanguageModel`, the on-device model, and never the server
model: a draft is guided generation of a `@Generable` type with two tools whose answers `MachineDraftFacts` words
from the catalog and this Mac's limits. It depends on Application and Domain, and only the app links it.
The draft it returns is the model's; Domain's `MachineDraft.fitted` checks it against the catalog and limits before
the creator's form takes it, and only the person's Create makes a machine
([ADR-0201](adr/0201-setup-assistant-on-apples-on-device-model.md)).

### `OSMatesMCP`

MCP contains `MCPServer`, `VirtualMachineToolbox` and `StdioTransport`. It depends on API, Application and Domain. It
parses protocol messages, validates tool arguments and formats resources and results through application ports. The
toolbox is shared with agent commands and remote sessions. It presents the operations available to a profile, but the
daemon independently checks permission and machine leases for every protected operation
([ADR-0012](adr/0012-mcp-server.md), [ADR-0036](adr/0036-mcp-surface.md),
[ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)).

### `OSMatesClients`

Clients contains `ClientRegistrar`, `ClientListing` and `SSHConfigEditor` for integrating OSMates with other local
tools, and `AccountCommandLine`, the account's commands over the `AccountService` port. It depends on API, Application,
Contracts, for the app's sign-in link, Domain and Process. `SchemaContext.commandLine` names the command line's error
object for its schemas. It edits client configuration and the person's SSH include without putting those formats into
the daemon's service contract. The app and command line share these adapters. Configuration changes must preserve
surrounding user content and use the supported format of each client ([ADR-0036](adr/0036-mcp-surface.md),
[ADR-0056](adr/0056-ssh.md), [ADR-0121](adr/0121-agent-registration-uses-block-yaml.md)).

### `OSMatesACP`

ACP contains `ACPConnection` and `ACPLocalAgents`, the client of the Agent Client Protocol that the app's Agent
windows use. It depends on Application, Domain and MCP, whose JSON values and JSON-RPC messages it shares. It
implements the `LocalAgents` port over a `LocalAgentProcess`, which Platform's `ChildLocalAgents` starts as the
person's child process. It offers the agent no file system or terminal and passes it only `osmates mcp`, so osmatesd
holds the agent to the person's grants, leases and audit as any agent
([ADR-0200](adr/0200-the-persons-own-agent-over-acp.md)).

### `OSMatesAPI`

API describes published command and tool outputs through `APIDocument`, `JSONSchema` and `TypeSchema`. It depends on
Application and Domain. The command line, Clients and MCP link it; Clients and MCP each name their surface's error
object as a `SchemaContext`. Schema generation runs for the API-reference command and tests rather than for each
request. This module keeps public JSON shapes and failure descriptions tied to the types that produce them, separately
from private XPC messages ([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)).

### `OSMatesPresentation`

Presentation contains observable main-actor models such as `LibraryModel`, `MachineCreatorModel` and
`MachineWindowModel`, and `RemoteMachineModel`, a paired Mac's machine in the remote window. It depends on
Application, Domain, SBOM and the remote API's screen viewer. Models follow service events, expose view state and
coordinate user actions through ports. They do not construct concrete XPC or engine adapters. Shared action rules live
here so library controls, machine windows, menus and the app's App Intents agree on what a machine can do;
`MachineShortcuts` is what the intents do, by those rules
([ADR-0047](adr/0047-library-window-and-machine-creator.md), [ADR-0048](adr/0048-the-machine-window.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md), [ADR-0180](adr/0180-app-intents-for-library-machines.md)).

### `OSMatesInterface`

Interface contains shared views, words and symbols, including `MachineCreatorView` and `MachineStatusLabel`. It depends
on Application, Domain, Presentation and SBOM and uses SwiftUI and AppKit. The app and worker link it and receive its
String Catalog resources. Their composition roots keep scenes, delegates and window controllers, while shared interface
code renders the presentation models and receives host-specific actions through interfaces the host passes in
([ADR-0047](adr/0047-library-window-and-machine-creator.md), [ADR-0155](adr/0155-library-window-and-shared-engine.md)).

### `OSMatesSSH`

SSH contains `SSHDialer` and `SSHProxyRoute`. It depends only on Domain and uses socket and network APIs to try a
bounded direct connection and hand the resulting socket to SSH. The proxy route can fall back to a stream through the
guest agent when direct guest networking is unavailable. SSH configuration editing remains in Clients, while the
command-line entry point connects the pieces ([ADR-0056](adr/0056-ssh.md),
[ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)).

### `OSMatesRemote`

Remote implements `RemoteHTTPServer`, `RemoteAPIListener`, `KeychainIdentities`, `BrowserListener`, `TailscaleCommand`,
`WebPushSender`, and the Funnel's `CloudService`, `CloudWebListener`, `CloudEndpoint` and `CloudAuthorizer`. It depends
on Application, Domain, Platform and Process, OSMatesRemoteAPI's contract, and the declared SwiftNIO, Hummingbird,
certificate, ASN.1 and cryptography products. Only the remote helper links this module. It supplies HTTP, WebSocket,
pairing, authenticated device connections and the tailnet browser's page through application ports, leaving MCP tool
dispatch and daemon authorization in their existing layers ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md),
[ADR-0174](adr/0174-remote-view-and-control.md), [ADR-0263](adr/0263-the-remote-apis-server.md)).

Its listeners share `PeerGate`, which decides on a connection before any TLS from its remote address and scope, its local
address and its interface. `DeviceTLS` holds the mutual TLS of device keys and reads the key a handshake proved.

`BrowserListener` serves the page and the [remote API](remote-protocol.md) at the tailnet name in every build
([ADR-0278](adr/0278-the-browsers-page-is-a-client-of-the-remote-api.md)). `BrowserSite` is what one name answers:
`BrowserGate` checks the name and the origin, `BrowserFiles` has the page's addresses, files and headers, and `RemoteAPI`
answers `/v1` as it does for a device, for a `RemoteCaller` that is a session. `BrowserSessions` holds the sessions with
their sockets and the challenges of a sign-in, `PasskeySignIn` the passkeys, and `RemoteOperations+Browser.swift` the
operations only a browser has. `DeviceAccess+Browsers.swift` in Application decides for them.

`RemoteAPIListener` serves the remote API to devices on port 7331 and announces it on Bonjour. A connection passes these
in order:

1. `PeerGate` checks the peer's address, its scope and interface, and the address it reached before TLS.
   `RemoteConnections` gives it one of the handshakes' places.
2. `RemoteAdmission` decides in the handshake whose key may finish it. `RemoteConnections` then counts the connection as
   its device's or a stranger's, and closes it when the device is removed.
3. `RemoteConnectionHandler` gives it 10 seconds for its first request, or for an upload's head, and answers one that
   can't be read. Hummingbird reads the requests.
4. `RemoteHTTPChannel` makes the first request a socket when it is a WebSocket handshake with a good ticket. Everything
   else goes on to Hummingbird, a refused upgrade as a plain request whose answer is the connection's last.
5. `RemoteAPI` holds what every request passes: the rate, the route, `RemoteCallMiddleware`, then the generated code.
   `RemoteOperations` has the handlers. A new operation is a method there, and a rule for all of them a middleware in
   `RemoteAPI`. `/mcp` is a route of its own, `RemoteAgents`, which reads `OSMates-Agent` and hands a paired Mac's
   request to an `MCPEndpoint` of OSMatesMCP.
6. `RemoteEvents` keeps each device's two event streams and reads `osmatesd`'s log for them.

`RemoteCallMiddleware` takes the caller, the risk, the need for an Idempotency-Key and the place in the audit trail from
the operation's `OperationRule` alone. It reads the body within its limit, checks a confirmation's parts against the
request, and asks `osmatesd` with `begin`. The answer is to run it, to give the first answer again, to ask for a
confirmation, or a refusal. A request that runs has an ID, by which it changes something about its device, and ends with
`end`, which `osmatesd` writes to the trail and keeps for the key. `RemoteReports` sends what has no answer, such as a
connection's start and end, one after the other.

`RemoteSockets` gives the tickets of `openView`, each with the worker's socket behind it, and closes both. `osmatesd`
opens a machine's screen once for the ID of an admitted `openView`, never for a device the helper only names.
`ScreenSocket` carries a screen's messages between the WebSocket and the worker unread, with the time each came, the
pings and the limits ([ADR-0267](adr/0267-the-macs-end-of-a-machines-screen.md)).

### `OSMatesMacClient`

This Mac as a client of another's remote API ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)). The app, `osmates`
and `osmates-remoted` link it. It depends on OSMatesCore, the remote API's contract and viewer, and OSMatesMobile's
Domain, Application, Device, Questions and Client, and on no networking package.

- In `osmates-remoted`, `MacDialing` takes `osmatesd`'s dials and `MacRelay` serves the socket of each: the app's
  requests, a screen's messages, a pairing, or a program's lines of MCP. One question about a move has no socket, and
  its answer is the dial's outcome.
- In the app and `osmates`, `RelayConnector` gives the shared client a transport over such a socket, `RelayedPairing`
  the six digits, and `AgentLines` the end of `osmates mcp --mac`. `MacEnclaveKeys` signs answers and confirmations.
  `OtherMacsClient` puts them together, and `LibraryFeed` is Application's port `OtherMacsFeed` over the shared
  `MacLibrary`, for the library, the menu bar and the agents' questions.

`KnownMacs` in Application is the list of those Macs in `osmatesd`, with the names of the keys, and answers
`MachineMoves` as its port `OtherMacs`. `FileKnownMacStore` writes it.

### `OSMatesSeamlessWire`

SeamlessWire holds the messages between a window host and its worker and a launcher's request to osmatesd, as checked
`Codable` values in `XPCDictionary`s with an IOSurface or an endpoint beside them. It depends on no other module, as the
launcher links no `OSMatesCore` ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).

### `OSMatesSeamlessHost`

SeamlessHost is the Mac side of the apps-only view: `SeamlessHost` keeps a set of borderless `SeamlessWindow`s as the
worker's window specs say, draws each one's crop of the display's IOSurface with one Metal blit a frame, reports the
windows' state and the person's input, and speaks through a `SeamlessHostTransport`: XPC in a launcher, a direct one in
the worker. It depends only on SeamlessWire and system frameworks ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).

### `OSMatesLaunchers`

Launchers implements osmatesd's side of the launchers: `LauncherPlan` decides which to write, remove or rename,
`LauncherStore` copies the template, writes its `Info.plist` and icon, signs it ad hoc with `codesign` and registers it
with LaunchServices, `Launchers` keeps each machine's `launchers.json` and implements `LauncherCatalog` and
`MachineLaunchers`, and `LauncherService` serves the launcher Mach service, checking each sender's code directory hash.
It depends on Application, Domain and SeamlessWire. Only osmatesd links it ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).

### `OSMatesReports`

Reports supplies `FileReportOutbox`, `URLSessionReportTransport` and `MetricKitHangs`. It depends on Application and
Domain and is linked only into the app. It adapts optional report collection, local queuing and transmission to
application ports. The person's settings control collection; report sending is confined to release builds. Keeping this
module out of the daemon, worker and command line makes that process boundary explicit
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)).

### `OSMatesSBOM`

SBOM defines `SPDXDocument` and `Acknowledgments`, the shared representation and reader for shipped dependency notices.
It depends only on Domain. The app's presentation code reads this document to display components and licenses, while
build tools produce it. Parsing and presenting the document therefore stay independent of the larger
dependency-discovery machinery used during a build ([ADR-0087](adr/0087-open-source-notices-and-sbom.md)).

### `OSMatesThirdParty`

ThirdParty contains `ComponentManifest`, `CargoMetadata` and `SBOMBuilder` for discovering dependencies and producing
notices. It depends on Domain and SBOM. Only the build tool and tests use it; shipped targets do not link it. This
separates build inputs and license-policy checks from the small document reader needed at runtime, while giving both
sides the same SPDX representation ([ADR-0087](adr/0087-open-source-notices-and-sbom.md)).

### `OSMatesTesting`

Testing provides port fakes and shared test utilities such as `ViewSettling`, `HostileGuest`, `GuestMarkupScan`,
`AttachedVolume` and `HostTool`. It depends on API, Application, Domain, GPU and Scanout, for the GPU's fakes, on
Process for `HostTool`, which runs a program of the Mac through `ChildProcess` with a limit, and on Storage for
`PrivateMountPoint`, the folder `AttachedVolume` mounts its image on. For the screen it has `FakeScreenMachine`,
`TestPicture`, whose pixels say which picture they are, and `ScreenDecoder`, a viewer's decoder. Unit tests can exercise
application decisions without launching a VM, while integration tests compose real adapters. Shared hostile-input
helpers check that guest strings stay bounded and marked through the same results a client receives
([ADR-0004](adr/0004-layered-architecture.md), [ADR-0038](adr/0038-xcode-test-plan.md),
[ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)).

### `OSMatesIntegrationSupport`

IntegrationSupport holds what the integration suites decide without a machine: the Windows suite's plan and base
manifest, the macOS base's manifest, `IntegrationBase`, which both bases share, the release and week soaks' plans,
`WeekSoak` with `FakeWeekSoakMachine`, a disk step's bounds, where a macOS guest's settings switch is on its screen, and
`RawTCPProbe`, the raw TCP packets a guest sends. It depends on Domain. Its tests run with the unit tests, and no
program links it ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md),
[ADR-0112](adr/0112-macos-tests-use-base-install-clones.md), [ADR-0211](adr/0211-week-long-soak-of-one-machine.md)).

### `OSMatesExpectations`

Expectations holds the package tests' waits built on Swift Testing: `eventually` for async code,
`eventuallyOnThisThread` for a synchronous test that waits on a thread of its own, and `value(of:within:)` for a task
a test made. Each fails at its bound and passes a cancel on, so a stuck wait ends its test instead of the run.
`value(of:within:)` uses Application's `withDeadline`, which is why Expectations depends on OSMatesCore.
`OSMatesTesting` does not import Swift Testing, since the UI tests link it and Xcode makes Swift Testing unavailable in
a UI test bundle.

### Test executables

`OSMatesStateProbe` depends on Hypervisor and exercises saved CPU and memory state across processes
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)). `OSMatesUnpackerProbe` depends on Images and runs the image
child-process paths under test ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)). `OSMatesSignatureProbe`
depends on Platform and checks how a process detects replacement of its containing app
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)). These are test support targets rather than shipped
services; their process boundaries let tests cover behavior that an in-process fake cannot reproduce.

## Concurrency

Application state is divided among actors: the supervisor coordinates machines, the runner coordinates one machine, the
library serializes bundle changes, and the job queue tracks long operations. Package modules default to nonisolated
code; main-actor isolation is explicit where presentation or a framework requires it. Async ports and sendable values
cross these boundaries. A new operation should respect the existing actor's state transitions instead of creating
another mutable copy of the same machine state ([ADR-0004](adr/0004-layered-architecture.md),
[ADR-0031](adr/0031-long-operations-run-as-jobs.md)). Work that must not interleave across a suspension takes a turn of
Application's `TurnQueue`, or `KeyedTurnQueue` for one key, which lets callers through one at a time in the order they
came.

Virtualization.framework machines run on the main actor. The Hypervisor.framework engine uses virtual-CPU threads and
separate device queues or threads, with locks around shared device state. Blocking disk work and real-time audio
callbacks have their own constraints. Engine work uses user-initiated quality of service so background windows still
receive timely device service ([ADR-0046](adr/0046-hypervisor-disk-io.md),
[ADR-0070](adr/0070-engine-threads-use-user-initiated-qos.md), [ADR-0099](adr/0099-engine-uses-usb-audio.md)). One
real-time thread a machine kicks the virtual CPUs out of the guest when their timers are due, as Hypervisor.framework's
own wait at WFI ends late ([ADR-0253](adr/0253-timer-wake-for-vcpus.md)). The
[threat model](threat-model.md#trust-boundaries) identifies which thread parses each class of guest input.

Cancellation and elapsed time are part of the service contract. Long operations use jobs, and calls into frameworks or
guests have deadlines. Guest execution can be paused for the person, host sleep or storage pressure; a guest deadline
must account for that paused time. Ending a caller's wait is not proof that a framework operation or guest program has
ended. See [ADR-0060](adr/0060-stops-wait-for-windows-servicing.md),
[ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md) and
[ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md) before changing timeout or shutdown behavior.

## Persistence and recovery

The daemon manages versioned machine bundles under the person's Application Support directory, and in a library on
any other APFS volume, which it finds by a bookmark and lists offline while the volume is not attached
([ADR-0159](adr/0159-machine-libraries-on-any-volume.md)). `MachineConfiguration`
becomes the `VirtualMachineSpec` sent to a worker. The worker writes the files belonging to the live machine, including
disks, firmware state, logs and saved memory. Configuration writes replace complete files, and loading refuses newer
formats that this build cannot safely rewrite. A machine clone receives a new identity; a copied bundle preserves its
existing one ([ADR-0014](adr/0014-machine-bundles.md), [ADR-0033](adr/0033-clones-and-runs.md)). A template is a
stopped library machine that the supervisor keeps from starting and changing; new machines are its clones, which APFS
keeps apart from its data from their first write. The guard lives in the use cases that start and change machines, not
in file permissions ([ADR-0161](adr/0161-templates-for-new-machines.md)). A run or a clone that names no machine takes
the template for agents, which a creation of the catalog's `agent-linux` makes and seals in one boot of its own; a job
makes it when there is none ([ADR-0162](adr/0162-template-for-agents.md)).

Snapshots and suspension preserve related state together: disks, firmware, TPM state and, when supported, memory.
Reverting or resuming must preserve their compatibility rather than treating a disk file as the whole machine. APFS
cloning reduces copy cost, while listing storage must avoid opening or locking a disk in use by
Virtualization.framework. Sparse image writers explicitly punch unwritten gaps because APFS can otherwise allocate zeros
for small gaps ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md),
[ADR-0064](adr/0064-hypervisor-memory-and-suspend.md), [ADR-0079](adr/0079-snapshots-and-machine-settings.md),
[ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)). `MacOSUpdates` saves a running macOS
machine while Software Update in it offers an update that restarts it, and its Update macOS… job saves the machine
before it has softwareupdate install, never after a failed save; both read the guest only through the agent. The
machine's record keeps the save that goes back to the version before, which retention spares
([ADR-0133](adr/0133-macos-snapshots-before-os-updates.md)). A Windows machine's firmware update, the person's job,
saves the stopped machine with its `firmware.fd`, has the agent suspend BitLocker for one start through a worker
request no client sends, swaps `firmware.fd` alone and boots once more to resume it; the variable store stays
Windows' ([ADR-0172](adr/0172-firmware-updates-between-bitlocker-suspend-and-resume.md)).

Worker locks prevent another process from changing a running bundle. After a daemon restart, same-build workers rejoin
with their assignment and current state. A shared network may need replacement, so guest addresses can change. Jobs and
handles in flight do not all survive a daemon restart, though recorded downloads can resume. Updating the app uses a
separate cross-build transition and can restore machines that were stopped for the update
([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md), [ADR-0031](adr/0031-long-operations-run-as-jobs.md),
[ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)).

The daemon alone writes the audit trail and recording indexes outside machine bundles. Those records outlive machine
deletion, and shares must not expose them. Guest files copied onto the Mac pass through checked extraction and
quarantine rules; explicitly shared folders have a different trust contract. The daemon keeps, while a machine runs,
a baseline of the files of its writable shares that the Mac runs, and tells what changed at its stop or an agent
session's end ([ADR-0168](adr/0168-writable-shares-report-return-paths.md)). See
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md),
[ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md),
[ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md) and the [file
boundary](threat-model.md#guest-files-and-disks-on-the-mac).

## IPC and public interfaces

Host IPC uses XPC, with `OSMatesContracts` describing requests and replies and `OSMatesXPC` carrying them. Each program
role has its own Mach service and signing requirement. The envelope identifies the build before the receiver decodes the
binary property-list body. A stable bootstrap lets different builds report incompatibility and coordinate updates.
Native attachments carry only the descriptors or network objects allowed by that message
([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md), [ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)).

Application failures cross this boundary as `ServiceError` values; transport failures remain distinguishable from
service refusals. Files selected by a client can be handed over as descriptors, preserving access to the file that was
opened. The receiver checks attachments instead of treating an arbitrary path or descriptor as authority. The [threat
model](threat-model.md) describes caller admission and the untrusted bytes each transport accepts
([ADR-0047](adr/0047-library-window-and-machine-creator.md),
[ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md),
[ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)).

MCP and command-line JSON are public interfaces with their own schemas and compatibility rules. Stdio, local HTTP and
paired-Mac connections reach the same application services, but have different framing and authentication. Keep public
API versioning separate from the private host build check and the guest protocol bootstrap
([ADR-0012](adr/0012-mcp-server.md), [ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md),
[ADR-0150](adr/0150-local-mcp-over-authenticated-http.md), [ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)).

## SDKs and integrations

`sdk/` and `integrations/` hold programs outside OSMates that drive machines through the public command line. They
link no OSMates module, ship apart from the app and rely only on the API that ADR-0130 promises
([ADR-0182](adr/0182-outside-programs-drive-the-command-line.md)).

| Folder | What it is | Reaches OSMates as |
|---|---|---|
| `sdk/python` | The `osmates` package: machines, programs, screenshots and input, drivers for Anthropic's and OpenAI's computer-use tools, an OSWorld provider and a Harbor environment | An agent, with `osmates agent call` |
| `sdk/typescript` | `@osmates/sdk`: the same core and drivers for Node | An agent, with `osmates agent call` |
| `integrations/hermes` | A terminal backend for Hermes Agent that runs each task's commands in a throwaway clone | An agent, through the Python SDK |
| `integrations/vagrant` | `vagrant-osmates`, a Vagrant provider that makes machines as clones of a template | The person, with `osmates` commands and `--json` |

Each call is one `osmates` process. An agent's calls share the session of the program above `osmates`, so `osmatesd`
applies the profile, grants, questions, lease and audit trail as for MCP. Nothing in these folders answers a question.
Each package reaches `osmates` through one transport with a fake beside it, so its tests start no machine;
[Testing](development/testing.md#sdks-and-integrations) gives each suite's command.

## Guest agent

The guest service provides operations that cannot reliably be inferred from a display or virtual device: program
execution, files, network status, clipboard, desktop accessibility and, for the apps-only view, a Windows desktop's
windows and Start menu apps. The worker connects over vsock to a Linux or
macOS guest, on Virtualization.framework's socket device or the engine's own, and over USB serial to Windows on the
engine, avoiding a dependency on guest IP connectivity. A Linux machine's creation chooses its engine, and one table
says what each engine gives it ([ADR-0187](adr/0187-linux-on-the-engine.md)). A FreeBSD machine has no agent: the worker
never connects, and the person reaches it with ssh and its window
([ADR-0207](adr/0207-windows-server-and-freebsd-on-the-engine.md)). Only the bootstrap, which covers framing, greeting and update methods, works across builds. Before serving
normal requests, the worker updates or downgrades the guest agent to the app's exact bundled build, even if the protocol
version matches. The host checks message sizes and reply shapes before accepting guest data
([ADR-0016](adr/0016-guest-agent.md), [ADR-0028](adr/0028-windows-guest-agent.md),
[ADR-0032](adr/0032-agent-protocol-2.md), [ADR-0040](adr/0040-guest-agent-updates-itself.md)).

Privilege inside a guest does not grant access to its interactive desktop. Windows uses session helpers for desktop
programs, the clipboard and accessibility, macOS uses a signed per-user app with accessibility permission that also
holds the pasteboard, starts desktop programs and shows the windows of drag and drop, and Linux uses helpers for the
active graphical session, one for accessibility and one that owns the clipboard
([ADR-0290](adr/0290-images-and-files-on-a-linux-clipboard.md)). Helpers communicate with the privileged guest service over restricted local sockets or pipes;
macOS's daemon passes a desktop program's pipes to its helper over that socket. Preserve both boundaries when adding an
operation: host to guest service, then guest service to user session. A view's capture connection follows the same
rule: the Linux service hands the connection, not root, to `session capture` in an X session or `session screencast`
in a Wayland session, which asks the desktop's ScreenCast portal and reads its PipeWire stream through
`osmates-agent-pipewire` as the user, and reads a text console's framebuffer itself
([ADR-0174](adr/0174-remote-view-and-control.md), [ADR-0246](adr/0246-wayland-screens-through-the-screencast-portal.md),
[ADR-0041](adr/0041-programs-on-the-users-desktop.md), [ADR-0043](adr/0043-shared-folders.md),
[ADR-0045](adr/0045-clipboard.md), [ADR-0058](adr/0058-windows-accessibility-tree.md),
[ADR-0081](adr/0081-macos-accessibility-tree.md),
[ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)).

A Linux machine with 3D acceleration has no framework keyboard or pointer: the Linux service makes a keyboard and an
absolute tablet with uinput, and the worker drives them over an input connection of its own
([ADR-0175](adr/0175-accelerated-linux-input-through-the-agent.md)).

A paired device's files go through the same service, which runs as root or LocalSystem. It opens each folder of a path in
turn as the account, from the account's home folder, and never follows a link out of it
([ADR-0276](adr/0276-terminal-and-files-of-a-machine-on-the-phone.md)).

The agent puts the credential authority in the guest's trust: the local machine's Root store in Windows, the
distribution's anchors in Linux, and in macOS a file that an administrator approves only when the person asks, since a
launch daemon can't change trust settings ([ADR-0160](adr/0160-proxy-credentials.md)).

Guest programs may request selected host actions through the agent, but these are relayed through the worker and checked
by the daemon against the person's grants. They are not a general host command channel. Accessibility trees, program
output and file contents remain guest data even after successful validation. See
[ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md),
[ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md) and the [guest-agent
boundary](threat-model.md#guest-agent-to-the-host) for bounds and failure behavior.

## Networking

The daemon manages named shared and host-only vmnet networks while machines use them. Workers manage the machine's
attachment and traffic. A daemon restart can replace a network, briefly interrupt connectivity and change guest
addresses, so clients use reported addresses rather than assuming one is permanent. Network readiness is a separate
result from successful VM startup: host routes, VPNs and network services can prevent usable connectivity
([ADR-0008](adr/0008-vmnet-network-ownership.md), [ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md),
[ADR-0078](adr/0078-network-start-and-readiness.md), [ADR-0148](adr/0148-named-host-only-and-shared-networks.md)).
A machine on NAT has a vmnet network of its worker's own on either engine. The worker makes it with the tunnel of the
Mac's internet route as its NAT's way out, and makes a new one when that route changes. The daemon does the same for a
shared network that names no interface: its machines leave it, the daemon makes it again on the same subnet, and they
join it under new leases, keeping their addresses. A library network with fixed addresses or a named interface has a
record of its own in the daemon, which it makes the network from.

A VPN Compatible machine's network is a program instead, `osmates-net`, which ends the guest's connections in a TCP/IP
stack of its own and opens them again with the Mac's sockets. It runs in App Sandbox, one for each run, started by the
daemon and connected to the worker alone ([ADR-0300](adr/0300-vpn-compatible-network.md)). With a proxy, it opens each
of those connections through the proxy and gives it the names; the worker's relays and lookups, and the credential
proxy's side to the service, go the same way, and nothing goes around it
([ADR-0301](adr/0301-proxy-per-machine.md)).

The worker enforces egress policy at the frame boundary. Hypervisor.framework runs pass through the filter; a
Virtualization.framework run that starts with a limited policy, or on the VPN Compatible network, uses the filtered
attachment. Its attachment kind stays
fixed for that run. Host-only networking is not itself an egress firewall, and a direct framework run retains macOS's
networking behavior. Filtered runs protect the Mac's loopback addresses and reject the multicast paths described in
[ADR-0086](adr/0086-worker-enforces-network-egress-policy.md) and
[ADR-0153](adr/0153-guest-isolation-from-host-loopback.md). The [threat model](threat-model.md) records the remaining
network exposure.

A Linux guest on NAT or a shared network resolves names through its agent: the agent answers DNS on the guest's
loopback for systemd-resolved, and the worker answers each query through the filter by the run's policy with the
Mac's resolver, so the Mac's VPN and its search domains apply
([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)).

A credential's value exists only in `osmatesd`. The worker hands TLS flows to a granted host to osmatesd's listener on
127.0.0.1, which puts the value in its placeholder's place; the guest, its worker and every reply see only the
placeholder ([ADR-0160](adr/0160-proxy-credentials.md)).

Port forwards are worker listeners on host loopback whose streams pass through the guest agent. They do not require
stable guest addresses or vmnet port-forward rules. SSH can try direct guest connectivity within a budget and fall back
to that transport. Remote MCP listeners belong to the remote helper and use their own authentication; they are distinct
from forwarding a guest port. The guest agent lists the guest's listening ports only when a client asks, and a listed
port opens nothing on the Mac ([ADR-0056](adr/0056-ssh.md),
[ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md),
[ADR-0285](adr/0285-listening-ports-of-a-guest.md),
[ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)).

## Account

The official app's account lives in `osmatesd` alone. `OfficialEdition.account(_:)` returns the private package's
`OSMatesPro.account(_:)`, and `osmatesd` takes that one value as its `EditionSource` and its `AccountService`. A build
without the package gets `UnavailableAccount` beside `BetaEdition` or `FreeEdition`. `AccountContext` hands the package
the `EditionBuild`, a quiet `KeychainSecretStore` for `com.osmates.OSMates.account` behind `ReplaceableSecretStore`,
`SystemHostIdentity` for the machine ID, its folder `~/Library/Application Support/OSMates/Account`, a clock and the
log ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)).

The app runs only the browser step. `AccountModel` asks `osmatesd` for `beginBrowserSignIn`, hands the page and its
`BrowserCallback` to the `WebAuthentication` port, which Platform's `SystemWebAuthentication` serves with an
`ASWebAuthenticationSession`, and passes the address the page answered at to `finishBrowserSignIn` unread. Clients'
`AccountCommandLine` opens `osmates://account/sign-in` at the Mac's screen, or watches `osmatesd`'s device code flow
over SSH. The account's requests cross XPC as `DaemonRequest` cases that only the app and the person's command line may
send; an agent's session reads `edition` alone, and no reply carries a token.

The private package signs in to the TablePro Account at `account.tablepro.app` and reaches OSMates' API at
`api.osmates.com` through one ephemeral `URLSession` and a `/v2` client generated ahead of time, on
swift-openapi-runtime and swift-openapi-urlsession. Its tokens are bound with DPoP to a key each sign-in makes, in the
Secure Enclave where the Mac has one. It verifies each entitlement against the keys it compiles in, judges it at a
clock only the service's times raise, keeps `entitlement.jwt`, `offline.jwt` and `state.json` in its folder, and
refreshes once a day through `NSBackgroundActivityScheduler`. The public code reads only the `Entitlement` it maps and
the `AccountStatus` it reports. The
[threat model](threat-model.md#the-account-service-to-osmatesd) lists its inputs and their checks.

## Security boundaries

The main boundaries are the agent client to the daemon, the guest to its worker, guest files to host storage, and remote
peers to the remote helper. Running each machine in a separate process limits the effect of a crash, but the host
programs are not App Sandbox containers. Code execution in a worker can reach the person's account. Treat device models,
guest replies, image formats and remote protocols as parsers of hostile input, with explicit size, count and time limits
([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md), [threat model](threat-model.md)).

Agent authority combines the session profile, the person's grants and a machine lease. The daemon checks it at the
request boundary and records accepted work in the audit trail. The person can take control through the machine window,
and held input must be released when its caller or lease ends. A tool's presence, an authenticated transport or a valid
guest reply does not replace these checks ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md),
[ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md),
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md),
[ADR-0282](adr/0282-one-yes-for-each-machine.md)).

Shared folders expose only selected host paths and exclude OSMates' own data. Copies from guests are validated and
quarantined before appearing at their destination. Text returned to a model is marked as guest content and bounded
separately from the host's explanation. When adding a new path from guest data to the host, follow its complete route
through parsing, storage and presentation and consult the relevant [trust boundary](threat-model.md#trust-boundaries)
([ADR-0043](adr/0043-shared-folders.md), [ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md),
[ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)).

## Display and input

Both engines expose display capture and input through application ports, but their mechanisms and capabilities differ.
Input coordinates refer to a captured display frame and its epoch so a resize cannot silently retarget a click. The
machine window and agent toolbox share the same machine state and control rules. Virtualization.framework's keyboard and
pointer use separate delivery paths and need a handover delay; its pointing device supports three buttons, so back and
forward are refused ([ADR-0011](adr/0011-display-capture-and-input.md),
[ADR-0074](adr/0074-input-lifetime-and-background-windows.md),
[ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)).

Guest accessibility supplements screenshots and text recognition. It does not make the guest's labels trusted, and a
tree is a bounded observation of a particular desktop session. Common presentation models and interface views keep
machine status and available actions consistent across the library and worker windows. The detailed behavior is in
[ADR-0058](adr/0058-windows-accessibility-tree.md), [ADR-0081](adr/0081-macos-accessibility-tree.md),
[ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md),
[ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md) and
[ADR-0155](adr/0155-library-window-and-shared-engine.md).

## Conventions

Use the [source map](#source-map) to find the composition root, then follow the port into its application use case and
adapter. Read that subsystem's ADRs, including their amendments, before changing its contract. This page provides the
map; wire formats, device registers, storage layouts and failure limits belong in their focused records and source.

[Code conventions](development/conventions.md) explains implementation rules. [Writing docs](development/docs.md) covers
the reference and ADR changes. [Testing](development/testing.md) and [Guest tests](development/guest-tests.md) describe checks
for each kind of change. For a new parser or trust boundary, also update the [threat model](threat-model.md) so its
process, inputs and controls remain discoverable.
