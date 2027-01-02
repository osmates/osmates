import Foundation
import OSMatesApplication

enum MultipartError: Error, Hashable, CustomStringConvertible {
    case notAForm
    // The body ended before its closing delimiter.
    case truncated
    case tooManyParts
    case headerTooLong
    case invalidHeader
    case encoded(String)
    case valueTooLong(String)

    var description: String {
        switch self {
        case .notAForm: "The Content-Type is not multipart/form-data with a boundary of 1 to 70 characters."
        case .truncated: "The multipart body ends before its closing delimiter."
        case .tooManyParts: "The multipart body has more than \(MultipartReader.maximumParts) parts."
        case .headerTooLong: "A part's header is longer than \(MultipartReader.maximumHeader) bytes."
        case .invalidHeader: "A part's header can't be read."
        case .encoded(let encoding): "A part is encoded as \(encoding); parts are sent as they are."
        case .valueTooLong(let name): "The value of \(name) is too long."
        }
    }
}

// A multipart/form-data body (RFC 7578, RFC 2046) part by part as it arrives, holding at most what the source gave last
// and one delimiter or header. One caller at a time.
actor MultipartReader {
    static let maximumParts = 10_000
    static let maximumHeader = 16 << 10
    // Spaces a transport left after a boundary (RFC 2046 section 5.1.1).
    private static let maximumPadding = 1 << 10

    private enum Place {
        case beforeParts, inPart, afterPart, atEnd
    }

    private enum Ending {
        case part, body, content, undecided
    }

    private let source: any HTTPBodySource
    private let delimiter: Data
    // The first delimiter needs no line before it.
    private var buffer = Data("\r\n".utf8)
    private var place = Place.beforeParts
    private var parts = 0

    init(_ source: any HTTPBodySource, contentType: String?) throws {
        guard let boundary = contentType.flatMap(Self.boundary(of:)) else { throw MultipartError.notAForm }
        self.source = source
        delimiter = Data("\r\n--\(boundary)".utf8)
    }

    // The next part's name, empty when it has none, once the rest of the part before was read and dropped. Nil after
    // the closing delimiter, with the body read to its end.
    func nextPart() async throws -> String? {
        while place == .beforeParts || place == .inPart { _ = try await content() }
        guard place == .afterPart else {
            while try await source.next() != nil {}
            return nil
        }
        parts += 1
        guard parts <= Self.maximumParts else { throw MultipartError.tooManyParts }
        let name = try Self.name(in: try await header())
        place = .inPart
        return name
    }

    // The part's next bytes, never none, or nil at its end.
    func content() async throws -> Data? {
        guard place == .beforeParts || place == .inPart else { return nil }
        while true {
            guard let found = buffer.range(of: delimiter) else {
                let kept = min(buffer.count, delimiter.count - 1)
                if buffer.count > kept { return take(buffer.count - kept) }
                try await fill()
                continue
            }
            if found.lowerBound > buffer.startIndex { return take(found.lowerBound - buffer.startIndex) }
            let (ending, length) = whatFollows(found.upperBound)
            switch ending {
            case .undecided: try await fill()
            // A line that only begins as the delimiter does.
            case .content: return take(delimiter.count)
            case .part, .body:
                _ = take(delimiter.count + length)
                place = ending == .part ? .afterPart : .atEnd
                return nil
            }
        }
    }

    // A part that is a short value.
    func text(of name: String, atMost limit: Int) async throws -> String {
        var value = Data()
        while let piece = try await content() {
            value += piece
            guard value.count <= limit else { throw MultipartError.valueTooLong(name) }
        }
        guard let text = String(validating: value, as: UTF8.self) else { throw MultipartError.invalidHeader }
        return text
    }

    private func take(_ count: Int) -> Data {
        let taken = Data(buffer.prefix(count))
        buffer = buffer.dropFirst(count)
        return taken
    }

    private func fill() async throws {
        guard let next = try await source.next() else { throw MultipartError.truncated }
        buffer = Data(buffer) + next
    }

    // What follows a boundary: padding and a line's end before a part, two hyphens at the body's end.
    private func whatFollows(_ index: Data.Index) -> (Ending, length: Int) {
        let rest = buffer[index...]
        if rest.first == UInt8(ascii: "-") {
            guard let second = rest.dropFirst().first else { return (.undecided, 0) }
            return second == UInt8(ascii: "-") ? (.body, 2) : (.content, 0)
        }
        let padding = rest.prefix(Self.maximumPadding).prefix { $0 == 0x20 || $0 == 0x09 }.count
        let line = rest.dropFirst(padding).prefix(2)
        if line.elementsEqual([0x0D, 0x0A]) { return (.part, padding + 2) }
        return line.isEmpty || line.elementsEqual([0x0D]) ? (.undecided, 0) : (.content, 0)
    }

    // The header's lines, without the empty one after them.
    private func header() async throws -> [String] {
        let end = Data("\r\n\r\n".utf8)
        while true {
            if buffer.starts(with: end.prefix(2)) {
                _ = take(2)
                return []
            }
            if let found = buffer.prefix(Self.maximumHeader).range(of: end) {
                let lines = take(found.upperBound - buffer.startIndex).dropLast(end.count)
                return String(decoding: lines, as: UTF8.self).components(separatedBy: "\r\n")
            }
            guard buffer.count < Self.maximumHeader else { throw MultipartError.headerTooLong }
            try await fill()
        }
    }

    // MARK: - Headers

    private static func name(in header: [String]) throws -> String {
        var name: String?
        for line in header {
            // A line that goes on from the one before begins with a space, and no form's sender writes one.
            guard let colon = line.firstIndex(of: ":"), colon > line.startIndex, line.first?.isWhitespace == false,
                !line.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0 })
            else { throw MultipartError.invalidHeader }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "content-disposition":
                guard name == nil, let (kind, parameters) = Self.parameters(of: value), kind == "form-data" else {
                    throw MultipartError.invalidHeader
                }
                name = parameters["name"] ?? ""
            case "content-transfer-encoding":
                guard ["7bit", "8bit", "binary"].contains(value.lowercased()) else {
                    throw MultipartError.encoded(value)
                }
            default: break
            }
        }
        return name ?? ""
    }

    static func boundary(of contentType: String) -> String? {
        guard let (kind, parameters) = Self.parameters(of: contentType), kind == "multipart/form-data",
            let boundary = parameters["boundary"], (1...70).contains(boundary.utf8.count), boundary.last != " "
        else { return nil }
        let others = Set("'()+_,-./:=? ".utf8)
        let isValid = boundary.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "a")...UInt8(ascii: "z"):
                true
            default: others.contains(byte)
            }
        }
        return isValid ? boundary : nil
    }

    // `value; name=token; name="quoted \" string"`, the value and the names in lower case.
    private static func parameters(of header: String) -> (value: String, parameters: [String: String])? {
        var rest = Substring(header)
        let value = take(from: &rest) { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        var parameters: [String: String] = [:]
        while rest.popFirst() != nil {
            _ = take(from: &rest) { $0 == " " || $0 == "\t" }
            if rest.isEmpty { break }
            let name = take(from: &rest) { !"=; \t".contains($0) }.lowercased()
            guard !name.isEmpty, rest.popFirst() == "=" else { return nil }
            var text = ""
            if rest.first == "\"" {
                rest.removeFirst()
                var isClosed = false
                while !isClosed {
                    guard let character = rest.popFirst() else { return nil }
                    switch character {
                    case "\"": isClosed = true
                    case "\\":
                        guard let escaped = rest.popFirst() else { return nil }
                        text.append(escaped)
                    default: text.append(character)
                    }
                }
            } else {
                text = String(take(from: &rest) { !"; \t".contains($0) })
            }
            _ = take(from: &rest) { $0 == " " || $0 == "\t" }
            guard rest.isEmpty || rest.first == ";", parameters.updateValue(text, forKey: name) == nil else {
                return nil
            }
        }
        return (value, parameters)
    }

    private static func take(from rest: inout Substring, while matches: (Character) -> Bool) -> Substring {
        let taken = rest.prefix(while: matches)
        rest = rest[taken.endIndex...]
        return taken
    }
}
