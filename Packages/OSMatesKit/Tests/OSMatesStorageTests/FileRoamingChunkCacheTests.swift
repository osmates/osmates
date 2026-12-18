import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// A prefetch's chunk objects in a folder of the test's own, one folder for each roamingID (ADR-0260 point 8).
@Suite(.timeLimit(.minutes(1))) struct FileRoamingChunkCacheTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-roaming-chunks-\(UUID().uuidString)", directoryHint: .isDirectory)
    let roamingID = RoamingIDs.make()

    func id(_ fill: UInt8) throws -> ChunkID {
        try #require(ChunkID(Data(repeating: fill, count: ChunkID.size)))
    }

    @Test func keepsChunksByMachineAndDiscardsThem() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FileRoamingChunkCache(folder: folder)
        #expect(try cache.held(of: roamingID).isEmpty)

        try cache.keep(Data("one".utf8), as: id(1), of: roamingID)
        try cache.keep(Data("two!".utf8), as: id(2), of: roamingID)
        try cache.keep(Data("other".utf8), as: id(1), of: RoamingIDs.make())

        #expect(try cache.held(of: roamingID) == [try id(1): 3, try id(2): 4])
        #expect(try cache.chunk(id(2), of: roamingID, limit: 4) == Data("two!".utf8))
        #expect(try cache.chunk(id(2), of: roamingID, limit: 3) == nil, "larger than a chunk's object")
        #expect(try cache.chunk(id(3), of: roamingID, limit: 64) == nil)

        try cache.discard([id(1), id(3)], of: roamingID)
        #expect(try cache.held(of: roamingID) == [try id(2): 4])

        try cache.discardAll(of: roamingID)
        try cache.discardAll(of: roamingID)
        #expect(try cache.held(of: roamingID).isEmpty)
    }

    @Test func aFileNotNamedByAChunkIsNoChunk() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FileRoamingChunkCache(folder: folder)
        try cache.keep(Data("one".utf8), as: id(1), of: roamingID)
        try Data("x".utf8).write(to: folder.appending(path: "\(roamingID)/notes.txt"))

        #expect(try cache.held(of: roamingID) == [try id(1): 3])
    }

    @Test func refusesWhatIsntARoamingID() throws {
        let cache = FileRoamingChunkCache(folder: folder)
        #expect(throws: StorageError.self) { try cache.keep(Data(), as: id(1), of: "../escape") }
        #expect(try cache.volume().available > 0)
    }
}
