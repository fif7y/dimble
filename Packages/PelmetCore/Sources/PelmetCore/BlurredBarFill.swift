// #185: with "Show menu bar background" on (System Settings › Menu Bar), the
// bar is a darkened blur of the wallpaper drawn inside WindowServer's
// Menubar window. A picture with that window left out is the wallpaper, a
// faint block under a cover (7 levels off on a dark teal, 2026-11-28).
// Filmed alone, the window is that blur with Apple's own glyphs on it; other
// apps' icons are not in it. This paints Apple's glyphs out, leaving the
// empty bar.

/// The blurred bar with its glyphs painted out, in place.
public enum BlurredBarFill {
    /// Levels off the blur that read as a glyph (the blur's own grain is ±1).
    static let inkLevels = 12
    /// Pixels each way around a glyph also painted: its anti-aliased edge
    /// is fainter than `inkLevels`.
    static let spread = 2
    /// More glyph than this between the two blur rows is not a bar of
    /// icons on a blur.
    static let maxInkShare = 0.5

    /// `pixels`: 4 bytes a pixel, colour in the first three (BGRA, opaque).
    /// The rows `height / 16` in from the top and bottom are the blur
    /// alone: glyphs sit in the bar's middle (rows 21…52 of 78 at the large
    /// menu bar size, 27.3), and the blur is smooth. Down each column, the
    /// bar is read as the blend of those two rows; a pixel far off it is a
    /// glyph, and each glyph's run along its row is painted with that blend
    /// plus what the blend misses at the run's two ends. The rest is kept
    /// as filmed. False, with the picture untouched, when it is too short to
    /// hold the two rows, when a glyph reaches either of them (an edge
    /// across one: the blur never steps `inkLevels` in 2 px), or when glyphs
    /// cover more than `maxInkShare` of the rows between (review,
    /// 2026-11-28): a blend read from glyphs paints the wrong colour.
    @discardableResult
    public static func eraseGlyphs(_ pixels: UnsafeMutablePointer<UInt8>, width w: Int, height h: Int, bytesPerRow: Int) -> Bool {
        let top = max(1, h / 16), bottom = h - 1 - max(1, h / 16)
        guard w > 0, bottom - top >= 2, bytesPerRow >= w * 4 else { return false }
        func at(_ x: Int, _ y: Int) -> UnsafeMutablePointer<UInt8> { pixels + y * bytesPerRow + x * 4 }
        func blend(_ x: Int, _ y: Int, _ c: Int) -> Double {
            let t = Double(y - top) / Double(bottom - top)
            return Double(at(x, top)[c]) * (1 - t) + Double(at(x, bottom)[c]) * t
        }
        for y in [top, bottom] where w > 2 {
            for x in 0..<(w - 2) {
                for c in 0..<3 where abs(Int(at(x, y)[c]) - Int(at(x + 2, y)[c])) > inkLevels { return false }
            }
        }
        let rows = (top + 1)..<bottom
        var ink = [Bool](repeating: false, count: w * h)
        var inked = 0
        for y in rows {
            for x in 0..<w {
                for c in 0..<3 where abs(Double(at(x, y)[c]) - blend(x, y, c)) > Double(inkLevels) {
                    ink[y * w + x] = true
                    inked += 1
                    break
                }
            }
        }
        guard Double(inked) <= maxInkShare * Double(w * rows.count) else { return false }
        guard inked > 0 else { return true }
        // Spread across, then down, within the painted rows.
        var across = ink
        for y in rows {
            for x in 0..<w where ink[y * w + x] {
                for i in max(0, x - spread)...min(w - 1, x + spread) { across[y * w + i] = true }
            }
        }
        var mask = across
        for y in rows {
            for x in 0..<w where across[y * w + x] {
                for j in max(rows.lowerBound, y - spread)...min(rows.upperBound - 1, y + spread) { mask[j * w + x] = true }
            }
        }
        for y in rows {
            var x = 0
            while x < w {
                guard mask[y * w + x] else { x += 1; continue }
                let a = x
                while x < w, mask[y * w + x] { x += 1 }
                let b = x  // the run is a..<b
                for c in 0..<3 {
                    let left = a > 0 ? Double(at(a - 1, y)[c]) - blend(a - 1, y, c) : nil
                    let right = b < w ? Double(at(b, y)[c]) - blend(b, y, c) : nil
                    for i in a..<b {
                        let missed: Double
                        switch (left, right) {
                        case let (l?, r?): missed = l + (r - l) * Double(i - a + 1) / Double(b - a + 1)
                        case let (l?, nil): missed = l
                        case let (nil, r?): missed = r
                        default: missed = 0
                        }
                        at(i, y)[c] = UInt8(clamping: Int((blend(i, y, c) + missed).rounded()))
                    }
                }
            }
        }
        return true
    }
}
