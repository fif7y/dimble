// OpaqueBarFill.swift
// The empty bar when the bar is opaque (Reduce Transparency). macOS draws
// that fill inside WindowServer's Menubar window, the window every bare
// picture leaves out to drop the icons, so a bare picture showed the
// wallpaper where the bar is solid: a grey block under every cover and
// cut-outs that never matched (#185). The fill is read instead from a
// picture with the icons in it. Pure pixel reading, so the rules are
// tested without a bar to film.

import Foundation

public enum OpaqueBarFill {
    /// The share of an edge row one colour must hold to be the fill.
    static let flatShare = 0.9

    /// The bar's fill as one 4-byte pixel in the picture's own byte order:
    /// the colour of its top row, or of its bottom row when something
    /// crosses the top. The bar under Reduce Transparency is one colour on
    /// every row, no line along an edge (27.3, 2026-11-28), and nothing on
    /// it reaches its edge rows, while a pill can fill most of the rows of
    /// a narrow strip, so no other row is asked. `pixels` holds 4 bytes a
    /// pixel, rows from the top, `bytesPerRow` apart. Nil when neither
    /// edge row is flat: not a flat bar.
    public static func fill(_ pixels: UnsafePointer<UInt8>, width w: Int, height h: Int, bytesPerRow: Int) -> UInt32? {
        guard w > 0, h > 0, bytesPerRow >= w * 4 else { return nil }
        for y in Set([0, h - 1]).sorted() {
            var counts: [UInt32: Int] = [:]
            let row = UnsafeRawPointer(pixels + y * bytesPerRow)
            for x in 0..<w { counts[row.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self), default: 0] += 1 }
            if let best = counts.max(by: { $0.value < $1.value }), Double(best.value) >= flatShare * Double(w) {
                return best.key
            }
        }
        return nil
    }
}
