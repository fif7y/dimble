import AppKit
import PelmetCore
import Testing
@testable import Pelmet

/// #234: the shade filmed off the bar, drawn over a picture of it.
@Suite struct WindowShadeTests {
    /// `grey(x, y)`, y from the top, over a bar standing at x = 100.
    private func film(_ w: Int, _ h: Int, _ grey: (Int, Int) -> UInt8) -> ConcealGhostOverlay.BarSnapshot {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w {
            let p = y * ctx.bytesPerRow + x * 4
            for c in 0..<3 { px[p + c] = grey(x, y) }
            px[p + 3] = 255
        } }
        return .init(image: ctx.makeImage()!, windowFrame: NSRect(x: 100, y: 0, width: CGFloat(w) / 2, height: CGFloat(h) / 2), takenAt: Date())
    }
    private func greys(_ image: CGImage) -> [[Int]] {
        let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: image.colorSpace!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        return (0..<image.height).map { y in (0..<image.width).map { Int(px[y * ctx.bytesPerRow + $0 * 4]) } }
    }

    @Test func aPictureGetsTheRowsOfTheRealBar() throws {
        let bare = film(40, 8) { _, _ in 120 }, real = film(40, 8) { _, y in UInt8(120 - y * 10) }
        let shade = try #require(WindowShade.between(real, bare, uniform: true))
        // Another stretch of the bar, wider, an icon on it.
        let picture = film(60, 8) { x, y in x == 5 && y == 2 ? 240 : 120 }
        let got = greys(shade.over(picture).image)
        for y in 0..<8 { #expect(abs(got[y][30] - (120 - y * 10)) <= 1, "row \(y)") }
        #expect(abs(got[2][5] - 200) <= 2)
    }

    @Test func aWindowUnderOneEndShadesThatEndWhereverThePieceStands() throws {
        let bare = film(40, 4) { _, _ in 120 }, real = film(40, 4) { x, y in x >= 30 && y == 3 ? 60 : 120 }
        let shade = try #require(WindowShade.between(real, bare, uniform: false))
        // A piece of the bar 10 pt in: the window starts 10 px into it.
        let piece = film(20, 4) { _, _ in 120 }.image
        let got = greys(shade.over(piece, at: 110...120))
        #expect(got[3][..<10].allSatisfy { abs($0 - 120) <= 1 })
        #expect(got[3][10...].allSatisfy { abs($0 - 60) <= 1 })
        #expect(got[0].allSatisfy { abs($0 - 120) <= 1 })
    }

    @Test func noWindowNoShade() {
        let bare = film(40, 4) { x, _ in UInt8(100 + x) }
        #expect(WindowShade.between(bare, bare, uniform: true) == nil)
    }
}
