import Foundation
import Testing
@testable import PelmetCore

@Suite struct PillFitTests {
    private func pill(_ width: Double, _ since: TimeInterval = 0) -> PillFit.Pill {
        PillFit.Pill(width: width, since: Date(timeIntervalSinceReferenceDate: since))
    }

    /// #222, 1.2.0-beta.9, 11:00:22.370: `mirrors [Now Playing 838..899] in
    /// the cover 850..902`. The pill's first 12 pt were cut at the notch.
    @Test func aPillAloneThatDoesNotFitIsNotDrawn() {
        #expect(PillFit.keep([pill(61)], gap: 8, room: 899 - 850, margin: 4) == [])
    }

    /// Same log, 11:00:10.224: `[Now Playing 916..977] in the cover 850..980`.
    @Test func aPillAloneThatFitsIsDrawn() {
        #expect(PillFit.keep([pill(61)], gap: 8, room: 977 - 850, margin: 4) == [0])
    }

    /// Whole, with its left end in the margin: still whole.
    @Test func aPillAloneMayUseTheMargin() {
        #expect(PillFit.keep([pill(61)], gap: 8, room: 62, margin: 4) == [0])
        #expect(PillFit.keep([pill(61)], gap: 8, room: 61, margin: 4) == [0])
    }

    @Test func theOldestGoesFirst() {
        #expect(PillFit.keep([pill(61, 10), pill(49, 20)], gap: 8, room: 122, margin: 4) == [0, 1])
        #expect(PillFit.keep([pill(61, 10), pill(49, 20)], gap: 8, room: 121, margin: 4) == [1])
        #expect(PillFit.keep([pill(61, 20), pill(49, 10)], gap: 8, room: 100, margin: 4) == [0])
    }

    /// The last one left is held to the same rule.
    @Test func noneFitting() {
        #expect(PillFit.keep([pill(61, 10), pill(60, 20)], gap: 8, room: 40, margin: 4) == [])
        #expect(PillFit.keep([], gap: 8, room: 40, margin: 4) == [])
    }
}
