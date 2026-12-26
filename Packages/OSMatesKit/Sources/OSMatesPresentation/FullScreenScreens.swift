import Foundation
import OSMatesDomain

// View > Displays for Full Screen: the Mac's screens the person turned off for Enter Full Screen on All Displays, by
// their UUIDs, for every machine. A screen never seen is on, and one unplugged keeps its choice (ADR-0288).
public struct FullScreenScreens: Sendable {
    public static let key = "ScreensOffInFullScreenOnAllDisplays"
    // One display is what Enter Full Screen gives.
    public static let fewest = 2

    public struct Item: Equatable, Sendable {
        public var id: String
        public var title: String
        public var isOn: Bool
        public var isEnabled: Bool
    }

    // nil is the process's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var off: [String] {
        UserDefaults(suiteName: suite)?.stringArray(forKey: Self.key) ?? []
    }

    // Those to use in the order of the displays: with the menu bar's screen off, Display 1 goes to the next one.
    public func used(of screens: [MacScreen]) -> [MacScreen] {
        let off = off
        return ScreenOrder.sorted(screens).filter { !off.contains($0.id) }
    }

    // One item a screen, left to right. While as few are on as the command takes, those stay on.
    public func items(for screens: [MacScreen], name: (MacScreen) -> String) -> [Item] {
        let used = Set(used(of: screens).map(\.id))
        let names = screens.map(name)
        let row = zip(screens, names).sorted {
            $0.0.frame.x != $1.0.frame.x ? $0.0.frame.x < $1.0.frame.x : $0.0.frame.maxY > $1.0.frame.maxY
        }
        var seen: [String: Int] = [:]
        return row.map { screen, name in
            seen[name, default: 0] += 1
            let isOn = used.contains(screen.id)
            let title = names.filter { $0 == name }.count > 1 ? "\(name) (\(seen[name] ?? 1))" : name
            return Item(id: screen.id, title: title, isOn: isOn, isEnabled: !isOn || used.count > Self.fewest)
        }
    }

    public func toggle(_ id: String) {
        var off = off
        if let index = off.firstIndex(of: id) {
            off.remove(at: index)
        } else {
            off.append(id)
        }
        UserDefaults(suiteName: suite)?.set(off, forKey: Self.key)
    }
}
