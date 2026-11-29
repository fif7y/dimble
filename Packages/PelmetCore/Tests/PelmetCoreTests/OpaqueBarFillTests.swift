import Testing
@testable import PelmetCore

@Suite struct OpaqueBarFillTests {
    /// A picture of a bar, one 4-byte pixel a value, rows `pad` pixels
    /// longer than the picture (a CGImage's row padding).
    private struct Bar {
        let w: Int, h: Int, pad: Int
        var px: [UInt32]

        init(_ w: Int, _ h: Int, fill: UInt32, pad: Int = 0) {
            self.w = w; self.h = h; self.pad = pad
            px = [UInt32](repeating: fill, count: (w + pad) * h)
        }

        mutating func paint(x: ClosedRange<Int>, y: ClosedRange<Int>, _ value: UInt32) {
            for row in y { for col in x { px[row * (w + pad) + col] = value } }
        }

        var fill: UInt32? {
            px.withUnsafeBytes {
                OpaqueBarFill.fill($0.bindMemory(to: UInt8.self).baseAddress!, width: w, height: h, bytesPerRow: (w + pad) * 4)
            }
        }
    }

    private let dark: UInt32 = 0xFF20_2020
    private let ink: UInt32 = 0xFFE8_E9E9

    // #185: the bar under Reduce Transparency is one colour; the icons
    // on it are not the bar.
    @Test func iconsOnAFlatBarAreLeftOut() {
        var bar = Bar(60, 20, fill: dark)
        bar.paint(x: 10...17, y: 4...15, ink)
        bar.paint(x: 30...37, y: 6...13, 0xFF80_8080)
        #expect(bar.fill == dark)
    }

    // A one-item strip (the item plus a little bar each side) around a
    // solid pill: most rows are mostly pill, and the pill is still not
    // the bar (review, 2026-11-28).
    @Test func aPillFillingMostOfANarrowStripIsNotTheBar() {
        var bar = Bar(30, 20, fill: dark)
        bar.paint(x: 1...28, y: 3...16, 0xFF3A_3A3C)
        #expect(bar.fill == dark)
    }

    @Test func somethingAcrossTheTopRowLeavesTheBottomRow() {
        var bar = Bar(40, 10, fill: dark)
        bar.paint(x: 0...30, y: 0...0, ink)
        #expect(bar.fill == dark)
    }

    @Test func rowPaddingIsNotPartOfTheBar() {
        var bar = Bar(10, 4, fill: dark, pad: 6)
        for y in 0..<4 { bar.paint(x: 10...15, y: y...y, ink) }
        #expect(bar.fill == dark)
    }

    /// A wallpaper behind a see-through bar: no colour holds an edge row.
    @Test func aPictureWithNoFlatEdgeIsNotAFlatBar() {
        var bar = Bar(10, 3, fill: 0)
        for y in 0..<3 { for x in 0..<10 { bar.paint(x: x...x, y: y...y, UInt32(0xFF00_0000) | UInt32(x * 20 + y)) } }
        #expect(bar.fill == nil)
    }
}
