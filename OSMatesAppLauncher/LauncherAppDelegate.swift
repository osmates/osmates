import AppKit
import OSMatesSeamlessHost
import OSMatesSeamlessWire
import XPC
import os

// Asks osmatesd for its machine's worker and hosts its app's windows until the worker ends the session; quits 2 seconds
// after the app's last window closes (ADR-0249 point 13). Files opened with it go to the worker (ADR-0283).
final class LauncherAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let identity = LauncherIdentity(bundle: .main, arguments: CommandLine.arguments)
    private var host: SeamlessHost?
    private var hadWindows = false
    private var lastWindowClosed: Task<Void, Never>?
    private var quitting: Task<Void, Never>?
    private let files = FilesToOpen()

    static let lingers = Duration.seconds(2)
    // Quit asks the guest to close the app's windows, which may ask to save first.
    static let quitWait = Duration.seconds(10)
    static let osmatesIdentifier = "com.osmates.OSMates"

    nonisolated private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "launcher")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = LauncherMenu.make(appName: identity.name)
        guard let request = identity.request(withFiles: !files.isEmpty) else {
            return stop(
                String(localized: "\(identity.name) is part of OSMates"),
                String(localized: "OSMates makes one for each Windows app, in the OSMates folder in Applications."))
        }
        let team = identity.team
        Task {
            let outcome = await LauncherService.connect(request, team: team)
            answered(outcome)
        }
    }

    // Before applicationDidFinishLaunching when the files started the launcher.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard files.add(urls) else {
            return alert(
                String(localized: "Too many files at once"),
                String(localized: "\(identity.name) opens up to \(WireLimits.openedFiles) files at a time."))
        }
        sendFiles()
    }

    private func sendFiles() {
        guard let host, !files.isEmpty else { return }
        let count = files.urls.count
        let unread = files.send(over: host)
        guard !unread.isEmpty else { return }
        alert(
            String(localized: "\(identity.name) could not open the file"),
            String(localized: "macOS did not let it read \(unread.formatted(.list(type: .and)))."))
        if unread.count == count, host.windowCount == 0 {
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let host, host.windowCount > 0, quitting == nil else { return .terminateNow }
        host.send(.quitApp)
        quitting = Task {
            try? await Task.sleep(for: Self.quitWait)
            guard !Task.isCancelled else { return }
            quitting = nil
            NSApp.reply(toApplicationShouldTerminate: false)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        host?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        false
    }

    // MARK: - osmatesd's answer

    private func answered(_ outcome: LauncherService.Outcome) {
        switch outcome {
        case .endpoint(let endpoint):
            run(endpoint)
        case .rewritten:
            reopen()
        case .refused(let reason):
            stop(String(localized: "\(identity.name) could not open"), reason)
        case .unreachable(let reason):
            Self.logger.error("osmatesd did not answer: \(reason, privacy: .public)")
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.osmatesIdentifier) == nil {
                stop(
                    String(localized: "OSMates is not installed"),
                    String(localized: "This app opens in a machine of OSMates. Install OSMates, then open it again."))
            } else {
                stop(
                    String(localized: "OSMates did not answer"),
                    String(localized: "Open OSMates, then open this app again."))
            }
        }
    }

    private func run(_ endpoint: XPCEndpoint) {
        let requirement = try? LauncherService.requirement(
            signingIdentifier: WireKeys.workerIdentifier, team: identity.team)
        let host = SeamlessHost(
            transport: XPCSeamlessTransport(endpoint: endpoint, requirement: requirement),
            hello: SeamlessHost.Hello(build: identity.build, app: identity.app, opened: identity.opened))
        host.ended = { [weak self] reason in self?.ended(reason) }
        host.windowsChanged = { [weak self] count in self?.windowsChanged(count) }
        host.forceQuitFailed = { [weak self] in self?.forceQuitFailed() }
        do {
            try host.start()
        } catch {
            Self.logger.error("The worker's session did not open: \(error, privacy: .public)")
            return stop(String(localized: "\(identity.name) could not open"), String(describing: error))
        }
        self.host = host
        sendFiles()
    }

    // osmatesd wrote every launcher again for its build, this one included: the new one runs in a process of its own.
    private func reopen() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = Array(CommandLine.arguments.dropFirst())
        Task {
            do {
                let launcher = Bundle.main.bundleURL
                _ =
                    files.isEmpty
                    ? try await NSWorkspace.shared.openApplication(at: launcher, configuration: configuration)
                    : try await NSWorkspace.shared.open(
                        files.urls, withApplicationAt: launcher, configuration: configuration)
            } catch {
                Self.logger.error("The rewritten launcher did not open: \(error, privacy: .public)")
                return stop(String(localized: "\(identity.name) could not open"), error.localizedDescription)
            }
            // Only now: an end before macOS has the files loses them.
            NSApp.terminate(nil)
        }
    }

    private func ended(_ reason: String?) {
        if let reason {
            Self.logger.notice("The worker ended the session: \(reason, privacy: .public)")
        }
        host = nil
        if quitting != nil {
            finishQuitting()
        } else {
            NSApp.terminate(nil)
        }
    }

    private func windowsChanged(_ count: Int) {
        lastWindowClosed?.cancel()
        lastWindowClosed = nil
        guard count == 0 else {
            hadWindows = true
            return
        }
        if quitting != nil {
            return finishQuitting()
        }
        guard hadWindows else { return }
        lastWindowClosed = Task {
            try? await Task.sleep(for: Self.lingers)
            guard !Task.isCancelled, (host?.windowCount ?? 0) == 0 else { return }
            NSApp.terminate(nil)
        }
    }

    private func finishQuitting() {
        quitting?.cancel()
        quitting = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func stop(_ message: String, _ information: String) {
        guard identity.opening.alertsWhenItCannotOpen else {
            Self.logger.notice("\(message, privacy: .public): \(information, privacy: .public)")
            return NSApp.terminate(nil)
        }
        alert(message, information)
        NSApp.terminate(nil)
    }

    private func alert(_ message: String, _ information: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        NSApp.activate()
        alert.runModal()
    }

    // MARK: - Force Quit (ADR-0288)

    // For an app that no longer answers its Quit, whose unsaved changes go.
    @objc func forceQuit(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Do you want to force “\(identity.name)” to quit?")
        alert.informativeText = String(localized: "You will lose any unsaved changes.")
        let quit = alert.addButton(withTitle: String(localized: "Force Quit"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        host?.send(.forceQuit)
    }

    private func forceQuitFailed() {
        alert(
            String(localized: "“\(identity.name)” could not be force quit"),
            String(localized: "Choose View > Show Desktop, then end it in Task Manager."))
    }

    // MARK: - Menus

    @objc func paste(_ sender: Any?) {
        host?.paste()
    }

    @objc func showDesktop(_ sender: Any?) {
        host?.send(.leave)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(paste(_:)):
            return host?.hasKeyWindow == true && SeamlessPaste.canRead(from: .general)
        case #selector(showDesktop(_:)):
            return host != nil
        case #selector(forceQuit(_:)):
            return (host?.windowCount ?? 0) > 0 && identity.app != WireKeys.fileExplorer
        default:
            return true
        }
    }
}
