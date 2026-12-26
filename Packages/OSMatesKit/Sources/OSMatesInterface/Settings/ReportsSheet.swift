import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct ReportsSheet: View {
    // Two columns a person reads in, so it keeps a size of its own instead of its content's.
    private static let minimumSize = CGSize(width: 600, height: 360)
    private static let idealSize = CGSize(width: 760, height: 480)

    @Environment(ReportsModel.self) private var reports
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var finder = TextFinder()
    // The arrows move in the reports as soon as they show.
    @FocusState private var listFocused: Bool

    public init(selection: UUID? = nil) {
        _selection = State(initialValue: selection)
    }

    private var selected: ReportsModel.Row? {
        (reports.waitingRows + reports.sentRows).first { $0.id == selection }
    }

    public var body: some View {
        Group {
            if let failure = reports.listingFailure {
                ContentUnavailableView {
                    Label {
                        Text("Can’t Read Reports", bundle: .module)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                } description: {
                    Text(verbatim: failure)
                } actions: {
                    Button {
                        Task { await reports.reload() }
                    } label: {
                        Text("Try Again", bundle: .module)
                    }
                    .accessibilityIdentifier("reports.tryAgain")
                }
                .accessibilityIdentifier("reports.failure")
                .safeAreaBar(edge: .bottom) { done }
            } else if reports.waitingRows.isEmpty && reports.sentRows.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Reports", bundle: .module)
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                } description: {
                    Text("Reports appear here before and after OSMates sends them.", bundle: .module)
                }
                .accessibilityIdentifier("reports.empty")
                .safeAreaBar(edge: .bottom) { done }
            } else {
                NavigationSplitView {
                    List(selection: $selection) {
                        rows(Text("Waiting", bundle: .module), reports.waitingRows)
                        rows(Text("Sent", bundle: .module), reports.sentRows)
                    }
                    .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
                    .focused($listFocused)
                    .onAppear { listFocused = true }
                    .accessibilityLabel(Text("Reports", bundle: .module))
                    .accessibilityIdentifier("reports.list")
                } detail: {
                    detail
                        .safeAreaBar(edge: .bottom) { done }
                }
            }
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, minHeight: Self.minimumSize.height,
            idealHeight: Self.idealSize.height
        )
        .presentationSizing(.fitted)
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reports.sheet")
        .task { await reports.reload() }
    }

    @ViewBuilder private var detail: some View {
        if let selected {
            ReportTextView(json: selected.json, finder: finder)
                .focusedSceneValue(\.find, FindAction { finder.showFindBar() })
        } else {
            ContentUnavailableView {
                Label {
                    Text("No Report Selected", bundle: .module)
                } icon: {
                    Image(systemName: "doc.text")
                }
            }
        }
    }

    private var done: some View {
        ActionBar {
            Button {
                dismiss()
            } label: {
                Text("Done", bundle: .module)
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("reports.done")
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func rows(_ title: Text, _ rows: [ReportsModel.Row]) -> some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: SettingsWords.report(row.subject))
                        Text(row.date, format: .dateTime)
                            .foregroundStyle(.secondary)
                    }
                    .tag(row.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: SettingsWords.report(row.subject)))
                    .accessibilityValue(Text(row.date, format: .dateTime))
                    .accessibilityIdentifier("reports.row")
                }
            } header: {
                title
            }
        }
    }
}

struct ReportTextView: NSViewRepresentable {
    let json: String
    let finder: TextFinder

    func makeNSView(context: Context) -> NSScrollView {
        Self.scrollView(finder: finder)
    }

    static func scrollView(finder: TextFinder) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        finder.textView = view
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .textColor
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.setAccessibilityLabel(String(localized: "Report", bundle: .module))
        view.setAccessibilityIdentifier("reports.json")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != json else { return }
        view.string = json
    }
}
