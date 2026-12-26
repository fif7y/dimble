// BarShade.swift
// What the windows under the menu bar do to it. The bar is clear glass: a
// window right under it casts its shadow up into the bar's bottom rows.
// Live mode's picture holds no window, it stays up for minutes, so it stood
// out as a lighter block over the shaded bar (#234). The shade is read from
// two films of the empty bar, with the windows and without, and drawn over
// the picture. Measured on 27.3 (2026-12-26): it is the same for a dark and
// a light window, in front or not, so where the windows stand says it all.
// Pure pixels and frames, so the rules are tested without a bar to film.

import CoreGraphics

public struct BarShade: Equatable, Sendable {
    /// 1 when every column is alike (`uniform`).
    public let width: Int
    public let height: Int
    /// How much black lies over the bar, rows from the top.
    public let alphas: [UInt8]

    /// A film, 4 bytes a pixel with the colours in the first three, rows
    /// from the top `bytesPerRow` apart.
    public struct Film {
        let pixels: UnsafePointer<UInt8>, bytesPerRow: Int
        public init(_ pixels: UnsafePointer<UInt8>, bytesPerRow: Int) {
            self.pixels = pixels
            self.bytesPerRow = bytesPerRow
        }
        func light(_ x: Int, _ y: Int) -> Int {
            let p = pixels + y * bytesPerRow + x * 4
            return Int(p[0]) + Int(p[1]) + Int(p[2])
        }
    }

    /// Below this the wallpaper is too dark to tell a shade on.
    static let dimmest = 30
    /// Two films of one bar differ by up to a level a colour on their own.
    static let noise = 4

    /// Nil when the windows leave the bar as it is. `uniform`: the windows
    /// reach past both ends, so each row has one shade, its median. A pill
    /// that stands in both films then leaves no hole in it.
    public init?(with: Film, without: Film, width w: Int, height h: Int, uniform: Bool) {
        guard w > 0, h > 0, with.bytesPerRow >= w * 4, without.bytesPerRow >= w * 4 else { return nil }
        func alpha(_ x: Int, _ y: Int) -> Int? {
            let bare = without.light(x, y)
            guard bare >= Self.dimmest else { return nil }
            let seen = with.light(x, y)
            return bare - seen <= Self.noise ? 0 : 255 - (seen * 255 + bare / 2) / bare
        }
        var out: [UInt8] = []
        out.reserveCapacity(uniform ? h : w * h)
        for y in 0..<h {
            let row = (0..<w).map { alpha($0, y) }
            if uniform {
                let told = row.compactMap { $0 }.sorted()
                out.append(told.isEmpty ? 0 : UInt8(told[told.count / 2]))
            } else {
                out += row.map { UInt8($0 ?? 0) }
            }
        }
        guard out.contains(where: { $0 > 0 }) else { return nil }
        width = uniform ? 1 : w
        height = h
        alphas = out
    }

    /// The windows whose shadow reaches `band`, as numbers that stay the
    /// same while they stand still. One that reaches past both ends says
    /// only how far under the bar it starts and how tall it is, so the next
    /// window of that size, or a wider picture, finds the same shade.
    /// `uniform`: they all do.
    public static func windows(_ frames: [CGRect], near band: CGRect, reach: CGFloat) -> (key: [[Int]], uniform: Bool) {
        let zone = band.insetBy(dx: -reach, dy: -reach)
        var uniform = true
        let key = frames.filter { $0.intersects(zone) }.map { frame -> [Int] in
            // A tall window's shadow is no different from a taller one's.
            let down = [Int(frame.minY - band.minY), Int(min(frame.height, 400))]
            if frame.minX <= zone.minX, frame.maxX >= zone.maxX { return down }
            uniform = false
            return down + [Int(frame.minX), Int(frame.width)]
        }
        return (key.sorted { $0.lexicographicallyPrecedes($1) }, uniform)
    }
}
