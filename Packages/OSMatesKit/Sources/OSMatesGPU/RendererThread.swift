import Foundation

// One OS thread, as EGL binds a context to its thread. While fences wait it polls when a watched descriptor turns
// readable, and every `pollInterval` for fences no descriptor tells of.
final class RendererThread: Thread, @unchecked Sendable {
    // `condition` guards `jobs`, `isStopping` and `isWoken`; `isWaiting` and `poll` are set before `start`.
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var isStopping = false
    private var isWoken = false
    private let watching = DispatchQueue(label: "com.osmates.gpu.fences", qos: .userInitiated)
    private let pollInterval: TimeInterval
    var isWaiting: () -> Bool = { false }
    var poll: () -> Void = {}

    init(name: String, pollInterval: TimeInterval = 0.001) {
        self.pollInterval = pollInterval
        super.init()
        self.name = name
        // ANGLE compiles the guest's shaders on this thread.
        stackSize = 16 << 20
        qualityOfService = .userInitiated
    }

    func async(_ job: @escaping @Sendable () -> Void) {
        condition.withLock {
            jobs.append(job)
            condition.signal()
        }
    }

    // Never from this thread.
    func sync<T: Sendable>(_ job: @escaping @Sendable () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let result = ResultBox<T>()
        async {
            result.value = job()
            done.signal()
        }
        done.wait()
        guard let value = result.value else { preconditionFailure("a renderer job returned nothing") }
        return value
    }

    // Polls once more, from any thread.
    func wake() {
        condition.withLock {
            isWoken = true
            condition.signal()
        }
    }

    func watch(_ descriptor: Int32) -> FenceWatch {
        FenceWatch(descriptor: descriptor, queue: watching) { [weak self] in self?.wake() }
    }

    // Ends the thread after the jobs already sent.
    func finish() {
        condition.withLock {
            isStopping = true
            condition.signal()
        }
    }

    override func main() {
        while true {
            condition.lock()
            if jobs.isEmpty, !isStopping, !isWoken {
                if isWaiting() {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: pollInterval))
                } else {
                    condition.wait()
                }
            }
            let batch = jobs
            jobs.removeAll(keepingCapacity: true)
            isWoken = false
            let ends = isStopping && batch.isEmpty
            condition.unlock()
            if ends { return }
            autoreleasepool {
                for job in batch {
                    job()
                }
                if isWaiting() {
                    poll()
                }
            }
        }
    }
}

// Reads what a descriptor holds each time it turns readable, then wakes the thread, which finds what signalled by
// polling. The source fires again while bytes are left, so a context that writes without end holds up no one.
final class FenceWatch: @unchecked Sendable {
    static let readsPerWake = 16

    private let source: DispatchSourceRead
    private let cancelled = DispatchSemaphore(value: 0)
    private var isCancelled = false

    init(descriptor: Int32, queue: DispatchQueue, wake: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler {
            var bytes = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            for _ in 0..<Self.readsPerWake {
                guard withUnsafeMutableBytes(of: &bytes, { read(descriptor, $0.baseAddress, $0.count) }) > 0 else {
                    break
                }
            }
            wake()
        }
        source.setCancelHandler { [cancelled] in cancelled.signal() }
        source.resume()
    }

    // Returns once nothing reads the descriptor, which its owner may close then.
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        source.cancel()
        cancelled.wait()
    }

    deinit {
        cancel()
    }
}

// A job's result, written on the renderer's thread before the semaphore it waits on is signalled.
private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}
