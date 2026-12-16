import Darwin
import Foundation
import OSMatesPlatform
import OSMatesVirgl

// The render server's bundle as scripts/build/embed-render-server.sh makes it for the app, signed ad hoc, with an
// identifier of its own, so that the tests' container is not the app's.
enum RenderServerBundle {
    static let identifier = "com.osmates.OSMates.RenderServer.Tests"
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let entitlements = repository.appending(path: "Configs/RenderServer")

    struct Failure: Error {
        var command: String
        var output: String
    }

    // In `bundle`, which stands for the worker's.
    static func make(in bundle: URL, identifier: String = identifier) throws -> RenderServer {
        let helpers = bundle.appending(path: "Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try run(
            repository.appending(path: "scripts/build/embed-render-server.sh").path, ANGLELibraries.frameworks.path,
            helpers.appending(path: "RenderServer.app").path, identifier)
        return RenderServer.inBundle(bundle)
    }

    static func sign(_ code: URL, entitlements name: String? = nil) throws {
        let claims = name.map { ["--entitlements", entitlements.appending(path: "\($0).entitlements").path] } ?? []
        try run(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none"] + claims + [code.path])
    }

    static func run(_ command: String...) throws {
        try run(command)
    }

    static func run(_ command: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: command[0])
        process.arguments = Array(command.dropFirst())
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let said = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(
                command: command.joined(separator: " "), output: String(decoding: said, as: UTF8.self))
        }
    }
}

extension RenderServerProcess {
    // Started by this process, as osmatesd does it; the socket is the caller's to close.
    static func launch(
        _ server: RenderServer, slot: Int = 0, diskLimit: UInt64 = RenderServer.diskLimit
    ) throws -> (process: RenderServerProcess, socket: Int32) {
        let launched = try server.launch(slot: slot, diskLimit: diskLimit)
        return (RenderServerProcess(launched.identifier), dup(launched.socket.fileDescriptor))
    }
}

// The bundle of `make virgl` and `make dxmt`, on a Mac whose GPU runs it.
enum VenusBundle {
    static let server: RenderServer? = {
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-venus-\(getpid())")
        guard let server = try? RenderServerBundle.make(in: bundle), server.unavailability() == nil else { return nil }
        return server
    }()

    // With another library in DXMT's place, or none.
    static func server(direct3D library: URL?) -> RenderServer? {
        var server = server
        server?.direct3D = library
        return server
    }
}
