import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesGPU
@testable import OSMatesVirgl

// The render server as osmatesd starts and ends it (ADR-0254).
extension RenderServerSandboxTests {
    static func slots(in folder: URL) -> URL {
        folder.appending(path: "slots-\(UUID().uuidString).json")
    }

    @Test func osmatesdStartsNoServerThatIsNotConfined() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-launcher-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try RenderServerBundle.make(in: folder)
        try RenderServerBundle.sign(server.slots[0])
        #expect(throws: RenderServerError.self) {
            _ = try BundledRenderServerLauncher(workerApplication: folder, slots: Self.slots(in: folder))
                .launch(for: VirtualMachineID())
        }
    }

    // A worker that crashed closed its sockets, which a context a guest took over doesn't care for.
    @Test func osmatesdEndsWhatAServerLeft() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-launcher-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try RenderServerBundle.make(in: folder)
        let launcher = BundledRenderServerLauncher(workerApplication: folder, slots: Self.slots(in: folder))
        let launched = try launcher.launch(for: VirtualMachineID())
        let server = launched.identifier
        let socket = launched.socket.fileDescriptor
        try Self.send([1, 1 << 6 | 1 << 7], to: socket)
        try Self.send([3, 1, 4] + [UInt32](repeating: 0, count: 8), to: socket)
        let contextSocket = try Self.receiveDescriptor(from: socket)
        let context = try #require(ProcessStart.group(server.process).keys.first { $0 != server.process })
        kill(server.process, SIGKILL)
        #expect(RenderServerTests.waitUntil { RenderServerTests.isGone(server.process) })
        let stopped = try StoppedProcess(context)
        defer { withExtendedLifetime(stopped) {} }
        close(contextSocket)
        #expect(!RenderServerTests.isGone(context))
        launcher.end(server)
        #expect(RenderServerTests.waitUntil { RenderServerTests.isGone(context) })
    }

    // The group's number is another program's once the server and its contexts are gone.
    @Test func osmatesdEndsNoOtherProgram() throws {
        let other = try StandIn.server(script: "exec /bin/sleep 60").launch()
        defer { kill(other.identifier.process, SIGKILL) }
        let folder = FileManager.default.temporaryDirectory
        BundledRenderServerLauncher(workerApplication: folder, slots: Self.slots(in: folder)).end(other.identifier)
        usleep(100_000)
        #expect(ProcessStart.isRunning(other.identifier.process, startedAt: other.identifier.startedAt))
    }
}

extension VirglRendererTests {
    // The server after osmatesd restarted: launchd is its parent, and it goes on until the worker ends it.
    private static func launchOrphan(_ server: RenderServer, in folder: URL) throws -> LaunchedRenderServer {
        let (starter, number) = (folder.appending(path: "starter"), folder.appending(path: "pid"))
        let script = """
            #!/usr/bin/perl
            use POSIX;
            if (my $server = fork) {
                open(my $file, ">", "\(number.path).new"); print $file $server; close($file);
                rename("\(number.path).new", "\(number.path)");
                exit;
            }
            POSIX::setpgid(0, 0);
            exec "\(server.slots[0].path)", @ARGV;
            """
        try Data(script.utf8).write(to: starter)
        chmod(starter.path, 0o755)
        var started = server
        started.slots[0] = starter
        let launched = try started.launch()
        guard RenderServerTests.waitUntil({ RenderServerTests.isGone(launched.identifier.process) }),
            let process = pid_t(try String(contentsOf: number, encoding: .utf8)),
            let startedAt = ProcessStart.of(process)
        else { throw RenderServerError.spawn(ESRCH) }
        return LaunchedRenderServer(
            identifier: RenderServerIdentifier(process: process, startedAt: startedAt), socket: launched.socket)
    }

    private static func parent(of process: pid_t) -> UInt32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size ? info.pbi_ppid : nil
    }

    @Test(.enabled(if: VenusBundle.server != nil)) func goesOnOnceOsmatesdExited() throws {
        let libraries = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(
                libraries: libraries, renderServer: server, launch: { try Self.launchOrphan($0, in: folder) })
            made.process = renderer.renderServerProcess
            return renderer
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let process = try #require(made.process)
        #expect(Self.parent(of: process.pid) == 1)
        let ram = TestRAM()
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 4), ram: ram)) == 0x1100)
        #expect(
            R.type(of: try send(gpu, R.createBlob(1, flags: 1, blob: 0, size: 16384, context: 1), ram: ram)) == 0x1100)
        let context = try #require(process.contextProcesses.first)
        gpu.stop()
        #expect(RenderServerTests.waitUntil { RenderServerTests.isGone(process.pid) })
        #expect(RenderServerTests.waitUntil { RenderServerTests.isGone(context) })
    }
}
