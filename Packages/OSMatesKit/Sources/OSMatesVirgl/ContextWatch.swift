import CVirgl
import Darwin
import Foundation
import Metal
import OSMatesPlatform
import os

// Ends the context that holds the most when a machine's together hold more of the Mac's memory, or more open files, than
// they may. The worker watches, as App Sandbox refuses the render server its own contexts' footprints (ADR-0254). A
// context's size is its footprint and the shared memory made for it that anyone still has, as a footprint leaves out
// what only the GPU touched.
final class ContextWatch: @unchecked Sendable {
    // What eight threads of one process that only touch new pages take in a second on an M4 Pro. The next reading comes
    // before the contexts could pass the limit at that rate.
    private static let fastestGrowth = Double(50 << 30)
    private static let readings = 0.01...0.25
    private static let loggedEnds = 20
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    private let limit: UInt64
    private let files: Int
    private let queue = DispatchQueue(label: "com.osmates.gpu.context-watch", qos: .userInitiated)
    // These three on `queue`.
    private var isReading = false
    // Contexts it ended that are still giving their memory back.
    private var ended: [pid_t: Int64] = [:]
    private var ends = 0

    init(memory limit: UInt64, files: Int) {
        self.limit = limit
        self.files = files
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
            end(largest.pid, started: started, because: reason(largest, usage))
            counted.removeAll { $0.pid == largest.pid }
            // The others may have shared memory again at once.
            _ = virgl_renderer_count_context_memory(&counted, UInt32(counted.count))
        }
        let opened = counted.map { (process: $0.pid, files: Self.openFiles(of: $0.pid)) }
        let held = opened.reduce(0) { $0 + $1.files }
        if held > files, let most = opened.max(by: { $0.files < $1.files }), let started = running[most.process] {
            end(
                most.process, started: started,
                because: "it had \(most.files) files open and the machine's contexts \(held), and may have \(files)")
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

    private func end(_ process: pid_t, started: Int64, because reason: @autoclosure () -> String) {
        guard RenderServerProcess.isRunning(process, started: started) else { return }
        kill(process, SIGKILL)
        ended[process] = started
        ends += 1
        guard ends <= Self.loggedEnds else { return }
        let reason = reason()
        Self.logger.error(
            "Ended the graphics context of process \(process, privacy: .public): \(reason, privacy: .public)")
    }

    private func reason(_ context: virgl_renderer_context_memory, _ usage: Usage) -> String {
        """
        it held \(context.own >> 20) MiB and \(context.shared >> 20) MiB of shared memory. The machine's contexts held \
        \(usage.own >> 20) MiB and \(usage.shared >> 20) MiB of shared memory, \(usage.withEnded >> 20) MiB with what \
        ended ones left, and may hold \(limit >> 20) MiB
        """
    }

    static func footprint(of process: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }

    static func openFiles(of process: pid_t) -> Int {
        withUnsafeTemporaryAllocation(of: proc_fdinfo.self, capacity: 8192) { list in
            let size = MemoryLayout<proc_fdinfo>.stride
            let listed = proc_pidinfo(process, PROC_PIDLISTFDS, 0, list.baseAddress, Int32(list.count * size))
            return max(0, Int(listed)) / size
        }
    }
}

extension RenderServer {
    private static let forMacOS: UInt64 = 4 << 30

    // The open files a machine's contexts may have together: a quarter of what macOS allows all programs.
    public static let contextFiles: Int = {
        var most: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.maxfiles", &most, &size, nil, 0) == 0, most > 0 else { return 1 << 14 }
        return Int(most) / 4
    }()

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
