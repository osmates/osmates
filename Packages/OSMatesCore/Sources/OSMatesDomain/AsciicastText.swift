import Foundation

// Nothing a terminal acts on survives: every escape and control sequence goes (ADR-0107 point 12).
public struct AsciicastText: Hashable, Sendable {
    public enum Line: Hashable, Sendable {
        case text(String)
        // An `m` event, such as the program's exit.
        case marker(String)
    }

    public static let lineCutMark = TerminalText.lineCutMark

    public var lines: [Line]
    // The reader kept only the cast's start, or the text passed its limit.
    public var isCut: Bool
    // Event lines that are not `[time, code, text]`.
    public var unreadable: Int

    public init(lines: [Line] = [], isCut: Bool = false, unreadable: Int = 0) {
        self.lines = lines
        self.isCut = isCut
        self.unreadable = unreadable
    }

    private struct Header: Decodable {
        var version: Int
    }

    private struct Event: Decodable {
        var code: String
        var text: String

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            _ = try container.decode(Double.self)
            code = try container.decode(String.self)
            text = try container.decode(String.self)
        }
    }

    // It parses the guest's bytes, so it has the fuzz target `cast-text` (ADR-0103).
    public static func render(_ cast: Data, isCut: Bool, limit: Int = 8 << 20, lineLimit: Int = 64 << 10) throws
        -> AsciicastText
    {
        var (rows, rest) = AuditLine.lines(of: cast)
        if rest != nil, !isCut {
            rows.append(rest ?? Data())
        }
        guard let first = rows.first, (try? JSONDecoder().decode(Header.self, from: first))?.version == 2 else {
            throw AsciicastTextError.notAVersion2Cast
        }
        var screen = TerminalText(limit: limit, lineLimit: lineLimit)
        var unreadable = 0
        for row in rows.dropFirst() where !screen.isFull {
            guard let event = try? JSONDecoder().decode(Event.self, from: row) else {
                unreadable += 1
                continue
            }
            switch event.code {
            case "o":
                for scalar in event.text.unicodeScalars where !screen.isFull {
                    screen.take(scalar)
                }
            case "m":
                screen.mark(GuestText.escaped(event.text))
            default:
                continue
            }
        }
        screen.finish()
        return AsciicastText(lines: screen.lines, isCut: isCut || screen.isFull, unreadable: unreadable)
    }
}

public enum AsciicastTextError: Error, Hashable, Sendable {
    case notAVersion2Cast
}

extension AsciicastTextError: HostTextConvertible {
    public var text: HostText {
        switch self {
        case .notAVersion2Cast: "The output is not an asciicast of version 2."
        }
    }
}
