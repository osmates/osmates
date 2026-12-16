import Darwin
import Foundation
import Metal
import OSMatesApplication
import OSMatesPlatform
import os

public typealias RenderServerLaunch = @Sendable (RenderServer) throws -> LaunchedRenderServer

extension RenderServer {
    // Why Venus and Direct3D cannot run on this Mac from these files, or nil when they can.
    public func unavailability(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) -> String? {
        for program in [executable] + slots
        where !FileManager.default.isExecutableFile(atPath: program.path) {
            return "the render server is missing"
        }
        guard FileManager.default.fileExists(atPath: driverManifest.path) else { return "the Vulkan driver is missing" }
        guard isConfined else { return RenderServerError.unconfined.description }
        // KosmicKrisp draws with Metal 4.
        guard let device, device.supportsFamily(.metal4) else { return "the Mac's GPU has no Metal 4" }
        return nil
    }
}

// The render server and its contexts' processes in a process group of their own, which `stop` ends.
public final class RenderServerProcess: @unchecked Sendable {
    private enum Phase {
        case running
        case ended
        // The worker ends it: the end of its sockets or `stop` is no end of its own.
        case stopping
        case stopped
    }

    public var pid: pid_t { server.process }
    private let server: RenderServerIdentifier
    private let phase = OSAllocatedUnfairLock(initialState: Phase.running)
    private let exits: any DispatchSourceProcess
    // The contexts' processes and when each started.
    private let contexts = OSAllocatedUnfairLock(initialState: [pid_t: Int64]())
    private let contextWatch: ContextWatch
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    // Its contexts together hold `contextMemory` bytes and `contextFiles` open files at most.
    public init(
        _ server: RenderServerIdentifier, contextMemory: UInt64 = RenderServer.contextMemory(guest: 0),
        contextFiles: Int = RenderServer.contextFiles
    ) {
        self.server = server
        contextWatch = ContextWatch(memory: contextMemory, files: contextFiles)
        exits = DispatchSource.makeProcessSource(
            identifier: server.process, eventMask: .exit, queue: .global(qos: .utility))
        exits.setEventHandler { [weak self] in self?.look(hasExited: true) }
        exits.activate()
        look()
    }

    deinit {
        stop()
    }

    private func look(hasExited: Bool = false) {
        let ended = phase.withLock { phase in
            guard case .running = phase, hasExited || !isRunning else { return false }
            phase = .ended
            return true
        }
        guard ended else { return }
        exits.cancel()
        Self.logger.error("The render server ended by itself; Venus stops until a restart")
    }

    private var isRunning: Bool { ProcessStart.isRunning(server.process, startedAt: server.startedAt) }

    // Readers look at the process themselves: the exit source's utility queue may not have run yet on a busy Mac.
    public var hasEnded: Bool {
        look()
        return phase.withLock { phase in
            if case .running = phase { return false }
            return true
        }
    }

    // Before anyone stopped it.
    public var endedByItself: Bool {
        look()
        return phase.withLock { phase in
            if case .ended = phase { return true }
            return false
        }
    }

    // Before the renderer closes its sockets: the server's exit after that is the stop's.
    public func willStop() {
        look()
        phase.withLock { phase in
            if case .running = phase { phase = .stopping }
        }
        exits.cancel()
    }

    // After each context's creation, before its process reads a command: one a guest takes over could leave the group and
    // end the server, and `stop` still ends it. False once the server ended, when its group's number may be another's.
    func holdContexts() -> Bool {
        let group = ProcessStart.group(pid)
        guard !hasEnded else { return false }
        contexts.withLock { held in
            held = held.filter(Self.isRunning)
            held.merge(group.filter { $0.key != pid }) { $1 }
        }
        // `stop` on another thread may have let go of the others meanwhile.
        guard !hasEnded else {
            endContexts()
            return false
        }
        contextWatch.start { [weak self] in self?.runningContexts() ?? [:] }
        return true
    }

    var contextProcesses: [pid_t] {
        contexts.withLock { Array($0.keys) }
    }

    private func runningContexts() -> [pid_t: Int64] {
        contexts.withLock { held in
            held = held.filter(Self.isRunning)
            return held
        }
    }

    static func isRunning(_ process: pid_t, started: Int64) -> Bool {
        ProcessStart.isRunning(process, startedAt: started)
    }

    // The group's number may be another's once the server ended.
    public func stop() {
        phase.withLock { $0 = .stopped }
        exits.cancel()
        if isRunning {
            killpg(pid, SIGKILL)
        }
        endContexts()
    }

    private func endContexts() {
        let held = contexts.withLock { contexts in
            defer { contexts = [:] }
            return contexts
        }
        for (context, start) in held where Self.isRunning(context, started: start) {
            kill(context, SIGKILL)
        }
    }
}
