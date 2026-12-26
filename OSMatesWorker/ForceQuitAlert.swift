import AppKit

// Force Quit for an app whose windows the worker shows itself, in the Mac's words; a launcher has its own (ADR-0288).
@MainActor
enum ForceQuitAlert {
    nonisolated static func title(_ app: String) -> String {
        String(localized: "Force Quit \(app)…")
    }

    // No button takes Return: only a click on Force Quit loses unsaved changes.
    static func confirms(_ app: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Do you want to force “\(app)” to quit?")
        alert.informativeText = String(localized: "You will lose any unsaved changes.")
        let quit = alert.addButton(withTitle: String(localized: "Force Quit"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func failed(_ app: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(app)” could not be force quit")
        alert.informativeText = String(localized: "Choose View > Show Desktop, then end it in Task Manager.")
        alert.runModal()
    }
}
