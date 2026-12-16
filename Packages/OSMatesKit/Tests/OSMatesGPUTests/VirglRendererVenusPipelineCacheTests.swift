import CryptoKit
import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// A pipeline cache a program saved goes back to the driver only with the signature Venus gave it, made with the key of
// the machine's slot (ADR-0255). In the renderer's serialized suite, as one renderer lives at a time.
extension VirglRendererTests {
    @Test(.enabled(if: VenusBundle.server != nil)) func givesTheDriverOnlyPipelineCachesItSigned() throws {
        typealias V = VenusCommands
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        let key = SymmetricKey(size: .bits256)
        let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, hostVisible: true)
        try gpu.start {
            try VirglRenderer(libraries: folder, renderServer: server, launch: { try $0.launch(key: hex) })
        }
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        let region = FakeGPUSharedMemory(size: 1 << 22)
        region.update { $0.answersAtOnce = true }
        gpu.attach(sharedMemory: region)
        let ram = TestRAM()
        let size: UInt64 = 1 << 18
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 4), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.createBlob(9, flags: 1, blob: 0, size: size), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.mapBlob(9, at: 0), ram: ram)) == 0x1106)
        let reply = try #require(region.current.mapped[0].flatMap { UnsafeMutableRawPointer(bitPattern: $0.address) })
        var fence: UInt64 = 1 << 40
        func run(_ commands: [UInt32]) throws -> Bool {
            fence += 1
            reply.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
            let done = try send(gpu, R.submit(1, V.seekReply() + commands, fence: fence, ring: 0), ram: ram)
            return R.type(of: done) == 0x1100 && reply.loadUnaligned(as: UInt32.self) == commands[0]
                && reply.loadUnaligned(fromByteOffset: 4, as: Int32.self) == 0
        }
        func data(of cache: UInt64) throws -> [UInt8] {
            try #require(try run(V.pipelineCacheData(of: cache, device: 3, size: 0)))
            let size = reply.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
            try #require(size > 0 && size < 1 << 17)
            try #require(try run(V.pipelineCacheData(of: cache, device: 3, size: size)))
            let written = Int(reply.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            return Array(UnsafeRawBufferPointer(start: reply + 32, count: written))
        }

        fence += 1
        #expect(
            R.type(of: try send(gpu, R.submit(1, V.replyStream(9, size: size), fence: fence, ring: 0), ram: ram))
                == 0x1100)
        for command in [
            V.instance(1), V.physicalDevices(instance: 1, ids: [2]), V.device(3, physicalDevice: 2),
            V.pipelineLayout(42, device: 3, sets: []), V.pipelineCache(50, device: 3),
            V.pipeline(60, device: 3, layout: 42, stages: [1], cache: 50), V.pipelineCache(51, device: 3),
        ] {
            #expect(try run(command), "command \(command[0])")
        }
        let saved = try data(of: 50)
        let empty = try data(of: 51)
        try #require(saved.count > 32 && empty.count > 32)
        let signed = saved.dropLast(32)
        #expect(Array(saved.suffix(32)) == Array(HMAC<SHA256>.authenticationCode(for: signed, using: key)))
        #expect(saved.count > empty.count, "the pipeline's entries")

        var forged = saved
        forged[forged.count / 2] ^= 1
        let given: [(String, [UInt8], [UInt8])] = [
            ("as it was saved", saved, saved),
            ("with a byte changed", forged, empty),
            ("without its signature", Array(signed), empty),
            (
                "with another key's",
                Array(signed)
                    + Array(
                        HMAC<SHA256>.authenticationCode(
                            for: signed, using: SymmetricKey(size: .bits256))), empty
            ),
        ]
        for (index, (name, bytes, kept)) in given.enumerated() {
            let cache = 70 + UInt64(index)
            #expect(try run(V.pipelineCache(cache, device: 3, initialData: bytes)), "\(name)")
            #expect(try data(of: cache).count == kept.count, "\(name)")
        }
        #expect(gpu.counters.lostContexts == 0)
    }
}

extension VenusCommands {
    static func pipelineCache(_ id: UInt64, device: UInt64, initialData: [UInt8] = []) -> [UInt32] {
        let size = UInt64(initialData.count)
        let padded = initialData + [UInt8](repeating: 0, count: (4 - initialData.count % 4) % 4)
        let words = stride(from: 0, to: padded.count, by: 4).map { at in
            padded[at..<at + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        return header(61) + u64(device) + u64(1) + [17] + u64(0) + [0] + u64(size) + u64(size) + words + u64(0)
            + u64(1) + u64(id)
    }

    // Its reply has the size at byte 16 and the data from byte 32; a size of 0 asks for the size alone.
    static func pipelineCacheData(of cache: UInt64, device: UInt64, size: UInt64) -> [UInt32] {
        header(63) + u64(device) + u64(cache) + u64(1) + u64(size) + u64(size)
    }
}
