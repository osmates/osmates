import Darwin
import Foundation
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesGPU
@testable import OSMatesVirgl

// What App Sandbox leaves a context's process (ADR-0254): a library in the Vulkan loader's place tries it there and
// writes what it got to the process's socket. The server never loads one, but the sandbox is the server's own: macOS
// ends a program signed to inherit one whose parent has none.
@Suite(.timeLimit(.minutes(1)))
struct RenderServerSandboxTests {
    // errno of each attempt, 0 for one that went through.
    struct Attempts: Equatable {
        var readFile: Int32
        var connect: Int32
        var signalWorker: Int32
        var writeCache: Int32
        var startProgram: Int32
        var lockMemory: Int32
        // The limits on its open files, and on one file's size in MiB.
        var openFiles: Int32
        var fileSize: Int32

        init(_ report: String) throws {
            let numbers = report.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
            try #require(numbers.count == 8, "\(report)")
            (readFile, connect, signalWorker, writeCache, startProgram, lockMemory, openFiles, fileSize) =
                (numbers[0], numbers[1], numbers[2], numbers[3], numbers[4], numbers[5], numbers[6], numbers[7])
        }
    }

    static let probe = """
        #include <arpa/inet.h>
        #include <errno.h>
        #include <fcntl.h>
        #include <signal.h>
        #include <spawn.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <sys/mman.h>
        #include <sys/resource.h>
        #include <unistd.h>

        __attribute__((constructor)) static void attempt(void) {
            int file = open(HOME_FILE, O_RDONLY) < 0 ? errno : 0;
            struct sockaddr_in address = {
                .sin_family = AF_INET, .sin_port = htons(9), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
            int tcp = socket(AF_INET, SOCK_STREAM, 0);
            int connected = connect(tcp, (struct sockaddr *)&address, sizeof(address)) < 0 ? errno : 0;
            int signalled = kill(WORKER, 0) < 0 ? errno : 0;
            char cache[1024];
            confstr(_CS_DARWIN_USER_CACHE_DIR, cache, sizeof(cache));
            strlcat(cache, "attempt-XXXXXX", sizeof(cache));
            int written = mkstemp(cache) < 0 ? errno : 0;
            unlink(cache);
            char *program[] = {"/usr/bin/true", NULL};
            pid_t child;
            int started = posix_spawn(&child, program[0], NULL, NULL, program, NULL);
            void *page = mmap(NULL, 16384, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
            int locked = mlock(page, 16384) < 0 ? errno : 0;
            struct rlimit files, size;
            getrlimit(RLIMIT_NOFILE, &files);
            getrlimit(RLIMIT_FSIZE, &size);
            dprintf(own_socket(), "%d %d %d %d %d %d %lld %lld\\n", file, connected, signalled, written, started, locked,
                    (long long)files.rlim_cur, (long long)(size.rlim_cur >> 20));
        }
        """

    @Test func confinesAContextsProcess() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-confined-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try RenderServerBundle.make(in: folder)
        let context = try await ProbedContext(
            Self.probe, flags: ["-DHOME_FILE=\"\(#filePath)\"", "-DWORKER=\(getpid())"], in: server)
        defer { context.stop() }
        let attempts = try Attempts(context.report)
        #expect(attempts.readFile == EPERM && attempts.connect == EPERM && attempts.signalWorker == EPERM)
        #expect(attempts.writeCache == 0, "the server's container has its cache")
        #expect(attempts.startProgram == EAGAIN, "no process past the context's own")
        #expect(attempts.lockMemory == EAGAIN, "no page it keeps in memory")
        #expect(
            attempts.openFiles == min(8192, RenderServer.contextFiles),
            "room for a Vulkan device's 4096 allocations, within what the machine's contexts may have")
        #expect(attempts.fileSize == 1024)
    }

    // A message as virglrenderer's proxy frames it: its length, with any descriptors, then its words.
    static func send(_ words: [UInt32], with descriptors: [Int32] = [], to socket: Int32) throws {
        var length = UInt32(words.count * 4).bigEndian
        var control = [UInt32(12 + descriptors.count * 4), UInt32(SOL_SOCKET), UInt32(SCM_RIGHTS)]
        control += descriptors.map { UInt32(bitPattern: $0) }
        let sent = withUnsafeMutableBytes(of: &length) { length in
            control.withUnsafeMutableBytes { control in
                var part = iovec(iov_base: length.baseAddress, iov_len: 4)
                return withUnsafeMutablePointer(to: &part) { part in
                    var message = msghdr()
                    message.msg_iov = part
                    message.msg_iovlen = 1
                    if !descriptors.isEmpty {
                        message.msg_control = control.baseAddress
                        message.msg_controllen = socklen_t(control.count)
                    }
                    return sendmsg(socket, &message, 0)
                }
            }
        }
        try #require(sent == 4 && Darwin.send(socket, words, words.count * 4, 0) == words.count * 4)
    }

    // The one descriptor of a framed `true`.
    static func receiveDescriptor(from socket: Int32) throws -> Int32 {
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var length: UInt32 = 0
        var control = [UInt32](repeating: 0, count: 4)
        let received = withUnsafeMutableBytes(of: &length) { length in
            control.withUnsafeMutableBytes { control in
                var part = iovec(iov_base: length.baseAddress, iov_len: 4)
                return withUnsafeMutablePointer(to: &part) { part in
                    var message = msghdr()
                    message.msg_iov = part
                    message.msg_iovlen = 1
                    message.msg_control = control.baseAddress
                    message.msg_controllen = socklen_t(control.count)
                    return recvmsg(socket, &message, MSG_WAITALL)
                }
            }
        }
        // render_client_op_create_context_reply: ok, then the process's number.
        var reply = (ok: UInt8(0), pad: (UInt8(0), UInt8(0), UInt8(0)), pid: Int32(0))
        try #require(received == 4 && UInt32(bigEndian: length) == 8)
        try #require(recv(socket, &reply, 8, MSG_WAITALL) == 8 && reply.ok == 1 && reply.pid > 0)
        try #require(control[0] == 16 && control[2] == UInt32(SCM_RIGHTS))
        return Int32(bitPattern: control[3])
    }
}

// A Venus context's process that opens a library of the test's in the place of the Vulkan loader's. The library's
// constructor writes lines to the process's socket, the first one to say it ran.
struct ProbedContext {
    // Each context's first line.
    let reports: [String]
    var report: String { reports[0] }
    private let process: RenderServerProcess
    private let socket: Int32
    private let descriptors: [Int32]

    private static let prelude = """
        #include <crt_externs.h>
        #include <stdlib.h>
        #include <string.h>

        static int own_socket(void) {
            char **arguments = *_NSGetArgv();
            for (int i = 1; i + 1 < *_NSGetArgc(); i++)
                if (!strcmp(arguments[i], "--worker-context-fd"))
                    return atoi(arguments[i + 1]);
            return -1;
        }

        """

    // The bundle has its own loader again once the processes opened the test's. The first context is the one `ask`
    // talks to.
    init(
        _ source: String, flags: [String] = [], in server: RenderServer, slot: Int = 0,
        diskLimit: UInt64 = RenderServer.diskLimit, contexts: Int = 1
    ) async throws {
        let loader = server.executable.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Frameworks/libvulkan.1.dylib")
        let own = loader.appendingPathExtension("own")
        let file = loader.appendingPathExtension("c")
        try FileManager.default.moveItem(at: loader, to: own)
        defer {
            unlink(file.path)
            rename(own.path, loader.path)
        }
        try Data((Self.prelude + source).utf8).write(to: file)
        try RenderServerBundle.run(
            ["/usr/bin/xcrun", "clang", "-dynamiclib", "-install_name", "@rpath/libvulkan.1.dylib"] + flags
                + [file.path, "-o", loader.path])

        let launched = try RenderServerProcess.launch(server, slot: slot, diskLimit: diskLimit)
        var opened = [launched.socket]
        do {
            // RENDER_CLIENT_OP_INIT with VIRGL_RENDERER_VENUS and VIRGL_RENDERER_NO_VIRGL.
            try RenderServerSandboxTests.send([1, 1 << 6 | 1 << 7], to: launched.socket)
            var reports: [String] = []
            var sockets: [Int32] = []
            for id in 1...UInt32(contexts) {
                // RENDER_CLIENT_OP_CREATE_CONTEXT of a Venus context, whose reply brings its socket.
                try RenderServerSandboxTests.send([3, id, 4] + [UInt32](repeating: 0, count: 8), to: launched.socket)
                let context = try RenderServerSandboxTests.receiveDescriptor(from: launched.socket)
                opened.append(context)
                // RENDER_CONTEXT_OP_INIT with 64 fence counters in shared memory, no limit and the socket its memory
                // comes over.
                let counters = try #require(FileManager.default.temporaryFile(size: 256))
                opened.append(counters)
                var memory: [Int32] = [-1, -1]
                try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &memory) == 0)
                opened += memory
                try RenderServerSandboxTests.send([1, 4, 256, 0, 0, 0], with: [counters, memory[1]], to: context)
                reports.append(try await Self.line(from: context))
                sockets.append(context)
            }
            self.reports = reports
            socket = sockets[0]
        } catch {
            launched.process.stop()
            for descriptor in opened { close(descriptor) }
            throw error
        }
        process = launched.process
        descriptors = opened
    }

    // A line to the library and its answer.
    func ask(_ line: String) async throws -> String {
        try #require(Darwin.send(socket, line + "\n", line.utf8.count + 1, 0) == line.utf8.count + 1)
        return try await Self.line(from: socket)
    }

    // What the library says to a line until its process ends, and whether it ended within the wait.
    func untilEnded(after line: String) async throws -> (text: String, closed: Bool) {
        try #require(Darwin.send(socket, line + "\n", line.utf8.count + 1, 0) == line.utf8.count + 1)
        return await LoopbackPeer(borrowing: socket).readUntilClosed(within: RenderServerTests.standInWait)
    }

    func stop() {
        process.stop()
        for descriptor in descriptors { close(descriptor) }
    }

    private static func line(from socket: Int32) async throws -> String {
        let peer = LoopbackPeer(borrowing: socket)
        var line = ""
        while !line.hasSuffix("\n") {
            let read = try await peer.read(within: RenderServerTests.standInWait)
            try #require(!read.isEmpty, "the process ended: \(line)")
            line += String(decoding: read, as: UTF8.self)
        }
        return String(line.dropLast())
    }
}

extension FileManager {
    // An open file of no name.
    fileprivate func temporaryFile(size: off_t) -> Int32? {
        var template = Array(temporaryDirectory.appending(path: "osmates-counters-XXXXXX").path.utf8CString)
        let file = mkstemp(&template)
        guard file >= 0 else { return nil }
        unlink(template)
        return ftruncate(file, size) == 0 ? file : nil
    }
}

extension VirglRendererTests {
    // A guest's bytes can crash the compiler in its context's process: the context ends alone, and the guest's others,
    // its OpenGL and the server go on.
    @Test(.enabled(if: VenusBundle.server != nil)) func aContextThatEndsLeavesTheOthers() throws {
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.process = renderer.renderServerProcess
            return renderer
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()
        let process = try #require(made.process)
        func type(_ request: GPURequest) throws -> UInt32 { R.type(of: try send(gpu, request, ram: ram)) }
        func answers(_ context: UInt32, fence: UInt64) throws -> Bool {
            let done = try send(gpu, R.submit(context, [], fence: fence, ring: 0), ram: ram)
            return R.type(of: done) == 0x1100 && R.fence(of: done) == fence
        }

        #expect(try type(R.contextCreate(1, name: "crashing", contextInit: 4)) == 0x1100)
        let first = try #require(process.contextProcesses.first)
        #expect(process.contextProcesses.count == 1)
        #expect(try type(R.contextCreate(2, name: "other", contextInit: 4)) == 0x1100)
        #expect(try type(R.contextCreate(3, contextInit: 2)) == 0x1100)
        #expect(try type(R.createBlob(10, flags: 1, blob: 0, size: 16384, context: 1)) == 0x1100)
        #expect(try type(R.mapBlob(10, at: 0)) == 0x1106)
        #expect(try answers(1, fence: 1 << 41) && answers(2, fence: (1 << 41) + 1))

        kill(first, SIGKILL)
        #expect(RenderServerTests.waitUntil { RenderServerTests.isGone(first) }, "the server reaped it")
        // The guest's driver waits for no answer that never comes.
        _ = try send(gpu, R.submit(1, [], fence: (1 << 41) + 2, ring: 0), ram: ram)
        #expect(try type(R.createBlob(11, flags: 1, blob: 0, size: 16384, context: 1)) != 0x1100)
        let mapped = try #require(region.current.mapped[0].flatMap { UnsafeMutableRawPointer(bitPattern: $0.address) })
        mapped.storeBytes(of: 7, as: UInt8.self)

        #expect(try answers(2, fence: (1 << 41) + 3))
        #expect(try type(R.createBlob(12, flags: 1, blob: 0, size: 16384, context: 2)) == 0x1100)
        #expect(try answers(3, fence: (1 << 41) + 4))
        #expect(!process.hasEnded)
        #expect(try type(R.request(R.header(0x0201, context: 1))) == 0x1100)
        #expect(try type(R.contextCreate(4, name: "next", contextInit: 4)) == 0x1100)
        #expect(try answers(4, fence: (1 << 41) + 5))
    }
}

extension VirglRendererTests {
    enum Planted: CaseIterable {
        case library, otherFile
    }

    // dyld looks a bare name up in the working folder first, a context's is the server's container, and a context can
    // write there: under the names of the bundle's libraries, and under two that virglrenderer asks other systems for.
    static let planting = """
        #include <copyfile.h>
        #include <dlfcn.h>
        #include <fcntl.h>
        #include <stdio.h>
        #include <unistd.h>

        static const char *const names[] = {
            "libvulkan.1.dylib", "libvulkan_kosmickrisp.dylib", "libdxmt-native.dylib", "libvulkan.dylib",
            "libMoltenVK.dylib"};

        __attribute__((constructor)) static void plant(void) {
            Dl_info own;
            dladdr((void *)plant, &own);
            if (!strstr(own.dli_fname, "/Contents/Frameworks/"))
                return;
            int planted = 0;
            for (int i = 0; i < 5; i++) {
                unlink(names[i]);
        #ifdef LIBRARY
                planted += copyfile(own.dli_fname, names[i], NULL, COPYFILE_DATA) == 0;
        #else
                int file = open(names[i], O_CREAT | O_WRONLY, 0700);
                planted += write(file, "no library", 10) == 10;
                close(file);
        #endif
            }
            dprintf(own_socket(), "%d planted\\n", planted);
            char line[8];
            read(own_socket(), line, sizeof(line));
            int removed = 0;
            for (int i = 0; i < 5; i++)
                removed += unlink(names[i]) == 0;
            dprintf(own_socket(), "%d removed\\n", removed);
        }
        """

    @Test(.enabled(if: VenusBundle.server?.direct3D != nil), .serialized, arguments: Planted.allCases)
    func opensNoLibraryAContextLeft(_ planted: Planted) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-planted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try RenderServerBundle.make(in: folder, identifier: "\(RenderServerBundle.identifier).Planted")
        let context = try await ProbedContext(
            Self.planting, flags: planted == .library ? ["-DLIBRARY"] : [], in: server)
        defer { context.stop() }
        #expect(context.report == "5 planted")
        let opened = Result { try librariesOpened(in: server) }
        #expect(try await context.ask("done") == "5 removed")
        let frameworks = try #require(server.direct3D).deletingLastPathComponent()
        let canonical = try #require(try frameworks.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let own = ["libvulkan.1.dylib", "libvulkan_kosmickrisp.dylib", "libdxmt-native.dylib"]
        #expect(try opened.get() == Set(own.map { "\(canonical)/\($0)" }))
    }

    // The files with a library's name that a Vulkan context and a Direct3D context on `server` mapped.
    private func librariesOpened(in server: RenderServer) throws -> Set<String> {
        let folder = try #require(ANGLELibraries.folder)
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, limits: .windows, hostVisible: true, direct3D: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.process = renderer.renderServerProcess
            return renderer
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20))
        let ram = TestRAM()
        var instance = VenusCommands.instance(1)
        instance[1] = 0  // no reply
        for (id, capset, commands): (UInt32, UInt32, [UInt32]) in [(1, 4, instance), (2, 7, [])] {
            #expect(R.type(of: try send(gpu, R.contextCreate(id, contextInit: capset), ram: ram)) == 0x1100)
            let done = try send(gpu, R.submit(id, commands, fence: 1 << 41 + UInt64(id), ring: 0), ram: ram)
            #expect(R.type(of: done) == 0x1100)
        }
        return try #require(made.process).contextProcesses.reduce(into: []) { opened, context in
            opened.formUnion(Self.mappedFiles(of: context).filter { $0.hasSuffix(".dylib") })
        }
    }

    private static func mappedFiles(of process: pid_t) -> Set<String> {
        var files: Set<String> = []
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout.size(ofValue: region))
        while proc_pidinfo(process, PROC_PIDREGIONPATHINFO, region.prp_prinfo.pri_address, &region, size) == size {
            files.insert(
                withUnsafeBytes(of: region.prp_vip.vip_path) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                })
            region.prp_prinfo.pri_address += region.prp_prinfo.pri_size
        }
        return files
    }
}
