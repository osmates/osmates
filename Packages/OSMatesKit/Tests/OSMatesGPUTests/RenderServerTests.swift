import Darwin
import Foundation
import Metal
import OSLog
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesVirgl

// The render server's process: what crosses into it, its process group and its end.
@Suite(.timeLimit(.minutes(1)))
struct RenderServerTests {
    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(10_000)
        }
        return true
    }

    static func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    // How long a stand-in's report may pause, as long as `waitUntil` waits.
    static let standInWait = Duration.seconds(10)

    @Test func liesInTheBundle() {
        let server = RenderServer.inBundle(
            URL(filePath: "/Applications/OSMates.app/Contents/Helpers/OSMatesWorker.app"))
        let contents = "OSMatesWorker.app/Contents/Helpers/RenderServer.app/Contents"
        #expect(server.executable.path.hasSuffix("\(contents)/MacOS/virgl_render_server"))
        #expect(server.slots.count == 16)
        #expect(server.slots.first?.path.hasSuffix("\(contents)/MacOS/slot-1") == true)
        #expect(server.slots.last?.path.hasSuffix("\(contents)/MacOS/slot-16") == true)
        #expect(server.driverManifest.path.hasSuffix("\(contents)/Resources/kosmickrisp_icd.json"))
    }

    // DXMT sits beside the Vulkan loader in the server's Frameworks, where the server's rpath finds it by name.
    @Test func runsDirect3DOnlyWhereTheBundleHasDXMT() throws {
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-dxmt-\(UUID().uuidString)")
        #expect(RenderServer.inBundle(bundle).direct3D == nil)
        let library = bundle.appending(
            path: "Contents/Helpers/RenderServer.app/Contents/Frameworks/libdxmt-native.dylib")
        try FileManager.default.createDirectory(
            at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: library)
        #expect(RenderServer.inBundle(bundle).direct3D == library)
        #expect(library.lastPathComponent == RenderServer.direct3DLibrary)
    }

    // What a Direct3D context's process gets from `make dxmt`'s DXMT, with no guest: directx-native's DXN_ABI_VERSION,
    // which virglrenderer's Direct3D renderer checks, and a Direct3D 11 device on this Mac's GPU.
    @Test(.enabled(if: DXMTLibrary.path != nil)) func dxmtMakesADeviceForTheRenderer() throws {
        // DXMT otherwise writes a log file into the working directory.
        setenv("DXMT_LOG_PATH", "none", 1)
        let handle = try #require(
            dlopen(try #require(DXMTLibrary.path), RTLD_NOW | RTLD_LOCAL),
            "\(dlerror().map { String(cString: $0) } ?? "")")
        typealias Version = @convention(c) () -> UInt32
        let version = unsafeBitCast(try #require(dlsym(handle, "dxmt_native_abi_version")), to: Version.self)
        #expect(version() == 1)

        typealias CreateDevice =
            @convention(c) (
                OpaquePointer?, Int32, OpaquePointer?, UInt32, UnsafePointer<UInt32>?, UInt32, UInt32,
                UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<UInt32>?,
                UnsafeMutablePointer<UnsafeMutableRawPointer?>?
            ) -> Int32
        let create = unsafeBitCast(try #require(dlsym(handle, "D3D11CreateDevice")), to: CreateDevice.self)
        var device: UnsafeMutableRawPointer?
        var context: UnsafeMutableRawPointer?
        var level: UInt32 = 0
        // D3D_DRIVER_TYPE_HARDWARE, every feature level it has, D3D11_SDK_VERSION.
        let result = create(nil, 1, nil, 0, nil, 0, 7, &device, &level, &context)

        #expect(result == 0)
        #expect(level >= 0xB000, "D3D_FEATURE_LEVEL_11_0 or above")
        for object in [context, device].compactMap(\.self) {
            DXMTLibrary.release(object)
        }
    }

    // DXMT's Direct3D 12 as a Direct3D context's process binds it: a device whose wave operations and shader model
    // Windows' runtime accepts, the root signature serializer's own ABI, and the heap import, whose placed buffer maps
    // the pages it was given.
    @Test(.enabled(if: DXMTLibrary.direct3D12Path != nil)) func dxmtMakesADirect3D12DeviceForTheRenderer() throws {
        setenv("DXMT_LOG_PATH", "none", 1)
        let handle = try #require(
            dlopen(try #require(DXMTLibrary.direct3D12Path), RTLD_NOW | RTLD_LOCAL),
            "\(dlerror().map { String(cString: $0) } ?? "")")
        typealias Object = UnsafeMutableRawPointer
        typealias Out = UnsafeMutablePointer<Object?>
        func function<T>(_ name: String, as type: T.Type) throws -> T {
            unsafeBitCast(try #require(dlsym(handle, name), "\(name)"), to: type)
        }
        func method<T>(_ object: Object, _ slot: Int, as type: T.Type) -> T {
            unsafeBitCast(object.load(as: UnsafePointer<UnsafeRawPointer>.self)[slot], to: type)
        }
        let device = DXMTLibrary.direct3D12Device
        let heap = DXMTLibrary.iid(0x6B3B_2502, 0x6E51, 0x45B3, [0x90, 0xEE, 0x98, 0x84, 0x26, 0x5E, 0x8D, 0xF3])
        let resource = DXMTLibrary.iid(0x6964_42BE, 0xA72E, 0x4059, [0xBC, 0x79, 0x5B, 0x5C, 0x98, 0x04, 0x0F, 0xAD])

        let create = try function(
            "D3D12CreateDevice", as: (@convention(c) (Object?, UInt32, UnsafeRawPointer, Out) -> Int32).self)
        var d3d12: Object?
        #expect(create(nil, 0xB000, device, &d3d12) == 0, "D3D_FEATURE_LEVEL_11_0")
        let made = try #require(d3d12)
        defer { DXMTLibrary.release(made) }

        // D3D12_FEATURE_D3D12_OPTIONS1: WaveOps, WaveLaneCountMin, WaveLaneCountMax, TotalLaneCount and two more BOOLs.
        let check = method(
            made, 13, as: (@convention(c) (Object, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32).self)
        var options1 = [UInt32](repeating: 0, count: 6)
        #expect(options1.withUnsafeMutableBytes { check(made, 8, $0.baseAddress!, 24) } == 0)
        #expect(options1[0] == (options1[1] == 32 ? 1 : 0), "WaveOps, which the converter lays out for 32 lanes")
        #expect(options1[1] >= 4, "WaveLaneCountMin, which the runtime refuses below 4 with wave operations or not")
        #expect(options1[1] <= options1[2], "WaveLaneCountMax")
        #expect(options1[3] >= options1[2], "TotalLaneCount")

        // D3D12_FEATURE_SHADER_MODEL asked for 6.2, which Windows' runtime holds a program's shader model to, and
        // D3D12_FEATURE_D3D12_OPTIONS4's Native16BitShaderOpsSupported, the third of three words, unclaimed.
        var shaderModel: UInt32 = 0x62
        #expect(withUnsafeMutableBytes(of: &shaderModel) { check(made, 7, $0.baseAddress!, 4) } == 0)
        #expect(shaderModel == 0x62, "HighestShaderModel")
        var options4 = [UInt32](repeating: 1, count: 3)
        #expect(options4.withUnsafeMutableBytes { check(made, 23, $0.baseAddress!, 12) } == 0)
        #expect(options4[2] == 0, "Native16BitShaderOpsSupported")

        // D3D12_ROOT_SIGNATURE_DESC with no parameters and ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT, at offset 32.
        let serialize = try function(
            "D3D12SerializeRootSignature", as: (@convention(c) (UnsafeRawPointer, UInt32, Out, Out) -> Int32).self)
        let rootSignature: [UInt64] = [0, 0, 0, 0, 1]
        var blob: Object?
        var error: Object?
        #expect(rootSignature.withUnsafeBytes { serialize($0.baseAddress!, 1, &blob, &error) } == 0)
        let serialized = try #require(blob)
        #expect(method(serialized, 4, as: (@convention(c) (Object) -> Int).self)(serialized) > 0, "GetBufferSize")
        DXMTLibrary.release(serialized)

        let page = Int(getpagesize())
        var template = Array(
            FileManager.default.temporaryDirectory.appending(path: "osmates-d3d12-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        try #require(fd >= 0)
        unlink(template)
        defer { close(fd) }
        try #require(ftruncate(fd, off_t(16 * page)) == 0)
        let mine: UnsafeMutableRawPointer = mmap(nil, 16 * page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        try #require(mine != UnsafeMutableRawPointer(bitPattern: -1))
        defer { munmap(mine, 16 * page) }

        let open = try function(
            "dxmt_open_existing_heap_from_fd",
            as: (@convention(c) (Object, Int32, UInt64, UInt64, UInt32, UInt32, UnsafeRawPointer, Out) -> Int32).self)
        var imported: Object?
        // A window of 8 pages from page 4, D3D12_HEAP_TYPE_UPLOAD, D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS.
        #expect(open(made, fd, UInt64(4 * page), UInt64(8 * page), 2, 0xC0, heap, &imported) == 0)
        let window = try #require(imported)
        var refused: Object?
        #expect(open(made, fd, UInt64(4 * page), UInt64(8 * page), 1, 0, heap, &refused) != 0, "DEFAULT")

        // D3D12_RESOURCE_DESC of a 4 KiB row-major buffer: dimension, alignment, width, height, depth and mips,
        // format and sample count, quality and layout, flags.
        let buffer: [UInt64] = [1, 0, 4096, 1 | 1 << 32 | 1 << 48, 1 << 32, 1 << 32, 0]
        typealias Place =
            @convention(c) (Object, Object, UInt64, UnsafeRawPointer, UInt32, UnsafeRawPointer?, UnsafeRawPointer, Out)
            -> Int32
        let place = method(made, 29, as: Place.self)
        var placed: Object?
        // 64 KiB into the heap, GENERIC_READ.
        let placing = buffer.withUnsafeBytes {
            place(made, window, 65536, $0.baseAddress!, 0xAC3, nil, resource, &placed)
        }
        #expect(placing == 0)
        DXMTLibrary.release(window)
        let mapped = try #require(placed)
        defer { DXMTLibrary.release(mapped) }
        var pointer: Object?
        let map = method(mapped, 8, as: (@convention(c) (Object, UInt32, UnsafeRawPointer?, Out) -> Int32).self)
        #expect(map(mapped, 0, nil, &pointer) == 0)
        let contents = try #require(pointer)
        let alias = mine + 4 * page + 65536
        memset(alias, 0x5A, 4096)
        #expect(contents.load(fromByteOffset: 4095, as: UInt8.self) == 0x5A, "a write to the memory, seen through Map")
        memset(contents, 0xA5, 4096)
        #expect(alias.load(as: UInt8.self) == 0xA5, "a write through Map, seen in the memory")
    }

    // A guest can make DXMT log without end, here with a Direct3D 12 feature it doesn't know: the system log takes a
    // process's first 200 lines and one that says so.
    @Test(.enabled(if: DXMTLibrary.direct3D12Path != nil)) func dxmtSendsAProcesssFirstLinesToTheSystemLog() throws {
        setenv("DXMT_LOG_PATH", "none", 1)
        let handle = try #require(dlopen(try #require(DXMTLibrary.direct3D12Path), RTLD_NOW | RTLD_LOCAL))
        typealias Object = UnsafeMutableRawPointer
        typealias Create = @convention(c) (Object?, UInt32, UnsafeRawPointer, UnsafeMutablePointer<Object?>) -> Int32
        typealias Check = @convention(c) (Object, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32
        let create = unsafeBitCast(try #require(dlsym(handle, "D3D12CreateDevice")), to: Create.self)
        var d3d12: Object?
        #expect(create(nil, 0xB000, DXMTLibrary.direct3D12Device, &d3d12) == 0)
        let made = try #require(d3d12)
        defer { DXMTLibrary.release(made) }
        let check = unsafeBitCast(made.load(as: UnsafePointer<UnsafeRawPointer>.self)[13], to: Check.self)
        var data = [UInt8](repeating: 0, count: 64)
        for _ in 0..<250 {
            #expect(data.withUnsafeMutableBytes { check(made, 0xFFFF, $0.baseAddress!, 64) } != 0)
        }

        // The store's scope is a process identifier, which an earlier process may have had, a render server's with
        // DXMT's lines among them: entries from before this process started, or from another process, are not ours.
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let started = try #require(Self.processStart())
        let name = ProcessInfo.processInfo.processName
        var lines: [String] = []
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            // The store can give an entry twice while the log moves it to disk.
            var seen: Set<[String]> = []
            lines = try store.getEntries(at: store.position(date: started)).compactMap { $0 as? OSLogEntryLog }
                .filter { $0.sender == RenderServer.direct3DLibrary && $0.process == name && $0.date >= started }
                .filter { seen.insert(["\($0.date.timeIntervalSinceReferenceDate)", $0.composedMessage]).inserted }
                .map(\.composedMessage)
            if lines.contains(where: { $0.contains("200 lines logged") }) { break }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        #expect(lines.count <= 201, "\(lines.count) lines")
        #expect(lines.last?.contains("200 lines logged") == true, "\(lines.suffix(2))")
        #expect(lines.filter { $0.contains("unhandled feature 65535") }.count < 250)
    }

    // When this process started, from the kernel's record of it.
    static func processStart() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    @Test func namesWhatKeepsVenusOff() throws {
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-off-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let server = try RenderServerBundle.make(in: bundle)
        #expect(server.unavailability(device: nil) == "the Mac's GPU has no Metal 4")
        if let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) {
            #expect(server.unavailability(device: device) == nil)
        }
        var missing = server
        missing.driverManifest = bundle.appending(path: "nothing")
        #expect(missing.unavailability() == "the Vulkan driver is missing")
        missing = server
        missing.executable = bundle.appending(path: "nothing")
        #expect(missing.unavailability() == "the render server is missing")
        missing = server
        missing.slots[7] = bundle.appending(path: "nothing")
        #expect(missing.unavailability() == "the render server is missing")

        // A build that signs neither program for App Sandbox, or one of them, runs without it.
        let unconfined = "the render server is not signed for App Sandbox"
        #expect(try StandIn.server(script: "exit 0").unavailability() == unconfined)
        try RenderServerBundle.sign(server.executable, entitlements: "Slot")
        #expect(server.unavailability() == unconfined, "a server that inherits no sandbox")
        try RenderServerBundle.sign(server.executable, entitlements: "Server")
        try RenderServerBundle.sign(server.slots[15])
        #expect(server.unavailability() == unconfined, "a slot without one")
    }

    // Only the socket and the server's own variables cross, none of the worker's descriptors or environment. The stand-in reports
    // through the socket, read as it comes, not through files a throttled process writes late.
    @Test func startsWithNothingOfTheWorkers() async throws {
        let server = try StandIn.server(
            script: """
                {
                    /usr/bin/env
                    echo --
                    /bin/pwd
                    echo --
                    /bin/ls /dev/fd
                } >&"$2"
                """)
        let null = open("/dev/null", O_RDONLY)
        let leaked = dup2(null, 200)
        close(null)
        defer { close(leaked) }
        setenv("OSMATES_RENDER_SERVER_CANARY", "1", 1)
        defer { unsetenv("OSMATES_RENDER_SERVER_CANARY") }
        let (process, socket) = try RenderServerProcess.launch(server)
        defer {
            process.stop()
            close(socket)
        }
        let (report, ended) = await LoopbackPeer(borrowing: socket).readUntilClosed(within: Self.standInWait)
        #expect(ended, "the stand-in's report ended")
        let parts = report.components(separatedBy: "--\n")
        try #require(parts.count == 3, "\(report)")
        let listed = Set(parts[2].split(separator: "\n").compactMap { Int($0) })
        #expect(!listed.contains(200), "a descriptor the worker left open")
        #expect(listed.isSuperset(of: [0, 1, 2]))
        let environment = Dictionary(
            parts[0].split(separator: "\n").map { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                return (parts[0], parts.count > 1 ? parts[1] : "")
            }, uniquingKeysWith: { first, _ in first })
        #expect(environment["VK_DRIVER_FILES"] == server.driverManifest.path)
        #expect(environment["VK_LOADER_LAYERS_DISABLE"] == "~all~")
        #expect(environment["RENDER_SERVER_EXEC_PATH"] == server.executable.path)
        #expect(environment["VKR_PIPELINE_CACHE_KEY"] == nil, "no key, so Venus starts every pipeline cache empty")
        let bundle = server.driverManifest.deletingLastPathComponent().path
        #expect(environment["XDG_CONFIG_HOME"] == bundle && environment["XDG_DATA_HOME"] == bundle)
        #expect(environment["DXMT_CONFIG_FILE"] == "\(bundle)/dxmt.conf" && environment["DXMT_LOG_PATH"] == "none")
        for name in ["OSMATES_RENDER_SERVER_CANARY", "HOME", "TMPDIR", "USER"] {
            #expect(environment[name] == nil, "\(name)")
        }
        #expect(parts[1] == "/\n")
    }

    // The server and every process it starts share a group, which `stop` ends. The stand-in names its child through
    // the socket.
    @Test func endsTheServerAndItsProcesses() async throws {
        let server = try StandIn.server(script: #"/bin/sleep 600 & echo $! >&"$2"; wait"#)
        let (process, socket) = try RenderServerProcess.launch(server)
        defer { close(socket) }
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(socket, SOL_SOCKET, SO_TYPE, &type, &length) == 0 && type == SOCK_STREAM)
        #expect(getpgid(process.pid) == process.pid)
        let peer = LoopbackPeer(borrowing: socket)
        var line = ""
        while !line.hasSuffix("\n") {
            let read = try await peer.read(within: Self.standInWait)
            try #require(!read.isEmpty, "the stand-in ended before it named its child")
            line += String(decoding: read, as: UTF8.self)
        }
        let child = try #require(pid_t(line.trimmingCharacters(in: .newlines)))
        #expect(getpgid(child) == process.pid, "its child is in its group")
        #expect(!process.hasEnded)
        process.stop()
        #expect(process.hasEnded)
        #expect(Self.waitUntil { Self.isGone(process.pid) }, "ended and reaped")
        #expect(Self.waitUntil { Self.isGone(child) }, "the child went with it")
        var byte: UInt8 = 0
        #expect(recv(socket, &byte, 1, 0) == 0, "the server's end closed")
        process.stop()
    }

    // A context a guest took over can leave the group and end the server, and goes with the machine all the same.
    @Test func endsAContextThatLeftTheGroup() async throws {
        let server = try StandIn.server(
            script: #"""
                exec /usr/bin/perl -MPOSIX -e '
                    open(my $socket, "+<&=", $ARGV[0]); select($socket); $| = 1;
                    if (my $child = fork) { print "$child\n"; waitpid($child, 0); exit }
                    <$socket>; POSIX::setsid(); print "left\n"; sleep(600);
                ' "$2"
                """#)
        let (process, socket) = try RenderServerProcess.launch(server)
        defer {
            process.stop()
            close(socket)
        }
        let peer = LoopbackPeer(borrowing: socket)
        func line() async throws -> String {
            var line = ""
            while !line.hasSuffix("\n") {
                let read = try await peer.read(within: Self.standInWait)
                try #require(!read.isEmpty, "the stand-in ended")
                line += String(decoding: read, as: UTF8.self)
            }
            return line.trimmingCharacters(in: .newlines)
        }
        let context = try #require(pid_t(try await line()))
        #expect(process.holdContexts())
        #expect(send(socket, "go\n", 3, 0) == 3)
        #expect(try await line() == "left")
        #expect(getpgid(context) == context, "out of the server's group")
        kill(process.pid, SIGKILL)
        #expect(Self.waitUntil { process.hasEnded })
        #expect(!process.holdContexts(), "a server that ended has no group to look in")
        #expect(!Self.isGone(context))
        process.stop()
        #expect(Self.waitUntil { Self.isGone(context) }, "the context went with the machine")
    }

    @Test func noticesAServerThatEnds() throws {
        let (process, socket) = try RenderServerProcess.launch(try StandIn.server(script: "exit 3"))
        defer { close(socket) }
        #expect(Self.waitUntil { process.hasEnded })
        #expect(Self.waitUntil { Self.isGone(process.pid) }, "reaped")
        #expect(process.endedByItself)
        process.stop()
    }

    // The renderer closes its sockets before it stops the server, which then exits as at any stop: no end of its own.
    @Test func aServerThatExitsAsItIsStoppedDidNotEndByItself() throws {
        let (process, socket) = try RenderServerProcess.launch(
            try StandIn.server(script: #"/bin/cat <&"$2" > /dev/null; exit 255"#))
        process.willStop()
        close(socket)
        #expect(Self.waitUntil { Self.isGone(process.pid) }, "the server exits once its socket closes")
        #expect(!process.endedByItself)
        process.stop()
    }

    @Test func refusesAMissingServer() throws {
        let server = try StandIn.server(script: "exit 0")
        try FileManager.default.removeItem(at: server.slots[0])
        #expect(throws: RenderServerError.self) { _ = try server.launch() }
    }
}

// `make dxmt`'s library, on a GPU DXMT takes: Apple7 and later, or Mac2.
enum DXMTLibrary {
    static let path: String? = {
        let library = ANGLELibraries.frameworks.appending(
            path: "libdxmt-native.xcframework/macos-arm64/\(RenderServer.direct3DLibrary)")
        guard FileManager.default.fileExists(atPath: library.path), let device = MTLCreateSystemDefaultDevice(),
            device.supportsFamily(.apple7) || device.supportsFamily(.mac2)
        else { return nil }
        return library.path
    }()

    // DXMT's Direct3D 12 device keeps its resources in a residency set, which a paravirtual GPU, as on CI's runners,
    // can't make.
    static let direct3D12Path: String? = {
        guard let path, let device = MTLCreateSystemDefaultDevice(),
            (try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor())) != nil
        else { return nil }
        return path
    }()

    static let direct3D12Device = iid(
        0x1898_19F1, 0x1DB6, 0x4B57, [0xBE, 0x54, 0x18, 0x21, 0x33, 0x9B, 0x85, 0xF7])

    // A GUID's 16 bytes as the API takes them.
    static func iid(_ data1: UInt32, _ data2: UInt16, _ data3: UInt16, _ data4: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: data1.littleEndian, Array.init) + withUnsafeBytes(of: data2.littleEndian, Array.init)
            + withUnsafeBytes(of: data3.littleEndian, Array.init) + data4
    }

    // IUnknown::Release, the third entry of a COM object's table.
    static func release(_ object: UnsafeMutableRawPointer) {
        typealias Release = @convention(c) (UnsafeMutableRawPointer) -> UInt32
        let table = object.load(as: UnsafePointer<UnsafeRawPointer>.self)
        _ = unsafeBitCast(table[2], to: Release.self)(object)
    }
}

// Holds a process still, as a context that doesn't answer, and ends it with this object or with a run that is cut off,
// whose pipe closes.
final class StoppedProcess {
    private let holder = Process()
    private let end = Pipe()

    init(_ process: pid_t) throws {
        let stopped = Pipe()
        holder.executableURL = URL(filePath: "/bin/sh")
        holder.arguments = ["-c", "kill -STOP $0; echo; read line; kill -KILL $0", String(process)]
        holder.standardInput = end
        holder.standardOutput = stopped
        holder.standardError = FileHandle.nullDevice
        try holder.run()
        _ = try stopped.fileHandleForReading.read(upToCount: 1)
    }

    deinit {
        try? end.fileHandleForWriting.close()
        holder.waitUntilExit()
    }
}

// Scripts in the render server's place, which take its arguments and environment and do what a test says.
enum StandIn {
    static func server(script: String) throws -> RenderServer {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-stand-in-\(UUID().uuidString)")
        let server = RenderServer.inBundle(folder)
        for file in [server.executable, server.driverManifest] {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        for program in [server.executable] + server.slots {
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: program)
            chmod(program.path, 0o755)
        }
        try Data("{}".utf8).write(to: server.driverManifest)
        return server
    }
}
