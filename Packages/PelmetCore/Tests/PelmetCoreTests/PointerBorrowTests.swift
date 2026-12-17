import Testing
@testable import PelmetCore

@Suite struct PointerBorrowTests {
    func verdict(quiet: Double, down: Bool, waitedOut: Bool = false, asked: Bool) -> PointerBorrow {
        PointerBorrow.verdict(quietFor: quiet, gap: 1.5, buttonDown: down, waitedOut: waitedOut, askedByUser: asked)
    }

    /// #159: a button held still for 3s is a quiet pointer by the clock.
    /// A pass nobody asked for (an own item's) does not drag into it.
    @Test func aHeldButtonPutsOffAPassNobodyAskedFor() {
        #expect(verdict(quiet: 3, down: true, asked: false) == .putOff)
        #expect(verdict(quiet: 3, down: true, waitedOut: true, asked: false) == .putOff)
        #expect(verdict(quiet: 0, down: true, asked: false) == .putOff)
    }

    /// Apply waits for the button like it waits for the pointer, and never
    /// drags into it: a press posted on top of a held one left every window
    /// on the Mac refusing to be dragged until a logout (2026-12-16, one
    /// round by hand). It used to go on shielded once the wait ran out.
    @Test func noPassEverDragsIntoAHeldButton() {
        #expect(verdict(quiet: 3, down: true, asked: true) == .wait)
        for asked in [true, false] {
            for quiet in [0, 0.2, 3, 30] {
                #expect(verdict(quiet: quiet, down: true, waitedOut: true, asked: asked) == .putOff)
            }
        }
    }

    /// A click needs no quiet pointer, only a free button.
    @Test func aClickWaitsForTheButtonAlone() {
        func verdict(down: Bool, waitedOut: Bool) -> PointerBorrow {
            PointerBorrow.verdict(quietFor: 0, gap: 0, buttonDown: down, waitedOut: waitedOut, askedByUser: true)
        }
        #expect(verdict(down: false, waitedOut: false) == .now)
        #expect(verdict(down: true, waitedOut: false) == .wait)
        #expect(verdict(down: true, waitedOut: true) == .putOff)
    }

    /// #159, again: a screen recording's Stop Recording pill was dragged
    /// 1.5s into a held Telegram button, the gap with no input since the
    /// press, and the recording ended (Fra's video, 2026-11-19).
    @Test func aHeldButtonStopsAnAutomaticPass() {
        #expect(!PointerBorrow.automaticMayDrag(quietFor: 1.5, gap: 1.5, buttonDown: true))
        #expect(!PointerBorrow.automaticMayDrag(quietFor: 30, gap: 1.5, buttonDown: true))
        #expect(PointerBorrow.automaticMayDrag(quietFor: 1.5, gap: 1.5, buttonDown: false))
        #expect(!PointerBorrow.automaticMayDrag(quietFor: 0.4, gap: 1.5, buttonDown: false))
    }

    @Test func withNoButtonHeldTheClockDecides() {
        for asked in [true, false] {
            #expect(verdict(quiet: 1.5, down: false, asked: asked) == .now)
            #expect(verdict(quiet: 0.4, down: false, asked: asked) == .wait)
            #expect(verdict(quiet: 0.4, down: false, waitedOut: true, asked: asked) == .shielded)
        }
    }
}
