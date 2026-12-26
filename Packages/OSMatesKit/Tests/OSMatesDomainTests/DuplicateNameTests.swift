import Testing

@testable import OSMatesDomain

@Suite struct DuplicateNameTests {
    private static func copy(_ name: String) -> String { "\(name) copy" }

    @Test(arguments: [
        ("dev", [], "dev copy"), ("dev", ["dev copy"], "dev copy 2"), ("dev copy", ["dev copy"], "dev copy 2"),
        ("dev copy 2", ["dev copy", "dev copy 2"], "dev copy 3"), ("dev 2", [], "dev 2 copy"),
        ("copy", [], "copy copy"),
    ])
    func countsCopies(_ name: String, _ taken: [String], _ expected: String) {
        #expect(DuplicateName.next(for: name, copy: Self.copy) { taken.contains($0) } == expected)
    }

    @Test func aLongNameIsCutToFit() {
        let name = String(repeating: "a", count: MachineName.maximumLength)
        let copy = DuplicateName.next(for: name, copy: Self.copy) { _ in false }
        #expect(copy.count == MachineName.maximumLength && copy.hasSuffix("a copy"))
    }
}
