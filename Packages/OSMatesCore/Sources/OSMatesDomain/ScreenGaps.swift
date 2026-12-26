import Foundation

// The screens of a Mac always touch, but those left once the person turned some off may not, and some desktops refuse
// displays with a gap between them. Each group that touches moves as one, the shortest way that ends against a screen
// of the lowest display's group and over no other (ADR-0288).
enum ScreenGaps {
    static func closed(_ frames: [Int: MacRect]) -> [Int: MacRect] {
        guard let lowest = frames.keys.min() else { return frames }
        var frames = frames
        var group = touching(lowest, in: frames)
        while group.count < frames.count {
            guard let next = shortest(to: group, in: frames) else { return frames }
            for display in next.displays {
                frames[display] = moved(frames[display], by: next)
            }
            group = touching(lowest, in: frames)
        }
        return frames
    }

    // The displays that `display` reaches over edges that touch.
    static func touching(_ display: Int, in frames: [Int: MacRect]) -> Set<Int> {
        var reached: Set<Int> = [display]
        var waiting = [display]
        while let next = waiting.popLast(), let frame = frames[next] {
            for (other, area) in frames where !reached.contains(other) && touch(frame, area) {
                reached.insert(other)
                waiting.append(other)
            }
        }
        return reached
    }

    private struct Move {
        var displays: Set<Int>
        var x: Double
        var y: Double
        var length: Double { abs(x) + abs(y) }
    }

    // A pixel's half: screens' frames are whole points.
    private static let tolerance = 0.5

    private static func touch(_ a: MacRect, _ b: MacRect) -> Bool {
        let (across, down) = gaps(a, b)
        return (abs(across) < tolerance && down < -tolerance) || (abs(down) < tolerance && across < -tolerance)
    }

    private static func overlap(_ a: MacRect, _ b: MacRect) -> Bool {
        let (across, down) = gaps(a, b)
        return across < -tolerance && down < -tolerance
    }

    // The room between the two on each axis, negative where they overlap on it.
    private static func gaps(_ a: MacRect, _ b: MacRect) -> (across: Double, down: Double) {
        (max(b.x - a.maxX, a.x - b.maxX), max(b.y - a.maxY, a.y - b.maxY))
    }

    private static func moved(_ frame: MacRect?, by move: Move) -> MacRect? {
        frame.map { MacRect(x: $0.x + move.x, y: $0.y + move.y, width: $0.width, height: $0.height) }
    }

    private static func shortest(to group: Set<Int>, in frames: [Int: MacRect]) -> Move? {
        var shortest: Move?
        for display in frames.keys.sorted() where !group.contains(display) {
            guard let frame = frames[display] else { continue }
            let displays = touching(display, in: frames)
            for neighbour in group.sorted().compactMap({ frames[$0] }) {
                for (x, y) in ways(from: frame, to: neighbour) {
                    let move = Move(displays: displays, x: x, y: y)
                    guard shortest.map({ move.length < $0.length }) ?? true, isFree(move, in: frames) else { continue }
                    shortest = move
                }
            }
        }
        return shortest
    }

    private static func isFree(_ move: Move, in frames: [Int: MacRect]) -> Bool {
        move.displays.allSatisfy { display in
            guard let place = moved(frames[display], by: move) else { return false }
            return frames.allSatisfy { move.displays.contains($0.key) || !overlap(place, $0.value) }
        }
    }

    // Against each side of `to`: straight where the two are level already, else with an end level with its end.
    private static func ways(from: MacRect, to: MacRect) -> [(x: Double, y: Double)] {
        let (across, down) = gaps(from, to)
        let ys = down < -tolerance ? [0] : [to.maxY - from.maxY, to.y - from.y]
        let xs = across < -tolerance ? [0] : [to.x - from.x, to.maxX - from.maxX]
        let beside = [to.maxX - from.x, to.x - from.maxX].flatMap { x in ys.map { (x: x, y: $0) } }
        let above = [to.maxY - from.y, to.y - from.maxY].flatMap { y in xs.map { (x: $0, y: y) } }
        return beside + above
    }
}
