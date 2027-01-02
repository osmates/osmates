import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// A sandbox's files as a client of its toolbox sees them, over a fake guest's (ADR-0304).
@Suite(.timeLimit(.minutes(1))) struct SandboxFilesTests {
    static let form = [HTTPField("Content-Type", "multipart/form-data; boundary=edge")]

    static func part(_ name: String, _ content: String) -> String {
        "--edge\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"x\"\r\n\r\n\(content)\r\n"
    }

    static func names(_ sandbox: SandboxGuest, in folder: String) async throws -> [String] {
        let listing = try await sandbox.send("GET", "files?path=\(folder)")
        #expect(listing.status == 200, "\(listing.message)")
        return listing.list.compactMap { $0["name"] as? String }
    }

    // MARK: - Uploads

    @Test(arguments: [false, true]) func aNewFileAndItsFoldersAreTheUsers(atomic: Bool) async throws {
        let sandbox = try await SandboxGuest()
        let content = String(repeating: "xin chào\r\n", count: 120_000)
        let answer = try await sandbox.send(
            "POST", "files/upload?path=/work/a/b.txt&atomic=\(atomic)", Self.part("file", content) + "--edge--\r\n",
            fields: Self.form)

        #expect(answer.status == 200 && answer.body.isEmpty, "\(answer.message)")
        #expect(sandbox.guest[file: "/work/a/b.txt"] == Data(content.utf8))
        let folder = GuestFolderRequest.makeFolder(path: "/work/a", owner: SandboxGuest.user)
        #expect(sandbox.guest.folders.requests.contains(folder))
        #expect(try await Self.names(sandbox, in: "/work/a") == ["b.txt"])
        if !atomic { #expect(sandbox.guest.owner(of: "/work/a/b.txt") == SandboxGuest.user) }
    }

    @Test func aFileThereKeepsItsOwnerAndGetsNoFolder() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/etc/app.conf"] = Data("old and longer".utf8)
        let body = Self.part("note", "x") + Self.part("file", "new") + "--edge--"
        let answer = try await sandbox.send("POST", "files/upload?path=/etc/app.conf", body, fields: Self.form)
        #expect(answer.status == 200 && sandbox.guest[file: "/etc/app.conf"] == Data("new".utf8))
        #expect(sandbox.guest.owner(of: "/etc/app.conf") == nil)
        #expect(!sandbox.guest.folders.requests.contains(where: \.isWrite))
    }

    @Test func anAtomicUploadCutShortLeavesTheFileAndNothingBeside() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/work/a"] = Data("old".utf8)
        let answer = try await sandbox.send(
            "POST", "files/upload?path=/work/a&atomic=true", Self.part("file", "new"), fields: Self.form)
        #expect(answer.status == 400 && answer.code == "BAD_REQUEST")
        #expect(sandbox.guest[file: "/work/a"] == Data("old".utf8))
        #expect(try await Self.names(sandbox, in: "/work") == ["a"])
    }

    @Test(arguments: [
        ("files/upload?path=work/a", "INVALID_FILE_PATH"), ("files/upload?path=", "INVALID_FILE_PATH"),
        ("files/upload", "BAD_REQUEST"), ("files/upload?path=/work", "INVALID_FILE_PATH"),
        ("files/upload?path=/new/", "INVALID_FILE_PATH"), ("files/upload?path=/work/a&atomic=1", "BAD_REQUEST"),
    ])
    func anUploadNeedsAPlaceForAFile(path: String, code: String) async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/work/a"] = Data("old".utf8)
        let answer = try await sandbox.send(
            "POST", path, Self.part("file", "new") + "--edge--", fields: Self.form)
        #expect(answer.status == 400 && answer.code == code, "\(answer.message)")
        #expect(sandbox.guest[file: "/work/a"] == Data("old".utf8))
    }

    @Test func anUploadWithoutAFileOrAFormIsRefused() async throws {
        let sandbox = try await SandboxGuest()
        let other = try await sandbox.send(
            "POST", "files/upload?path=/a", Self.part("files", "x") + "--edge--", fields: Self.form)
        #expect(other.status == 400 && other.message.contains("file"))
        let json = try await sandbox.send(
            "POST", "files/upload?path=/a", "{}", fields: [HTTPField("Content-Type", "application/json")])
        #expect(json.status == 400 && json.code == "BAD_REQUEST")
        #expect(sandbox.guest[file: "/a"] == nil)
    }

    @Test func manyFilesAreStoredEachWithItsPath() async throws {
        let sandbox = try await SandboxGuest()
        let body =
            Self.part("files[0].path", "/work/a") + Self.part("files[0].file", "one")
            + Self.part("files[1].file", "lost") + Self.part("files[2].path", "/work/b")
            + Self.part("files[2].file", "") + Self.part("files[3].path", "/work/c")
        let answer = try await sandbox.send("POST", "files/bulk-upload", body, fields: Self.form)

        #expect(answer.status == 200)
        let files = try #require(answer.json["files"] as? [[String: Any]])
        #expect(files.map { $0["path"] as? String } == ["/work/a", "/work/b"])
        #expect(files.map { $0["bytes"] as? Int } == [3, 0])
        let errors = try #require(answer.json["errors"] as? [String])
        #expect(errors.count == 2 && errors[0].contains("files[1]") && errors[1].contains("closing"))
        #expect(sandbox.guest[file: "/work/a"] == Data("one".utf8) && sandbox.guest[file: "/work/b"] == Data())
    }

    @Test func aPathNoFileCanHaveRefusesAllOfThem() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/work/a"] = Data()
        for path in ["work/b", "/work"] {
            let body = Self.part("files[0].path", path) + Self.part("files[0].file", "x") + "--edge--"
            let answer = try await sandbox.send("POST", "files/bulk-upload", body, fields: Self.form)
            #expect(answer.status == 400 && answer.code == "INVALID_FILE_PATH", "\(path)")
        }
        let none = try await sandbox.send(
            "POST", "files/bulk-upload", Self.part("file", "x") + "--edge--", fields: Self.form)
        #expect(none.status == 400 && none.code == "BAD_REQUEST")
    }

    // MARK: - Downloads

    @Test(arguments: [1, GuestFile.maximumChunk, 5 * GuestFile.maximumChunk + 17])
    func aFileIsReadWholeAtItsLength(size: Int) async throws {
        let sandbox = try await SandboxGuest()
        let content = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        sandbox.guest[file: "/work/big file"] = content
        let (fields, body) = try await sandbox.content("GET", "files/download?path=/work/big%20file")
        #expect(fields.contains(HTTPField("Content-Length", String(size))))
        #expect(fields.contains(HTTPField("Content-Type", "application/octet-stream")))
        #expect(try await PiecedBody.whole(body) == content)
    }

    @Test func anEmptyFileIsReadToItsEndWithoutALength() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/proc/1/status"] = Data()
        let (fields, body) = try await sandbox.content("GET", "files/download?path=/proc/1/status")
        sandbox.guest[file: "/proc/1/status"] = Data("Name: init".utf8)
        #expect(!fields.contains { $0.name == "Content-Length" })
        #expect(try await PiecedBody.whole(body) == Data("Name: init".utf8))
    }

    @Test func aFileThatShrinksFailsInsteadOfEnding() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/a"] = Data("longer".utf8)
        let (_, body) = try await sandbox.content("GET", "files/download?path=/a")
        sandbox.guest[file: "/a"] = Data("short".utf8)
        await #expect(throws: SandboxAPIError.self) { _ = try await PiecedBody.whole(body) }
    }

    @Test(arguments: [
        ("files/download?path=/none", 404, "FILE_NOT_FOUND"), ("files/download?path=/work", 400, "INVALID_FILE_PATH"),
        ("files/download?path=work/a", 400, "INVALID_FILE_PATH"), ("files/download", 400, "BAD_REQUEST"),
        ("files/info?path=/none", 404, "FILE_NOT_FOUND"), ("files?path=/none", 404, "FILE_NOT_FOUND"),
        ("files?path=/work/a", 400, "BAD_REQUEST"), ("files?path=/work&depth=0", 400, "BAD_REQUEST"),
        ("files?path=/work&depth=9", 400, "BAD_REQUEST"), ("files/search?path=/&pattern=a", 501, "NOT_IMPLEMENTED"),
    ])
    func aReadSaysWhyItFails(path: String, status: Int, code: String) async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/work/a"] = Data()
        let answer = try await sandbox.send("GET", path)
        #expect(answer.status == status && answer.code == code, "\(answer.message)")
        #expect(answer["source"] == "DAYTONA_DAEMON")
    }

    @Test func manyFilesAreReadAsParts() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/a"] = Data("one\r\n--".utf8)
        sandbox.guest[file: "/chào \"b\""] = Data("two".utf8)
        let (fields, body) = try await sandbox.content(
            "POST", "files/bulk-download", #"{"paths":["/a","/none","/chào \"b\"","/a"]}"#)
        let bytes = try await PiecedBody.whole(body)
        #expect(bytes.starts(with: Data("--".utf8)))

        let type = fields.first { $0.name == "Content-Type" }?.value
        let reader = try MultipartReader(PiecedBody(bytes, of: 50), contentType: type)
        #expect(try await reader.nextPart() == "file")
        #expect(try await reader.text(of: "file", atMost: 100) == "one\r\n--")
        #expect(try await reader.nextPart() == "error")
        let error = try JSONDecoder().decode(
            [String: String].self, from: Data(try await reader.text(of: "error", atMost: 1000).utf8))
        #expect(error["path"] == "/none" && error["code"] == "FILE_NOT_FOUND" && error["source"] == "DAYTONA_DAEMON")
        #expect(try await reader.nextPart() == "file")
        #expect(try await reader.text(of: "file", atMost: 100) == "two")
        #expect(try await reader.nextPart() == nil)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#"filename="/a""#) && text.contains("filename*=UTF-8''%2Fch%C3%A0o%20%22b%22"))
    }

    @Test func aFileThatFailsOnTheWayIsFollowedByItsError() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/a"] = Data("longer".utf8)
        sandbox.guest[file: "/b"] = Data("b".utf8)
        let (fields, body) = try await sandbox.content("POST", "files/bulk-download", #"{"paths":["/a","/b"]}"#)
        sandbox.guest[file: "/a"] = Data("x".utf8)
        let type = fields.first { $0.name == "Content-Type" }?.value
        let reader = try MultipartReader(body, contentType: type)
        var names: [String] = []
        while let name = try await reader.nextPart() { names.append(name) }
        #expect(names == ["file", "error", "file"])
    }

    @Test(arguments: [
        (#"{"paths":[]}"#, 400, "BAD_REQUEST"), ("{", 400, "BAD_REQUEST"), ("{}", 422, "UNPROCESSABLE_ENTITY"),
        (#"{"paths":"/a"}"#, 422, "UNPROCESSABLE_ENTITY"), (#"{"paths":["a"]}"#, 400, "INVALID_FILE_PATH"),
        (#"{"paths":["/work"]}"#, 400, "INVALID_FILE_PATH"),
        (#"{"paths":["/work/a"],"zip":true}"#, 400, "UNSUPPORTED_OPERATION"),
    ])
    func aBulkDownloadThatCannotBeginIsRefused(body: String, status: Int, code: String) async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "/work/a"] = Data()
        let answer = try await sandbox.send("POST", "files/bulk-download", body)
        #expect(answer.status == status && answer.code == code, "\(answer.message)")
    }

    // MARK: - Folders

    @Test func aFolderIsListedToItsDepth() async throws {
        let sandbox = try await SandboxGuest()
        sandbox.guest[file: "\(SandboxGuest.folder)/src/main.py"] = Data("print()".utf8)
        let here = try await sandbox.send("GET", "files")
        #expect(here.list.map { $0["path"] as? String } == ["/app/src"])
        let deep = try await sandbox.send("GET", "files?path=/app&depth=2").list
        #expect(deep.map { $0["path"] as? String } == ["/app/src", "/app/src/main.py"])
        let (folder, file) = (try #require(deep.first), try #require(deep.last))
        #expect(folder["isDir"] as? Bool == true && folder["mode"] as? String == "drwxr-xr-x")
        #expect(
            Set(file.keys) == [
                "name", "path", "isDir", "size", "mode", "permissions", "owner", "group", "modTime", "modifiedAt",
            ])
        #expect(file["size"] as? Int == 7 && file["mode"] as? String == "-rw-r--r--")
        #expect(file["permissions"] as? String == "0644" && file["owner"] as? String == "0")
        #expect(file["modTime"] as? String == "2027-01-15T08:00:00Z" && file["name"] as? String == "main.py")
        let info = try await sandbox.send("GET", "files/info?path=/app/src/main.py").json
        #expect(info as? [String: AnyHashable] == file as? [String: AnyHashable])
    }

    @Test func aListThatIsNotWholeIsRefused() async throws {
        let sandbox = try await SandboxGuest()
        for number in 0...GuestFolderRequest.maximumItems { sandbox.guest[file: "/many/\(number)"] = Data() }
        let answer = try await sandbox.send("GET", "files?path=/many")
        #expect(answer.status == 400 && answer.message.contains("1000"))
    }

    @Test func aFolderIsMadeMovedAndRemoved() async throws {
        let sandbox = try await SandboxGuest()
        let made = try await sandbox.send("POST", "files/folder?path=/work/new&mode=0700")
        #expect(made.status == 201 && made.body.isEmpty)
        let request = GuestFolderRequest.makeFolder(path: "/work/new", mode: 0o700, owner: SandboxGuest.user)
        #expect(sandbox.guest.folders.requests.last == request)
        #expect(try await sandbox.send("POST", "files/folder?path=/work/new&mode=rwx").status == 400)

        sandbox.guest[file: "/work/new/a"] = Data("a".utf8)
        let moved = try await sandbox.send("POST", "files/move?source=/work/new&destination=/work/old")
        #expect(moved.status == 200 && sandbox.guest[file: "/work/old/a"] == Data("a".utf8))
        sandbox.guest[file: "/work/b"] = Data("b".utf8)
        let taken = try await sandbox.send("POST", "files/move?source=/work/b&destination=/work/old/a")
        #expect(taken.status == 409 && taken.code == "CONFLICT")
        #expect(sandbox.guest[file: "/work/old/a"] == Data("a".utf8))
        #expect(try await sandbox.send("POST", "files/move?source=/none&destination=/work/c").status == 404)

        #expect(try await sandbox.send("DELETE", "files?path=/work/b&recursive=false").status == 204)
        let kept = try await sandbox.send("DELETE", "files?path=/work/old")
        #expect(kept.status == 400 && kept.message.contains("recursive"))
        #expect(try await sandbox.send("DELETE", "files?path=/work/old&recursive=1").status == 204)
        #expect(try await sandbox.send("DELETE", "files?path=/work/old&recursive=true").status == 404)
        #expect(try await sandbox.send("DELETE", "files?path=/&recursive=true").code == "FILE_ACCESS_DENIED")
    }
}
