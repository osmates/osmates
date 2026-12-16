import CVirgl
import Darwin
import Foundation
import OSMatesPlatform
import OSMatesTesting
import Testing

@testable import OSMatesGPU
@testable import OSMatesVirgl

// What a machine's contexts may hold in the Mac's memory together (ADR-0254).
struct ContextMemoryTests {
    // Shared memory that ended contexts left with others counts too, an eighth past the limit.
    @Test func countsWhatEachContextHolds() {
        let contexts = [
            virgl_renderer_context_memory(pid: 10, own: 100, shared: 50),
            virgl_renderer_context_memory(pid: 11, own: 30, shared: 0),
        ]
        let usage = ContextWatch.usage(contexts, shared: 80)
        #expect(usage == ContextWatch.Usage(own: 130, shared: 50, withEnded: 210))
        #expect(usage.held == 180)
        #expect(ContextWatch.usage(contexts, shared: 0).withEnded == 180, "never less than the live contexts'")
    }

    @Test(
        arguments: [
            // physical, guest, Metal's working set, what the contexts may hold, in GiB
            (24, 8, 20, 12), (24, 4, 20, 16), (24, 16, 20, 12), (16, 8, 11, 8), (64, 8, 50, 45), (8, 4, 5, 4),
            (8, 8, 5, 4),
        ] as [(UInt64, UInt64, UInt64, UInt64)])
    func leavesTheGuestAndMacOSTheirs(physical: UInt64, guest: UInt64, workingSet: UInt64, limit: UInt64) {
        #expect(
            RenderServer.contextMemory(guest: guest << 30, physical: physical << 30, workingSet: workingSet << 30)
                == limit << 30)
    }

    @Test func takesAnyGuest() {
        #expect(RenderServer.contextMemory(guest: .max, physical: 8 << 30, workingSet: nil) == 4 << 30)
        #expect(RenderServer.contextMemory(guest: 4 << 30, physical: 16 << 30, workingSet: nil) == 8 << 30)
    }
}

extension VirglRendererTests {
    // The Vulkan loader with a thread in front that opens FILES files, or with none takes memory without end, but for
    // 3 GiB, in a context named "runaway".
    private static let runaway = """
        #include <crt_externs.h>
        #include <fcntl.h>
        #include <pthread.h>
        #include <string.h>
        #include <sys/mman.h>
        #include <unistd.h>

        static void *take(void *unused) {
            for (int i = 0; i < FILES; i++)
                open("/dev/null", O_RDONLY);
            const size_t step = 16 << 20;
            for (size_t taken = 0; !FILES && taken < (size_t)3 << 30; taken += step) {
                char *memory = mmap(NULL, step, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
                if (memory == MAP_FAILED)
                    break;
                memset(memory, 1, step);
                usleep(PAUSE);
            }
            return NULL;
        }

        __attribute__((constructor)) static void start(void) {
            char **arguments = *_NSGetArgv();
            for (int i = 1; i + 1 < *_NSGetArgc(); i++) {
                pthread_t thread;
                if (!strcmp(arguments[i], "--worker-context-name") && !strcmp(arguments[i + 1], "runaway"))
                    pthread_create(&thread, NULL, take, NULL);
            }
        }
        """

    // The context that passes the limit ends within a second, and the guest's others, its OpenGL and the server go on.
    // At 2.5 GiB a second, as fast as one thread can, and with a quarter of the limit in another's shared memory, which
    // counts as that one's: with half, both would hold as much as the limit is passed.
    @Test(
        .enabled(if: VenusBundle.server != nil),
        arguments: [(6000, 0, 0), (0, 0, 0), (6000, 256 << 20, 0), (0, 0, 2000)])
    func endsAContextThatTakesTooMuch(pause: Int, shared: UInt64, files: Int) throws {
        let folder = try #require(ANGLELibraries.folder)
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-runaway-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let server = try RenderServerBundle.make(in: bundle)
        let frameworks = server.executable.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Frameworks")
        let loader = frameworks.appending(path: "libvulkan.1.dylib")
        let real = frameworks.appending(path: "libvulkan.real.dylib")
        try FileManager.default.moveItem(at: loader, to: real)
        try RenderServerBundle.run("/usr/bin/install_name_tool", "-id", "@rpath/libvulkan.real.dylib", real.path)
        try RenderServerBundle.sign(real)
        let source = bundle.appending(path: "runaway.c")
        try Data(Self.runaway.utf8).write(to: source)
        try RenderServerBundle.run(
            "/usr/bin/xcrun", "clang", "-dynamiclib", "-DPAUSE=\(pause)", "-DFILES=\(files)", "-install_name",
            "@rpath/libvulkan.1.dylib", source.path, "-Wl,-reexport_library,\(real.path)", "-o", loader.path)

        let limit: UInt64 = 1 << 30
        let made = Made()
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            let renderer = try VirglRenderer(
                libraries: folder, renderServer: server, contextMemory: limit, contextFiles: 1000)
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

        #expect(try type(R.contextCreate(1, name: "other", contextInit: 4)) == 0x1100)
        let other = try #require(process.contextProcesses.first)
        #expect(try type(R.contextCreate(2, contextInit: 2)) == 0x1100)
        if shared > 0 {
            #expect(try type(R.createBlob(9, flags: 1, blob: 0, size: shared, context: 1)) == 0x1100)
        }
        #expect(try answers(1, fence: 1 << 41))
        #expect(try type(R.contextCreate(3, name: "runaway", contextInit: 4)) == 0x1100)
        let runaway = try #require(process.contextProcesses.first { $0 != other })

        let clock = ContinuousClock()
        var peak: UInt64 = 0
        var passed: ContinuousClock.Instant?
        let deadline = clock.now + .seconds(20)
        while !RenderServerTests.isGone(runaway), clock.now < deadline {
            peak = max(peak, ContextWatch.footprint(of: runaway) ?? 0)
            if passed == nil, peak + shared > limit { passed = clock.now }
            usleep(1000)
        }
        #expect(RenderServerTests.isGone(runaway), "it held \(peak >> 20) MiB")
        if let passed { #expect(clock.now - passed < .seconds(1)) }
        #expect(peak + shared < limit + limit / 4, "\(peak >> 20) MiB")

        #expect(try answers(1, fence: (1 << 41) + 1))
        #expect(try type(R.createBlob(10, flags: 1, blob: 0, size: 16384, context: 1)) == 0x1100)
        #expect(try answers(2, fence: (1 << 41) + 2))
        #expect(process.contextProcesses.contains(other) && !process.hasEnded)
        #expect(try type(R.contextCreate(4, name: "next", contextInit: 4)) == 0x1100)
        #expect(try answers(4, fence: (1 << 41) + 3))
    }

    // A context is refused shared memory past the limit, whoever holds the rest of it, and goes on.
    @Test(.enabled(if: VenusBundle.server != nil))
    func refusesSharedMemoryPastTheLimit() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            try VirglRenderer(libraries: folder, renderServer: VenusBundle.server, contextMemory: 1 << 30)
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()
        func type(_ request: GPURequest) throws -> UInt32 { R.type(of: try send(gpu, request, ram: ram)) }
        func blob(_ resource: UInt32, size: UInt64, context: UInt32) -> GPURequest {
            R.createBlob(resource, flags: 1, blob: 0, size: size, context: context)
        }

        for context: UInt32 in [1, 2] {
            #expect(try type(R.contextCreate(context, contextInit: 4)) == 0x1100)
        }
        #expect(try type(blob(10, size: 1 << 30, context: 1)) == 0x1200)
        #expect(try type(blob(11, size: 512 << 20, context: 1)) == 0x1100)
        #expect(try type(blob(12, size: 512 << 20, context: 2)) == 0x1200)
        #expect(try type(blob(13, size: 16384, context: 1)) == 0x1100)
        #expect(try type(blob(14, size: 16384, context: 2)) == 0x1100)
    }

    // A Vulkan program that asks what it may take hears the limit, as heap and as budget.
    @Test(.enabled(if: VenusBundle.server != nil))
    func tellsVulkanProgramsTheLimit() throws {
        typealias V = VenusCommands
        let folder = try #require(ANGLELibraries.folder)
        let limit: UInt64 = 1 << 30
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start { try VirglRenderer(libraries: folder, renderServer: VenusBundle.server, contextMemory: limit) }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 4), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.createBlob(9, flags: 1, blob: 0, size: 16384), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.mapBlob(9, at: 0), ram: ram)) == 0x1106)
        let address = try #require(region.current.mapped[0]?.address)
        let reply = try #require(UnsafeMutableRawPointer(bitPattern: address))

        for command in [V.instance(1), V.physicalDevices(instance: 1, ids: [2]), V.memoryProperties(of: 2)] {
            let commands = V.replyStream(9, size: 16384) + command
            #expect(R.type(of: try send(gpu, R.submit(1, commands, fence: 1 << 40, ring: 0), ram: ram)) == 0x1100)
        }
        #expect(reply.loadUnaligned(as: UInt32.self) == 152)
        #expect(reply.loadUnaligned(fromByteOffset: 576, as: UInt32.self) == 1, "heaps")
        #expect(reply.loadUnaligned(fromByteOffset: 588, as: UInt64.self) == limit / 8 * 7)
        let budget = reply.loadUnaligned(fromByteOffset: 44, as: UInt64.self)
        #expect(budget > 0 && budget <= limit / 8 * 7)

        // A second program that asks halves what each is told, so that the two together stay under the limit.
        #expect(R.type(of: try send(gpu, R.contextCreate(2, contextInit: 4), ram: ram)) == 0x1100)
        #expect(
            R.type(of: try send(gpu, R.createBlob(10, flags: 1, blob: 0, size: 16384, context: 2), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.mapBlob(10, at: 16384), ram: ram)) == 0x1106)
        let other = try #require(
            region.current.mapped[16384].flatMap { UnsafeMutableRawPointer(bitPattern: $0.address) })
        for command in [V.instance(1), V.physicalDevices(instance: 1, ids: [2]), V.memoryProperties(of: 2)] {
            let commands = V.replyStream(10, size: 16384) + command
            #expect(R.type(of: try send(gpu, R.submit(2, commands, fence: 1 << 40, ring: 0), ram: ram)) == 0x1100)
        }
        let commands = V.replyStream(9, size: 16384) + V.memoryProperties(of: 2)
        #expect(R.type(of: try send(gpu, R.submit(1, commands, fence: (1 << 40) + 1, ring: 0), ram: ram)) == 0x1100)
        let half = limit / 8 * 7 / 2 + (64 << 20)
        for told in [reply, other].map({ $0.loadUnaligned(fromByteOffset: 44, as: UInt64.self) }) {
            #expect(told > 0 && told <= half, "\(told >> 20) MiB")
        }
    }
}

extension VenusCommands {
    // With the budgets. Its reply has the first heap's budget at byte 44, the number of heaps at 576 and the first one's
    // size at 588.
    static func memoryProperties(of physicalDevice: UInt64) -> [UInt32] {
        header(152) + u64(physicalDevice) + u64(1) + [1_000_059_006] + u64(1) + [1_000_237_000] + u64(0) + u64(32)
            + u64(16)
    }
}
