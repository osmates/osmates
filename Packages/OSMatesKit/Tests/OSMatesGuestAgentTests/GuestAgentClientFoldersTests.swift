import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The folder methods, against an agent that answers as a script says.
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientFoldersTests {
    typealias Requests = GuestAgentClientClipboardTests.Requests

    // The answer's JSON, since a script runs on another thread.
    private func client(_ answer: [String: Any], log: Requests = Requests()) async throws -> any GuestAgent {
        let json = try JSONSerialization.data(withJSONObject: answer)
        let agent = try ScriptedAgent { id, method, params, sent in
            log.record(method, params, sent)
            return .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json), data: Data())])
        }
        return try await agent.connect()
    }

    private static func entry(_ path: String, _ changes: [String: Any] = [:]) -> [String: Any] {
        [
            "path": path, "kind": "file", "size": 3, "mode": 0o644, "owner": 1000, "group": 100,
            "modified": 1_800_000_000_000,
        ].merging(changes) { $1 }
    }

    @Test func listsAFolderAndWhatIsBelowIt() async throws {
        let log = Requests()
        let client = try await client(
            ["items": [Self.entry("b", ["kind": "directory"]), Self.entry("b/a.txt")], "more": true], log: log)

        let reply = try await client.folders(.list(path: "/srv/", depth: 2, limit: 2))

        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            reply
                == .listing(
                    GuestFolderListing(
                        items: [
                            GuestFileEntry(
                                name: "b", path: "/srv/b", kind: .directory, size: 3, mode: 0o644, owner: 1000,
                                group: 100, modified: modified),
                            GuestFileEntry(
                                name: "a.txt", path: "/srv/b/a.txt", kind: .file, size: 3, mode: 0o644, owner: 1000,
                                group: 100, modified: modified),
                        ], hasMore: true)))
        let asked = try #require(log.all.first)
        let params = try #require(try JSONSerialization.jsonObject(with: asked.json) as? NSDictionary)
        #expect(asked.method == "folder/list")
        #expect(params == ["path": "/srv/", "depth": 2, "limit": 2])
    }

    @Test func aWindowsFolderKeepsItsSeparator() async throws {
        let entry: [String: Any] = ["path": "b/a.txt", "kind": "file", "size": 3]
        let client = try await client(["items": [entry], "more": false])
        let reply = try await client.folders(.list(path: #"C:\srv"#, depth: 2, limit: 2))
        #expect(
            reply
                == .listing(
                    GuestFolderListing(items: [
                        GuestFileEntry(name: "a.txt", path: #"C:\srv\b\a.txt"#, kind: .file, size: 3)
                    ])))
    }

    @Test(arguments: [("/srv/a.txt", "a.txt"), ("/", "/")]) func describesAPath(_ path: String, _ name: String)
        async throws
    {
        let client = try await client(Self.entry(""))
        guard case .entry(let entry) = try await client.folders(.describe(path: path)) else {
            Issue.record("not an entry")
            return
        }
        #expect(entry.path == path && entry.name == name)
    }

    @Test(arguments: ["", "..", "../etc", "a//b", "a/b/c", "/etc", "a\0", "../\u{301}a"])
    func anEntryOutsideTheListEndsTheConnection(
        _ path: String
    ) async throws {
        let client = try await client(["items": [Self.entry(path)], "more": false])
        await #expect(throws: ServiceError.self) {
            _ = try await client.folders(.list(path: "/srv", depth: 2, limit: 2))
        }
        #expect(!client.isConnected)
    }

    @Test func moreThanAskedForEndsTheConnection() async throws {
        let client = try await client(["items": [Self.entry("a"), Self.entry("b")], "more": false])
        await #expect(throws: ServiceError.self) { _ = try await client.folders(.list(path: "/srv", limit: 1)) }
        #expect(!client.isConnected)
    }

    @Test func changesAFolder() async throws {
        let log = Requests()
        let client = try await client([:], log: log)
        #expect(try await client.folders(.makeFolder(path: "/a", mode: 0o700, owner: "me")) == .done)
        #expect(try await client.folders(.remove(path: "/a", recursive: true)) == .done)
        #expect(try await client.folders(.move(from: "/a", to: "/b")) == .done)
        #expect(log.methods == ["folder/make", "folder/remove", "folder/move"])
    }

    @Test(arguments: GuestFolderRefusal.allCases) func aRefusalIsAnAnswer(_ refusal: GuestFolderRefusal) async throws {
        let client = try await client(["refused": refusal.rawValue])
        #expect(try await client.folders(.describe(path: "/a")) == .refused(refusal))
        #expect(try await client.folders(.remove(path: "/a", recursive: false)) == .refused(refusal))
        #expect(client.isConnected)
    }

    @Test func aRefusalNobodyKnowsEndsTheConnection() async throws {
        let client = try await client(["refused": "because"])
        await #expect(throws: ServiceError.self) { _ = try await client.folders(.describe(path: "/a")) }
        #expect(!client.isConnected)
    }
}
