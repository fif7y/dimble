import CoreGraphics
import Foundation
import Testing
@testable import PelmetCore

@Suite struct NoRoomHoldTests {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func at(_ s: TimeInterval) -> Date { start.addingTimeInterval(s) }

    @Test func itHoldsWhileTheSameActivitiesRun() {
        var hold = NoRoomHold(count: 2, strike: 1, now: start)
        for s in stride(from: 0.0, to: 599, by: 0.5) {
            #expect(hold.ends(count: 2, chevronX: 1221, at: at(s)) == nil)
        }
        // Another one only asks for more room.
        #expect(hold.ends(count: 3, chevronX: 1221, at: at(599)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1221, at: at(600)) != nil)
    }

    @Test func anActivityEndingLiftsItAtOnce() {
        var hold = NoRoomHold(count: 2, strike: 1, now: start)
        #expect(hold.ends(count: 1, chevronX: 1221, at: at(0.3)) == "an activity ended")
    }

    @Test func anIconLeavingLiftsItOnceTheRoomStays() {
        var hold = NoRoomHold(count: 2, strike: 1, now: start)
        // Still parked as live mode leaves, then the slide: no baseline.
        _ = hold.ends(count: 2, chevronX: 1310, at: at(0.5))
        #expect(hold.chevronX == nil)
        // The capture indicator goes: that room is not an icon's.
        _ = hold.ends(count: 2, chevronX: 1189, at: at(4))
        _ = hold.ends(count: 2, chevronX: 1221, at: at(9))
        #expect(hold.ends(count: 2, chevronX: 1221, at: at(20)) == nil)
        #expect(hold.chevronX == 1221)
        // A moment further right, then back: nothing.
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(21)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1221, at: at(22)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(24)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(25)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(26)) == "the bar has more room")
    }

    @Test func aRevealSaysNothingAboutTheRoom() {
        var hold = NoRoomHold(count: 2, strike: 1, now: start)
        _ = hold.ends(count: 2, chevronX: 1221, at: at(16))
        // The bar out has no concealed chevron to read (nil), and the second
        // it stood further right before that doesn't count on.
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(20)) == nil)
        #expect(hold.ends(count: 2, chevronX: nil, at: at(21)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(40)) == nil)
        #expect(hold.ends(count: 2, chevronX: 1268, at: at(42)) == "the bar has more room")
    }

    @Test func anIconComingAndGoingIsNoMoreRoom() {
        var hold = NoRoomHold(count: 2, strike: 1, now: start)
        _ = hold.ends(count: 2, chevronX: 1221, at: at(16))
        _ = hold.ends(count: 2, chevronX: 1180, at: at(17))
        for s in 18...40 { #expect(hold.ends(count: 2, chevronX: 1221, at: at(Double(s))) == nil) }
    }

    @Test func eachTryInARowWaitsLongerUpToAnHour() {
        #expect(NoRoomHold(count: 2, strike: 1, now: start).until == at(600))
        #expect(NoRoomHold(count: 2, strike: 2, now: start).until == at(1200))
        #expect(NoRoomHold(count: 2, strike: 9, now: start).until == at(3600))
    }
}
