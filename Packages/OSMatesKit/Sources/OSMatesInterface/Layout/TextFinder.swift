import AppKit

// Edit > Find calls it: SwiftUI's menu has no AppKit Find item that would reach the text view.
@MainActor
final class TextFinder {
    weak var textView: NSTextView?

    func showFindBar() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(action)
    }
}
