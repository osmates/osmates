import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The home methods, against an agent that answers as a script says (ADR-0276).
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientHomeFilesTests {
    typealias Requests = GuestAgentClientClipboardTests.Requests

    static let home = HomePlace(user: "me", folder: .documents, path: "Work")
    static let upload = String(repeating: "0a", count: 16)

    // The answer's JSON, since a script runs on another thread.
    private func client(_ answer: [String: Any], data: Data = Data(), log: Requests = Requests()) async throws
        -> any GuestAgent
    {
        let json = try JSONSerialization.data(withJSONObject: answer)
        let agent = try ScriptedAgent { id, method, params, sent in
            log.record(method, params, sent)
            return .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json), data: data)])
        }
        return try await agent.connect()
    }

    private static func entry(_ changes: [String: Any] = [:]) -> [String: Any] {
        ["name": "a.txt", "kind": "file", "size": 3, "modified": 1_800_000_000_000].merging(changes) { $1 }
    }

    @Test func listsAFolder() async throws {
        let log = Requests()
        let client = try await client(
            ["items": [Self.entry(["name": "Old", "kind": "folder"]), Self.entry()], "more": true], log: log)

        let reply = try await client.homeFiles(.list(Self.home, limit: 2, after: .init(isFolder: true, name: "New")))

        #expect(
            reply
                == .page(
                    HomeFilePage(
                        items: [
                            HomeFile(name: "Old", kind: .folder, modified: Date(timeIntervalSince1970: 1_800_000_000)),
                            HomeFile(
                                name: "a.txt", kind: .file, size: 3,
                                modified: Date(timeIntervalSince1970: 1_800_000_000)),
                        ], hasMore: true)))
        let asked = try #require(log.all.first)
        let params = try #require(try JSONSerialization.jsonObject(with: asked.json) as? NSDictionary)
        #expect(asked.method == "home/list")
        #expect(
            params == [
                "place": ["user": "me", "folder": "documents", "path": "Work"], "limit": 2,
                "after": ["folder": true, "name": "New"],
            ])
    }

    // A file's date is the guest's to choose; one no calendar has costs only the date.
    @Test func aDateNoCalendarHasIsLeftOut() async throws {
        let client = try await client(["items": [Self.entry(["modified": Int64.max])], "more": false])
        let reply = try await client.homeFiles(.list(Self.home, limit: 1, after: nil))
        #expect(reply == .page(HomeFilePage(items: [HomeFile(name: "a.txt", kind: .file, size: 3)])))
    }

    @Test(arguments: ["", ".", "..", "a/b", "a\0b", String(repeating: "a", count: HomeFile.maximumName + 1)])
    func aNameThatIsNoneEndsTheConnection(_ name: String) async throws {
        let client = try await client(["items": [Self.entry(["name": name])], "more": false])
        await #expect(throws: ServiceError.self) {
            _ = try await client.homeFiles(.list(Self.home, limit: 1, after: nil))
        }
        #expect(!client.isConnected)
    }

    @Test func moreThanWasAskedForEndsTheConnection() async throws {
        let client = try await client(["items": [Self.entry(), Self.entry()], "more": false])
        await #expect(throws: ServiceError.self) {
            _ = try await client.homeFiles(.list(Self.home, limit: 1, after: nil))
        }
        #expect(!client.isConnected)
    }

    @Test func readsAPiece() async throws {
        let client = try await client(["size": 10, "version": "a-1.2"], data: Data("cde".utf8))
        let reply = try await client.homeFiles(.read(Self.home, offset: 2, length: 3, version: "a-1.2"))
        #expect(reply == .chunk(HomeFileChunk(data: Data("cde".utf8), size: 10, version: "a-1.2")))
    }

    @Test(arguments: [("a\"\r\nX: y", 3), ("b", 3), ("a", 2), ("a", 4)])
    func aPieceThatDoesNotFitEndsTheConnection(_ version: String, _ count: Int) async throws {
        let client = try await client(["size": 10, "version": version], data: Data(count: count))
        await #expect(throws: ServiceError.self) {
            _ = try await client.homeFiles(.read(Self.home, offset: 2, length: 3, version: "a"))
        }
        #expect(!client.isConnected)
    }

    @Test func sendsAPieceAndEndsIt() async throws {
        let log = Requests()
        let client = try await client(Self.entry(), log: log)
        _ = try await client.homeFiles(
            .write(Self.home, upload: Self.upload, offset: 5, data: Data("ab".utf8), begins: false, size: nil))
        let reply = try await client.homeFiles(.finish(Self.home, upload: Self.upload, name: "a.txt"))
        _ = try await client.homeFiles(.discard(Self.home, upload: Self.upload))
        #expect(log.methods == ["home/write", "home/finish", "home/discard"])
        #expect(log.all.first?.data == Data("ab".utf8) && log.all.first?.params["offset"] == "5")
        guard case .file(let file) = reply else {
            Issue.record("\(reply)")
            return
        }
        #expect(file.name == "a.txt" && file.size == 3)
    }

    @Test(arguments: HomeFileRefusal.allCases) func aRefusalIsAnAnswer(_ refusal: HomeFileRefusal) async throws {
        let client = try await client(["refused": refusal.rawValue])
        #expect(try await client.homeFiles(.list(Self.home, limit: 1, after: nil)) == .refused(refusal))
        #expect(client.isConnected)
    }

    // What opening files on both sides asks of a home (ADR-0283).
    @Test func changesAFileByItsVersion() async throws {
        let log = Requests()
        let client = try await client(["size": 3, "version": "a-2"], log: log)
        #expect(try await client.changeHome(.folder(Self.home)) == nil)
        #expect(try await client.changeHome(.remove(Self.home, version: "a-1")) == nil)
        #expect(try await client.changeHome(.replace(Self.home, upload: Self.upload, version: "a-1")) == "a-2")
        #expect(log.methods == ["home/folder", "home/remove", "home/replace"])
        await #expect(throws: (any Error).self) {
            _ = try await client.changeHome(.replace(Self.home, upload: "../a", version: "a-1"))
        }
        #expect(log.methods.count == 3)
    }

    @Test(arguments: HomeFileRefusal.allCases) func aRefusedChangeIsThrown(_ refusal: HomeFileRefusal) async throws {
        let client = try await client(["refused": refusal.rawValue])
        await #expect(throws: refusal) { try await client.changeHome(.remove(Self.home, version: "a-1")) }
        await #expect(throws: refusal) {
            try await client.changeHome(.replace(Self.home, upload: Self.upload, version: "a-1"))
        }
        #expect(client.isConnected)
    }

    @Test func aVersionNoFileHasEndsTheConnection() async throws {
        let client = try await client(["size": 3, "version": "a\r\nX: y"])
        await #expect(throws: ServiceError.self) {
            try await client.changeHome(.replace(Self.home, upload: Self.upload, version: "a-1"))
        }
        #expect(!client.isConnected)
    }

    @Test func aRefusalNobodyKnowsEndsTheConnection() async throws {
        let client = try await client(["refused": "because"])
        await #expect(throws: ServiceError.self) {
            _ = try await client.homeFiles(.list(Self.home, limit: 1, after: nil))
        }
        #expect(!client.isConnected)
    }
}
