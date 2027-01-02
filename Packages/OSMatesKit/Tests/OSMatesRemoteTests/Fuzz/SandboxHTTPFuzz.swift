import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesRemote

// What a program sends the sandbox API, before osmatesd or a guest is asked anything: a form reads the same however it
// arrives, and a path, a JSON body, a boundary or a cursor is taken whole or refused in the API's words (ADR-0103,
// ADR-0304). The first byte picks the reader, and a form's second one the size of its pieces.
enum SandboxHTTPFuzz {
    static let name = "sandbox-http"

    enum Reader: UInt8, CaseIterable {
        case form, process, signal, bulkDownload, boundary, cursor, path, create
    }

    static let target = FuzzTarget(
        name: name, maximumSize: 4096,
        tokens: [
            "--edge", "\r\n--edge", "\r\n--edge--", "\r\n\r\n", "Content-Disposition: form-data; name=\"file\"",
            "; filename=\"", "files[0].path", "files[0].file", "Content-Transfer-Encoding: ", "multipart/form-data",
            "boundary=", "\"argv\":[", "\"shellCommand\":", "\"kind\":\"exec\"", "\"env\":{", "\"timeoutMs\":", "null",
            "\"signal\":\"SIGTERM\"", "\"escalateAfterMs\":", "\"paths\":[\"/", "18446744073709551615.", ".",
            "/sandboxes/v2/toolbox/", "%2F", "?path=", "&recursive=true", "\"image\":\"python\"", "\"lifecycle\":{",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let input = Array(bytes)
        let done = DispatchSemaphore(value: 0)
        Task {
            await run(input)
            done.signal()
        }
        done.wait()
    }

    struct Form: Equatable {
        var parts: [String] = []
        var contents: [Data] = []
        var error: MultipartError?
    }

    // Whether the reader took the input.
    @discardableResult static func run(_ input: [UInt8]) async -> Bool {
        guard let first = input.first, let reader = Reader(rawValue: first % UInt8(Reader.allCases.count)) else {
            return false
        }
        let data = Data(input.dropFirst())
        let text = String(decoding: data, as: UTF8.self)
        switch reader {
        case .form:
            guard let size = data.first else { return false }
            let form = await form(data.dropFirst(), pieces: Int(size) + 1)
            guard await form == self.form(data.dropFirst(), pieces: 4096) else {
                fatalError("\(name): a form read in pieces is another one")
            }
            return form.error == nil
        case .process:
            guard let launch = read(SandboxLaunch.self, data) else { return false }
            guard (launch.argv == nil) != (launch.shellCommand == nil) else {
                fatalError("\(name): a process with two programs or none")
            }
            do {
                try launch.process.validate()
                return true
            } catch is GuestRequestError {
                return false
            } catch {
                fatalError("\(name): a process was refused with \(error)")
            }
        case .signal: return read(SandboxSignal.self, data) != nil
        case .bulkDownload:
            guard let request = read(SandboxBulkDownloadRequest.self, data) else { return false }
            guard !request.paths.isEmpty, request.paths.allSatisfy({ $0.hasPrefix("/") }),
                Set(request.paths).count == request.paths.count
            else { fatalError("\(name): a download of \(request.paths)") }
            return true
        case .boundary:
            guard let boundary = MultipartReader.boundary(of: text) else { return false }
            guard (1...70).contains(boundary.utf8.count), !boundary.contains(where: \.isNewline) else {
                fatalError("\(name): a boundary of \(boundary.utf8.count) bytes")
            }
            return true
        case .cursor:
            guard let cursor = try? SandboxLogCursor(named: text) else { return false }
            guard let again = try? SandboxLogCursor(named: cursor.description), again == cursor else {
                fatalError("\(name): a cursor does not read back")
            }
            return true
        case .path:
            let head = HTTPHead(method: "GET", target: text, fields: [])
            guard let target = SandboxRequestTarget(head) else { return false }
            guard !target.path.isEmpty, !target.path.contains("") else { fatalError("\(name): a path with a hole") }
            return true
        case .create:
            do {
                _ = try SandboxCreateBody(data, key: nil)
                return true
            } catch {
                let refusal = SandboxAPIError(error)
                guard (400..<500).contains(refusal.status) else {
                    fatalError("\(name): a create was refused with \(error)")
                }
                return false
            }
        }
    }

    private static func form(_ body: Data, pieces size: Int) async -> Form {
        var form = Form()
        do {
            let reader = try MultipartReader(
                PiecedBody(Data(body), of: size), contentType: "multipart/form-data; boundary=edge")
            while let name = try await reader.nextPart() {
                form.parts.append(name)
                form.contents.append(Data())
                while let piece = try await reader.content() {
                    guard !piece.isEmpty else { fatalError("\(Self.name): an empty piece") }
                    form.contents[form.contents.count - 1] += piece
                }
            }
        } catch let error as MultipartError {
            form.error = error
            // How much of a part came before its body broke off goes by the pieces.
            if !form.contents.isEmpty { form.contents.removeLast() }
        } catch {
            fatalError("\(name): a form failed with \(error)")
        }
        let length = form.contents.reduce(0) { $0 + $1.count }
        guard length <= body.count else { fatalError("\(name): \(length) bytes of a body of \(body.count)") }
        return form
    }

    private static func read<Body: Decodable>(_ type: Body.Type, _ data: Data) -> Body? {
        do {
            return try SandboxToolboxBody.read(type, from: data)
        } catch let error as SandboxAPIError {
            guard error.status == 400 || error.status == 422 else {
                fatalError("\(name): a body was refused with \(error.status)")
            }
            return nil
        } catch {
            fatalError("\(name): a body was refused with \(error)")
        }
    }

    static func seed(_ label: String, _ reader: Reader, _ text: String, size: UInt8? = nil) -> FuzzSeed {
        FuzzSeed(label, [reader.rawValue] + (size.map { [$0] } ?? []) + Array(text.utf8))
    }

    static let seeds: [FuzzSeed] = [
        seed(
            "upload", .form,
            "--edge\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\"\r\n"
                + "Content-Type: application/octet-stream\r\n\r\none\r\n--edg\r\n--edgeling\r\n--edge--\r\n",
            size: 2),
        seed(
            "bulk-upload", .form,
            "--edge\r\nContent-Disposition: form-data; name=\"files[0].path\"\r\n\r\n/tmp/x\r\n"
                + "--edge\r\nContent-Disposition: form-data; name=\"files[0].file\"; filename=\"x\"\r\n\r\n1\r\n--edge--\r\n",
            size: 15),
        seed("cut-upload", .form, "before\r\n--edge \t\r\n\r\nno header\r\n--edge", size: 0),
        seed(
            "shell-command", .process,
            #"{"kind":"exec","shellCommand":"echo hi","stdin":"closed","keepLogs":"on_exit_ttl"}"#),
        seed(
            "program", .process,
            #"{"argv":["ls","-l"],"cwd":"/srv","env":{"A":"1"},"user":"root","timeoutMs":5000,"tag":null}"#),
        seed("signal", .signal, #"{"signal":"SIGTERM","escalateAfterMs":5000,"escalateTo":"SIGKILL"}"#),
        seed("bulk-download", .bulkDownload, #"{"paths":["/tmp/a","/tmp/b","/tmp/a"]}"#),
        seed("boundary", .boundary, #"multipart/form-data; charset=utf-8; boundary="a b:c""#),
        seed("cursor", .cursor, "4096.17"),
        seed("path", .path, "/sandboxes/v2/toolbox/8c6ae1d2-0000-4000-8000-000000000001/files?path=%2Ftmp&depth=2"),
        seed("create", .create, #"{"image":"python:3.12-slim","name":"two","env":{"A":"1"},"wait_seconds":0}"#),
    ]
}
