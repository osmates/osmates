import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What a machine wrote to its console since it last started, to read, search and copy; nothing is typed here
// (ADR-0288).
public struct ConsoleView: View {
    public static let idealSize = CGSize(width: 760, height: 520)
    public static let minimumSize = CGSize(width: 420, height: 240)

    private let model: ConsoleModel
    private let machine: String
    @State private var finder = TextFinder()

    public init(model: ConsoleModel, machine: String) {
        self.model = model
        self.machine = machine
    }

    public var body: some View {
        content
            .frame(
                minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
                minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
            )
            .navigationTitle(ConsoleWords.title(machine: machine))
            .navigationSubtitle(model.isGone ? ConsoleWords.gone : isCut ? ConsoleWords.cut : "")
            .task { await model.follow() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("console.window")
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .reading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            MessagePage(symbol: "text.page", title: ConsoleWords.empty, text: ConsoleWords.emptyDetail)
        case .failed(let explanation):
            MessagePage(
                symbol: "exclamationmark.triangle", title: ConsoleWords.failed,
                text: explanation.problem.description)
        case .shows(let console):
            ConsoleTextView(text: console.text, finder: finder)
                .focusedSceneValue(\.find, FindAction { finder.showFindBar() })
        }
    }

    private var isCut: Bool {
        if case .shows(let console) = model.state { console.isCut } else { false }
    }
}
