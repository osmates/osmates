import Testing

@testable import OSMatesDomain

// The Mac's screens that stay once some are turned off for full screen on all displays, without gaps (ADR-0288).
@Suite struct ScreenGapsTests {
    static func rect(_ x: Double, _ y: Double, _ width: Double = 1000, _ height: Double = 800) -> MacRect {
        MacRect(x: x, y: y, width: width, height: height)
    }

    @Test func leavesScreensThatTouch() {
        let frames = [0: Self.rect(0, 0), 1: Self.rect(1000, 200), 2: Self.rect(-300, 800)]
        #expect(ScreenGaps.closed(frames) == frames)
        #expect(ScreenGaps.closed([:]).isEmpty)
        #expect(ScreenGaps.closed([3: Self.rect(50, 50)]) == [3: Self.rect(50, 50)])
    }

    @Test func closesTheGapOfAScreenBetween() {
        let row = [0: Self.rect(0, 0), 1: Self.rect(2560, 100)]
        #expect(ScreenGaps.closed(row) == [0: Self.rect(0, 0), 1: Self.rect(1000, 100)])
        let left = [0: Self.rect(0, 0), 1: Self.rect(-3000, 100)]
        #expect(ScreenGaps.closed(left)[1] == Self.rect(-1000, 100))
        let column = [0: Self.rect(0, 0), 1: Self.rect(200, 2000)]
        #expect(ScreenGaps.closed(column)[1] == Self.rect(200, 800))
    }

    // One right and one above the menu bar's screen, which is off: only their corners met.
    @Test func putsScreensThatMeetAtACornerSideBySide() {
        let frames = [0: Self.rect(0, 800), 1: Self.rect(1000, 0)]
        #expect(ScreenGaps.closed(frames) == [0: Self.rect(0, 800), 1: Self.rect(1000, 800)])
    }

    @Test func movesAGroupAsOne() {
        let frames = [0: Self.rect(0, 0), 1: Self.rect(2000, 0), 2: Self.rect(3000, 0)]
        #expect(ScreenGaps.closed(frames) == [0: Self.rect(0, 0), 1: Self.rect(1000, 0), 2: Self.rect(2000, 0)])
    }

    // Every set of up to four screens of a grid ends as one group with none over another.
    @Test func closesEverySetWithoutOverlap() {
        let grid = (0..<4).flatMap { x in (0..<3).map { y in Self.rect(Double(x) * 1000, Double(y) * 800) } }
        for mask in 1..<(1 << grid.count) where mask.nonzeroBitCount <= 4 {
            let chosen = grid.indices.filter { mask & (1 << $0) != 0 }.map { grid[$0] }
            let frames = Dictionary(uniqueKeysWithValues: chosen.enumerated().map { ($0, $1) })
            let closed = ScreenGaps.closed(frames)
            #expect(ScreenGaps.touching(0, in: closed).count == frames.count, "\(chosen)")
            for (display, a) in closed {
                for (other, b) in closed where other > display {
                    let over = a.x < b.maxX && b.x < a.maxX && a.y < b.maxY && b.y < a.maxY
                    #expect(!over, "\(chosen)")
                }
            }
        }
    }
}
