import Foundation
import OSMatesDomain
import Testing

// A console log's end as the Console window shows it (ADR-0288).
@Suite struct ConsoleTextTests {
    @Test func showsTheLinesABootWrites() {
        let console = ConsoleText(
            log: "\u{1B}[2J\u{1B}[01;01HBdsDxe: starting\r\n"
                + "[\u{1B}[0;32m  OK  \u{1B}[0m] Reached target\r\ndev login: ")
        #expect(console.text == "BdsDxe: starting\n[  OK  ] Reached target\ndev login: ")
        #expect(!console.isCut && !console.isEmpty)
    }

    @Test func nothingATerminalActsOnGetsThrough() {
        let console = ConsoleText(
            log: "a\u{1B}]52;c;aGk=\u{7}b\u{9B}31mc\u{202E}d"
                + "\u{1B}]8;;https://example.com\u{1B}\\link\u{1B}]8;;\u{1B}\\\n")
        #expect(console.text == "abc\\u{202e}dlink")
    }

    @Test func aLogOfSpacesAndControlsIsEmpty() {
        #expect(ConsoleText(log: "").isEmpty)
        #expect(ConsoleText(log: "\u{1B}[2J\r\n \r\n").isEmpty)
    }

    @Test func aCutLogStartsAtItsSecondLine() {
        let line = "0;32m half of a sequence\n"
        let rest = String(repeating: "x", count: ConsoleText.readLimit - line.utf8.count - 4) + "\nend"
        let console = ConsoleText(log: line + rest)
        #expect(console.isCut)
        #expect(!console.text.contains("half") && console.text.hasSuffix("end"))
    }

    // What grows most: tabs pad up to eight columns for a byte, and a hidden character is spelled out.
    @Test(arguments: ["\t\t\t\t\t\t\t\t\t\t\t\t\t\t\tx\n", "\u{AD}", "\u{E0001}\n", "\t\r"])
    func theEndShowsWhateverComesBefore(_ unit: String) {
        let count = (ConsoleText.readLimit - 16) / unit.utf8.count
        let console = ConsoleText(log: String(repeating: unit, count: count) + "\r\nthe end")
        #expect(console.text.hasSuffix("the end"))
        #expect(console.text.utf8.count <= 9 * ConsoleText.readLimit)
    }
}
