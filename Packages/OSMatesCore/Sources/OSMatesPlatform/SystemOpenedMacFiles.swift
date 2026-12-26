import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import UniformTypeIdentifiers

// The Mac's files that are open on both sides, through their descriptors (ADR-0283).
public struct SystemOpenedMacFiles: OpenedMacFiles {
    public init() {}

    public func version(of file: HandedFile) -> MacFileVersion? {
        var status = stat()
        guard fstat(file.handle.fileDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_nlink > 0,
            let path = HostFiles().path(of: file), !Self.isInTrash(path)
        else { return nil }
        return MacFileVersion(
            inode: status.st_ino, size: UInt64(status.st_size), modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: UInt32(status.st_mtimespec.tv_nsec))
    }

    static func isInTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    public func source(of file: HandedFile) throws -> any HostByteSource {
        PositionedSource(handle: file.handle)
    }

    // The room is checked first and the end cut last, so a full disk leaves the file as it was.
    public func overwrite(_ file: HandedFile, with staged: String) throws {
        let source = Darwin.open(staged, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw POSIXError.current }
        defer { close(source) }
        let target = file.handle.fileDescriptor
        var (new, volume) = (stat(), statfs())
        guard fstat(source, &new) == 0, fstatfs(target, &volume) == 0 else {
            throw POSIXError.current
        }
        let free = UInt64(volume.f_bavail) * UInt64(volume.f_bsize)
        guard UInt64(new.st_size) <= free else { throw POSIXError(.ENOSPC) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        while true {
            let count = pread(source, &buffer, buffer.count, offset)
            guard count >= 0 else { throw POSIXError.current }
            if count == 0 { break }
            var written = 0
            while written < count {
                let result = buffer.withUnsafeBytes { bytes in
                    pwrite(target, bytes.baseAddress?.advanced(by: written), count - written, offset + off_t(written))
                }
                guard result > 0 else { throw POSIXError.current }
                written += result
            }
            offset += off_t(count)
        }
        guard ftruncate(target, offset) == 0, fsync(target) == 0 else { throw POSIXError.current }
    }

    public func open(_ path: String, writing: Bool) throws -> HandedFile {
        try handed(path, flags: writing ? O_RDWR : O_RDONLY)
    }

    public func create(_ path: String) throws -> HandedFile {
        try handed(path, flags: O_RDWR | O_CREAT)
    }

    private func handed(_ path: String, flags: Int32) throws -> HandedFile {
        let descriptor = Darwin.open(path, flags | O_CLOEXEC | O_NONBLOCK, 0o644)
        guard descriptor >= 0 else { throw POSIXError.current }
        return HandedFile(
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true),
            name: (path as NSString).lastPathComponent)
    }

    // The Mac's own idea of the name's type, beside the list, which also names types without a declaration on every Mac.
    static let refusedTypes: [UTType] = [
        .executable, .application, .script, .diskImage, .internetLocation, .aliasFile, .symbolicLink, .pluginBundle,
        .systemPreferencesPane, .x509Certificate, .pkcs12,
    ]

    public func opensOnMac(_ name: String) -> Bool {
        let name = LauncherNaming.cleaned(name)
        let ending = (name as NSString).pathExtension.lowercased()
        guard !ending.isEmpty else { return true }
        guard !OpenedFileLimits.refusedExtensions.contains(ending) else { return false }
        guard let type = UTType(filenameExtension: ending) else { return true }
        return !Self.refusedTypes.contains { type.conforms(to: $0) }
    }

    // Terminal runs a program that has no type of its own by its name.
    public func opensOnMac(at path: String) -> Bool {
        let file = URL(filePath: path)
        guard opensOnMac(file.lastPathComponent),
            let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType,
            !Self.refusedTypes.contains(where: { type.conforms(to: $0) })
        else { return false }
        let isNamed = UTType(filenameExtension: file.pathExtension).map { !$0.isDynamic } ?? false
        return isNamed || !FileManager.default.isExecutableFile(atPath: path)
    }

    // A Windows app's launcher would take the file straight back into the guest.
    @MainActor
    public func show(_ path: String) async throws {
        let file = URL(filePath: path)
        let workspace = NSWorkspace.shared
        let chosen =
            ([workspace.urlForApplication(toOpen: file)].compactMap(\.self)
            + workspace.urlsForApplications(toOpen: file)).first {
                Bundle(url: $0)?.bundleIdentifier?.hasPrefix(LauncherNaming.identifierPrefix) != true
            }
        guard let chosen else { throw OpenedFileError.noApp(name: file.lastPathComponent) }
        _ = try await workspace.open([file], withApplicationAt: chosen, configuration: NSWorkspace.OpenConfiguration())
    }
}

// A read of its own through a descriptor others read and write too.
private final class PositionedSource: HostByteSource {
    private let handle: FileHandle
    private let io = BlockingIO()
    private let hasher = SHA256Stream()
    private let offset = Mutex<off_t>(0)

    init(handle: FileHandle) {
        self.handle = handle
    }

    func read(upTo count: Int) async throws -> Data? {
        let start = offset.withLock { $0 }
        let data = try await io.run { [handle] in
            var data = Data(count: count)
            let result = data.withUnsafeMutableBytes { pread(handle.fileDescriptor, $0.baseAddress, count, start) }
            guard result >= 0 else { throw POSIXError.current }
            return data.prefix(result)
        }
        guard !data.isEmpty else { return nil }
        offset.withLock { $0 += off_t(data.count) }
        hasher.update(data)
        return data
    }

    func finish() async throws -> String {
        hasher.hex
    }

    func cancel() async {}
}
