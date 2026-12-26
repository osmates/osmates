// The line a terminal draws, and where the parser is among the sequences it drops (ECMA-48 5.4, 5.6, 8.3).
struct TerminalText {
    static let lineCutMark = "…"

    private enum State {
        case ground
        case escape
        // ESC and intermediates, up to a final character.
        case escapeIntermediate
        case controlSequence
        // OSC, DCS, SOS, PM and APC, up to ST, BEL, CAN or SUB.
        case string
        case stringEscape
    }

    let limit: Int
    let lineLimit: Int
    private(set) var lines: [AsciicastText.Line] = []
    private(set) var isFull = false
    private var state = State.ground
    private var line: [Unicode.Scalar] = []
    private var lineBytes = 0
    private var lineIsCut = false
    private var column = 0
    private var bytes = 0

    init(limit: Int, lineLimit: Int) {
        self.limit = limit
        self.lineLimit = lineLimit
    }

    private static let escape: Unicode.Scalar = "\u{1B}"
    private static let controlSequenceIntroducer: Unicode.Scalar = "\u{9B}"
    private static let stringTerminator: Unicode.Scalar = "\u{9C}"
    // OSC, DCS, SOS, PM and APC, in their C1 forms and as the character after ESC.
    private static let stringOpeners: Set<Unicode.Scalar> = ["\u{9D}", "\u{90}", "\u{98}", "\u{9E}", "\u{9F}"]
    private static let stringsAfterEscape: Set<Unicode.Scalar> = ["]", "P", "X", "^", "_"]
    private static let ends: Set<Unicode.Scalar> = ["\u{07}", "\u{18}", "\u{1A}", stringTerminator]

    mutating func take(_ scalar: Unicode.Scalar) {
        switch state {
        case .ground:
            ground(scalar)
        case .escape:
            if scalar == "[" {
                state = .controlSequence
            } else if Self.stringsAfterEscape.contains(scalar) {
                state = .string
            } else if (0x20...0x2F).contains(scalar.value) {
                state = .escapeIntermediate
            } else if scalar == Self.escape {
                state = .escape
            } else if (0x30...0x7E).contains(scalar.value) {
                state = .ground
            } else {
                state = .ground
                ground(scalar)
            }
        case .escapeIntermediate:
            if (0x30...0x7E).contains(scalar.value) {
                state = .ground
            } else if !(0x20...0x2F).contains(scalar.value) {
                state = .ground
                ground(scalar)
            }
        case .controlSequence:
            if (0x40...0x7E).contains(scalar.value) {
                state = .ground
            } else if !(0x20...0x3F).contains(scalar.value) {
                state = .ground
                ground(scalar)
            }
        case .string:
            if scalar == Self.escape {
                state = .stringEscape
            } else if Self.ends.contains(scalar) {
                state = .ground
            }
        case .stringEscape:
            state = .ground
            if scalar != "\\" {
                state = .escape
                take(scalar)
            }
        }
    }

    private mutating func ground(_ scalar: Unicode.Scalar) {
        switch scalar {
        case Self.escape:
            state = .escape
        case Self.controlSequenceIntroducer:
            state = .controlSequence
        case _ where Self.stringOpeners.contains(scalar):
            state = .string
        case "\n":
            endLine()
        case "\r":
            column = 0
        case "\u{08}":
            column = max(0, column - 1)
        case "\t":
            column = (column / 8 + 1) * 8
        case _ where GuestText.isControl(scalar):
            break
        case _ where GuestText.isHidden(scalar):
            for spelled in GuestText.spelled(scalar).unicodeScalars {
                put(spelled)
            }
        default:
            put(scalar)
        }
    }

    // At the column, over what is there; a column past the line's end pads it with spaces.
    private mutating func put(_ scalar: Unicode.Scalar) {
        let size = String(scalar).utf8.count
        let replaced = column < line.count ? String(line[column]).utf8.count : 0
        let padding = max(0, column - line.count)
        let grows = size - replaced + padding
        guard lineBytes + grows <= lineLimit else {
            lineIsCut = true
            return
        }
        guard bytes + lineBytes + grows <= limit else {
            isFull = true
            return
        }
        if padding > 0 {
            line += Array(repeating: " ", count: padding)
        }
        if column < line.count {
            line[column] = scalar
        } else {
            line.append(scalar)
        }
        lineBytes += grows
        column += 1
    }

    private mutating func endLine() {
        var text = ""
        text.unicodeScalars.append(contentsOf: line)
        if lineIsCut {
            text += Self.lineCutMark
        }
        lines.append(.text(text))
        bytes += lineBytes + 1
        line = []
        lineBytes = 0
        lineIsCut = false
        column = 0
    }

    mutating func mark(_ text: String) {
        if !line.isEmpty || lineIsCut {
            endLine()
        }
        guard bytes + text.utf8.count <= limit else {
            isFull = true
            return
        }
        lines.append(.marker(text))
        bytes += text.utf8.count + 1
        state = .ground
    }

    mutating func finish() {
        if !line.isEmpty || lineIsCut {
            endLine()
        }
    }
}
