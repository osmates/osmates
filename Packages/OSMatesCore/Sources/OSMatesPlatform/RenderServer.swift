import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Security
import os

// virglrenderer's render server, which runs each Venus context's Vulkan driver, and each Direct3D context's, in a
// process outside the worker, under App Sandbox (ADR-0254). A slot starts it in a container of the slot's own, which
// keeps one machine's caches (ADR-0255).
public struct RenderServer: Equatable, Sendable {
    // virglrenderer's program, which runs as the server and as each context's process, in the sandbox of the slot that
    // started it.
    public var executable: URL
    // Each carries a bundle identifier of its own, which macOS keys a container on.
    public var slots: [URL]
    // The Khronos loader's manifest of the one driver it may load.
    public var driverManifest: URL
    // DXMT, which a Direct3D context's process loads by its name from the server's rpath; nil runs no Direct3D.
    public var direct3D: URL?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    // scripts/build/embed-render-server.sh makes as many.
    public static let slotCount = 16
    // What a slot may hold on disk, its shader caches above all.
    public static let diskLimit: UInt64 = 4 << 30

    public init(executable: URL, slots: [URL], driverManifest: URL, direct3D: URL? = nil) {
        self.executable = executable
        self.slots = slots
        self.driverManifest = driverManifest
        self.direct3D = direct3D
    }

    // The name a Direct3D context's process opens DXMT by.
    public static let direct3DLibrary = "libdxmt-native.dylib"

    // The bundle scripts/build/embed-render-server.sh makes in the worker's Helpers. The server's rpath names its
    // Frameworks, with the loader, the driver and DXMT; one without DXMT runs no Direct3D.
    public static func inBundle(_ bundle: URL) -> RenderServer {
        let contents = bundle.appending(path: "Contents/Helpers/RenderServer.app/Contents")
        let direct3D = contents.appending(path: "Frameworks/\(direct3DLibrary)")
        return RenderServer(
            executable: contents.appending(path: "MacOS/virgl_render_server"),
            slots: (1...slotCount).map { contents.appending(path: "MacOS/slot-\($0)") },
            driverManifest: contents.appending(path: "Resources/kosmickrisp_icd.json"),
            direct3D: FileManager.default.fileExists(atPath: direct3D.path) ? direct3D : nil)
    }

    // Nothing of the caller's: the one driver, no layers, and the program of the contexts' processes. The loader and
    // DXMT look for their settings in the bundle, as a context can write where they would look in the container; and
    // DXMT keeps no log file there. `key` signs the pipeline caches Venus gives programs; without it they start empty.
    private func environment(key: String?) -> [String: String] {
        let bundle = driverManifest.deletingLastPathComponent()
        var environment = [
            "VK_DRIVER_FILES": driverManifest.path, "VK_LOADER_LAYERS_DISABLE": "~all~",
            "XDG_CONFIG_HOME": bundle.path, "XDG_DATA_HOME": bundle.path,
            "DXMT_CONFIG_FILE": bundle.appending(path: "dxmt.conf").path, "DXMT_LOG_PATH": "none",
            "RENDER_SERVER_EXEC_PATH": executable.path,
        ]
        environment["VKR_PIPELINE_CACHE_KEY"] = key
        return environment
    }

    // macOS confines each program by its own signature, and starts one without the entitlement unconfined.
    public var isConfined: Bool {
        Self.claims(executable, ["com.apple.security.app-sandbox", "com.apple.security.inherit"])
            && slots.allSatisfy { Self.claims($0, ["com.apple.security.app-sandbox"]) }
    }

    private static func claims(_ program: URL, _ entitlements: [String]) -> Bool {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let claimed = (information as? [CFString: Any])?[kSecCodeInfoEntitlementsDict] as? [String: Any]
        else { return false }
        return entitlements.allSatisfy { claimed[$0] as? Bool == true }
    }

    // In a process group of its own, which its contexts' processes start in.
    public func launch(slot: Int = 0, key: String? = nil, diskLimit: UInt64 = diskLimit) throws -> LaunchedRenderServer
    {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw RenderServerError.socket(errno) }
        for end in pair {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }
        let socket = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        defer { close(pair[1]) }
        let pid = try spawn(
            slots[slot], ["--socket-fd", String(pair[1]), "--disk-limit", String(diskLimit)], key: key,
            inheriting: pair[1])
        // Before anything reaps it: its number is no other process's yet.
        let startedAt = ProcessStart.of(pid) ?? 0
        Self.reap(pid)
        Self.logger.notice(
            "The render server of slot \(slot + 1, privacy: .public) runs as process \(pid, privacy: .public)")
        return LaunchedRenderServer(
            identifier: RenderServerIdentifier(process: pid, startedAt: startedAt), socket: socket)
    }

    // Removes what the slot's container holds, from inside its sandbox, as no other program may enter it.
    public func empty(slot: Int, within timeout: Duration = .seconds(60)) throws {
        let pid = try spawn(slots[slot], ["--empty"], key: nil, inheriting: nil)
        let deadline = ContinuousClock.now + timeout
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            guard ContinuousClock.now < deadline else {
                kill(pid, SIGKILL)
                waitpid(pid, &status, 0)
                throw RenderServerError.notEmptied(slot + 1, "it took over \(timeout)")
            }
            usleep(10000)
        }
        guard status == 0 else { throw RenderServerError.notEmptied(slot + 1, Self.describe(status)) }
    }

    private func spawn(_ program: URL, _ arguments: [String], key: String?, inheriting socket: Int32?) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The server logs to the system log; only its socket goes across.
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        if let socket {
            posix_spawn_file_actions_addinherit_np(&actions, socket)
        }
        posix_spawn_file_actions_addchdir(&actions, "/")
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        var noSignal = sigset_t()
        sigemptyset(&noSignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)
        let environment = environment(key: key).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let result = withCStrings([program.path] + arguments) { argv in
            withCStrings(environment) { envp in
                posix_spawn(&pid, program.path, &actions, &attributes, argv, envp)
            }
        }
        guard result == 0 else { throw RenderServerError.spawn(result) }
        return pid
    }

    // The source keeps itself until the server exits; one that exited before the source was there is reaped at once.
    private static func reap(_ server: pid_t) {
        let exits = DispatchSource.makeProcessSource(
            identifier: server, eventMask: .exit, queue: .global(qos: .utility))
        let reap = { @Sendable in
            var status: Int32 = 0
            guard waitpid(server, &status, WNOHANG) == server else { return }
            exits.cancel()
            logger.notice("Render server \(server, privacy: .public) exited, \(describe(status), privacy: .public)")
        }
        exits.setEventHandler(handler: reap)
        exits.activate()
        reap()
    }

    static func describe(_ status: Int32) -> String {
        let signal = status & 0x7F
        return signal == 0 ? "status \((status >> 8) & 0xFF)" : "signal \(signal)"
    }
}

public enum RenderServerError: Error, CustomStringConvertible {
    case socket(Int32)
    case spawn(Int32)
    case unconfined
    case notEmptied(Int, String)
    case noSlot

    public var description: String {
        switch self {
        case .socket(let code): "no socket for the render server: \(String(cString: strerror(code)))"
        case .spawn(let code): "the render server did not start: \(String(cString: strerror(code)))"
        case .unconfined: "the render server is not signed for App Sandbox"
        case .notEmptied(let slot, let why): "the render server's slot \(slot) was not emptied: \(why)"
        case .noSlot: "every slot of the render server runs another machine's"
        }
    }
}

// osmatesd's: macOS gives a program the privacy grants of the one that starts it, and osmatesd asks for none where the
// worker asks for Accessibility (ADR-0254). It gives each machine a slot of its own (ADR-0255).
public struct BundledRenderServerLauncher: RenderServerLauncher {
    private let server: RenderServer
    private let slots: RenderServerSlots

    public init(workerApplication: URL, slots file: URL) {
        server = RenderServer.inBundle(workerApplication)
        slots = RenderServerSlots(file: file, count: server.slots.count)
    }

    public func launch(for machine: VirtualMachineID) throws -> LaunchedRenderServer {
        guard server.isConfined else { throw RenderServerError.unconfined }
        return try slots.launch(
            for: machine, isRunning: Self.isRunning, empty: { try server.empty(slot: $0) },
            start: { try server.launch(slot: $0, key: $1) })
    }

    public func discardCaches(of machine: VirtualMachineID, deleted: Bool) {
        slots.discard(machine, deleted: deleted, isRunning: Self.isRunning, empty: { try server.empty(slot: $0) })
    }

    // The first start of a bundle identifier makes its container, which a machine's 3D would wait a second or more for:
    // osmatesd starts the slot the next new machine gets, and lets it go.
    public func prepare() {
        guard server.isConfined, let slot = slots.next(isRunning: Self.isRunning) else { return }
        _ = try? server.launch(slot: slot)
    }

    // By their programs' names: the group's number may be another program's once the server ended, and an update moves
    // the bundle of one that runs.
    public func end(_ launched: RenderServerIdentifier) {
        let group = ProcessStart.group(launched.process)
        if let leader = group[launched.process], leader != launched.startedAt { return }
        let programs = ([server.executable] + server.slots).map(\.lastPathComponent)
        for process in group.keys where programs.contains(Self.name(of: process)) {
            kill(process, SIGKILL)
        }
    }

    private static func isRunning(_ server: RenderServerIdentifier) -> Bool {
        ProcessStart.isRunning(server.process, startedAt: server.startedAt)
    }

    private static func name(of process: pid_t) -> String {
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN))
        let length = proc_name(process, &name, UInt32(name.count))
        return String(decoding: name.prefix(Int(max(length, 0))).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

// The strings as a NULL-terminated array of C strings for the length of `body`.
private func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
    let pointers = strings.map { strdup($0) } + [nil]
    defer {
        for pointer in pointers {
            free(pointer)
        }
    }
    return body(pointers)
}
