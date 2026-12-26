import Foundation

// The end of a machine's console log as the app shows it. The guest writes it, so it is plain lines: every escape and
// control sequence goes, and hidden characters are written as \u{...} (ADR-0288).
public struct ConsoleText: Hashable, Sendable {
    // Read each second while a console window shows.
    public static let readLimit = 256 << 10
    static let lineLimit = 64 << 10
    // A tab takes one byte and shows as eight at most, which no other character passes, so the end always fits.
    static let limit = 9 * readLimit

    public var text: String
    // The log is longer than what was read.
    public var isCut: Bool

    // `log`: at most the last `readLimit` bytes. A cut one starts at its second line, as its first may start inside an
    // escape sequence.
    public init(log: String) {
        // The log's reader drops up to 3 bytes of a character it cut.
        isCut = log.utf8.count > Self.readLimit - 4
        var scalars = log.unicodeScalars[...]
        if isCut, let end = scalars.firstIndex(of: "\n") {
            scalars = scalars[scalars.index(after: end)...]
        }
        var screen = TerminalText(limit: Self.limit, lineLimit: Self.lineLimit)
        for scalar in scalars {
            screen.take(scalar)
        }
        screen.finish()
        text = screen.lines.map { line in
            switch line {
            case .text(let words), .marker(let words): words
            }
        }
        .joined(separator: "\n")
    }

    public var isEmpty: Bool {
        text.allSatisfy(\.isWhitespace)
    }
}
