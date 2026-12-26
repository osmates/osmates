import Foundation
import OSMatesSeamlessWire

// The files the person opened with a launcher, opened here as macOS gives them to this process alone, until the worker's
// session takes them (ADR-0283).
@MainActor
public final class FilesToOpen {
    public private(set) var urls: [URL] = []

    public init() {}

    public var isEmpty: Bool { urls.isEmpty }

    // False when they are more than one opening takes, or something else than files.
    public func add(_ opened: [URL]) -> Bool {
        guard urls.count + opened.count <= WireLimits.openedFiles, opened.allSatisfy(\.isFileURL) else { return false }
        urls += opened
        return true
    }

    // The names of those that did not open.
    public func send(over host: SeamlessHost) -> [String] {
        let opened = urls.map { url in (url.lastPathComponent, Self.open(url)) }
        urls = []
        let files = opened.compactMap(\.1)
        if !files.isEmpty {
            host.send(.open(files.map { WireOpenedFile(isWritable: $0.isWritable) }), files: files.map(\.handle))
        }
        return opened.filter { $0.1 == nil }.map(\.0)
    }

    // A folder does not open for writing, nor does the worker take one.
    static func open(_ url: URL) -> (handle: FileHandle, isWritable: Bool)? {
        let path = url.path(percentEncoded: false)
        for (flags, isWritable) in [(O_RDWR, true), (O_RDONLY, false)] {
            let descriptor = Darwin.open(path, flags | O_CLOEXEC | O_NONBLOCK)
            if descriptor >= 0 {
                return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), isWritable)
            }
        }
        return nil
    }
}
