import OSMatesDomain
import OSMatesPresentation
import Testing

// The right Command as the Windows key in Mac Style, the left one with its shortcuts (ADR-0291).
extension KeyRouterTests {
    static func rightIsWindows(system: GuestOperatingSystem = .windows, pasteIsTheMacs: Bool = false) -> Router {
        let keys = Router(style: .mac, system: system, pasteIsTheMacs: pasteIsTheMacs)
        keys.router.rightCommand = .windows
        return keys
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func aLoneRightCommandTapsTheWindowsKey(system: GuestOperatingSystem) {
        let keys = Self.rightIsWindows(system: system)
        #expect(keys.down(.rightCommand) == [], "it waits for the next event")
        #expect(keys.up(.rightCommand) == ["(command↓)", "(command↑)"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func rightCommandHoldsTheWindowsKeyAcrossACombination() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        #expect(keys.down(.e) == ["(command↓)", "e↓"])
        #expect(keys.up(.e) == ["e↑"])
        #expect(keys.down(.r) == ["r↓"], "held for the next one")
        _ = keys.up(.r)
        #expect(keys.up(.rightCommand) == ["(command↑)"], "no second tap")
        #expect(keys.router.held.isEmpty)
    }

    @Test func theLeftCommandKeepsItsShortcuts() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.command)
        #expect(keys.down(.c) == ["(control↓)", "c↓"])
        #expect(keys.up(.command) == ["(c↑)", "(control↑)"])
        _ = keys.down(.command)
        #expect(keys.up(.command) == [], "a lone left Command sends nothing")
        _ = keys.down(.command)
        #expect(keys.down(.tab) == ["(option↓)", "tab↓"])
        _ = keys.up(.command)
        #expect(keys.router.held.isEmpty)
    }

    // ⌘Space, ⌘Q and ⌘Tab have meanings of their own on the left key alone.
    @Test(arguments: [Key.space, .q, .tab, .l])
    func rightCommandsCombinationsAreTheWindowsKeys(key: Key) {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        #expect(keys.down(key) == ["(command↓)", "\(key.rawValue)↓"])
        #expect(keys.up(key) == ["\(key.rawValue)↑"])
        #expect(keys.up(.rightCommand) == ["(command↑)"])
    }

    // Win+V is Windows' clipboard history; the left ⌘V stays the Mac's paste.
    @Test func onlyTheLeftCommandVIsTheMacsPaste() {
        let keys = Self.rightIsWindows(pasteIsTheMacs: true)
        _ = keys.down(.rightCommand)
        #expect(keys.down(.v) == ["(command↓)", "v↓"])
        _ = keys.up(.v)
        _ = keys.up(.rightCommand)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["menus v↓"])
        _ = keys.up(.v)
        #expect(keys.up(.command) == [])
        #expect(keys.router.held.isEmpty)
    }

    @Test func onlyTheLeftCommandOpensTheWindowsMenus() {
        let keys = Self.rightIsWindows()
        keys.router.capturePointerIsTheMacs = true
        keys.router.appsOnlyIsTheMacs = true
        for key in [Key.p, .a] {
            _ = keys.down(.control)
            _ = keys.down(.rightCommand)
            #expect(keys.down(key) == ["control↓", "(command↓)", "\(key.rawValue)↓"])
            _ = keys.up(key)
            _ = keys.up(.rightCommand)
            _ = keys.up(.control)
            #expect(keys.router.held.isEmpty)
        }
    }

    @Test func rightCommandWithAClickOrAScroll() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        #expect(keys.pointer(.left) == ["(command↓)", "pointer"])
        #expect(keys.pointer(nil) == ["pointer"])
        #expect(keys.up(.rightCommand) == ["(command↑)"])
    }

    // Ctrl+Win+D: each key keeps its part, whichever goes up first.
    @Test(arguments: [[Key.command, .rightCommand], [.rightCommand, .command]])
    func bothCommandsKeepTheirParts(order: [Key]) {
        for released in [order, order.reversed()] {
            let keys = Self.rightIsWindows()
            _ = keys.down(order[0])
            _ = keys.down(order[1])
            #expect(keys.down(.d) == ["(command↓)", "(control↓)", "d↓"])
            _ = keys.up(.d)
            let first = keys.up(released[0])
            let second = keys.up(released[1])
            #expect(first == (released[0] == .command ? ["(control↑)"] : ["(command↑)"]))
            #expect(second == (released[1] == .command ? ["(control↑)"] : ["(command↑)"]))
            #expect(keys.router.held.isEmpty)
        }
    }

    @Test func aRightTapLeavesAWaitingLeftCommandWaiting() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.command)
        _ = keys.down(.rightCommand)
        #expect(keys.up(.rightCommand) == ["(command↓)", "(command↑)"])
        #expect(keys.down(.c) == ["(control↓)", "c↓"])
        #expect(keys.up(.command) == ["(c↑)", "(control↑)"])
        #expect(keys.router.held.isEmpty)
    }

    // MARK: - Keys that could stay down

    @Test(arguments: [RightCommandKey.shortcuts, .windows])
    func aChangeWhileHeldAppliesAtTheNextPress(from: RightCommandKey) {
        let to: RightCommandKey = from == .windows ? .shortcuts : .windows
        let role = [RightCommandKey.shortcuts: "control", .windows: "command"]
        for decided in [true, false] {
            let keys = Router(style: .mac)
            keys.router.rightCommand = from
            _ = keys.down(.rightCommand)
            if decided {
                #expect(keys.down(.e) == ["(\(role[from]!)↓)", "e↓"])
                _ = keys.up(.e)
            }
            keys.router.rightCommand = to
            if !decided {
                #expect(keys.down(.e) == ["(\(role[from]!)↓)", "e↓"], "the press it went down with")
                _ = keys.up(.e)
            }
            #expect(keys.up(.rightCommand) == ["(\(role[from]!)↑)"])
            #expect(keys.router.held.isEmpty)
            _ = keys.down(.rightCommand)
            #expect(keys.down(.e) == ["(\(role[to]!)↓)", "e↓"])
        }
    }

    // A style changed while the key is held doesn't change the key that goes up either.
    @Test func aStyleChangedWhileHeldLiftsTheKeyThatWentDown() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        _ = keys.down(.e)
        keys.router.style = .pc
        #expect(keys.up(.rightCommand) == ["(e↑)", "(command↑)"])
        #expect(keys.router.held.isEmpty)
    }

    // The window resigns key, the machine pauses or suspends, or its display goes.
    @Test func captureEndingLiftsTheWindowsKeyOnce() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        _ = keys.down(.e)
        #expect(keys.router.captureEnded().keys == [.e, .command])
        #expect(keys.up(.e) == [] && keys.up(.rightCommand) == [])

        _ = keys.down(.rightCommand)
        #expect(keys.router.captureEnded().isEmpty, "it never reached the guest")
        #expect(keys.up(.rightCommand) == [], "and opens no Start menu")
    }

    @Test func aReleaseThatWentElsewhereLiftsTheWindowsKey() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        _ = keys.down(.e)
        #expect(keys.sync([]) == ["(e↑)", "(command↑)"])
        #expect(keys.up(.rightCommand) == [])

        _ = keys.down(.rightCommand)
        #expect(keys.sync([]) == [], "no tap for a release the window never saw")
        #expect(keys.down(.a, mac: []) == ["a↓"])
    }

    @Test func watchingAnAgentLiftsTheWindowsKeyAndATapTakesOver() {
        let keys = Self.rightIsWindows()
        _ = keys.down(.rightCommand)
        _ = keys.down(.e)
        #expect(keys.router.watch().keys == [.e, .command])
        _ = keys.up(.e)
        #expect(keys.up(.rightCommand) == [])

        _ = keys.outcome(.rightCommand, isDown: true)
        let tap = keys.outcome(.rightCommand, isDown: false)
        #expect(tap.isTouch && tap.steps.isEmpty)
    }

    @Test func pcStyleAndMacOSIgnoreTheChoice() {
        let pc = Router(style: .pc)
        pc.router.rightCommand = .windows
        _ = pc.down(.rightCommand)
        #expect(pc.down(.e) == ["right-command↓", "e↓"])
        let mac = Router(style: nil, system: .macOS)
        mac.router.rightCommand = .windows
        #expect(mac.down(.rightCommand) == ["right-command↓"])
        #expect(mac.up(.rightCommand) == ["right-command↑"])
    }
}
