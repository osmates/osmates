import Foundation

enum ConsoleWords {
    static func title(machine: String) -> String {
        String(localized: "Console of “\(machine)”", bundle: .module)
    }

    static var cut: String {
        String(
            localized: "Only the last lines are shown", bundle: .module,
            comment: "A console window's subtitle, when the machine wrote more than the window shows")
    }

    static var gone: String {
        String(
            localized: "The machine was deleted", bundle: .module,
            comment: "A console window's subtitle; what the machine wrote last still shows")
    }

    static var empty: String {
        String(localized: "Nothing Written", bundle: .module, comment: "A machine's console has no text")
    }

    static var emptyDetail: String {
        String(localized: "What the machine writes to its console as it runs shows here.", bundle: .module)
    }

    static var failed: String {
        String(localized: "The console can’t be read", bundle: .module)
    }
}
