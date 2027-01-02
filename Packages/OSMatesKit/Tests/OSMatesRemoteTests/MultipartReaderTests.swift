import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesRemote

@Suite(.timeLimit(.minutes(1))) struct MultipartReaderTests {
    struct Part: Hashable {
        var name: String
        var content: String
    }

    static let form = "multipart/form-data; boundary=edge"

    static func parts(_ body: String, of size: Int = 1000) async throws -> [Part] {
        let reader = try MultipartReader(PiecedBody(Data(body.utf8), of: size), contentType: form)
        var parts: [Part] = []
        while let name = try await reader.nextPart() {
            var content = Data()
            while let piece = try await reader.content() {
                #expect(!piece.isEmpty)
                content += piece
            }
            parts.append(Part(name: name, content: String(decoding: content, as: UTF8.self)))
        }
        return parts
    }

    static func part(_ name: String, _ content: String) -> String {
        "--edge\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(content)\r\n"
    }

    // A preamble, padding after a boundary, lines that only begin as a boundary does, and an epilogue.
    @Test(arguments: [1, 2, 3, 7, 64, 4096]) func aBodyReadsTheSameHoweverItIsCut(size: Int) async throws {
        let contents = ["", "one\r\n--edg\r\n--edgeling\r\n--edge-x\r\n-", "\r\n\r\n--", "\r\n--edge \t x"]
        let body =
            "before\r\n"
            + contents.enumerated().map { Self.part("p\($0)", $1) }.joined()
            + "--edge \t\r\n\r\nno header\r\n--edge--\r\nafter --edge\r\n"

        let parts = try await Self.parts(body, of: size)

        #expect(
            parts == contents.enumerated().map { Part(name: "p\($0)", content: $1) }
                + [Part(name: "", content: "no header")])
    }

    @Test func aPartLeftUnreadIsPassedOver() async throws {
        let body = Self.part("a", String(repeating: "x", count: 5000)) + Self.part("b", "b") + "--edge--"
        let reader = try MultipartReader(PiecedBody(Data(body.utf8), of: 100), contentType: Self.form)
        #expect(try await reader.nextPart() == "a")
        #expect(try await reader.content()?.isEmpty == false)
        #expect(try await reader.nextPart() == "b")
        #expect(try await reader.text(of: "b", atMost: 1) == "b")
        #expect(try await reader.content() == nil)
        #expect(try await reader.nextPart() == nil)
        #expect(try await reader.nextPart() == nil)
    }

    @Test(arguments: [
        "", "--edge", "--edge\r\n", "--edge\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx",
        MultipartReaderTests.part("a", "x"), MultipartReaderTests.part("a", "x") + "--edge",
        MultipartReaderTests.part("a", "x") + "--edge-",
    ])
    func aBodyWithoutItsEndIsTruncated(body: String) async throws {
        await #expect(throws: MultipartError.truncated) { _ = try await Self.parts(body) }
    }

    @Test(arguments: [
        ("multipart/form-data; boundary=abc", "abc"), (#"Multipart/Form-Data; Boundary="a b:c""#, "a b:c"),
        ("multipart/form-data; charset=utf-8;boundary=x ;", "x"),
        ("multipart/form-data; boundary=" + String(repeating: "a", count: 70), String(repeating: "a", count: 70)),
    ])
    func aBoundaryIsRead(type: String, boundary: String) {
        #expect(MultipartReader.boundary(of: type) == boundary)
    }

    @Test(arguments: [
        "", "multipart/form-data", "multipart/mixed; boundary=a", "multipart/form-data; boundary=",
        #"multipart/form-data; boundary="a"#, #"multipart/form-data; boundary="a ""#,
        "multipart/form-data; boundary=a; boundary=b", "multipart/form-data; boundary=é",
        "multipart/form-data; boundary=" + String(repeating: "a", count: 71),
    ])
    func aTypeWithoutAUsableBoundaryIsRefused(type: String) {
        #expect(MultipartReader.boundary(of: type) == nil)
        #expect(throws: MultipartError.notAForm) {
            _ = try MultipartReader(PiecedBody(Data(), of: 1), contentType: type)
        }
    }

    @Test func aNameIsReadAsItsSenderQuotedIt() async throws {
        let body = #"form-data; filename="a\"; name=\"b\\"; name="files[0].file""#
        let parts = try await Self.parts("--edge\r\ncontent-disposition: \(body)\r\nX: y\r\n\r\n1\r\n--edge--")
        #expect(parts == [Part(name: "files[0].file", content: "1")])
    }

    @Test(arguments: [
        ("no colon", MultipartError.invalidHeader), (": empty", .invalidHeader),
        ("Content-Disposition: attachment; name=\"a\"", .invalidHeader),
        ("Content-Disposition: form-data; name=\"a", .invalidHeader),
        ("Content-Disposition: form-data;\r\n name=\"a\"", .invalidHeader),
        ("Content-Transfer-Encoding: base64", .encoded("base64")),
    ])
    func aHeaderThatMeansSomethingElseIsRefused(header: String, error: MultipartError) async throws {
        await #expect(throws: error) { _ = try await Self.parts("--edge\r\n\(header)\r\n\r\nx\r\n--edge--") }
    }

    @Test func headersPartsAndValuesHaveLimits() async throws {
        let long = String(repeating: "x", count: MultipartReader.maximumHeader)
        await #expect(throws: MultipartError.headerTooLong) { _ = try await Self.parts("--edge\r\nX: \(long)") }
        let many = String(repeating: "--edge\r\n\r\n\r\n", count: MultipartReader.maximumParts + 1)
        await #expect(throws: MultipartError.tooManyParts) { _ = try await Self.parts(many + "--edge--", of: 9999) }
        let reader = try MultipartReader(
            PiecedBody(Data((Self.part("a", "12345") + "--edge--").utf8), of: 3), contentType: Self.form)
        _ = try await reader.nextPart()
        await #expect(throws: MultipartError.valueTooLong("a")) { _ = try await reader.text(of: "a", atMost: 4) }
    }
}
