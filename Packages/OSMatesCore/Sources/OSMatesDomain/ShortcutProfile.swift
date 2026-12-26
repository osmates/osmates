import Foundation

// How Command reaches a Windows or Linux guest from the machine's window (ADR-0054): Mac Style makes ⌘C Ctrl+C,
// PC Style makes Command the Windows or Super key. Agents' keys go as they name them either way.
public enum ShortcutProfile: String, Codable, Hashable, Sendable, CaseIterable {
    case mac
    case pc

    // Nil for a macOS guest, which gets the Mac's keys as they are; Mac Style when nothing was chosen.
    public static func effective(_ chosen: ShortcutProfile?, for system: GuestOperatingSystem?) -> ShortcutProfile? {
        system == .macOS ? nil : chosen ?? .mac
    }

    public static func validate(for system: GuestOperatingSystem?) throws {
        guard system != .macOS else { throw ShortcutProfileError.notOnMacOS }
    }
}

// What the right Command key is in a Windows or Linux guest in Mac Style (ADR-0291): the same as the left one, or the
// Windows or Super key. PC Style makes both that key.
public enum RightCommandKey: String, Codable, Hashable, Sendable, CaseIterable {
    case shortcuts
    case windows
}

public enum ShortcutProfileError: Error, Codable, Hashable, Sendable, Worded {
    case notOnMacOS

    public func description(in words: Wording) -> String {
        words("macOS machines get the Mac's keys as they are.")
    }
}
