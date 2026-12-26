// "Dev copy", then "Dev copy 2"; a copy of "Dev copy" goes on counting.
public enum DuplicateName {
    public static func next(for name: String, copy: (String) -> String, isTaken: (String) -> Bool) -> String {
        let base = original(name, suffix: copy(""))
        for number in 1...10_000 {
            let candidate = fitted(base) { number == 1 ? copy($0) : "\(copy($0)) \(number)" }
            if !isTaken(candidate) { return candidate }
        }
        return name
    }

    private static func original(_ name: String, suffix: String) -> String {
        var base = Substring(name)
        if let space = base.lastIndex(of: " "), base[base.index(after: space)...].allSatisfy(\.isWholeNumber) {
            let counted = base[..<space]
            if counted.hasSuffix(suffix) { base = counted }
        }
        guard !suffix.isEmpty, base.hasSuffix(suffix), base.count > suffix.count else { return name }
        return String(base.dropLast(suffix.count))
    }

    private static func fitted(_ base: String, _ name: (String) -> String) -> String {
        var base = base
        while !base.isEmpty, name(base).unicodeScalars.count > MachineName.maximumLength {
            base.removeLast()
        }
        return MachineName.normalized(name(base))
    }
}
