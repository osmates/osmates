import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What files open on both sides ask and tell the person (ADR-0283): a sheet on the machine's window while it shows, else
// an alert of its own, one at a time.
@MainActor
final class OpenedFileAlerts {
    weak var window: MachineWindowController?
    weak var appsOnly: AppsOnlyController?
    weak var model: MachineWindowModel?
    private var last: Task<Void, Never>?
    private var shown: NSWindow?
    private var isClosed = false

    nonisolated init() {}

    nonisolated var questions: OpenedFileQuestions {
        OpenedFileQuestions(
            mayAsk: { [weak self] in await self?.window?.isInFront == true },
            openOnMac: { [weak self] name in await self?.openOnMac(name) ?? false },
            choose: { [weak self] name, problem in await self?.choose(name, problem) ?? .unanswered },
            savedBeside: { [weak self] name, newName in await self?.savedBeside(name, newName) },
            tell: { [weak self] step, reason in await self?.tell(step, reason) })
    }

    // Neither answer is Return's: a key meant for Windows may be on its way as the question shows.
    private func openOnMac(_ name: String) async -> Bool {
        let machine = model?.name ?? ""
        return await inTurn { [self] in
            let alert = NSAlert()
            alert.messageText = String(localized: "Open “\(LauncherNaming.cleaned(name))” on this Mac?")
            alert.informativeText = String(
                localized:
                    "A program in “\(machine)” asks to open this file with a Mac app. Open it only if you chose Open on Mac in Windows."
            )
            alert.addButton(withTitle: String(localized: "Open")).keyEquivalent = ""
            alert.addButton(withTitle: String(localized: "Don’t Open")).keyEquivalent = "\u{1b}"
            return await show(alert) == .alertFirstButtonReturn
        }
    }

    private func choose(_ name: String, _ problem: UnsavedFileProblem) async -> OpenedFileChoice {
        await inTurn { [self] in
            while true {
                let alert = NSAlert()
                (alert.messageText, alert.informativeText) = Self.words(for: problem, name: name)
                alert.addButton(withTitle: String(localized: "Save a Copy…"))
                let offersReplace = problem == .changedOnMac
                if offersReplace {
                    let replace = alert.addButton(withTitle: String(localized: "Replace"))
                    replace.hasDestructiveAction = true
                    replace.keyEquivalent = ""
                }
                alert.addButton(withTitle: String(localized: "Don’t Save")).keyEquivalent = ""
                let response = await show(alert)
                switch response {
                case .alertFirstButtonReturn:
                    guard let path = await savePanel(name) else {
                        if isClosed { return .unanswered }
                        continue
                    }
                    return .saveCopy(path: path)
                case .alertSecondButtonReturn where offersReplace: return .replace
                case .abort: return .unanswered
                default: return .discard
                }
            }
        }
    }

    private static func words(for problem: UnsavedFileProblem, name: String) -> (title: String, text: String) {
        switch problem {
        case .changedOnMac:
            (
                String(localized: "“\(name)” changed on this Mac and in Windows"),
                String(
                    localized:
                        "Replace the file on this Mac with the one saved in Windows, or save that one as a copy. If you don’t save it, it stays in Windows only."
                )
            )
        case .readOnly:
            (
                String(localized: "“\(name)” is read-only on this Mac"),
                String(
                    localized:
                        "Save the changes made in Windows as a copy. If you don’t save them, they stay in Windows only."
                )
            )
        case .gone:
            (
                String(localized: "“\(name)” is no longer on this Mac"),
                String(
                    localized:
                        "Save the changes made in Windows as a copy. If you don’t save them, they stay in Windows only."
                )
            )
        case .notWritten(let reason):
            (
                String(localized: "“\(name)” could not be saved on this Mac"),
                reason.description(in: .app) + "\n\n"
                    + String(
                        localized:
                            "Save the changes made in Windows as a copy. If you don’t save them, they stay in Windows only."
                    )
            )
        }
    }

    private func savedBeside(_ name: String, _ newName: String) async {
        await inform(
            String(localized: "“\(name)” changed in Windows too"),
            String(localized: "The changes made on this Mac are beside it in Windows, as “\(newName)”."))
    }

    func tell(_ step: OpenedFileStep, _ reason: FailureReason) async {
        let title =
            switch step {
            case .opening: String(localized: "The file could not be opened")
            case .saving: String(localized: "The file’s changes were not saved on both sides")
            }
        await inform(title, reason.description(in: .app))
    }

    private func inform(_ message: String, _ information: String) async {
        await inTurn { [self] in
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = information
            _ = await show(alert)
        }
    }

    // The worker ends, which a modal alert would hold up: what was asked is asked again at the machine's next start.
    func close() {
        isClosed = true
        guard let shown else { return }
        if let parent = shown.sheetParent {
            parent.endSheet(shown, returnCode: .abort)
        } else if NSApp.modalWindow === shown {
            NSApp.stopModal(withCode: .abort)
        }
    }

    // MARK: - Showing

    private func inTurn<Answer: Sendable>(_ ask: @escaping @MainActor () async -> Answer) async -> Answer {
        let before = last
        let turn = Task { @MainActor in
            await before?.value
            return await ask()
        }
        last = Task { _ = await turn.value }
        return await turn.value
    }

    private func show(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        // Otherwise AppKit refuses every quit while the alert shows.
        alert.window.preventsApplicationTerminationWhenModal = false
        guard let parent = window?.openForSheet else {
            appsOnly?.comeForward()
            return await modally(alert.window) { alert.runModal() }
        }
        return await onSheet(of: parent, closing: alert.window) {
            alert.beginSheetModal(for: parent, completionHandler: $0)
        }
    }

    private func savePanel(_ name: String) async -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.isExtensionHidden = false
        let response: NSApplication.ModalResponse
        if let parent = window?.openForSheet {
            response = await onSheet(of: parent, closing: panel) {
                panel.beginSheetModal(for: parent, completionHandler: $0)
            }
        } else {
            appsOnly?.comeForward()
            response = await modally(panel) { panel.runModal() }
        }
        return response == .OK ? panel.url?.path(percentEncoded: false) : nil
    }

    // A modal loop begun in a main-queue block holds the main actor, and the machine's reports with it.
    private func modally(_ window: NSWindow, _ run: @escaping @MainActor () -> NSApplication.ModalResponse) async
        -> NSApplication.ModalResponse
    {
        shown = window
        defer { shown = nil }
        return await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { continuation.resume(returning: self.isClosed ? .abort : run()) }
            }
        }
    }

    // A window that closes takes the sheet along, whose answer is then none.
    private func onSheet(
        of parent: NSWindow, closing sheet: NSWindow,
        _ begin: (@escaping (NSApplication.ModalResponse) -> Void) -> Void
    ) async -> NSApplication.ModalResponse {
        guard !isClosed else { return .abort }
        shown = sheet
        defer { shown = nil }
        let closing = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: nil
        ) { [weak parent, weak sheet] _ in
            MainActor.assumeIsolated {
                if let parent, let sheet { parent.endSheet(sheet, returnCode: .abort) }
            }
        }
        defer { NotificationCenter.default.removeObserver(closing) }
        return await withCheckedContinuation { continuation in
            begin { continuation.resume(returning: $0) }
        }
    }
}
