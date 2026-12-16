import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// libepoxy ends the process at a call of a function the host's OpenGL lacks, and ANGLE on Metal is OpenGL ES 3.0.
extension VirglRendererTests {
    @Test func goesOnAfterEveryCommandItsOpenGLLacks() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        let target: UInt32 = 8
        let layers: UInt32 = 9
        let buffer: UInt32 = 10
        let bytes: UInt32 = 11
        for resource in [
            R.create3D(target, bind: 1 << 1 | 1 << 3, width: 8, height: 8),
            R.create3D(layers, target: 7, bind: 1 << 1 | 1 << 3, width: 8, height: 8, arraySize: 4),
            R.create3D(buffer, target: 0, format: 64, bind: 1 << 3, width: 256, height: 1),
            R.create3D(bytes, target: 0, format: 64, bind: 1 << 4, width: 256, height: 1),
        ] {
            #expect(R.type(of: try send(gpu, resource, ram: ram)) == 0x1100)
        }

        let red = S.floats(1, 0, 0, 1)
        let layered = S.command(1, 8, [1, layers, 1, 0, 0 | 3 << 16])
        let commands: [(name: String, stream: [UInt32])] = [
            ("clear texture", S.command(47, 0, [target, 0, 0, 0, 0, 8, 8, 1] + red)),
            ("layered target", layered + S.command(5, 0, [1, 0, 1]) + S.command(7, 0, [1 << 2] + red + [0, 0, 0])),
            ("layered depth", layered + S.command(5, 0, [0, 1])),
            ("clear a layered surface", layered + S.command(62, 0, [1 << 1, 1] + red + [0, 0, 8, 8])),
            ("buffer view", S.command(1, 6, [9, buffer, 64, 0, 255, 0o3210]) + S.command(10, 0, [1, 0, 9])),
            ("vertex buffer view", S.command(1, 6, [9, bytes, 64, 0, 255, 0o3210]) + S.command(10, 0, [1, 0, 9])),
            ("images", S.command(35, 0, [1, 0, 1, 1, 0, 0, target])),
            ("shader buffers", S.command(34, 0, [1, 0, 0, 16, bytes])),
            ("atomic buffers", S.command(40, 0, [0, 0, 16, bytes])),
            ("memory barrier", S.command(36, 0, [UInt32.max])),
            ("texture barrier", S.command(39, 0, [3])),
            ("grid", S.command(37, 0, [1, 1, 1, 1, 1, 1, 0, 0])),
            ("indirect grid", S.command(37, 0, [1, 1, 1, 1, 1, 1, bytes, 0])),
            ("no attachments", S.command(38, 0, [8 | 8 << 16, 1])),
            ("tessellation", S.command(32, 0, S.floats(1, 1, 1, 1, 1, 1))),
            ("sample shading", S.command(33, 0, [4])),
            ("polygon stipple", S.command(22, 0, [UInt32](repeating: 1, count: 32))),
            ("clip planes", S.command(23, 0, [UInt32](repeating: 0, count: 32))),
            ("second viewport", S.command(4, 0, [1] + S.floats(4, 4, 0.5, 4, 4, 0.5)) + S.command(15, 0, [1, 0, 8])),
            ("query in a stream", S.command(1, 9, [9, 6 | 1 << 16, 0, bytes]) + S.command(19, 0, [9])),
            ("query to a buffer", S.command(1, 9, [9, 1, 0, bytes]) + S.command(42, 0, [9, bytes, 0, 0, 0, 0])),
            (
                "conditional",
                S.command(1, 9, [9, 1, 0, bytes]) + S.command(26, 0, [9, 0, 0]) + S.command(26, 0, [0, 0, 0])
            ),
            ("indirect draw", S.command(8, 0, [0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0, 0, 0, bytes, 0, 16, 1, 0, 0])),
            ("copy", S.command(17, 0, [layers, 0, 0, 0, 1, target, 0, 0, 0, 0, 8, 8, 1])),
        ]
        for (index, command) in commands.enumerated() {
            let context = UInt32(index + 1)
            #expect(R.type(of: try send(gpu, R.contextCreate(context, name: "feature\(context)"), ram: ram)) == 0x1100)
            for id in [target, layers, buffer, bytes] {
                let attach = R.request(R.header(0x0202, context: context) + R.words(id, 0))
                #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
            }
            _ = try send(gpu, R.submit(context, command.stream, fence: UInt64(context)), ram: ram)
            #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: context)), ram: ram)) == 0x1100)
        }

        // Another context draws as before, and a surface of several layers is its first.
        #expect(R.type(of: try send(gpu, R.contextCreate(100), ram: ram)) == 0x1100)
        #expect(
            R.type(of: try send(gpu, R.request(R.header(0x0202, context: 100) + R.words(layers, 0)), ram: ram))
                == 0x1100)
        let clear =
            S.command(1, 8, [1, layers, 1, 0, 1 | 2 << 16]) + S.command(5, 0, [1, 0, 1])
            + S.command(7, 0, [1 << 2] + S.floats(0, 0, 1, 1) + [0, 0, 0])
        #expect(R.type(of: try send(gpu, R.submit(100, clear), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.attach(layers, [(TestRAM.base, 8 * 8 * 4 * 4)]), ram: ram)) == 0x1100)
        let back = R.transfer3D(layers, box: [0, 0, 1, 8, 8, 1], stride: 8 * 4, toHost: false)
        #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)
        #expect(Array(UnsafeRawBufferPointer(start: ram.bytes, count: 4)) == [255, 0, 0, 255])
    }

    // ANGLE on Metal lists S3TC's formats as four extensions.
    @Test func offersS3TC() throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()

        let caps = try send(gpu, R.request(R.header(0x0109) + R.words(2, 2)), ram: ram)
        try #require(R.type(of: caps) == 0x1103)
        let offered = (105..<113).filter { format in
            caps[caps.startIndex + 24 + 4 + format / 8] & 1 << (format % 8) != 0
        }
        #expect(offered == Array(105..<113), "DXT1 to DXT5 and their sRGB formats")
    }

    // Mesa copies a texture's levels from where a program wrote them into the whole texture.
    @Test(arguments: [false, true]) func copiesS3TC(staged: Bool) throws {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { try VirglRenderer(libraries: folder) }
        defer { gpu.stop() }
        let ram = TestRAM()
        typealias S = VirglStream

        let target: UInt32 = 8
        let level: UInt32 = 9
        let texture: UInt32 = 10
        let vertices: UInt32 = 11
        let staging: UInt32 = 12
        let dxt1: UInt32 = 105
        for resource in [
            R.create3D(target, bind: 1 << 1 | 1 << 3, width: 8, height: 8),
            R.create3D(level, format: dxt1, bind: 1 << 3, width: 8, height: 8),
            R.create3D(texture, format: dxt1, bind: 1 << 3, width: 16, height: 16, lastLevel: 4),
            R.create3D(vertices, target: 0, format: 64, bind: 1 << 4, width: 48, height: 1),
            R.create3D(staging, target: 0, format: 64, bind: 1 << 19, width: 64, height: 1),
        ] {
            #expect(R.type(of: try send(gpu, resource, ram: ram)) == 0x1100)
        }
        let memory: [(id: UInt32, offset: UInt64, size: UInt32)] = [
            (target, 0, 256), (level, 256, 32), (texture, 512, 256), (staging, 1024, 64),
        ]
        for piece in memory {
            let attach = R.attach(piece.id, [(TestRAM.base + piece.offset, piece.size)])
            #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
        }
        #expect(R.type(of: try send(gpu, R.contextCreate(1), ram: ram)) == 0x1100)
        for id in [target, level, texture, vertices, staging] {
            let attach = R.request(R.header(0x0202, context: 1) + R.words(id, 0))
            #expect(R.type(of: try send(gpu, attach, ram: ram)) == 0x1100)
        }

        // Four blocks of one color each: red and green, then blue and white.
        let colors: [UInt32] = [0xF800, 0x07E0, 0x001F, 0xFFFF]
        let blocks: [UInt32] = colors.flatMap { [$0 | $0 << 16, 0] }
        ram.bytes.advanced(by: staged ? 1024 : 256).copyMemory(from: blocks, byteCount: 32)
        if staged {
            let upload = S.command(45, 0, [level, 0, 1 << 3, 16, 32, 0, 0, 0, 8, 8, 1, staging, 0, 0])
            #expect(R.type(of: try send(gpu, R.submit(1, upload), ram: ram)) == 0x1100)
        } else {
            let upload = R.transfer3D(level, box: [0, 0, 0, 8, 8, 1], stride: 16)
            #expect(R.type(of: try send(gpu, upload, ram: ram)) == 0x1100)
        }

        // The whole level, then its white block over its red one.
        var stream = S.command(17, 0, [texture, 1, 0, 0, 0, level, 0, 0, 0, 0, 8, 8, 1])
        stream += S.command(17, 0, [texture, 1, 0, 0, 0, texture, 1, 4, 4, 0, 4, 4, 1])
        stream += S.command(1, 8, [1, target, 1, 0, 0])
        stream += S.command(1, 1, [2, 0, 0, 0xF << 27] + [UInt32](repeating: 0, count: 7))
        stream += S.command(1, 3, [3, 0, 0, 0, 0])
        stream += S.command(1, 2, [4, 1 << 1 | 1 << 29] + S.floats(1) + [0, 0] + S.floats(1) + [0, 0, 0])
        stream += S.command(1, 5, [5, 0, 0, 0, 31])
        stream += S.shader(6, type: 0, Self.texturedVertices) + S.shader(7, type: 1, Self.texturedPixels)
        stream += S.command(2, 1, [2]) + S.command(2, 3, [3]) + S.command(2, 2, [4]) + S.command(2, 5, [5])
        stream += S.command(31, 0, [6, 0]) + S.command(31, 0, [7, 1])
        stream += S.command(5, 0, [1, 0, 1])
        stream += S.command(4, 0, [0] + S.floats(4, 4, 0.5, 4, 4, 0.5))
        stream += S.inlineWrite(vertices, S.floats(-1, -1, 0, 0, 3, -1, 2, 0, -1, 3, 0, 2))
        stream += S.command(6, 0, [16, 0, vertices])
        stream += S.command(1, 6, [9, texture, dxt1, 0, 1 | 1 << 8, 0 | 1 << 3 | 2 << 6 | 3 << 9])
        stream += S.command(10, 0, [1, 0, 9])
        stream += VirglStream.Sampler().create(10) + S.command(18, 0, [1, 0, 10])
        stream += S.command(8, 0, [0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0])
        #expect(R.type(of: try send(gpu, R.submit(1, stream, fence: 1), ram: ram)) == 0x1100)
        let back = R.transfer3D(target, box: [0, 0, 0, 8, 8, 1], stride: 32, toHost: false)
        #expect(R.type(of: try send(gpu, back, ram: ram)) == 0x1100)

        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            Array(UnsafeRawBufferPointer(start: ram.bytes + (y * 8 + x) * 4, count: 3))
        }
        #expect(pixel(1, 1) == [255, 255, 255], "the white block copied over the red one")
        #expect(pixel(6, 1) == [0, 255, 0])
        #expect(pixel(1, 6) == [255, 0, 0], "blue, in BGRA")
        #expect(pixel(6, 6) == [255, 255, 255])
        #expect(gpu.counters.lostContexts == 0 && gpu.counters.rendererErrors == 0)
    }

    static let texturedVertices = """
        VERT
        DCL IN[0]
        DCL OUT[0], POSITION
        DCL OUT[1], GENERIC[0]
        DCL TEMP[0]
        IMM[0] FLT32 {    0.0000,     1.0000,     0.0000,     0.0000}
        MOV TEMP[0].xy, IN[0].xyxx
        MOV TEMP[0].zw, IMM[0].xxxy
        MOV OUT[0], TEMP[0]
        MOV TEMP[0].xy, IN[0].zwxx
        MOV OUT[1], TEMP[0]
        END
        """

    static let texturedPixels = """
        FRAG
        DCL IN[0], GENERIC[0], PERSPECTIVE
        DCL OUT[0], COLOR
        DCL SAMP[0]
        DCL SVIEW[0], 2D, FLOAT
        DCL TEMP[0]
        TEX TEMP[0], IN[0], SAMP[0], 2D
        MOV OUT[0], TEMP[0]
        END
        """
}
