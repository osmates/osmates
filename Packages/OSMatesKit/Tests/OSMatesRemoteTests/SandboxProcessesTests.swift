import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesRemote

// A sandbox's programs as a client of its toolbox sees them, over osmatesd's jobs and a fake guest (ADR-0304).
@Suite(.timeLimit(.minutes(1))) struct SandboxProcessesTests {
    static let run = #"{"kind":"exec","shellCommand":"run","stdin":"closed","keepLogs":"on_exit_ttl"}"#

    static func guest() -> FakeGuestAgent {
        let guest = FakeGuestAgent { command in
            guard command.arguments.last == "run" else { return GuestCommandResult(exitCode: 0) }
            return GuestCommandResult(
                exitCode: 3, standardOutput: Data("xin chào\n".utf8), standardError: Data("no\n".utf8))
        }
        guest.endless = ["sleep"]
        guest.refuseToStart("nothing", because: "no such program")
        return guest
    }

    static func frames(_ page: Any?) -> [[String: Any]] {
        (page as? [String: Any])?["frames"] as? [[String: Any]] ?? []
    }

    // A program that runs until it is told, by its id here and in the guest.
    private func sleeping(in sandbox: SandboxGuest) async throws -> (id: String, process: String) {
        let started = sandbox.guest.startedProcesses.count
        let id = try #require(try await sandbox.send("POST", "processes", #"{"argv":["sleep"]}"#)["id"])
        try await eventually { sandbox.guest.startedProcesses.count > started }
        return (id, try #require(sandbox.guest.startedProcesses.last))
    }

    // MARK: - Starting

    @Test func aShellCommandIsWaitedForWithItsOutput() async throws {
        let sandbox = try await SandboxGuest(Self.guest())

        let answer = try await sandbox.send("POST", "processes?waitMs=30000&logs=text", Self.run)

        #expect(answer.status == 201 && answer["state"] == "terminal" && answer["reason"] == "exited")
        #expect(answer.json["exitCode"] as? Int == 3 && answer["shellCommand"] == "run" && answer.json["argv"] == nil)
        #expect(answer["cwd"] == SandboxGuest.folder && answer["kind"] == "exec" && answer["stdin"] == "closed")
        let logs = try #require(answer.json["logs"] as? [String: Any])
        #expect(Self.frames(logs).map { $0["channel"] as? String } == ["stdout", "stderr"])
        #expect(Self.frames(logs).map { $0["data"] as? String } == ["xin chào\n", "no\n"])
        #expect(logs["eof"] as? Bool == true && logs["nextCursor"] as? String == "10.3")
        let command = try #require(sandbox.guest.commands.last)
        #expect(command.arguments == ["/bin/sh", "-c", "run"] && command.user == SandboxGuest.user)
    }

    @Test func aProgramGetsWhatItWasGivenAndItsEnvironmentIsNotShown() async throws {
        let sandbox = try await SandboxGuest(Self.guest())

        let answer = try await sandbox.send(
            "POST", "processes?waitMs=30000",
            #"{"argv":["env","-0"],"cwd":"/srv","env":{"KEY":"s3cret"},"user":"root","timeoutMs":5000,"tag":null}"#)

        #expect(answer.status == 201 && answer.json["argv"] as? [String] == ["env", "-0"])
        #expect(answer["cwd"] == "/srv" && answer["user"] == "root" && answer.json["timeoutMs"] as? Int == 5000)
        #expect(!String(decoding: answer.body, as: UTF8.self).contains("s3cret") && answer.json["logs"] == nil)
        let command = try #require(sandbox.guest.commands.last)
        #expect(command.workingDirectory == "/srv" && command.user == "root" && command.timeout == .seconds(5))
        #expect(command.environment["KEY"] == "s3cret")
    }

    @Test(arguments: [
        ("", 400, "BAD_REQUEST", "JSON"), ("[]", 422, "UNPROCESSABLE_ENTITY", ""),
        (#"{"argv":"ls"}"#, 422, "UNPROCESSABLE_ENTITY", "argv"), ("{}", 400, "BAD_REQUEST", "argv"),
        (#"{"argv":["ls"],"shellCommand":"ls"}"#, 400, "BAD_REQUEST", "argv"),
        (#"{"argv":[]}"#, 400, "BAD_REQUEST", ""), (#"{"argv":["ls"],"cwd":"srv"}"#, 400, "BAD_REQUEST", "srv"),
        (#"{"argv":["ls"],"timeoutMs":3600001}"#, 400, "BAD_REQUEST", ""),
        (#"{"argv":["ls"],"kind":"pty"}"#, 400, "UNSUPPORTED_OPERATION", "pty"),
        (#"{"argv":["ls"],"stdin":"open"}"#, 400, "UNSUPPORTED_OPERATION", "stdin"),
        (#"{"argv":["ls"],"terminal":{"cols":80}}"#, 400, "UNSUPPORTED_OPERATION", "terminal"),
        (#"{"argv":["ls"],"login":true}"#, 400, "UNSUPPORTED_OPERATION", "login"),
        (#"{"argv":["ls"],"keepLogs":"none"}"#, 400, "UNSUPPORTED_OPERATION", "keepLogs"),
        (#"{"argv":["ls"],"nice":5}"#, 400, "UNSUPPORTED_OPERATION", "nice"),
    ])
    func whatIsNotDoneIsRefusedByName(body: String, status: Int, code: String, word: String) async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let answer = try await sandbox.send("POST", "processes", body)
        #expect(answer.status == status && answer.code == code && answer["source"] == "DAYTONA_DAEMON")
        #expect(word.isEmpty || answer.message.contains(word), "\(answer.message)")
        #expect(sandbox.guest.startedProcesses.isEmpty)
    }

    @Test func aProgramThatCannotStartSaysSo() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let waited = try await sandbox.send("POST", "processes?waitMs=30000", #"{"argv":["nothing"]}"#)
        #expect(waited.status == 400 && waited.code == "PROCESS_START_FAILED")
        #expect(waited.message.contains("no such program"))

        let started = try await sandbox.send("POST", "processes", #"{"argv":["nothing"]}"#)
        let id = try #require(started["id"])
        let exit = try await sandbox.send("GET", "processes/\(id)/wait?timeoutMs=0")
        #expect(started.status == 201 && exit["reason"] == "failed" && exit.json["exitCode"] == nil)
        #expect(try await sandbox.send("GET", "processes/\(id)")["state"] == "terminal")
    }

    @Test func outputIsInlinedOnlyForAWait() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        #expect(try await sandbox.send("POST", "processes?logs=text", Self.run).status == 400)
        #expect(try await sandbox.send("POST", "processes?waitMs=1&logs=utf-16", Self.run).status == 400)
        #expect(try await sandbox.send("POST", "processes?waitMs=-1", Self.run).status == 400)
        #expect(sandbox.guest.startedProcesses.isEmpty)
    }

    // MARK: - Waiting and ending

    @Test func aWaitThatEndsFirstLeavesTheProgram() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let (id, process) = try await sleeping(in: sandbox)
        let expired = try await sandbox.send("GET", "processes/\(id)/wait?timeoutMs=1")
        #expect(expired.status == 200 && expired.json as? [String: String] == ["reason": "timed_out"])
        #expect(try await sandbox.send("GET", "processes/\(id)")["state"] == "running")

        sandbox.guest.end(process, exitCode: 0)
        let exit = try await sandbox.send("GET", "processes/\(id)/wait")
        #expect(exit["reason"] == "exited" && exit.json["exitCode"] as? Int == 0)
    }

    @Test(arguments: ["{}", #"{"signal":"SIGKILL"}"#, #"{"signal":"","escalateAfterMs":500,"escalateTo":"SIGKILL"}"#])
    func aSignalEndsAProgramOnce(body: String) async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let (id, _) = try await sleeping(in: sandbox)
        let sent = try await sandbox.send("POST", "processes/\(id)/signals", body)
        #expect(sent.status == 204 && sent.body.isEmpty)
        let exit = try await sandbox.send("GET", "processes/\(id)/wait")
        #expect(exit["reason"] == "signaled" && exit["signal"] == "SIGKILL")
        let again = try await sandbox.send("POST", "processes/\(id)/signals", body)
        #expect(again.status == 409 && again.code == "PROCESS_TERMINAL")
    }

    @Test(arguments: [
        (#"{"signal":"SIGHUP"}"#, "UNSUPPORTED_OPERATION"), (#"{"escalateAfterMs":600001}"#, "BAD_REQUEST"),
        (#"{"to":"SIGTERM"}"#, "UNSUPPORTED_OPERATION"),
    ])
    func anotherSignalLeavesTheProgram(body: String, code: String) async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let (id, _) = try await sleeping(in: sandbox)
        let answer = try await sandbox.send("POST", "processes/\(id)/signals", body)
        #expect(answer.status == 400 && answer.code == code)
        #expect(try await sandbox.send("GET", "processes/\(id)")["state"] == "running")
    }

    @Test func programsAreListedInTheirOrderAndByState() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let ended = try #require(try await sandbox.send("POST", "processes?waitMs=30000", Self.run)["id"])
        let (running, _) = try await sleeping(in: sandbox)
        func ids(_ query: String) async throws -> [String] {
            let items = try await sandbox.send("GET", "processes" + query).json["items"] as? [[String: Any]]
            return try #require(items).compactMap { $0["id"] as? String }
        }

        for (query, expected) in [
            ("", [ended, running]), ("?state=all&kind=exec", [ended, running]), ("?state=running", [running]),
            ("?state=terminal", [ended]), ("?kind=pty", []), ("?name=x", []),
        ] { #expect(try await ids(query) == expected, "\(query)") }
        #expect(try await sandbox.send("GET", "processes?state=lost").status == 400)
    }

    @Test func aProcessThatIsNotThereIsNotFound() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        for path in ["processes/17", "processes/job-0123456789ab", "processes/job-0123456789ab/logs"] {
            let answer = try await sandbox.send("GET", path)
            #expect(answer.status == 404 && answer.code == "PROCESS_NOT_FOUND", "\(path)")
        }
        for (method, path) in [("DELETE", "processes/17"), ("POST", "processes/17/stdin"), ("GET", "git/status")] {
            #expect(try await sandbox.send(method, path).status == 501, "\(method) \(path)")
        }
    }

    // MARK: - Output

    @Test func outputIsReadFromACursor() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let id = try #require(try await sandbox.send("POST", "processes?waitMs=30000", Self.run)["id"])
        func logs(_ query: String) async throws -> SandboxGuestAnswer {
            try await sandbox.send("GET", "processes/\(id)/logs" + query)
        }

        let first = try await logs("?limit=1")
        #expect(Self.frames(first.json).map { $0["data"] as? String } == ["xin chào\n"])
        #expect(first["nextCursor"] == "10.0" && first.json["eof"] as? Bool == false)
        let second = try await logs("?limit=1&cursor=10.0")
        #expect(Self.frames(second.json).map { $0["data"] as? String } == ["no\n"])
        #expect(second["nextCursor"] == "10.3" && second.json["eof"] as? Bool == true)
        let end = try await logs("?cursor=10.3")
        #expect(Self.frames(end.json).isEmpty && end.json["eof"] as? Bool == true)
        let bytes = try await logs("?encoding=base64&cursor=8.3")
        #expect(Self.frames(bytes.json).map { $0["data"] as? String } == ["bwo="])
        for cursor in ["11.0", "1", "-1.0", "1.0.0", "x.y", "99999999999999999999.0"] {
            let refused = try await logs("?cursor=\(cursor)")
            #expect(refused.status == 400 && refused.code == "INVALID_CURSOR", "\(cursor)")
        }
    }

    @Test func aCharacterCutInTwoComesWhole() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let (id, process) = try await sleeping(in: sandbox)
        let bytes = Data("aệ".utf8)
        func logs(_ query: String = "") async throws -> SandboxGuestAnswer {
            try await sandbox.send("GET", "processes/\(id)/logs" + query)
        }

        sandbox.guest.write(bytes.prefix(3), from: process)
        try await eventually { try await logs("?encoding=base64")["nextCursor"] == "3.0" }
        let cut = try await logs()
        #expect(Self.frames(cut.json).map { $0["data"] as? String } == ["a"] && cut["nextCursor"] == "1.0")

        sandbox.guest.write(bytes.dropFirst(3), from: process)
        try await eventually { try await logs("?encoding=base64")["nextCursor"] == "4.0" }
        let rest = try await logs("?cursor=1.0")
        #expect(Self.frames(rest.json).map { $0["data"] as? String } == ["ệ"])
    }

    @Test(
        arguments: [
            ([], 0), ([0x61], 0), ([0xC3], 1), ([0xC3, 0xA0], 0), ([0x61, 0xE1, 0xBB], 2), ([0xE1, 0xBB, 0x87], 0),
            ([0xF0, 0x9F, 0x98], 3), ([0xF0, 0x9F, 0x98, 0x80], 0), ([0x80, 0x80, 0x80, 0x80], 0), ([0xFF], 0),
        ] as [([UInt8], Int)])
    func onlyTheStartOfACharacterWaits(bytes: [UInt8], count: Int) {
        #expect(SandboxLogPage.cutCharacter(at: Data(bytes)) == count)
    }

    // MARK: - Following

    struct Event: Hashable {
        var name: String
        var id: String
        var data: String
    }

    static func events(_ text: Data) -> [Event] {
        String(decoding: text, as: UTF8.self).components(separatedBy: "\n\n").compactMap { block in
            let lines = block.components(separatedBy: "\n")
            func value(_ field: String) -> String? {
                lines.first { $0.hasPrefix(field + ": ") }.map { String($0.dropFirst(field.count + 2)) }
            }
            guard let name = value("event"), let id = value("id"), let data = value("data") else { return nil }
            return Event(name: name, id: id, data: data)
        }
    }

    @Test func aFollowerGetsTheOutputAsItIsWritten() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let (id, process) = try await sleeping(in: sandbox)
        let (fields, body) = try await sandbox.content("GET", "processes/\(id)/logs?follow=true")
        #expect(fields.contains { $0.name == "Content-Type" && $0.value == "text/event-stream" })

        let begun = Self.events(try #require(try await body.next()))
        #expect(begun.map(\.name) == ["state"] && begun.first?.data.contains(#""state":"running""#) == true)
        sandbox.guest.write(Data("one\n".utf8), from: process)
        let written = Self.events(try #require(try await body.next()))
        #expect(written.map(\.name) == ["log"] && written.map(\.id) == ["4.0"])
        #expect(written.first?.data.contains(#""data":"one\n""#) == true)

        sandbox.guest.end(process, exitCode: 0, output: Data("two\n".utf8))
        let rest = Self.events(try await PiecedBody.whole(body))
        #expect(rest.map(\.name) == ["log", "state", "eof"] && rest.allSatisfy { $0.id == "8.0" })
        #expect(rest.dropFirst().first?.data.contains(#""state":"terminal""#) == true)
        #expect(rest.last?.data == #"{"cursor":"8.0"}"#)
    }

    @Test func aFollowerGoesOnAfterItsLastEvent() async throws {
        let sandbox = try await SandboxGuest(Self.guest())
        let id = try #require(try await sandbox.send("POST", "processes?waitMs=30000", Self.run)["id"])
        let (_, body) = try await sandbox.content(
            "GET", "processes/\(id)/logs?follow=true&cursor=0.0", fields: [HTTPField("Last-Event-ID", "10.0")])
        let events = Self.events(try await PiecedBody.whole(body))
        #expect(events.map(\.name) == ["state", "log", "state", "eof"])
        #expect(events.filter { $0.name == "log" }.allSatisfy { $0.data.contains("stderr") })
        let refused = try await sandbox.send(
            "GET", "processes/\(id)/logs?follow=true", fields: [HTTPField("Last-Event-ID", "9000.0")])
        #expect(refused.status == 400 && refused.code == "INVALID_CURSOR")
    }
}
