import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor
@testable import OSMatesImages

// What the reader unpacks is what the engine's disk writer takes.
@Suite(.timeLimit(.minutes(2))) final class AndroidSystemDiskTests {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "osmates-android-system-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() async throws {
        await AndroidFixture.ready.value
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func theReaderUnpacksWhatTheSystemDiskHolds() {
        #expect(Set(AndroidDisks.slotted + ["super"]) == Set(AndroidImage.Partition.allCases.map(\.rawValue)))
    }

    @Test func aCheckedImageFillsTheSystemDisk() async throws {
        let archive = root.appending(path: "image.zip")
        try AndroidFixture.zip(AndroidFixture.whole).write(to: archive)
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        let images = root.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let reader = AndroidImageReader(mode: .inProcess(trusting: AndroidFixture.trusted.digest))
        _ = try await reader.unpack(input, into: images, limit: 1 << 30).result()

        let disk = root.appending(path: "system.disk")
        try AndroidDisks.writeSystem(images: images, to: disk)

        let bytes = try Data(contentsOf: disk)
        let size = UInt64(bytes.count)
        let location = try GUIDPartitionTable.locate(head: bytes.prefix(8192), diskSize: size)
        let entries = bytes[Int(location.entries.lowerBound)..<Int(location.entries.upperBound)]
        let table = try GUIDPartitionTable.parse(head: bytes.prefix(8192), entries: Data(entries), diskSize: size)
        let names = (AndroidDisks.slotted.flatMap { [$0 + "_a", $0 + "_b"] } + ["misc", "super"]).sorted()
        try #require(table.partitions.count == names.count)
        for (name, partition) in zip(names, table.partitions) where name != "misc" {
            let image = name.hasSuffix("_a") || name.hasSuffix("_b") ? String(name.dropLast(2)) : name
            let content = try Data(contentsOf: images.appending(path: "\(image).img"))
            #expect(bytes[(Int(partition.first) * 512)...].prefix(content.count) == content, "\(name)")
        }
    }
}

// AOSP's image itself, where OSMATES_ANDROID_IMAGE_ZIP names its zip: about 7 GB of room and minutes in a debug build.
@Suite(.enabled(if: AndroidFixture.publishedZip != nil), .timeLimit(.minutes(10)))
struct PublishedAndroidImageTests {
    @Test func isReadUnpackedAndPutOnTheSystemDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-android-published-\(UUID().uuidString)", directoryHint: .isDirectory)
        let images = root.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = try FileHandle(forReadingFrom: URL(filePath: try #require(AndroidFixture.publishedZip)))
        defer { try? input.close() }
        let probe = Bundle(for: AndroidSystemDiskTests.self).bundleURL.deletingLastPathComponent()
            .appending(path: "OSMatesUnpackerProbe")
        let child = AndroidImageReader(executable: probe)
        let clock = ContinuousClock()
        let start = clock.now

        let image = try await child.read(input).result()
        let checked = clock.now
        let again = try await child.unpack(input, into: images, limit: 8 << 30).result()
        let unpacked = clock.now
        let disk = root.appending(path: "system.disk")
        try AndroidDisks.writeSystem(images: images, to: disk)
        let written = clock.now

        #expect(image == again && image.version == "17" && image.pageSize == 4096)
        let allocated = try disk.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize ?? 0
        print("\(image)")
        print("checked in \(checked - start), checked and unpacked in \(unpacked - checked)")
        print("system disk in \(written - unpacked), \(allocated >> 20) MiB on the volume")
    }
}
