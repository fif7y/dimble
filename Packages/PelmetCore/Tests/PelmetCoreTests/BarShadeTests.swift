import CoreGraphics
import Testing
@testable import PelmetCore

@Suite struct BarShadeTests {
    /// A film of a bar, one grey a pixel, rows `pad` pixels longer.
    private struct Film {
        let w: Int, h: Int, pad: Int
        var px: [UInt8]
        init(_ w: Int, _ h: Int, grey: (Int, Int) -> UInt8, _ pad: Int = 0) {
            self.w = w; self.h = h; self.pad = pad
            px = [UInt8](repeating: 7, count: (w + pad) * h * 4)
            for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * (w + pad) + x) * 4 + c] = grey(x, y) } } }
        }
    }
    private func shade(_ with: Film, _ without: Film, uniform: Bool) -> BarShade? {
        with.px.withUnsafeBufferPointer { a in
            without.px.withUnsafeBufferPointer { b in
                BarShade(with: .init(a.baseAddress!, bytesPerRow: (with.w + with.pad) * 4),
                         without: .init(b.baseAddress!, bytesPerRow: (without.w + without.pad) * 4),
                         width: with.w, height: with.h, uniform: uniform)
            }
        }
    }
    /// What the shade makes of `grey`.
    private func over(_ grey: Int, _ alpha: UInt8) -> Int { (grey * (255 - Int(alpha)) + 127) / 255 }

    // #234, the bar's own numbers over Gab's wallpaper: rows 0, 40, 60, 76
    // and the window's dark rim on row 77.
    @Test func theShadeGivesTheRealBarsRows() throws {
        let bare: [UInt8] = [121, 122, 124, 127, 127], real: [UInt8] = [121, 119, 116, 110, 8]
        let got = try #require(shade(Film(40, 5, grey: { real[$1] }, 0), Film(40, 5, grey: { bare[$1] }, 0), uniform: true))
        #expect(got.width == 1 && got.height == 5)
        for y in 0..<5 { #expect(abs(over(Int(bare[y]), got.alphas[y]) - Int(real[y])) <= 1, "row \(y)") }
    }

    @Test func noWindowNoShade() {
        let bare = Film(40, 6, grey: { _, y in UInt8(90 + y) }, 3)
        #expect(shade(bare, bare, uniform: true) == nil)
        // One level of noise is no shade either, whichever way it goes.
        let noisy = Film(40, 6, grey: { x, y in UInt8(90 + y - x % 2) })
        #expect(shade(noisy, bare, uniform: true) == nil)
        #expect(shade(noisy, bare, uniform: false) == nil)
    }

    // macOS's own pill can stand on the bare bar, in both films alike.
    @Test func aPillInBothFilmsLeavesNoHole() throws {
        let pill = 10..<20
        let bare = Film(60, 4, grey: { x, _ in pill.contains(x) ? 40 : 120 })
        let real = Film(60, 4, grey: { x, y in pill.contains(x) ? 40 : UInt8(120 - y * 10) })
        let got = try #require(shade(real, bare, uniform: true))
        #expect(got.alphas.map { over(120, $0) } == [120, 110, 100, 90])
    }

    @Test func aWindowUnderOneHalfShadesThatHalf() throws {
        let bare = Film(20, 2, grey: { _, _ in 100 })
        let real = Film(20, 2, grey: { x, y in x >= 10 && y == 1 ? 80 : 100 })
        let got = try #require(shade(real, bare, uniform: false))
        #expect(got.width == 20)
        #expect(got.alphas[0..<30].allSatisfy { $0 == 0 })
        #expect(got.alphas[30..<40].allSatisfy { over(100, $0) == 80 })
    }

    // Over black nothing can be told, and nothing shows.
    @Test func aBlackWallpaperHasNoShade() {
        #expect(shade(Film(20, 2, grey: { _, _ in 0 }), Film(20, 2, grey: { _, _ in 5 }), uniform: true) == nil)
    }

    private let band = CGRect(x: 1000, y: 0, width: 650, height: 39)

    @Test func windowsFarFromTheBarDontCount() {
        let far = [CGRect(x: 0, y: 100, width: 1800, height: 900), CGRect(x: 0, y: 39, width: 900, height: 900)]
        let got = BarShade.windows(far, near: band, reach: 48)
        #expect(got.key.isEmpty && got.uniform)
    }

    // Two maximised apps: the shade measured under one serves the other, on
    // a wider picture too.
    @Test func windowsPastBothEndsAreAlike() {
        let a = BarShade.windows([CGRect(x: 0, y: 39, width: 1800, height: 1130)], near: band, reach: 48)
        let b = BarShade.windows([CGRect(x: 0, y: 39, width: 1753, height: 1000)], near: band.insetBy(dx: -4, dy: 0), reach: 48)
        #expect(a.key == b.key && a.uniform && b.uniform)
        // Two of them, one behind the other, cast two shadows.
        let two = BarShade.windows([CGRect](repeating: CGRect(x: 0, y: 39, width: 1800, height: 1130), count: 2), near: band, reach: 48)
        #expect(two.key != a.key && two.uniform)
    }

    @Test func aWindowEndingUnderTheCoverIsItsOwnCase() {
        let edge = BarShade.windows([CGRect(x: 1200, y: 39, width: 600, height: 900)], near: band, reach: 48)
        let moved = BarShade.windows([CGRect(x: 1210, y: 39, width: 600, height: 900)], near: band, reach: 48)
        #expect(!edge.uniform && edge.key != moved.key)
    }
}
