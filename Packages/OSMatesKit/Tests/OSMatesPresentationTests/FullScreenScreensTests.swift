import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// View > Displays for Full Screen (ADR-0288).
@Suite struct FullScreenScreensTests {
    let suite = "com.osmates.tests.screens.\(UUID().uuidString)"

    static let menu = AllDisplaysFullScreenTests.menu
    static let right = AllDisplaysFullScreenTests.right
    static let left = AllDisplaysFullScreenTests.left

    @Test func usesEveryScreenUntilOneIsTurnedOff() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let choice = FullScreenScreens(suite: suite)
        let screens = [Self.menu, Self.right, Self.left]
        #expect(choice.used(of: screens) == [Self.menu, Self.left, Self.right])

        choice.toggle("right")
        #expect(choice.used(of: screens) == [Self.menu, Self.left])
        #expect(choice.used(of: [Self.menu, Self.left]) == [Self.menu, Self.left], "unplugged")
        #expect(choice.used(of: screens) == [Self.menu, Self.left], "plugged in again, still off")

        choice.toggle("right")
        #expect(choice.used(of: screens) == [Self.menu, Self.left, Self.right])
    }

    // macOS lists the others in any order, and Display 1 has to stay where it is.
    @Test func firstIsTheLeftmostWithTheMenuBarScreenOff() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let choice = FullScreenScreens(suite: suite)
        choice.toggle("menu")
        #expect(choice.used(of: [Self.menu, Self.right, Self.left]) == [Self.left, Self.right])
        #expect(choice.used(of: [Self.menu, Self.left, Self.right]) == [Self.left, Self.right])
    }

    @Test func listsTheScreensLeftToRightAndKeepsTwoOn() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let choice = FullScreenScreens(suite: suite)
        let screens = [Self.menu, Self.right, Self.left]
        func rows() -> [String] {
            choice.items(for: screens, name: { $0.id == "menu" ? "Built-in" : "Studio" }).map {
                "\($0.id) \($0.title) \($0.isOn ? "on" : "off")\($0.isEnabled ? "" : " dimmed")"
            }
        }
        #expect(rows() == ["left Studio (1) on", "menu Built-in on", "right Studio (2) on"])
        choice.toggle("left")
        #expect(rows() == ["left Studio (1) off", "menu Built-in on dimmed", "right Studio (2) on dimmed"])
    }

    // A screen turned off while the mode is on leaves it as one unplugged does.
    @Test func aScreenTurnedOffLeavesTheMode() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let choice = FullScreenScreens(suite: suite)
        let screens = [Self.menu, Self.right, Self.left]
        var state = AllDisplaysFullScreenTests.on(choice.used(of: screens))
        choice.toggle("right")
        let actions = state.screensChanged(to: choice.used(of: screens))
        #expect(actions.first == .exitFullScreen(display: 2))
        #expect(state.isOn)
    }
}
