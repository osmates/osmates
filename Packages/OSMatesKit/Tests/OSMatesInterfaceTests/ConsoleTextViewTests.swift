import AppKit
import Testing

@testable import OSMatesInterface

// The Console window's text, in a view no window shows (ADR-0288).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ConsoleTextViewTests {
    @MainActor private struct Shown {
        let finder = TextFinder()
        let coordinator = ConsoleTextView.Coordinator()
        let scroll: NSScrollView
        let view: NSTextView

        init() throws {
            scroll = ConsoleTextView.scrollView(finder: finder, coordinator: coordinator)
            view = try #require(finder.textView)
        }
    }

    @Test func isPlainTextToReadAndFind() throws {
        let shown = try Shown()
        #expect(!shown.view.isEditable && shown.view.isSelectable && !shown.view.isRichText)
        #expect(!shown.view.isAutomaticLinkDetectionEnabled)
        shown.finder.showFindBar()
        #expect(shown.scroll.isFindBarVisible)
    }

    @Test func newLinesWaitWhileTextIsSelected() async throws {
        let shown = try Shown()
        shown.coordinator.show("one\ntwo")
        #expect(shown.view.string == "one\ntwo")

        shown.view.setSelectedRange(NSRange(location: 0, length: 3))
        shown.coordinator.show("two\nthree")
        #expect(shown.view.string == "one\ntwo")
        #expect(shown.view.selectedRange() == NSRange(location: 0, length: 3))

        shown.view.setSelectedRange(NSRange(location: 0, length: 0))
        while shown.view.string != "two\nthree" {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
