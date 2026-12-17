import CoreGraphics
import Testing
@testable import PelmetCore

/// The pointer tap that comes up and hears nothing outside Dimble (#213).
@Suite struct PointerHearingTests {
    let start = CGPoint(x: 100, y: 100)

    /// The verdict after each click, `(heard, pointer)`.
    func verdicts(_ clicks: [(CGPoint, CGPoint)]) -> [Bool] {
        var hearing = PointerHearing()
        return clicks.map { hearing.isDeaf(heard: $0.0, pointer: $0.1) }
    }

    @Test func clicksWhereTheTapHeardThePointerAreFine() {
        let clicks = stride(from: 100.0, to: 1500, by: 200).map { (CGPoint(x: $0, y: 400), CGPoint(x: $0 + 8, y: 396)) }
        #expect(!verdicts(clicks).contains(true))
    }

    @Test func twoClicksItNeverHeardThePointerReach() {
        #expect(verdicts([(start, CGPoint(x: 700, y: 500)), (start, CGPoint(x: 900, y: 300))]) == [false, true])
    }

    /// A pointer an app warped, or a press right after a drag.
    @Test func oneMissBetweenHeardClicksIsForgotten() {
        let pair = [(start, CGPoint(x: 700, y: 500)), (start, start)]
        #expect(!verdicts(pair + pair + pair).contains(true))
    }
}
