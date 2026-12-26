// WindowShade.swift
// The shade the windows under the bar cast on it (`BarShade`), as a picture
// to draw over live mode's (#234).

import AppKit
import PelmetCore

struct WindowShade: @unchecked Sendable {
    let shade: BarShade
    let image: CGImage
    /// The bar it was filmed over (Cocoa, global). One column wide it serves
    /// any stretch of that bar.
    let frame: NSRect

    /// The bar over `rect` (primary space, top-left) of `display` filmed
    /// twice with no icon on it, with the windows and without. `failed`
    /// when either film doesn't come, `shade` nil when they are alike.
    enum Measured { case failed, shade(WindowShade?) }

    @MainActor static func measure(over rect: CGRect, display: CGDirectDisplayID, uniform: Bool) async -> Measured {
        let bare = await ConcealGhostOverlay.snapshotSet(
            of: rect, excludingOwnWindows: true, displays: [display], bare: true, liveMirror: true).first
        let real = await ConcealGhostOverlay.snapshotSet(
            of: rect, excludingOwnWindows: true, displays: [display], bare: true, liveMirror: true, withWindows: true).first
        guard let bare, let real, bare.windowFrame == real.windowFrame,
              bare.image.width == real.image.width, bare.image.height == real.image.height else { return .failed }
        return .shade(await Task.detached(priority: .userInitiated) { between(real, bare, uniform: uniform) }.value)
    }

    nonisolated static func between(
        _ real: ConcealGhostOverlay.BarSnapshot, _ bare: ConcealGhostOverlay.BarSnapshot, uniform: Bool
    ) -> WindowShade? {
        let w = bare.image.width, h = bare.image.height
        guard let a = context(w, h, like: bare.image), let b = context(w, h, like: bare.image) else { return nil }
        a.draw(real.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        b.draw(bare.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let with = a.data?.assumingMemoryBound(to: UInt8.self), let without = b.data?.assumingMemoryBound(to: UInt8.self),
              let shade = BarShade(with: .init(with, bytesPerRow: a.bytesPerRow), without: .init(without, bytesPerRow: b.bytesPerRow),
                                   width: w, height: h, uniform: uniform),
              let out = context(shade.width, h, like: bare.image), let px = out.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        // Black at each alpha, premultiplied: the alpha byte alone.
        for y in 0..<h { for x in 0..<shade.width { px[y * out.bytesPerRow + x * 4 + 3] = shade.alphas[y * shade.width + x] } }
        return out.makeImage().map { WindowShade(shade: shade, image: $0, frame: bare.windowFrame) }
    }

    /// `image`, a stretch of the bar standing at `span` (global x), with the
    /// shade over it.
    nonisolated func over(_ image: CGImage, at span: ClosedRange<CGFloat>) -> CGImage {
        let w = image.width, h = image.height
        guard span.upperBound > span.lowerBound, let ctx = Self.context(w, h, like: image) else { return image }
        let scale = CGFloat(w) / (span.upperBound - span.lowerBound)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(self.image, in: shade.width == 1
            ? CGRect(x: 0, y: 0, width: w, height: h)
            : CGRect(x: ((frame.minX - span.lowerBound) * scale).rounded(), y: 0, width: CGFloat(shade.width), height: CGFloat(h)))
        return ctx.makeImage() ?? image
    }

    func over(_ picture: ConcealGhostOverlay.BarSnapshot) -> ConcealGhostOverlay.BarSnapshot {
        let f = picture.windowFrame
        return .init(image: over(picture.image, at: f.minX...f.maxX), windowFrame: f, takenAt: picture.takenAt)
    }

    /// In the picture's own colours, so its bytes come through as they are.
    nonisolated private static func context(_ w: Int, _ h: Int, like image: CGImage) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }
}
