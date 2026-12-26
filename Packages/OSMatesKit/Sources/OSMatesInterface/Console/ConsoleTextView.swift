import AppKit
import SwiftUI

// Plain text, never a terminal. It stays at its end while the person is there, and waits while they have something
// selected, so that new lines never take it away.
struct ConsoleTextView: NSViewRepresentable {
    let text: String
    let finder: TextFinder

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        Self.scrollView(finder: finder, coordinator: context.coordinator)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.show(text)
    }

    static func scrollView(finder: TextFinder, coordinator: Coordinator) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        finder.textView = view
        coordinator.view = view
        view.delegate = coordinator
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .textColor
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.setAccessibilityLabel(String(localized: "Console", bundle: .module))
        view.setAccessibilityIdentifier("console.text")
        return scroll
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var view: NSTextView?
        private var waiting: String?

        func show(_ text: String) {
            guard let view, view.string != text else {
                waiting = nil
                return
            }
            guard view.selectedRange().length == 0 else {
                waiting = text
                return
            }
            waiting = nil
            let followsEnd = isAtEnd(of: view)
            let visible = view.enclosingScrollView?.contentView.bounds.origin
            view.string = text
            if followsEnd {
                view.scrollToEndOfDocument(nil)
            } else if let visible {
                view.scroll(visible)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard waiting != nil, view?.selectedRange().length == 0 else { return }
            // The selection still changes here; the text waits for it to end.
            Task { [weak self] in
                guard let self, let waiting else { return }
                show(waiting)
            }
        }

        private func isAtEnd(of view: NSTextView) -> Bool {
            view.string.isEmpty || view.visibleRect.maxY >= view.bounds.maxY - 1
        }
    }
}
