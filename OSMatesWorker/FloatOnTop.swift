import AppKit

extension NSWindow {
    // Above other apps' windows, and in Mission Control and ⌘` as before, which AppKit leaves a floating window out of
    // by default. A window in full screen has a Space of its own, so it takes the normal level there (ADR-0288).
    func floatOnTop(_ floats: Bool) {
        collectionBehavior.formUnion([.managed, .participatesInCycle])
        let level: NSWindow.Level = floats && !styleMask.contains(.fullScreen) ? .floating : .normal
        guard self.level != level else { return }
        self.level = level
        for child in childWindows ?? [] {
            child.level = level
        }
    }
}
