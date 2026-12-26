import Foundation

// A person's word for a group of machines, such as "work": text on one line, compared as names are (ADR-0284).
public enum MachineTag {
    public static let maximumLength = 64
    public static let maximumCount = 20

    public enum Problem: String, Error, Codable, Hashable, Sendable, CaseIterable, Worded {
        case empty
        case tooLong
        case hiddenCharacters
        case comma
        case tooMany

        public func description(in words: Wording) -> String {
            switch self {
            case .empty: words("Enter a tag.")
            case .tooLong: words("A tag has at most \(MachineTag.maximumLength) characters.")
            case .hiddenCharacters: words("A tag can't have control or invisible characters.")
            case .comma: words("A tag can't have a comma.")
            case .tooMany: words("A machine has at most \(MachineTag.maximumCount) tags.")
            }
        }
    }

    public static func normalized(_ text: String) -> String {
        MachineName.normalized(text)
    }

    public static func key(_ tag: String) -> String {
        MachineName.key(tag)
    }

    // Of a normalized tag. The comma separates tags wherever they are read as a list.
    public static func problem(of tag: String) -> Problem? {
        if tag.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) { return .empty }
        if tag.unicodeScalars.count > maximumLength { return .tooLong }
        if tag.unicodeScalars.contains(where: { GuestText.isControl($0) || GuestText.isHidden($0) }) {
            return .hiddenCharacters
        }
        return tag.contains(",") ? .comma : nil
    }

    // Tags from outside this library, such as another Mac's: what isn't a tag is left out.
    public static func accepted(_ tags: [String]) -> [String] {
        let valid = tags.lazy.map(normalized).filter { problem(of: $0) == nil }
        return Array(unique(valid).prefix(maximumCount))
    }

    // Each tag of a library once, in the order a person reads them.
    public static func all(of machines: some Sequence<[String]>) -> [String] {
        sorted(unique(machines.joined()))
    }

    public static func sorted(_ tags: [String]) -> [String] {
        tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func unique(_ tags: some Sequence<String>) -> [String] {
        var keys: Set<String> = []
        return tags.filter { keys.insert(key($0)).inserted }
    }
}

// Tags one change puts on a machine and takes off it.
public struct MachineTagEdit: Codable, Hashable, Sendable, CustomStringConvertible {
    public var adding: [String]
    public var removing: [String]

    public init(adding: [String] = [], removing: [String] = []) {
        self.adding = adding.map(MachineTag.normalized)
        self.removing = removing.map(MachineTag.normalized)
    }

    // A tag that is there keeps its place and spelling.
    public func applied(to tags: [String]) -> [String] {
        let removed = Set(removing.map(MachineTag.key))
        var kept = tags.filter { !removed.contains(MachineTag.key($0)) }
        var keys = Set(kept.map(MachineTag.key))
        for tag in adding where keys.insert(MachineTag.key(tag)).inserted {
            kept.append(tag)
        }
        return kept
    }

    public func validate(for tags: [String]) throws(MachineTag.Problem) {
        for tag in adding {
            if let problem = MachineTag.problem(of: tag) { throw problem }
        }
        let count = applied(to: tags).count
        if count > MachineTag.maximumCount, count > tags.count { throw .tooMany }
    }

    // In the spelling the library already has, so "Work" and "work" stay one tag.
    public func spelled(as known: [String]) -> MachineTagEdit {
        var edit = self
        edit.adding = adding.map { tag in
            known.first { MachineTag.key($0) == MachineTag.key(tag) } ?? tag
        }
        return edit
    }

    public var description: String {
        (adding.map { "add tag \"\($0)\"" } + removing.map { "remove tag \"\($0)\"" }).joined(separator: ", ")
    }
}
