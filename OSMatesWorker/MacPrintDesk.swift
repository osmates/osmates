import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation

// What a Windows guest printed, in the Mac's print panel: a sheet on the machine's window, or a panel of its own while
// only its apps show. OSMates never opens the PDF: the Mac's print system takes the file as it is, so the panel has no
// preview (ADR-0293).
@MainActor
final class MacPrintDesk: PrintDesk {
    weak var window: MachineWindowController?
    weak var appsOnly: AppsOnlyController?
    weak var model: MachineWindowModel?
    // Shows the person why a document was not printed.
    var tell: (_ message: String, _ information: String) async -> Void = { _, _ in }
    private var panel: Panel?
    private var isClosed = false

    private struct Panel {
        var token: UUID
        var info: NSPrintInfo
        var parent: NSWindow?
        var sheet: NSWindow?
        var answer: (Bool) -> Void
    }

    private enum Problem: Error, CustomStringConvertible {
        case refused(OSStatus)
        case notPDF
        case noPlace
        case notOpened

        var description: String {
            switch self {
            case .refused(let status): "the Mac's print system answered \(status)"
            case .notPDF: "it can only be saved as a PDF"
            case .noPlace: "the print panel named no place for it"
            case .notOpened: "Preview did not open it"
            }
        }

        var words: String {
            switch self {
            case .refused(let status): String(localized: "The Mac’s print system refused it (error \(Int(status))).")
            case .notPDF: String(localized: "It can only be saved as a PDF.")
            case .noPlace: String(localized: "The print panel gave no place to save it.")
            case .notOpened: String(localized: "Preview could not open it.")
            }
        }
    }

    nonisolated init() {}

    nonisolated static let freeSpace: @Sendable () -> Int64? = {
        try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity.map(Int64.init)
    }

    nonisolated func ask(
        about document: GuestPrintDocument, waits: @escaping @Sendable () -> Void
    ) async -> PrintJobOutcome {
        await show(document, waits: waits)
    }

    // The worker ends, which a modal panel would hold up.
    func close() {
        isClosed = true
        takeAway()
    }

    private func show(_ document: GuestPrintDocument, waits: @escaping @Sendable () -> Void) async -> PrintJobOutcome {
        if window?.window?.isVisible != true, appsOnly?.isOn != true {
            waits()
        }
        let info = printInfo(for: document)
        guard await untilAPanelFits(), await panel(for: document, info), !Task.isCancelled else { return .cancelled }
        do {
            return try await hand(document, info)
        } catch {
            let words = (error as? Problem)?.words ?? FailureReason(error).description(in: .app)
            Task { await tell(String(localized: "“\(document.name)” was not printed"), words) }
            return .failed((error as? Problem)?.description ?? FailureReason(error).description)
        }
    }

    // MARK: - The panel

    // Without a window, or with another sheet on it, the document waits. False once nobody waits for an answer.
    private func untilAPanelFits() async -> Bool {
        while !Task.isCancelled, !isClosed {
            if appsOnly?.isOn == true || window?.openForSheet != nil { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private func panel(for document: GuestPrintDocument, _ info: NSPrintInfo) async -> Bool {
        let panel = NSPrintPanel()
        // The document has its pages and their paper, so the panel offers no range, size or scale of its own.
        panel.options = [.showsCopies]
        panel.addAccessoryController(PrintSource(document: document.name, machine: model?.name ?? ""))
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
        let token = UUID()
        defer { self.panel = nil }
        return await withTaskCancellationHandler {
            if appsOnly?.isOn != true, let parent = window?.openForSheet {
                await onSheet(panel, info, of: parent, token)
            } else {
                await modally(panel, info, token)
            }
        } onCancel: {
            Task { @MainActor in
                if self.panel?.token == token { self.takeAway() }
            }
        }
    }

    private func onSheet(_ panel: NSPrintPanel, _ info: NSPrintInfo, of parent: NSWindow, _ token: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Bool, Never>? = continuation
            let answer = { (isPrinted: Bool) in
                waiting?.resume(returning: isPrinted)
                waiting = nil
            }
            self.panel = Panel(token: token, info: info, parent: parent, sheet: nil, answer: answer)
            panel.beginSheet(using: info, on: parent) { answer($0 == .printed) }
            self.panel?.sheet = parent.attachedSheet
            // Otherwise AppKit refuses every quit while the panel shows.
            parent.attachedSheet?.preventsApplicationTerminationWhenModal = false
            if Task.isCancelled || isClosed { takeAway() }
        }
    }

    // A modal loop begun in a main-queue block holds the main actor, and the machine's reports with it.
    private func modally(_ panel: NSPrintPanel, _ info: NSPrintInfo, _ token: UUID) async -> Bool {
        appsOnly?.comeForward()
        self.panel = Panel(token: token, info: info, parent: nil, sheet: nil) { _ in }
        return await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    guard !self.isClosed, let shown = self.panel, shown.token == token else {
                        return continuation.resume(returning: false)
                    }
                    RunLoop.main.perform(inModes: [.modalPanel]) {
                        MainActor.assumeIsolated {
                            NSApp.modalWindow?.preventsApplicationTerminationWhenModal = false
                        }
                    }
                    // Not before: it would end another alert that this one waits for.
                    self.panel?.answer = { _ in NSApp.stopModal(withCode: .abort) }
                    let response = panel.runModal(with: shown.info)
                    continuation.resume(returning: response == NSApplication.ModalResponse.OK.rawValue)
                }
            }
        }
    }

    private func takeAway() {
        guard let panel else { return }
        self.panel = nil
        panel.answer(false)
        if let parent = panel.parent, let sheet = panel.sheet ?? parent.attachedSheet {
            parent.endSheet(sheet, returnCode: .cancel)
        }
    }

    // MARK: - The document

    private func printInfo(for document: GuestPrintDocument) -> NSPrintInfo {
        let info = NSPrintInfo()
        if let paper = document.paper {
            info.paperSize = NSSize(width: Double(paper.width) / 2540 * 72, height: Double(paper.height) / 2540 * 72)
        }
        let settings = OpaquePointer(info.pmPrintSettings())
        PMSetCopies(settings, UInt32(document.copies), false)
        let duplex =
            switch document.sides {
            case .one: kPMDuplexNone
            case .longEdge: kPMDuplexNoTumble
            case .shortEdge: kPMDuplexTumble
            }
        PMSetDuplex(settings, PMDuplexMode(duplex))
        if document.isGrey {
            PMPrintSettingsSetValue(settings, "print-color-mode" as CFString, "monochrome" as CFString, false)
        }
        PMPrintSettingsSetJobName(settings, document.name as CFString)
        info.updateFromPMPrintSettings()
        return info
    }

    private func hand(_ document: GuestPrintDocument, _ info: NSPrintInfo) async throws -> PrintJobOutcome {
        let session = OpaquePointer(info.pmPrintSession())
        let settings = OpaquePointer(info.pmPrintSettings())
        let format = OpaquePointer(info.pmPageFormat())
        var destination = PMDestinationType(kPMDestinationPrinter)
        try check(PMSessionGetDestinationType(session, settings, &destination))
        switch Int(destination) {
        case kPMDestinationFile:
            guard let place = info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL else {
                throw Problem.noPlace
            }
            guard place.pathExtension.lowercased() == "pdf" else { throw Problem.notPDF }
            try await copy(document, to: place)
            return .saved
        case kPMDestinationPreview:
            let place = try await kept(document)
            guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview"),
                (try? await NSWorkspace.shared.open(
                    [place], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())) != nil
            else { throw Problem.notOpened }
            return .saved
        case kPMDestinationProcessPDF:
            var item: Unmanaged<CFURL>?
            try check(PMSessionCopyDestinationLocation(session, settings, &item))
            guard let item = item?.takeRetainedValue() else { throw Problem.noPlace }
            // The item opens or moves the file after this returns, when the job's own is gone.
            let place = try await kept(document)
            try check(PMWorkflowSubmitPDFWithSettings(item, settings, place as CFURL))
            return .saved
        default:
            var printer: PMPrinter?
            try check(PMSessionGetCurrentPrinter(session, &printer))
            guard let printer else { throw Problem.noPlace }
            try check(
                PMPrinterPrintWithFile(
                    printer, settings, format, "application/pdf" as CFString, document.file as CFURL))
            return .printed
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        throw Problem.refused(status)
    }

    // A copy that outlives the job, for another app. The system clears what is left in the temporary folder.
    private func kept(_ document: GuestPrintDocument) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "OSMates Previews/\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let place = folder.appending(path: LauncherNaming.cleaned(document.name) + ".pdf")
        try await copy(document, to: place)
        return place
    }

    // Quarantined, as every file a guest gives the Mac (ADR-0129).
    private func copy(_ document: GuestPrintDocument, to place: URL) async throws {
        let file = document.file
        try await Task.detached {
            let sink = try HostFiles().createFileFromGuest(HostFiles.withoutLinks(to: place))
            let source = try FileHandle(forReadingFrom: file)
            defer { try? source.close() }
            do {
                while let bytes = try source.read(upToCount: 1 << 20), !bytes.isEmpty {
                    try await sink.write(bytes)
                }
                _ = try await sink.finish()
            } catch {
                await sink.cancel()
                throw error
            }
        }.value
    }
}

// Whose document the panel is about, as its first group of settings.
private final class PrintSource: NSViewController, NSPrintPanelAccessorizing {
    private let document: String
    private let machine: String

    init(document: String, machine: String) {
        self.document = document
        self.machine = machine
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "From “\(machine)”")
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let label = NSTextField(wrappingLabelWithString: document)
        label.isSelectable = false
        let content = NSStackView(views: [label])
        content.edgeInsets = NSEdgeInsets(top: 8, left: 20, bottom: 8, right: 20)
        view = content
    }

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        [
            [.itemName: String(localized: "Machine"), .itemDescription: machine],
            [.itemName: String(localized: "Document"), .itemDescription: document],
        ]
    }
}
