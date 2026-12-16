import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Hands out sockets whose other ends it keeps in the servers' place, and records what it ended.
public final class FakeRenderServerLauncher: RenderServerLauncher {
    private let servers = Mutex<[FileHandle]>([])
    private let endings = Mutex<[RenderServerIdentifier]>([])
    private let endCount = CountWatch()
    private let machines = Mutex<[VirtualMachineID]>([])
    private let discards = Mutex<[(machine: VirtualMachineID, deleted: Bool)]>([])

    public init() {}

    // The servers' ends, in the order they were launched.
    public var sockets: [FileHandle] { servers.withLock { $0 } }
    public var ended: [RenderServerIdentifier] { endings.withLock { $0 } }
    // The machine of each launch, in order.
    public var launchedFor: [VirtualMachineID] { machines.withLock { $0 } }
    public var discarded: [(machine: VirtualMachineID, deleted: Bool)] { discards.withLock { $0 } }

    public func launch(for machine: VirtualMachineID) throws -> LaunchedRenderServer {
        machines.withLock { $0.append(machine) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let count = servers.withLock { servers in
            servers.append(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
            return servers.count
        }
        return LaunchedRenderServer(
            identifier: RenderServerIdentifier(process: 1000 + Int32(count), startedAt: 1),
            socket: FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
    }

    public func end(_ server: RenderServerIdentifier) {
        let count = endings.withLock { ended in
            ended.append(server)
            return ended.count
        }
        endCount.set(count)
    }

    public func discardCaches(of machine: VirtualMachineID, deleted: Bool) {
        discards.withLock { $0.append((machine, deleted)) }
    }

    public func untilEnded(_ count: Int) async -> Bool {
        await endCount.until { $0 >= count }
    }
}
