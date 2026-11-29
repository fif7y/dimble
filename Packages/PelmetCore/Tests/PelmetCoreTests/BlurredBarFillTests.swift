import Foundation
import Testing
@testable import PelmetCore

@Suite struct BlurredBarFillTests {
    /// A picture of a blurred bar, BGRA, rows `pad` pixels longer than the
    /// picture (a CGImage's row padding), the blur given by `field`.
    private struct Bar {
        let w: Int, h: Int, pad: Int
        let field: (Int, Int) -> (Int, Int, Int)
        var px: [UInt8]

        init(_ w: Int, _ h: Int, pad: Int = 0, field: @escaping (Int, Int) -> (Int, Int, Int) = Bar.drift) {
            self.w = w; self.h = h; self.pad = pad; self.field = field
            px = [UInt8](repeating: 255, count: (w + pad) * 4 * h)
            for y in 0..<h { for x in 0..<w { set(x, y, field(x, y)) } }
        }

        /// Drifting across, curved down the same way in every column (the
        /// blend down each column misses up to ~6 levels in the middle rows).
        static func drift(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let curve = (y - 20) * (y - 20) / 40
            return (40 + x / 6, 60 + x / 10 - curve, 20 + (x % 50) / 10)
        }

        /// Down each column a slope that steepens across (the blend has to
        /// read both rows), plus a bulge in the middle rows that grows
        /// across the first 60 px: what the blend misses differs at a run's
        /// two ends, so the run is painted from both (review, 2026-11-28).
        static func bending(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let bulge = Int(10 * sin(Double.pi * Double(y - 2) / 35))
            return (40 + x / 4 + x * y / 100, 60 + bulge * min(x, 60) / 60, 30)
        }

        mutating func set(_ x: Int, _ y: Int, _ c: (Int, Int, Int)) {
            let o = y * (w + pad) * 4 + x * 4
            px[o] = UInt8(c.0); px[o + 1] = UInt8(c.1); px[o + 2] = UInt8(c.2)
        }

        mutating func paint(x: ClosedRange<Int>, y: ClosedRange<Int>, _ c: (Int, Int, Int)) {
            for row in y { for col in x { set(col, row, c) } }
        }

        /// The blur there, `by` levels brighter in green.
        mutating func lift(x: ClosedRange<Int>, y: ClosedRange<Int>, by: Int) {
            for row in y { for col in x { let b = field(col, row); set(col, row, (b.0, b.1 + by, b.2)) } }
        }

        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let o = y * (w + pad) * 4 + x * 4
            return (Int(px[o]), Int(px[o + 1]), Int(px[o + 2]))
        }

        /// The most any colour byte ends up off the blur.
        var worstOff: Int {
            var worst = 0
            for y in 0..<h {
                for x in 0..<w {
                    let p = pixel(x, y), b = field(x, y)
                    worst = max(worst, abs(p.0 - b.0), abs(p.1 - b.1), abs(p.2 - b.2))
                }
            }
            return worst
        }

        mutating func erase() -> Bool {
            let (w, h, stride) = (w, h, (w + pad) * 4)
            return px.withUnsafeMutableBufferPointer {
                BlurredBarFill.eraseGlyphs($0.baseAddress!, width: w, height: h, bytesPerRow: stride)
            }
        }
    }

    // #185: Apple's glyphs on the blurred bar, light and dark, each with a
    // faint anti-aliased edge, are painted out to the blur under them.
    @Test func glyphsOnTheBlurArePaintedOut() {
        var bar = Bar(160, 40)
        bar.paint(x: 30...45, y: 10...30, (230, 230, 230))
        bar.paint(x: 29...29, y: 10...30, (52, 66, 25))  // edge, a few levels off
        bar.paint(x: 90...92, y: 12...28, (5, 5, 5))
        bar.paint(x: 100...130, y: 19...20, (200, 200, 200))
        #expect(bar.worstOff > 100)
        let erased = bar.erase()
        #expect(erased)
        #expect(bar.worstOff <= 2)
    }

    // A blur that bends differently across, a glyph with a faint top edge
    // (only the spread down reaches it) and a dim one (20 levels off).
    @Test func aBendingBlurIsRebuiltUnderEveryGlyph() {
        var bar = Bar(100, 40, field: Bar.bending)
        bar.paint(x: 20...50, y: 12...28, (230, 230, 230))
        bar.lift(x: 20...50, y: 11...11, by: 8)
        bar.lift(x: 70...80, y: 14...26, by: 20)
        #expect(bar.worstOff > 100)
        let erased = bar.erase()
        #expect(erased)
        #expect(bar.worstOff <= 2)
    }

    @Test func aBarWithNoGlyphIsKeptAsFilmed() {
        var bar = Bar(80, 30)
        let before = bar.px
        let erased = bar.erase()
        #expect(erased)
        #expect(bar.px == before)
    }

    @Test func aGlyphAtTheSideIsPaintedFromItsOtherEnd() {
        var bar = Bar(60, 40)
        bar.paint(x: 0...10, y: 12...26, (230, 230, 230))
        bar.paint(x: 52...59, y: 12...26, (230, 230, 230))
        let erased = bar.erase()
        #expect(erased)
        #expect(bar.worstOff <= 2)
    }

    @Test func rowPaddingIsLeftAlone() {
        var bar = Bar(40, 32, pad: 3)
        bar.paint(x: 10...20, y: 10...20, (230, 230, 230))
        for y in 0..<32 { for i in 0..<12 { bar.px[y * 43 * 4 + 40 * 4 + i] = 7 } }
        let erased = bar.erase()
        #expect(erased)
        #expect(bar.worstOff <= 2)
        for y in 0..<32 { for i in 0..<12 { #expect(bar.px[y * 43 * 4 + 40 * 4 + i] == 7) } }
    }

    // A pill as tall as the bar crosses the rows the blur is read from:
    // its columns would be painted the pill's colour.
    @Test func aGlyphReachingTheBlurRowsIsRefused() {
        var bar = Bar(80, 24)
        bar.paint(x: 30...50, y: 0...23, (230, 230, 230))
        let before = bar.px
        let erased = bar.erase()
        #expect(!erased)
        #expect(bar.px == before)
    }

    @Test func aStripMostlyGlyphIsRefused() {
        var bar = Bar(80, 40)
        bar.paint(x: 0...79, y: 8...30, (230, 230, 230))
        let before = bar.px
        let erased = bar.erase()
        #expect(!erased)
        #expect(bar.px == before)
    }

    @Test func aStripTooShortForTwoBlurRowsIsRefused() {
        var bar = Bar(20, 4)
        let erased = bar.erase()
        #expect(!erased)
    }
}
