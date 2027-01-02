import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct GuestFoldersTests {
    @Test(arguments: [
        GuestFolderRequest.list(path: "a", limit: 1), .list(path: "/a", depth: 0, limit: 1),
        .list(path: "/a", depth: 9, limit: 1), .list(path: "/a", limit: 0), .list(path: "/a", limit: 1001),
        .describe(path: "/a\0"), .makeFolder(path: "/a", mode: 0o10000), .makeFolder(path: "/a", owner: ""),
        .remove(path: "a", recursive: true), .move(from: "/a", to: "b"),
    ]) func refusesWhatNoAgentTakes(_ request: GuestFolderRequest) {
        #expect(throws: GuestRequestError.self) { try GuestRequest.folders(request).validate() }
    }

    @Test(arguments: [
        GuestFolderRequest.list(path: "/", depth: 8, limit: 1000), .describe(path: #"C:\Users"#),
        .makeFolder(path: "/a", mode: 0o1777, owner: "1000:1000"), .remove(path: "/a", recursive: false),
        .move(from: "/a", to: "/b"),
    ]) func takesTheRest(_ request: GuestFolderRequest) throws {
        try GuestRequest.folders(request).validate()
        let data = try JSONEncoder().encode(GuestRequest.folders(request))
        #expect(try JSONDecoder().decode(GuestRequest.self, from: data) == .folders(request))
    }

    @Test func aFakeGuestKeepsItsFolders() async throws {
        let guest = FakeGuestAgent()
        guest[file: "/srv/b/a.txt"] = Data("one".utf8)
        #expect(try await guest.folders(.makeFolder(path: "/srv/c/d", mode: 0o700)) == .done)
        #expect(try await guest.folders(.makeFolder(path: "/srv/b/a.txt/e")) == .refused(.notAFolder))

        guard case .listing(let listing) = try await guest.folders(.list(path: "/srv", depth: 2, limit: 3)) else {
            Issue.record("no listing")
            return
        }
        #expect(listing.items.map(\.path) == ["/srv/b", "/srv/b/a.txt", "/srv/c"] && listing.hasMore)
        #expect(listing.items.map(\.kind) == [.directory, .file, .directory])

        #expect(try await guest.folders(.move(from: "/srv/b/a.txt", to: "/srv/c")) == .refused(.isAFolder))
        #expect(try await guest.folders(.move(from: "/srv/b/a.txt", to: "/srv/c/a.txt")) == .done)
        #expect(guest[file: "/srv/c/a.txt"] == Data("one".utf8))
        #expect(try await guest.folders(.remove(path: "/srv/c", recursive: false)) == .refused(.notEmpty))
        #expect(try await guest.folders(.remove(path: "/srv/c", recursive: true)) == .done)
        #expect(try await guest.folders(.describe(path: "/srv/c/a.txt")) == .refused(.noSuchFile))
        #expect(try await guest.folders(.remove(path: "/", recursive: true)) == .refused(.denied))
    }
}
