import AppKit
import CoreGraphics
import Testing
@testable import Pelmet

/// The blink cuts its cover out of the picture the idle pre-capture already
/// holds instead of taking one at the click (#45, #46). Cutting the wrong
/// columns shows the round trip the cover exists to hide, so the geometry is
/// pinned here — `cropColumns` is the whole decision, display-free.
struct BarSnapshotCropTests {
    /// A 2x picture of the bar from x=1000 to x=1400.
    let frame = NSRect(x: 1000, y: 900, width: 400, height: 39)
    let imageWidth = 800

    @Test func spanInsideThePictureBecomesItsColumns() {
        let columns = ConcealGhostOverlay.cropColumns(span: 1100...1300, frame: frame, imageWidth: imageWidth)
        // The crop pads the way a capture of that span would have, so the
        // background stays continuous: 1100-6 → 1306+6, doubled.
        #expect(columns == 188..<612)
    }

    @Test func aSpanReachingBothEdgesKeepsTheWholePicture() {
        // capturePadding on each side is exactly what snapshotSet added, so
        // the picture reaches this span precisely — no slack to spare.
        let span = (frame.minX + ConcealGhostOverlay.capturePadding)...(frame.maxX - ConcealGhostOverlay.capturePadding)
        #expect(ConcealGhostOverlay.cropColumns(span: span, frame: frame, imageWidth: imageWidth) == 0..<imageWidth)
    }

    @Test func aPictureShortOnTheRightIsRefused() {
        // The trailing edge lands just short of the clock; a picture cut
        // before it would leave the clock uncovered.
        #expect(ConcealGhostOverlay.cropColumns(span: 1100...1400, frame: frame, imageWidth: imageWidth) == nil)
    }

    @Test func aSpanStartingOffThePictureIsClampedNotRefused() {
        // A cover rect that budgets for icons sliding in starts far left of
        // the bar — a blink cover measured -430 where the bar starts at 0.
        // `snapshotSet` clamps a live capture to the display edge in exactly
        // the same way, so the stored picture is not short, it is the same
        // picture. Take it from column 0.
        #expect(ConcealGhostOverlay.cropColumns(span: 500...1300, frame: frame, imageWidth: imageWidth) == 0..<612)
        #expect(ConcealGhostOverlay.cropColumns(span: 990...1300, frame: frame, imageWidth: imageWidth) == 0..<612)
    }

    @Test func halfAPointOfSlackKeepsAPictureThatJustReachesTheClock() {
        let span = 1100...(frame.maxX - ConcealGhostOverlay.capturePadding + 0.4)
        #expect(ConcealGhostOverlay.cropColumns(span: span, frame: frame, imageWidth: imageWidth) != nil)
        let tooFar = 1100...(frame.maxX - ConcealGhostOverlay.capturePadding + 0.6)
        #expect(ConcealGhostOverlay.cropColumns(span: tooFar, frame: frame, imageWidth: imageWidth) == nil)
    }

    @Test func aCropTooNarrowToFloatIsRefused() {
        // Padding alone is 12pt, so no span is narrow enough on a real
        // picture — the floor catches a picture too coarse to carry the
        // span instead: 10 columns over 400pt leaves 6 for a 212pt crop.
        #expect(ConcealGhostOverlay.cropColumns(span: 1100...1300, frame: frame, imageWidth: 10) == nil)
        // 20 columns over the same 400pt leaves 10, and the crop stands.
        #expect(ConcealGhostOverlay.cropColumns(span: 1100...1300, frame: frame, imageWidth: 20) == 5..<15)
    }

    @Test func anEmptyPictureIsRefusedRatherThanDividedBy() {
        #expect(ConcealGhostOverlay.cropColumns(span: 1100...1300, frame: .zero, imageWidth: imageWidth) == nil)
        #expect(ConcealGhostOverlay.cropColumns(span: 1100...1300, frame: frame, imageWidth: 0) == nil)
    }
}

/// Live mode's picture where it caught macOS's own pill: the empty bar goes
/// over it, wallpaper and all, never one column repeated.
struct EmptiedPictureTests {
    let frame = NSRect(x: 1000, y: 900, width: 20, height: 4)

    /// 2x: 40×8 px, each its own grey.
    func snap(_ frame: NSRect, width: Int = 40, _ grey: (Int) -> UInt8) -> ConcealGhostOverlay.BarSnapshot {
        let ctx = CGContext(
            data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<8 { for x in 0..<width { for c in 0..<4 { px[(y * width + x) * 4 + c] = c == 3 ? 255 : grey(x) } } }
        return .init(image: ctx.makeImage()!, windowFrame: frame, takenAt: Date(timeIntervalSince1970: 0))
    }

    func row(_ image: CGImage) -> [UInt8] {
        let w = image.width
        let ctx = CGContext(
            data: nil, width: w, height: image.height, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: image.height))
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return (0..<w).map { px[(3 * w + $0) * 4] }
    }

    @Test func thePatternGoesOnBehindThePill() throws {
        let pattern: (Int) -> UInt8 = { UInt8($0 * 5) }
        // The pill from pixel 24 on, over the same pattern.
        let picture = snap(frame) { $0 < 24 ? pattern($0) : 0 }
        let out = try #require(ConcealGhostOverlay.emptied(picture, from: 1011, with: snap(frame, pattern)))
        #expect(row(out.image) == (0..<40).map(pattern))
        #expect(out.windowFrame == frame && out.takenAt == picture.takenAt)
    }

    @Test func leftOfItThePictureStays() throws {
        let out = try #require(ConcealGhostOverlay.emptied(snap(frame) { _ in 9 }, from: 1011, with: snap(frame) { _ in 200 }))
        #expect(row(out.image) == Array(repeating: 9, count: 22) + Array(repeating: 200, count: 18))
    }

    @Test func onlyAFilmOfTheSameBarWillDo() {
        let pattern: (Int) -> UInt8 = { UInt8($0 * 5) }
        let picture = snap(frame) { $0 < 24 ? pattern($0) : 0 }
        #expect(ConcealGhostOverlay.sameBar(snap(frame, pattern), as: picture, leftOf: 1011))
        #expect(ConcealGhostOverlay.sameBar(snap(frame) { pattern($0) + 2 }, as: picture, leftOf: 1011), "a rounding apart")
        #expect(!ConcealGhostOverlay.sameBar(snap(frame) { pattern($0) + 7 }, as: picture, leftOf: 1011), "the wallpaper with no blur")
        #expect(!ConcealGhostOverlay.sameBar(snap(frame, width: 20, pattern), as: picture, leftOf: 1011))
    }

    /// A cover on each display is no transition, one over another is.
    @Test func coversOnSeparateDisplaysDoNotStack() {
        let one = CGRect(x: 1012, y: 1081, width: 632, height: 38), left = CGRect(x: -982, y: 1407, width: 780, height: 30)
        let past = CGRect(x: 1644, y: 1081, width: 40, height: 38)
        #expect(!ConcealGhostOverlay.stacked([one, left, past]))
        #expect(ConcealGhostOverlay.stacked([one, left, one.insetBy(dx: 100, dy: 0)]))
        #expect(!ConcealGhostOverlay.stacked([]))
    }

    @Test func anIconStillSlidingIsNotInBothFilms() {
        let bar: (Int) -> UInt8 = { UInt8($0 * 5) }
        func icon(at x: Int) -> ConcealGhostOverlay.BarSnapshot { snap(frame) { (x..<x + 8).contains($0) ? 255 : bar($0) } }
        #expect(!ConcealGhostOverlay.sameIcons(icon(at: 4), icon(at: 10), leftOf: 1020), "half way out")
        #expect(!ConcealGhostOverlay.sameIcons(snap(frame, bar), icon(at: 4), leftOf: 1020), "gone in the next")
        #expect(ConcealGhostOverlay.sameIcons(icon(at: 4), icon(at: 4), leftOf: 1020), "one that stays")
        #expect(ConcealGhostOverlay.sameIcons(icon(at: 28), snap(frame, bar), leftOf: 1013), "macOS's pill, right of it")
    }

    @Test func aFilmOfAnotherStretchIsRefused() {
        let picture = snap(frame) { _ in 9 }
        #expect(ConcealGhostOverlay.emptied(picture, from: 1011, with: snap(frame.offsetBy(dx: 2, dy: 0)) { _ in 200 }) == nil)
        #expect(ConcealGhostOverlay.emptied(picture, from: 1011, with: snap(frame, width: 20) { _ in 200 }) == nil)
    }
}
