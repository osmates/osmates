import CVirgl
import Darwin
import Foundation
import Metal
import OSMatesPlatform
import os

// Ends the largest of a machine's contexts when together they hold more of the Mac's memory than they may. The worker
// watches, as App Sandbox refuses the render server its own contexts' footprints (ADR-0254). A context's size is its
// footprint and the shared memory made for it that anyone still has, as a footprint leaves out what only the GPU touched.
final class ContextMemoryWatch: @unchecked Sendable {
    // What eight threads of one process that only touch new pages take in a second on an M4 Pro. The next reading comes
    // before the contexts could pass the limit at that rate.
    private static let fastestGrowth = Double(50 << 30)
    private static let readings = 0.01...0.25
    private static let loggedEnds = 20
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    private let limit: UInt64
    private let queue = DispatchQueue(label: "com.osmates.gpu.context-memory", qos: .userInitiated)
    // These three on `queue`.
    private var isReading = false
    // Contexts it ended that are still giving their memory back.
    private var ended: [pid_t: Int64] = [:]
    private var ends = 0

    init(limit: UInt64) {
        self.limit = limit
    }

    // After each context's creation; it reads until none is left. `contexts` gives the processes that still run, with
    // when each started.
    func start(_ contexts: @escaping @Sendable () -> [pid_t: Int64]) {
        queue.async { [self] in
            guard !isReading else { return }
            isReading = true
            read(contexts)
        }
    }

    private func read(_ contexts: @escaping @Sendable () -> [pid_t: Int64]) {
        let running = contexts()
        guard !running.isEmpty else {
            _ = virgl_renderer_count_context_memory(nil, 0)
            isReading = false
            return
        }
        ended = ended.filter { running[$0.key] == $0.value }
        var counted = running.keys.filter { ended[$0] == nil }.compactMap { process in
            Self.footprint(of: process).map { virgl_renderer_context_memory(pid: process, own: $0, shared: 0) }
        }
        let shared = virgl_renderer_count_context_memory(&counted, UInt32(counted.count))
        let usage = Self.usage(counted, shared: shared)
        if usage.held > limit || usage.withEnded > limit + limit / 8,
            let largest = counted.max(by: { $0.own + $0.shared < $1.own + $1.shared }),
            let started = running[largest.pid]
        {
            end(largest, started: started, usage: usage)
            // The others may have shared memory again at once.
            var others = counted.filter { $0.pid != largest.pid }
            _ = virgl_renderer_count_context_memory(&others, UInt32(others.count))
        }
        let room = Double(limit - min(usage.held, limit))
        let wait = min(max(room / Self.fastestGrowth, Self.readings.lowerBound), Self.readings.upperBound)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.read(contexts) }
    }

    struct Usage: Equatable {
        // The running contexts' footprints, and their shared memory.
        var own: UInt64
        var shared: UInt64
        // With what is left of ended contexts that others still have, which may pass the limit by an eighth before a
        // running context ends for it.
        var withEnded: UInt64
        var held: UInt64 { own + shared }
    }

    static func usage(_ contexts: [virgl_renderer_context_memory], shared all: UInt64) -> Usage {
        let own = contexts.reduce(0) { $0 + $1.own }
        let shared = contexts.reduce(0) { $0 + $1.shared }
        return Usage(own: own, shared: shared, withEnded: own + max(all, shared))
    }

    private func end(_ context: virgl_renderer_context_memory, started: Int64, usage: Usage) {
        guard RenderServerProcess.isRunning(context.pid, started: started) else { return }
        kill(context.pid, SIGKILL)
        ended[context.pid] = started
        ends += 1
        guard ends <= Self.loggedEnds else { return }
        Self.logger.error(
            """
            Ended the graphics context of process \(context.pid, privacy: .public), which held \
            \(context.own >> 20, privacy: .public) MiB and \(context.shared >> 20, privacy: .public) MiB of shared \
            memory: the machine's contexts held \(usage.own >> 20, privacy: .public) MiB and \
            \(usage.shared >> 20, privacy: .public) MiB of shared memory, \(usage.withEnded >> 20, privacy: .public) MiB \
            with ended ones', and may hold \(self.limit >> 20, privacy: .public) MiB
            """)
    }

    static func footprint(of process: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }
}

extension RenderServer {
    private static let forMacOS: UInt64 = 4 << 30

    // What a machine's contexts may hold in the Mac's memory together, to stop one that takes it without end: what the
    // guest and macOS leave or half of it, whichever is more, as a few programs that only draw take 2 GiB. Nine tenths
    // of Metal's working set at most, as they can pass the limit by some before one ends.
    public static func contextMemory(
        guest: UInt64, physical: UInt64 = ProcessInfo.processInfo.physicalMemory,
        workingSet: UInt64? = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize
    ) -> UInt64 {
        let (taken, overflow) = guest.addingReportingOverflow(forMacOS)
        let left = overflow || taken > physical ? 0 : physical - taken
        let share = max(left, physical / 2)
        return min(share, workingSet.map { $0 / 10 * 9 } ?? share)
    }
}
