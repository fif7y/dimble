import CoreGraphics
import Testing
@testable import PelmetCore

struct HoverZoneTests {
    /// How much of the bar a hover opens from.
    private func width(middle: CGFloat, end: CGFloat, menusEnd: CGFloat? = nil) -> CGFloat {
        max(0, end - HoverZone.start(middle: middle, end: end, menusEnd: menusEnd))
    }

    @Test func theZoneStartsAtTheMiddleWithRoomToSpare() {
        #expect(HoverZone.start(middle: 900, end: 1576, menusEnd: nil) == 900)
    }

    // #239, 2560 wide: a full bar pushed Dimble's icon from 1412 to 1287,
    // then left of the middle at 1118. The hover had 7pt, then none.
    @Test func aFullBarKeepsRoomForAHover() {
        #expect(width(middle: 1280, end: 1412) >= 200)
        #expect(width(middle: 1280, end: 1287) >= 200)
        #expect(width(middle: 1280, end: 1118) >= 200)
    }

    // #21: reaching for an app's menus leaves the bar alone.
    @Test func theZoneNeverReachesOverTheMenus() {
        #expect(HoverZone.start(middle: 1280, end: 1118, menusEnd: 1000) == 1000)
        #expect(HoverZone.start(middle: 1280, end: 1118, menusEnd: 400) < 1000)
    }

    // Menus past the middle don't move a zone that starts there.
    @Test func longMenusLeaveAMiddleStartAlone() {
        #expect(HoverZone.start(middle: 720, end: 1300, menusEnd: 800) == 720)
        #expect(HoverZone.start(middle: 720, end: 900, menusEnd: 800) == 720)
    }
}
