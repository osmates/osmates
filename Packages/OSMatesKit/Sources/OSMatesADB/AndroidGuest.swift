import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// An Android machine's guest channel: adbd itself, with nothing of OSMates inside. Everything runs as adb's shell
// user, never as root.
public final class AndroidGuest: GuestAgent, GuestAgentUpdater {
    // adbd's own port, on vsock as on TCP.
    public static let port: UInt32 = 5555
    static let maximumProcesses = 64

    let connection: ADBConnection
    let shell: AndroidShell
    let dumps = Turnstile(1)
    let refs = Mutex(ElementRefs())
    // The display's own size, which holds for the run; nil until asked for.
    private let panelSize = Mutex<(width: Int, height: Int)?>(nil)
    private let deadline: GuestDeadline
    private let replyTimeout: Duration
    private let processes = Mutex<[String: AndroidProcess]>([:])
    private let tunnels = Mutex<[String: AndroidTunnel]>([:])

    private init(connection: ADBConnection, deadline: GuestDeadline, replyTimeout: Duration) {
        self.connection = connection
        self.deadline = deadline
        self.replyTimeout = replyTimeout
        shell = AndroidShell(connection: connection, deadline: deadline, replyTimeout: replyTimeout)
    }

    deinit {
        connection.close()
    }

    public static func connect(
        over handle: FileHandle, replyTimeout: Duration = .seconds(30),
        timeZone: TimeZone = .current, frozenTime: @escaping @Sendable () -> Duration = { .zero },
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> GuestAgentConnection {
        let deadline = GuestDeadline(clock: clock, frozenTime: frozenTime)
        let connection = try await ADBConnection.connect(over: handle, within: replyTimeout, on: deadline)
        let guest = AndroidGuest(connection: connection, deadline: deadline, replyTimeout: replyTimeout)
        let identity = try await guest.identity()
        let shell = guest.shell
        // A failure leaves no note in the guest, so the next connection tries again.
        Task { try? await shell.succeed(Self.firstStart(in: timeZone), within: .seconds(900)) }
        return GuestAgentConnection(identity: identity, agent: guest, updater: guest)
    }

    // Without a phone network Android stays in GMT, so it takes the Mac's time zone. The machine has no Bluetooth
    // controller, and Android's app for it crashes every 25 s while Bluetooth is on. Done once: Android keeps the note
    // with its settings, so a person can change both.
    static func firstStart(in timeZone: TimeZone) -> String {
        """
        until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 2; done
        [ "$(settings get global osmates_first_start)" = null ] || exit 0
        cmd alarm set-timezone '\(timeZone.identifier)'
        cmd bluetooth_manager disable && settings put global osmates_first_start 1
        """
    }

    private func identity() async throws -> GuestAgentIdentity {
        try await answer(to: "getprop ro.build.version.release && getprop ro.build.fingerprint && uname -m") {
            try AndroidAnswers.identity($0)
        }
    }

    // What a script writes, where an answer that isn't one closes the connection.
    private func answer<Answer>(
        to script: String, limit: Int = AndroidShell.maximumOutput, within timeout: Duration? = nil,
        _ read: (Data) throws -> Answer
    ) async throws -> Answer {
        let output = try await shell.succeed(script, limit: limit, within: timeout)
        do {
            return try read(output)
        } catch let error as ADBProtocolError {
            throw connection.violation(error.words)
        }
    }

    private static func unavailable(_ what: String) -> ServiceError {
        .guestFeatureUnavailable(FailureReason("\(what) in an Android guest"))
    }

    public var isConnected: Bool { connection.isConnected }
    public var lastHeard: SuspendingClock.Instant? { connection.lastHeard }

    // MARK: - Updates

    public func send(_ package: GuestAgentPackage) async throws {
        throw Self.unavailable("there is no agent to update")
    }

    public func apply(_ package: GuestAgentPackage) async throws {
        throw Self.unavailable("there is no agent to update")
    }

    public func close() {
        connection.close()
    }

    // MARK: - Programs

    public func startProcess(_ request: GuestProcessRequest, id: String, again: Bool) async throws
        -> GuestProcessStart
    {
        let process = try processes.withLock { processes -> AndroidProcess in
            if let known = processes[id] { return known }
            guard !again else { throw Self.noProcess(id) }
            if processes.count >= Self.maximumProcesses {
                let kept = SuspendingClock.now - GuestProcessLimits.keptUnasked
                processes = processes.filter { $0.value.isRunning || $0.value.lastAsked > kept }
            }
            guard processes.count < Self.maximumProcesses else {
                throw ServiceError.guestAgentBusy("\(Self.maximumProcesses) programs are kept already.")
            }
            let process = try AndroidProcess(request, id: id, on: shell)
            processes[id] = process
            return process
        }
        do {
            return try await process.started()
        } catch let error as ServiceError {
            _ = processes.withLock { $0.removeValue(forKey: id) }
            throw error
        }
    }

    private static func noProcess(_ id: String) -> ServiceError {
        .noSuchGuestProcess("Android runs no program \(id): one ends with the connection that started it.")
    }

    private func process(_ id: String) throws -> AndroidProcess {
        guard let process = processes.withLock({ $0[id] }) else { throw Self.noProcess(id) }
        return process
    }

    public func writeInput(
        _ data: Data, at offset: UInt64, closing: Bool, to process: String, waiting wait: Duration
    ) async throws -> UInt64 {
        try await self.process(process).write(data, at: offset, closing: closing, waiting: wait)
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        try await self.process(process).read(stream, at: offset, length: length, waiting: wait)
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        try await self.process(process).wait(upTo: wait)
    }

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        try await self.process(process).signal(signal)
    }

    public func releaseProcess(_ process: String) async throws {
        guard let released = processes.withLock({ $0.removeValue(forKey: process) }) else {
            throw Self.noProcess(process)
        }
        await released.release()
    }

    // MARK: - Files

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try GuestFile.validateRead(path: path, length: length)
        let data = try await shell.succeed(
            "dd \(Self.quoted("if=", path)) bs=65536 iflag=skip_bytes,count_bytes skip=\(offset) count=\(length) status=none",
            limit: length)
        return GuestFileChunk(data: data, isEnd: data.count < length)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        try chunk.validate()
        guard chunk.owner == nil || chunk.owner == "shell" else {
            throw Self.unavailable("files belong to the shell user")
        }
        let path = ADBShellReader.quoted(chunk.path)
        var script = ""
        if chunk.truncates {
            // The other chunks open the file again, so its owner keeps the right to write; shared storage has no modes.
            let mode = String((chunk.mode ?? 0o644) | 0o200, radix: 8)
            script = ": > \(path) || exit 1\nchmod \(mode) \(path) 2>/dev/null\n"
        }
        script +=
            "dd \(Self.quoted("of=", chunk.path)) bs=65536 conv=notrunc oflag=seek_bytes seek=\(chunk.offset) status=none"
        _ = try await shell.succeed(script, input: chunk.data)
    }

    private static func quoted(_ option: String, _ path: String) -> String {
        ADBShellReader.quoted(option + path)
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try GuestFile.validate(path: path)
        guard path.utf8.count <= 1024 else { throw GuestRequestError.invalidPath(path) }
        let connection = connection
        return try await deadline.within(
            replyTimeout, orThrow: .guestRequestFailed("Android didn't answer within \(replyTimeout).")
        ) {
            do {
                let sync = ADBSync(
                    stream: try await connection.open("sync:"),
                    hasVersion2: connection.banner?.features.contains("stat_v2") == true)
                do {
                    return try await Self.status(sync.stat(path, followsLinks: true))
                } catch ADBSync.Failure.system(let number) {
                    // A link that leads nowhere is described itself.
                    if let link = try? await sync.stat(path, followsLinks: false), Self.status(link).kind == .symlink {
                        return Self.status(link)
                    }
                    throw ServiceError.guestRequestFailed(
                        "cannot read \(GuestText.escaped(path)): \(Self.systemError(number))")
                }
            } catch let error as ADBProtocolError {
                throw connection.violation(error.words)
            } catch is ADBStreamError {
                throw ServiceError.guestRequestFailed("Android's adbd ended the request for a file's status.")
            }
        }
    }

    private static func status(_ stat: ADBSync.Stat) -> GuestFileStatus {
        let kind: GuestFileKind =
            switch stat.mode & 0o170000 {
            case 0o100000: .file
            case 0o040000: .directory
            case 0o120000: .symlink
            default: .other
            }
        return GuestFileStatus(kind: kind, size: stat.size)
    }

    // Linux and macOS number the errors a path meets alike, but for these.
    private static func systemError(_ number: UInt32) -> String {
        switch number {
        case 36: String(cString: strerror(ENAMETOOLONG))
        case 40: String(cString: strerror(ELOOP))
        case 1...34 where number != 11: String(cString: strerror(Int32(number)))
        default: "error \(number)"
        }
    }

    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        try GuestFile.validate(path: path)
        let quoted = ADBShellReader.quoted(path)
        let missing = ADBShellReader.quoted("\(path) is not a regular file")
        return try await answer(
            to:
                "[ -f \(quoted) ] || { echo \(missing) >&2; exit 1; }\nstat -L -c %s \(quoted) && sha256sum < \(quoted)",
            within: GuestRequest.digestDeadline
        ) { try AndroidAnswers.digest($0) }
    }

    public func flushDisks() async throws {
        _ = try await shell.succeed("sync")
    }

    // MARK: - The guest

    // The alarm service sets it for a caller with SET_TIME, which the shell has; date asks the kernel, which refuses.
    public func setClock(to date: Date) async throws {
        let milliseconds = date.timeIntervalSince1970 * 1000
        guard (0..<4e12).contains(milliseconds) else {
            throw ServiceError.invalidGuestRequest("Android's clock can't show \(date).")
        }
        _ = try await shell.succeed("cmd alarm set-time \(Int64(milliseconds))")
    }

    // Through Android's own shutdown: `reboot -p` goes to init and loses settings written just before.
    // Android refuses it until it has started, longer than the runner waits for a yes, so a process there waits instead.
    public func powerOff() async throws {
        do {
            _ = try await shell.succeed(
                """
                [ "$(getprop sys.boot_completed)" = 1 ] && exec svc power shutdown
                setsid sh -c 'until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 1; done; svc power shutdown' \
                    </dev/null >/dev/null 2>&1 &
                """)
        } catch  where !connection.isConnected {
            // It went down before the command said so.
        }
    }

    public func info() async throws -> GuestInfo {
        try await answer(
            to:
                "uname -n && getprop ro.build.version.release && uname -r && date +%s.%N && ip -o addr show scope global"
        ) { try AndroidAnswers.info($0) }
    }

    // Its console tells of changes alone, so a screen that starts turned or comes back from a suspend is asked for.
    public func screenTurn() async throws -> ScreenTurn {
        try await answer(
            to: """
                until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 1; done
                dumpsys window displays | grep -o -m1 'mCurrentRotation=ROTATION_[0-9]*'
                """, within: .seconds(900)
        ) { try AndroidAnswers.screenTurn($0) }
    }

    func panel(within timeout: Duration) async throws -> (width: Int, height: Int) {
        if let known = panelSize.withLock(\.self) { return known }
        let size = try await answer(to: "wm size", within: timeout) { try AndroidAnswers.panel($0) }
        panelSize.withLock { $0 = size }
        return size
    }

    public func listeningPorts() async throws -> ListeningPorts {
        try await answer(to: "cat /proc/net/tcp /proc/net/tcp6", limit: 4 << 20) { AndroidAnswers.listeningPorts($0) }
    }

    // No tool names Android's name servers or asks one, so ping has Android's resolver look a name up. ping's own answer
    // isn't awaited: a firewall may drop it.
    public func checkNetwork(_ targets: [String], lookup: Bool, timeout: Duration) async throws -> NetworkCheck {
        let hosts = try targets.map { target -> (address: IPv4Address, port: UInt16) in
            let parts = target.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let address = IPv4Address(String(parts[0])), let port = UInt16(parts[1]), port > 0
            else { throw ServiceError.invalidGuestRequest("\(target) is not an IPv4 address and a port.") }
            return (address, port)
        }
        let seconds = max(1, Int(timeout.components.seconds))
        let connects = hosts.enumerated().map { "connect \($0) \($1.address) \($1.port) &" }
        let script = """
            connect() { e=$(nc -z -w \(seconds) "$2" "$3" 2>&1 </dev/null) && e=connected; echo "$1 $e"; }
            \(connects.joined(separator: "\n"))
            \(lookup ? "timeout \(seconds) ping -c 1 -w 1 a.root-servers.net 2>/dev/null | grep '^PING ' &" : "")
            wait
            """
        return AndroidAnswers.networkCheck(
            try await shell.succeed(script, within: .seconds(seconds + 5)), targets: targets, lookup: lookup)
    }

    public func sessionState() async throws -> GuestSessionState {
        try await sessionState(within: replyTimeout)
    }

    public func sessionState(within timeout: Duration) async throws -> GuestSessionState {
        let booted = try await shell.succeed("getprop sys.boot_completed", within: timeout) == Data("1\n".utf8)
        return GuestSessionState(isGraphical: true, user: booted ? "Owner" : nil)
    }

    // MARK: - Tunnels

    public func openTunnel(_ request: GuestTunnelRequest) async throws -> IPAddress {
        guard GuestTunnelRequest.isID(request.id) else {
            throw ServiceError.invalidGuestRequest("\(request.id.debugDescription) is not a tunnel's id.")
        }
        let localhost = IPAddress.ipv4(IPv4Address(0x7F00_0001))
        if tunnels.withLock({ $0[request.id] != nil }) { return localhost }
        guard !request.again else { throw Self.noTunnel(request.id) }
        guard request.transport == .tcp else { throw Self.unavailable("adb carries no UDP") }
        guard request.target == .localhost || request.target == .address(localhost) else {
            throw ServiceError.guestConnectFailed(
                .notThisGuest, "Android's adbd connects to the guest's localhost alone")
        }
        let connection = connection
        do {
            let stream = try await deadline.within(
                request.timeout, orThrow: .guestConnectFailed(.timedOut, "nothing answered in \(request.timeout)")
            ) {
                try await connection.open("tcp:\(request.port)")
            }
            tunnels.withLock { $0[request.id] = AndroidTunnel(stream, clock: deadline.clock) }
            return localhost
        } catch ADBStreamError.refused {
            throw ServiceError.guestConnectFailed(.refused, "nothing in the guest listens on port \(request.port)")
        }
    }

    private static func noTunnel(_ id: String) -> ServiceError {
        .noSuchGuestTunnel("Android holds no tunnel \(id).")
    }

    private func tunnel(_ id: String) throws -> AndroidTunnel {
        guard let tunnel = tunnels.withLock({ $0[id] }) else { throw Self.noTunnel(id) }
        return tunnel
    }

    public func sendTunnel(_ data: Data, at offset: UInt64, closing: Bool, to tunnel: String) async throws
        -> GuestTunnelTaken
    {
        try self.tunnel(tunnel).send(data, at: offset, closing: closing)
    }

    public func readTunnel(
        _ tunnel: String, _ transport: ForwardTransport, at offset: UInt64, length: Int, waiting wait: Duration,
        room: Bool
    ) async throws -> GuestTunnelChunk {
        try await self.tunnel(tunnel).read(at: offset, length: length, waiting: wait, room: room)
    }

    public func closeTunnel(_ tunnel: String, reset: Bool) async throws {
        tunnels.withLock { $0.removeValue(forKey: tunnel) }?.close()
    }
}

// MARK: - What Android has no way for

extension AndroidGuest {
    public func homeFiles(_ request: HomeFileRequest) async throws -> HomeFileReply {
        throw Self.unavailable("there is no home folder")
    }

    public func folders(_ request: GuestFolderRequest) async throws -> GuestFolderReply {
        throw Self.unavailable("folders can't be listed or changed this way")
    }

    public func loginFocus(waiting wait: Duration) async throws -> LoginFocus {
        throw Self.unavailable("there is no login window")
    }

    public func watchClipboard(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState {
        throw Self.unavailable("the clipboard isn't shared")
    }

    public func readClipboard(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent {
        throw Self.unavailable("the clipboard isn't shared")
    }

    public func setClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws
        -> UInt64
    {
        throw Self.unavailable("the clipboard isn't shared")
    }

    public func setDisplay(_ display: DisplaySpec, on index: Int, mayShowAnotherSize: Bool) async throws
        -> GuestDisplayState
    {
        throw Self.unavailable("the display keeps its size")
    }

    public func displayLayout() async throws -> DesktopLayout {
        throw Self.unavailable("there is no desktop to arrange displays on")
    }

    public func watchDisplayLayout(after generation: UInt64?, waiting wait: Duration) async throws -> DesktopLayout {
        throw Self.unavailable("there is no desktop to arrange displays on")
    }

    public func arrangeDisplays(_ places: [DesktopPlace], primary: Int?, units: DesktopLayout.Units) async throws
        -> DesktopLayout
    {
        throw Self.unavailable("there is no desktop to arrange displays on")
    }

    public func dropFiles(_ paths: [String], at point: DisplayPoint) async throws -> DropEffect {
        throw Self.unavailable("files can't be dropped on the screen")
    }

    public func takeDraggedFiles(at point: DisplayPoint) async throws -> [GuestDraggedFile] {
        throw Self.unavailable("files can't be dragged off the screen")
    }

    public func dragWindowReady() async throws {
        throw Self.unavailable("files can't be dragged")
    }

    public func mountShares(generation: String, names: [String], force: Bool) async throws -> ShareMount {
        throw Self.unavailable("shared folders can't be mounted")
    }

    public func replayShareChanges(_ items: [ShareReplay]) async throws -> ShareReplayResult {
        throw Self.unavailable("shared folders can't be mounted")
    }

    public func growDisk(to size: UInt64) async throws -> GuestDiskGrowth {
        throw Self.unavailable("the disk's partitions aren't grown from outside")
    }

    public func usbControllers() async throws -> [GuestUSBController] {
        throw Self.unavailable("the USB controllers can't be read")
    }

    public func keyboardLayout() async throws -> GuestKeyboardLayout {
        throw Self.unavailable("the keyboard layout can't be read")
    }

    public func registerRosetta(again: Bool) async throws -> Bool {
        throw Self.unavailable("Rosetta can't be registered")
    }

    public func nextHostCall(waiting wait: Duration) async throws -> GuestHostCall? {
        throw Self.unavailable("no program asks OSMates")
    }

    public func answerHostCall(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        throw Self.unavailable("no program asks OSMates")
    }

    public func sendNotice(_ notice: GuestNotice) async throws {
        throw Self.unavailable("no program asks OSMates")
    }

    public func locale() async throws -> GuestLocaleState {
        throw Self.unavailable("the locale isn't set from the Mac")
    }

    public func setLocale(_ locale: MacOSLocale) async throws -> GuestLocaleSetting {
        throw Self.unavailable("the locale isn't set from the Mac")
    }

    public func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        throw Self.unavailable("the shell user can't change what the system trusts")
    }

    public func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        throw Self.unavailable("there is no BitLocker")
    }

    public func deviceDrivers(matching id: String) async throws -> [GuestDeviceDriver] {
        throw Self.unavailable("there are no Windows drivers")
    }

    public func installDriver(_ inf: String, on id: String) async throws -> Bool {
        throw Self.unavailable("there are no Windows drivers")
    }

    public func stopDevices(matching id: String) async throws -> [String] {
        throw Self.unavailable("there are no Windows drivers")
    }

    public func startDevices(matching id: String) async throws -> [String] {
        throw Self.unavailable("there are no Windows drivers")
    }
}
