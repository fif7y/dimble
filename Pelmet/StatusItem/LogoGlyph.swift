// LogoGlyph.swift
// Dimble's logo as its own menu bar icon (#207): the app icon's D mark,
// whose two ghost dots tuck into the solid one while icons are hidden and
// come back out when they show, on the motion of the animated app icon.

import AppKit
import PelmetEngine

/// The app icon's D mark in the icon SVG's 1024 space (y down): the D, its
/// solid dot and the two ghost dots, carved so they never overlap the dot to
/// their right (the moon shapes in `AppIcon.icon`). One geometry for the
/// animated icon in Settings and the logo style of the menu bar icon.
enum DimbleMark {
    /// The D's box; every dot sits inside it.
    static let bounds = CGRect(x: 294.4, y: 324.35, width: 439.2, height: 375.3)

    static let d: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 294.4, y: 324.35))
        p.addLine(to: CGPoint(x: 533.541, y: 324.35))
        p.addCurve(to: CGPoint(x: 733.6, y: 512),
                   control1: CGPoint(x: 667.163, y: 324.35),
                   control2: CGPoint(x: 733.6, y: 411.073))
        p.addCurve(to: CGPoint(x: 533.541, y: 699.65),
                   control1: CGPoint(x: 733.6, y: 612.927),
                   control2: CGPoint(x: 667.163, y: 699.65))
        p.addLine(to: CGPoint(x: 294.4, y: 699.65))
        p.addLine(to: CGPoint(x: 294.4, y: 591.2))
        p.addLine(to: CGPoint(x: 533.541, y: 591.2))
        p.addCurve(to: CGPoint(x: 617.148, y: 512),
                   control1: CGPoint(x: 588.781, y: 591.2),
                   control2: CGPoint(x: 617.148, y: 553.841))
        p.addCurve(to: CGPoint(x: 533.541, y: 432.8),
                   control1: CGPoint(x: 617.148, y: 470.159),
                   control2: CGPoint(x: 588.781, y: 432.8))
        p.addLine(to: CGPoint(x: 294.4, y: 432.8))
        p.closeSubpath()
        return p
    }()

    static let solidDot = CGPath(ellipseIn: CGRect(x: 537.948 - 50.4, y: 512 - 50.4, width: 100.8, height: 100.8),
                                 transform: nil)

    /// A ghost dot at home, how far right it slides to tuck into the solid
    /// dot, and how much ink it has at home.
    struct Ghost {
        let path: CGPath
        let travel: CGFloat
        let opacity: CGFloat
    }

    /// The ghost beside the solid dot.
    static let near = Ghost(path: carvedDot(center: CGPoint(x: 441.374, y: 512), radius: 50.4,
                                            neighbor: CGPoint(x: 537.948, y: 512), clearance: 73.8),
                            travel: 96.574, opacity: 0.65)
    /// The ghost at the D's open end.
    static let far = Ghost(path: carvedDot(center: CGPoint(x: 344.8, y: 512), radius: 50.4,
                                           neighbor: CGPoint(x: 441.374, y: 512), clearance: 73.8),
                           travel: 193.148, opacity: 0.3)

    private static func carvedDot(center: CGPoint, radius: CGFloat, neighbor: CGPoint, clearance: CGFloat) -> CGPath {
        let dot = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                           width: radius * 2, height: radius * 2), transform: nil)
        let carve = CGPath(ellipseIn: CGRect(x: neighbor.x - clearance, y: neighbor.y - clearance,
                                             width: clearance * 2, height: clearance * 2), transform: nil)
        return dot.subtracting(carve)
    }

    /// Fill the mark into `ctx`, already scaled to the 1024 space with y
    /// down. `near` and `far` are how far out each ghost is: 1 at home,
    /// 0 tucked into the solid dot (gone).
    static func fill(in ctx: CGContext, color: CGColor, near nearOut: CGFloat, far farOut: CGFloat) {
        ctx.setFillColor(color)
        ctx.addPath(d)
        ctx.addPath(solidDot)
        ctx.fillPath()
        for (ghost, out) in [(near, nearOut), (far, farOut)] where out > 0 {
            ctx.saveGState()
            ctx.translateBy(x: (1 - out) * ghost.travel, y: 0)
            ctx.setAlpha(ghost.opacity * out)
            ctx.addPath(ghost.path)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

/// The logo style's bar glyph. The mark stands 12pt tall (the D is 14pt
/// wide) in a 16pt square canvas, so every frame of the motion has the
/// same size and a flip never moves or relays the item. A template: the
/// translucent ghosts keep their share of the bar's ink in light, dark and
/// tinted bars alike.
enum LogoGlyph {
    static let canvas = NSSize(width: 16, height: 16)
    static let markHeight: CGFloat = 12

    /// Frames are kept per position, quantized to 1/48 of the travel, so an
    /// identical frame is the same image and the animator skips the swap.
    private static var cache: [Int: NSImage] = [:]
    private static let steps: CGFloat = 48

    static func image(near: CGFloat, far: CGFloat, warning: Bool = false) -> NSImage {
        let n = Int((min(max(near, 0), 1) * steps).rounded())
        let f = Int((min(max(far, 0), 1) * steps).rounded())
        let key = (n * 100 + f) * 2 + (warning ? 1 : 0)
        if let image = cache[key] { return image }
        let scale = markHeight / DimbleMark.bounds.height
        let image = NSImage(size: canvas, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: (canvas.width - DimbleMark.bounds.width * scale) / 2,
                            y: (canvas.height - markHeight) / 2)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -DimbleMark.bounds.minX, y: -DimbleMark.bounds.minY)
            DimbleMark.fill(in: ctx, color: (warning ? NSColor.systemOrange : .black).cgColor,
                            near: CGFloat(n) / steps, far: CGFloat(f) / steps)
            return true
        }
        // A template, so the bar inks it like a symbol; the warning is the
        // palette symbols' orange, its own colour (see `applyImage`).
        image.isTemplate = !warning
        image.accessibilityDescription = "Dimble"
        cache[key] = image
        return image
    }
}

/// Moves the logo's ghost dots from where they are to where the bar state
/// wants them, on the animated app icon's motion: each ghost takes 0.45s,
/// the far one 0.05s behind the near one. A change mid-way turns back from
/// where the dots are. Every frame is a full status item image swap (~5ms
/// of main thread on macOS 27, see `ExtraAnimator`), so the clock runs at
/// 30fps and only while a dot moves.
///
/// Coming out, the dots ease out. A ghost starts behind the solid dot with
/// no ink, so on the icon's ease-in-out its first 0.17s showed almost
/// nothing (≤12% of the change). Eased out, half the change is on screen by
/// 0.13s. Tucking in keeps the icon's ease-in-out: an ease-in held them out
/// for 0.2s after the icons had gone.
///
/// The clock moves per frame drawn, never more than `maxStep`: a reveal
/// out of live mode holds the main thread ~0.5s and a wall clock jumped
/// the dots from 0.22 to the end (measured 2026-12-14). And it stands
/// still while `hold` says a cover is over the item.
final class LogoAnimator {
    static let duration: TimeInterval = 0.45
    static let trail: TimeInterval = 0.05
    private static let fps: Double = 30
    private static let maxStep: TimeInterval = 1.5 / fps

    private struct Move {
        var from: CGFloat = 0
        var to: CGFloat = 0
        /// Time left before it starts (the far dot's trail).
        var wait: TimeInterval = 0
        var progress: Double = 1

        var done: Bool { progress >= 1 }
        var value: CGFloat {
            let t = min(max(progress, 0), 1)
            let eased = to > from ? 1 - pow(1 - t, 3) : t * t * (3 - 2 * t)
            return from + (to - from) * CGFloat(eased)
        }

        mutating func advance(_ dt: TimeInterval) {
            let waited = min(wait, dt)
            wait -= waited
            progress = min(1, progress + (dt - waited) / LogoAnimator.duration)
        }
    }

    private var near = Move()
    private var far = Move()
    private var timer: Timer?
    private var lastTick: TimeInterval = 0
    private let draw: (_ near: CGFloat, _ far: CGFloat) -> Void

    /// True while the dots can't be seen move: one of Dimble's covers is
    /// over the item, and the bar under it shows the cover's still picture
    /// (a reveal's for up to 0.6s, measured 2026-12-14). The dots stand
    /// still under it, up to `maxWait`, rather than play out unseen.
    var hold: (() -> Bool)?
    private static let maxWait: TimeInterval = 0.8
    private var heldSince: TimeInterval?

    init(draw: @escaping (_ near: CGFloat, _ far: CGFloat) -> Void) {
        self.draw = draw
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Head for `near`/`far` (1 out, 0 tucked). Not animated: there at once.
    func move(near nearTo: CGFloat, far farTo: CGFloat, animated: Bool) {
        guard animated else {
            near = Move(from: nearTo, to: nearTo)
            far = Move(from: farTo, to: farTo)
            stop()
            draw(nearTo, farTo)
            return
        }
        let nearMoves = nearTo != near.to
        if nearMoves { near = Move(from: near.value, to: nearTo, progress: 0) }
        if farTo != far.to {
            // The far dot follows the near one when both go; alone, it goes at once.
            far = Move(from: far.value, to: farTo, wait: nearMoves ? Self.trail : 0, progress: 0)
        }
        guard timer == nil, !(near.done && far.done) else { return }
        lastTick = now
        // On the main run loop in common modes, so it keeps going while a
        // menu is open; it ticks in place, like `ExtraAnimator`.
        let timer = Timer(timeInterval: 1 / Self.fps, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.1 / Self.fps
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        heldSince = nil
    }

    private func tick() {
        let t = now
        let dt = min(t - lastTick, Self.maxStep)
        lastTick = t
        if hold?() == true {
            let since = heldSince ?? t
            heldSince = since
            if t - since < Self.maxWait { return }
        } else if let since = heldSince {
            heldSince = nil
            PelmetLog.log("status: logo dots waited \(Int((t - since) * 1000))ms under a cover")
        }
        near.advance(dt)
        far.advance(dt)
        draw(near.value, far.value)
        if near.done, far.done { stop() }
    }
}
