import CoreGraphics
import Testing
@testable import Pelmet

/// 27.4 (#224): where the cover goes over the icons that have no switch.
struct NoSwitchCoverTests {
    private let width: CGFloat = 1512
    private let band: CGFloat = 38

    @Test func eachIconOnTheMainBarIsCovered() {
        let spans = NoSwitchCover.spans(
            of: [CGRect(x: 880, y: 0, width: 35, height: 38), CGRect(x: 1200, y: 0, width: 24, height: 38)],
            primaryWidth: width, bandHeight: band
        )
        #expect(spans == [880...915, 1200...1224])
    }

    @Test func iconsSideBySideAreOneCover() {
        let spans = NoSwitchCover.spans(
            of: [CGRect(x: 915, y: 0, width: 38, height: 38), CGRect(x: 880, y: 0, width: 35, height: 38)],
            primaryWidth: width, bandHeight: band
        )
        #expect(spans == [880...953])
    }

    @Test func anIconOffTheMainBarIsLeftShowing() {
        let spans = NoSwitchCover.spans(
            of: [
                CGRect(x: 1600, y: 0, width: 30, height: 24),   // another display, right of the main one
                CGRect(x: -300, y: 0, width: 30, height: 24),   // another display, left of it
                CGRect(x: 400, y: 900, width: 30, height: 24),  // not on a bar
                CGRect(x: 500, y: 0, width: 0, height: 38),     // no width: not drawn
            ],
            primaryWidth: width, bandHeight: band
        )
        #expect(spans.isEmpty)
    }

    @Test func aNarrowIconIsWidenedToBePictured() {
        // `cropped` refuses a span of 8pt or less.
        let spans = NoSwitchCover.spans(of: [CGRect(x: 700, y: 0, width: 6, height: 38)], primaryWidth: width, bandHeight: band)
        #expect(spans == [698...708])
    }

    @Test func theCropMarginIsTakenOffSoNoNeighbourIsClipped() {
        #expect(NoSwitchCover.inset(1528...1561, by: 6) == 1534...1555)
        // Never narrower than a crop allows: a 10pt span keeps 9pt, so the
        // cover of an icon under 21pt runs past it by up to 6pt a side.
        #expect(NoSwitchCover.inset(698...708, by: 6) == 698.5...707.5)
    }

    @Test func aCoverMovesOnlyWhenAnIconDid() {
        #expect(NoSwitchCover.same([880...915], [880.3...915.2]))
        #expect(!NoSwitchCover.same([880...915], [881...916]))
        #expect(!NoSwitchCover.same([880...915], [880...915, 1200...1224]))
    }
}
