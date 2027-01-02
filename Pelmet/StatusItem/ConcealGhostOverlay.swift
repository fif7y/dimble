// ConcealGhostOverlay.swift
// Snapshot covers floated over the bar. The agent animates every swap on
// its own (a slide-in on reveal, a fade in place on conceal — frame-burst
// 2026-09-08, 27.0 b8) and offers no way to turn that off, so Pelmet's
// styles are pictures animated OVER it: an empty-bar capture hides the
// agent's motion, and a picture of the icons (opaque, or cut out against
// the empty bar so it can move without smearing the wallpaper) performs the
// style's own move — see `AnimationRecipe` in TransitionCoordinator. Without
// a usable capture a style falls back to the agent's animation.

import AppKit
import PelmetCore
import PelmetEngine
import QuartzCore
import ScreenCaptureKit

/// Explicit Core Animation alpha fade. On macOS 27, `animator().alphaValue`
/// under NSAnimationContext completes almost immediately for windows AND
/// views (verified with presentation sampling, 2026-08-20) — the fade reads
/// as a pop. Only an explicit CABasicAnimation composites fractional alpha
/// over the full duration.
@MainActor
enum AlphaFade {
    static func run(
        _ view: NSView,
        to target: CGFloat,
        duration: CFTimeInterval,
        controlPoints points: (Float, Float, Float, Float),
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        view.wantsLayer = true
        guard let layer = view.layer else { completion?(); return }
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        if let completion {
            CATransaction.setCompletionBlock {
                Task { @MainActor in completion() }
            }
        }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = Float(target)
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(
            controlPoints: points.0, points.1, points.2, points.3
        )
        layer.add(anim, forKey: "pelmetAlphaFade")
        layer.opacity = Float(target)
        CATransaction.commit()
    }
}

@MainActor
/// Takes the clicks on a held bar's picture: the clicks on the covered run are
/// the bar's (#88). A see-through window of its own, because a click raises the
/// window it lands on, in the window server, before any code here runs (measured
/// with the main thread blocked). On the picture that hid what sits above it,
/// Sconce's glass, for 18-41 ms a click. Raised, this one shows nothing.
private final class HeldBarPanel: NSPanel {
    /// Live mode: takes every click on the picture; the mirror's
    /// forwards it to the real pill.
    var clickHook: ((NSPoint, NSEvent) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            let point = convertPoint(toScreen: event.locationInWindow)
            if let clickHook {
                clickHook(point, event)
            } else if event.type == .leftMouseDown {
                ConcealGhostOverlay.onHeldBarClick?(screen?.directDisplayID, event.clickCount)
            } else {
                ConcealGhostOverlay.onHeldBarRightClick?(point)
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            break
        default:
            super.sendEvent(event)
        }
    }
}

final class ConcealGhostOverlay {
    /// A click on a held bar's picture, with its display and click count:
    /// an empty-bar click there, so it does what one would (AppState).
    static var onHeldBarClick: ((CGDirectDisplayID?, Int) -> Void)?
    /// A right-click there, at its global point. The band's monitor is global,
    /// so it never sees a click on Dimble's own window.
    static var onHeldBarRightClick: ((NSPoint) -> Void)?

    /// True while a reveal cover is up — SeparatorManager and ExtrasManager
    /// skip their per-item ghosts under it (a fading copy showing through
    /// would double-expose). Count-tracked: with back-to-back reveals, an
    /// OLDER cover's fade completion must not clear the flag while a newer
    /// cover is still up.
    static var stripActive: Bool { activeStripCount > 0 }
    private static var activeStripCount = 0

    /// One cover per display: the assertion swaps EVERY display's bar at
    /// once, so each bar gets its own strip. Forwarding wrapper so callers
    /// keep the single-cover call shape.
    struct GhostSet {
        fileprivate let overlays: [ConcealGhostOverlay]
        /// Live mode: the covers, to hang a mirror in each.
        var members: [ConcealGhostOverlay] { overlays }
        /// The covers' ids as they read in the `ghost:` lines, "#3 #4".
        var ids: String { overlays.map { "#\($0.id)" }.joined(separator: " ") }
        /// Still on screen: not dismissed, faded or timed out.
        var isUp: Bool { overlays.contains { !$0.finished } }
        func dismiss() { for overlay in overlays { overlay.dismiss() } }
        /// Keeps the safety fade at least `seconds` from now.
        func keepUp(for seconds: TimeInterval) { for overlay in overlays { overlay.keepUp(for: seconds) } }
        /// A held bar takes clicks; `true` lets them reach the bar beneath.
        func passClicks(_ through: Bool) { for overlay in overlays { overlay.passClicks(through) } }
        func fadeOut(duration: CFTimeInterval = ConcealGhostOverlay.dismissDuration, slide: Bool = false) {
            for overlay in overlays { overlay.fadeOut(duration: duration, slide: slide) }
        }
        /// Perform a recipe move: `entering` runs it from the offset/faded
        /// state to rest, otherwise from rest away. A `.pop` is a no-op
        /// (the picture is simply there, or simply lifted by the caller).
        func animate(_ move: AnimationRecipe.Move, entering: Bool) {
            for overlay in overlays { overlay.animate(move, entering: entering) }
        }
        /// Reveal the pictures from their right end leftwards, the way
        /// Notification Center's panel slides in under the bar (#51).
        func wipeInFromRight(insets: [CGFloat], frame: CFTimeInterval, delay: CFTimeInterval, edge: CGFloat) {
            for overlay in overlays { overlay.wipeInFromRight(insets: insets, frame: frame, delay: delay, edge: edge) }
        }
        /// Darken the pictures the way Notification Center's open panel
        /// darkens the bar through the glass (measured 2026-09-22: ×0.965
        /// at the top row to ×0.89 at the bottom).
        func addPanelShade() {
            for overlay in overlays { overlay.addPanelShade() }
        }
    }

    /// SCShareableContent lookup is the slow part (can be 100ms+) — cache the
    /// display handles so repeat conceals only pay for the captures.
    /// Invalidated on display reconfiguration: a stale SCDisplay makes every
    /// capture fail (no hide animation) or capture wrong geometry.
    private static var cachedDisplays: [CGDirectDisplayID: SCDisplay] = [:]
    private static var reconfigureObserver: NSObjectProtocol?

    static func prewarmDisplay() {
        if reconfigureObserver == nil {
            reconfigureObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    cachedDisplays = [:]
                    _ = await scDisplay(for: CGMainDisplayID())
                }
            }
        }
        Task { _ = await scDisplay(for: CGMainDisplayID()) }
    }

    private static func scDisplay(for id: CGDirectDisplayID) async -> SCDisplay? {
        if let cached = cachedDisplays[id] { return cached }
        guard let content = try? await ScreenCaptures.windows()
        else { return nil }
        for display in content.displays {
            cachedDisplays[display.displayID] = display
        }
        return cachedDisplays[id]
    }

    /// Other processes' surfaces drawn IN the bar over `rect` (CG global,
    /// top-left origin): at or above the bar's own level, taller than the
    /// band, reaching its top half. Never a status item (band-height), never
    /// the bar itself, never the Dock's layer-20 full-screen backstop
    /// (below the bar), never a panel whose top edge merely grazes the
    /// band's last rows.
    static func foreignBandWindows(
        intersecting rect: CGRect, bandHeight: CGFloat,
        in list: [[String: Any]]? = nil
    ) -> [(id: CGWindowID, owner: String)] {
        guard let list = list ?? onScreenWindows() else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let layer = w[kCGWindowLayer as String] as? Int, layer >= barLevel,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  CGRect(x: x, y: y, width: width, height: height).intersects(rect)
            else { return nil }
            // Pelmet's own windows are the covers, except a menu: the
            // status item's context menu hangs into the band's last rows
            // while it fades out, and a picture taken at that conceal
            // replayed its top edge on the next hover reveal (#40).
            if pid == me {
                return layer >= menuLevel ? (id, "Pelmet menu") : nil
            }
            // The bar itself, whatever height the band was read at: a 45pt
            // bar over a band read at 40 passed for a foreign surface (#156).
            if BarBand.isBarWindow(
                owner: w[kCGWindowOwnerName as String] as? String, layer: layer, barLevel: barLevel,
                y: y, top: rect.minY, height: height) { return nil }
            // Its top anywhere above the band's last row: Snib's panel
            // hangs 2pt into the bar (y 37 of 39), and a picture filmed
            // with it carried its top edge as a line under the tile.
            guard height > bandHeight + 1, y < rect.minY + bandHeight - 0.5 else { return nil }
            return (id, w[kCGWindowOwnerName as String] as? String ?? "pid \(pid)")
        }
    }

    /// The window server's on-screen list, fetched once per capture set:
    /// every display's band is filtered from the same list.
    /// `maxAge`: a list that recent will do (live mode's looks at rest share one).
    static func onScreenWindows(maxAge: TimeInterval = 0) -> [[String: Any]]? {
        if windowsListed(within: maxAge) { return lastWindows?.list }
        let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]]
        lastWindows = list.map { ($0, ProcessInfo.processInfo.systemUptime) }
        return list
    }
    /// By uptime: a clock set back would keep one list for good.
    private static var lastWindows: (list: [[String: Any]], at: TimeInterval)?
    static func windowsListed(within age: TimeInterval) -> Bool {
        age > 0 && lastWindows.map { ProcessInfo.processInfo.systemUptime - $0.at < age } ?? false
    }

    /// What shows through the glass behind `rect` (CG global, top-left):
    /// every other process's window below the bar's level whose bounds
    /// come within `backdropReach` of the band, on any display, as
    /// `[id, x, y, w, h]` runs sorted by id. Two equal signatures = the
    /// same backdrop; a moved, resized, raised or closed window changes
    /// it, and a picture of the bar taken under the old one is stale (#33:
    /// a Finder window's top edge slid in with the bar).
    /// `primaryOnly`: the primary display's band alone (the clock blink's
    /// under-panel picture is only ever shown there, and window traffic
    /// near the other bars invalidated it on every other click).
    static func backdropSignature(of rect: CGRect?, in list: [[String: Any]]? = nil, primaryOnly: Bool = false) -> [Int] {
        guard let rect, rect.width > 8, let list = list ?? onScreenWindows(),
              let primary = NSScreen.screens.first else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let notificationCenter = ClockClickRelay.notificationCenterPID()
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let zones: [CGRect] = (primaryOnly ? [primary] : NSScreen.screens).compactMap { screen in
            guard let displayID = screen.directDisplayID else { return nil }
            let bounds = CGDisplayBounds(displayID)
            let shift = screen.frame.maxX - primary.frame.maxX
            let band = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY, rect.maxY)
            return CGRect(
                x: rect.minX + shift - backdropReach, y: bounds.minY,
                width: rect.width + 2 * backdropReach, height: band + backdropReach)
        }
        var runs: [(CGWindowID, [Int])] = []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let layer = w[kCGWindowLayer as String] as? Int, layer < barLevel,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"]
            else { continue }
            // Notification Center is not a backdrop: its panel's state is
            // tracked on its own (`revealCoverUnderPanel`, the clock relay),
            // its windows linger in this list ~0.6s past the panel's exit,
            // its desktop widgets hide while the panel is open, and the
            // Dock raises a display-sized backstop under it. In the
            // signature they dropped the idle picture on every open and
            // again a second after every close (#51, 2026-09-22).
            // By pid, not name: the owner name is localized ("알림 센터").
            if ClockClickRelay.isNotificationCenterWindow(w, pid: notificationCenter) { continue }
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            if owner == "Dock", width >= 1000, height >= 700 { continue }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            guard zones.contains(where: { $0.intersects(frame) }) else { continue }
            runs.append((id, [Int(id), Int(x), Int(y), Int(width), Int(height)]))
        }
        return runs.sorted { $0.0 < $1.0 }.flatMap(\.1)
    }
    /// What the bar's glass shows besides windows: the wallpaper behind each
    /// screen and the appearance. Two ints appended to the window
    /// signature, so a new wallpaper or a light/dark flip drops the
    /// pictures the way a moved window does (Gab, 2026-09-22: the blink
    /// cover showed the previous wallpaper for a quarter of an hour once
    /// it stopped capturing live, PR #50).
    static let surfaceSignatureCount = 2
    /// The wallpaper store's index is rewritten on every change, including
    /// the ones `desktopImageURL` misses: picking another variant of the
    /// same dynamic wallpaper keeps the path (Gab, 2026-09-22 14:21: the
    /// store changed, the URL did not, and the parked picture of the old
    /// wallpaper was restored a second later).
    static let wallpaperStoreIndex = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist").path
    static func surfaceSignature() -> [Int] {
        var hasher = Hasher()
        for screen in NSScreen.screens {
            hasher.combine(NSWorkspace.shared.desktopImageURL(for: screen)?.path ?? "")
        }
        let modified = (try? FileManager.default.attributesOfItem(atPath: wallpaperStoreIndex))?[.modificationDate] as? Date
        hasher.combine(modified?.timeIntervalSinceReferenceDate ?? 0)
        // A bare picture is the wallpaper or the bar's fill (#185).
        hasher.combine(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        hasher.combine(barHasBackground)
        return [NSApp.effectiveAppearance.name.rawValue.hashValue, hasher.finalize()]
    }

    /// Mean luminance of the picture's columns over `primaryX` (debug: is a
    /// picture of the bar under Notification Center's panel darker?).
    static func meanLuma(_ snap: BarSnapshot, primaryX: ClosedRange<CGFloat>) -> Double {
        let scale = CGFloat(snap.image.width) / snap.windowFrame.width
        let x0 = max(0, Int((primaryX.lowerBound - snap.windowFrame.minX) * scale))
        let x1 = min(snap.image.width, Int((primaryX.upperBound - snap.windowFrame.minX) * scale))
        guard x1 > x0, let data = snap.image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return -1 }
        let bpr = snap.image.bytesPerRow, bpp = snap.image.bitsPerPixel / 8
        var sum = 0.0, n = 0.0
        for y in stride(from: 0, to: snap.image.height, by: 4) {
            for x in stride(from: x0, to: x1, by: 4) {
                let o = y * bpr + x * bpp
                sum += (Double(ptr[o]) + Double(ptr[o + 1]) + Double(ptr[o + 2])) / 3; n += 1
            }
        }
        return n > 0 ? sum / n : -1
    }

    /// Who moved between two signatures, by owner, for the log (#49: the
    /// changes were almost all one window in and out of the zone, and the
    /// count alone never said which).
    static func backdropMovers(from old: [Int], to new: [Int], in list: [[String: Any]]?) -> String {
        func runs(_ sig: [Int]) -> Set<[Int]> { Set(stride(from: 0, to: sig.count, by: 5).map { Array(sig[$0..<min($0 + 5, sig.count)]) }) }
        if old.suffix(surfaceSignatureCount) != new.suffix(surfaceSignatureCount) { return "wallpaper or appearance" }
        let changed = runs(old.dropLast(surfaceSignatureCount)).symmetricDifference(runs(new.dropLast(surfaceSignatureCount))).compactMap(\.first)
        var names: [String] = []
        for id in Set(changed).sorted() {
            let owner = list?.first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == id }?[kCGWindowOwnerName as String] as? String
            let name = owner ?? "closed"
            if !names.contains(name) { names.append(name) }
        }
        return names.prefix(4).joined(separator: ", ") + (names.count > 4 ? ", …" : "")
    }
    /// How far below the band a window still tints it: the glass blur
    /// and a window's shadow both reach a few dozen points.
    static let backdropReach: CGFloat = 48

    /// WindowServer's own bar window, every icon's glyph drawn in it:
    /// "Menubar" at the main menu level with no app behind it — an owner
    /// with an empty bundle id on 27.2, not a nil one (live, 2026-10-19).
    static func isSystemBar(_ window: SCWindow) -> Bool {
        window.title == "Menubar" && (window.owningApplication?.bundleIdentifier ?? "").isEmpty
    }

    private let window: NSWindow
    /// The foreign surface this cover slipped in beneath, if any.
    private var beneathID: CGWindowID?
    private let imageView: NSImageView
    /// A held bar's stationary twin (`watchMissionControl`).
    private var twin: NSWindow?
    /// What takes a held bar's clicks, directly above its picture.
    private var catcher: HeldBarPanel?
    /// The twin's picture before `shapeTwin` cuts it down to the icons.
    private var twinPicture: CGImage?
    /// `iconLayout` when the twin was cut, or when its cut last followed
    /// the icons; nil while it is whole.
    private var twinLayout: [Int]?
    /// What `shapeTwin` cut it from: the icons filmed alone, and the
    /// `iconFrames` they stood at then (`fillIcons`).
    private var twinCut: (glyphs: CGImage, frames: [CGRect])?
    /// Cut to the icons, the twin sits opaque beneath its held bar
    /// (`syncTwin`).
    private var twinCovers = false
    private var twinShapeGeneration = 0
    /// When this twin last filmed the bar (`twinFilms`).
    private var twinFilmedAt: Date?
    private var finished = false
    private var stoodDown = false
    /// The display whose bar this cover was made for, and where each of its
    /// windows last sat on that bar (global CG points, by window number):
    /// `watchMoves`.
    private var barDisplay: CGDirectDisplayID?
    private var barSpot: [Int: CGRect] = [:]
    private var moveWatch: [NSObjectProtocol] = []
    private var puttingBack = false
    private static var lastMoveStack = Date.distantPast
    /// Counted in `stripActive`: a transition's cover. A held bar
    /// (`holdsBar`) stays up for a whole reveal and is not one.
    private let countsAsStrip: Bool
    /// When the safety fade is due. Fixed at `begin` unless a caller that
    /// knows better (a picture pass running follow-up rounds) pushes it out.
    private var safetyEnd = Date()
    /// One per cover, in the `ghost:` log lines, so a cover that outlived
    /// its blink can be matched to the line that raised it (#52).
    private static var nextID = 0
    let id: Int

    /// A captured strip image ready to float — pre-captured at conceal settle
    /// so the reveal path pays zero capture latency.
    struct BarSnapshot: @unchecked Sendable {
        let image: CGImage
        /// Cocoa bottom-left global — where this display's cover floats.
        let windowFrame: NSRect
        let takenAt: Date

        /// The display this picture floats on.
        @MainActor var display: CGDirectDisplayID? {
            NSScreen.screens.first { NSMouseInRect(NSPoint(x: windowFrame.midX, y: windowFrame.midY), $0.frame, false) }?
                .directDisplayID
        }
    }

    /// Capture the strip on every display. `rect` is the primary-band strip
    /// in AX global top-left coordinates (the engine's canonical frames);
    /// other bars mirror the same items against their own trailing edge, so
    /// the rect translates right-anchored (the notch only eats the leading
    /// side). Empty result → callers run uncovered, never blocked.
    /// Without Screen Recording every reveal runs uncovered (the agent's
    /// slide-in shows). Contextual: the system prompt fires the first time a
    /// cover is actually wanted (once per launch, see ScreenRecordingAccess);
    /// the General tab's Permissions card carries the row for anyone who
    /// dismissed it (issue #6).
    /// Points the capture extends past the requested rect on each side so
    /// the picture's background is continuous with the bar around it.
    nonisolated static let capturePadding: CGFloat = 6

    /// When Pelmet last took a picture. Every capture lights the system's
    /// screen-capture indicator at the bar's right end, which shifts the
    /// whole cluster left ~3pt and stays ~3s past the last capture
    /// (measured 3.0–3.2s, `screencapture` and a one-frame SCStream alike,
    /// 2026-09-16). While it is lit the bar is already in its shifted
    /// place, so a picture taken now needs no retake.
    private(set) static var lastCaptureAt: Date?
    static var captureIndicatorLit: Bool {
        lastCaptureAt.map { Date().timeIntervalSince($0) < AppTiming.captureIndicatorHold } ?? false
    }

    /// When the status item's context menu last closed. NSMenu fades out
    /// for a beat after the click that dismisses it, still on screen for
    /// the window list, and a picture taken inside that beat carried the
    /// menu's top rows into the next hover reveal (#40). Captures wait it
    /// out; `foreignBandWindows` leaves the menu out should one overlap.
    static var menuClosedAt: Date?
    static let menuFadeHold: TimeInterval = 0.5

    /// Pelmet's own on-screen windows, for `snapshotSet(ownWindows:)`: a
    /// pass films several frames under one cover and looks them up once,
    /// not once per display per frame (10-40ms each, review EFF-1).
    static func ownWindows() async -> [SCWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        let content = try? await ScreenCaptures.windows()
        return content?.windows.filter { $0.owningApplication?.processID == me } ?? []
    }

    /// Said once per display and heights, not per film.
    private static var lastBandClampLine = ""
    private static var lastLeftOutLine: [CGDirectDisplayID: String] = [:]
    /// How the last bare picture was made (said on a change).
    private static var lastBareKind = ""
    /// Displays whose blurred bar last fell back to the wallpaper (said once).
    private static var blurFallbacks: Set<CGDirectDisplayID> = []

    /// "Show menu bar background" (System Settings › Menu Bar): the bar is
    /// a blur of the wallpaper drawn in WindowServer's Menubar window (#185).
    static var barHasBackground: Bool { UserDefaults.standard.bool(forKey: "SLSMenuBarUseBlurredAppearance") }

    /// The windows a capture of `display`'s band left out, each with its
    /// frame, said when the set changes: the line above names owners only,
    /// not the display or what the windows span, and a window that draws a
    /// bar's icons left out is a strip with no icon to cut (#156).
    private static func sayLeftOut(_ ids: Set<CGWindowID>, display: CGDirectDisplayID, bandHeight: CGFloat, in list: [[String: Any]]?) {
        let described = (list ?? []).compactMap { w -> String? in
            guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value, ids.contains(id),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"]
            else { return nil }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            return "\(owner) \(Int(width))×\(Int(height)) at \(Int(x)),\(Int(y)) layer \(layer)"
        }
        let line = "ghost: display \(display) band \(Int(bandHeight))pt, left out — \(described.joined(separator: "; "))"
        guard lastLeftOutLine[display] != line else { return }
        lastLeftOutLine[display] = line
        PelmetLog.log(line)
    }

    /// `excludingOwnWindows`: leave Pelmet's own windows out, so a picture
    /// taken under a cover shows the real bar beneath it (the panel's
    /// picture pass); `ownWindows` names them, looked up here when nil.
    /// `primaryOnly`: the primary display's band alone, all a pass cuts
    /// from (review EFF-2).
    /// `displays`: only these displays' bars (nil: every one).
    /// `bare`: the bar as it is with no icon on it, at any time — the
    /// WindowServer's Menubar window (the items and the menus) and Pelmet's
    /// own windows left out. The bar is clear glass: what is left matches
    /// the empty bar pixel for pixel, window shadows under it included
    /// (2026-10-19, three displays, max diff 0 outside the glyphs).
    /// Live mode: the live mirror's cover is over the bar and the
    /// assertion is down, so any other picture would film the hidden icons
    /// or the mirror itself. Everyone else's capture runs uncovered.
    static var liveModeBlocksCaptures = false

    /// Windows of ordinary apps (layers below the Dock's): never part of a
    /// picture of the bar that has to stay true for minutes. Show Desktop's
    /// shade is in that range and darkens the bar: it stays in (#204).
    static func ordinaryAppWindows(_ windows: [SCWindow]) -> [SCWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        return windows.filter {
            $0.windowLayer >= 0 && $0.windowLayer < 20 && $0.owningApplication?.processID != me && $0.title != showDesktopShade
        }
    }

    static func snapshotSet(
        of rect: CGRect?, excludingOwnWindows: Bool = false, ownWindows: [SCWindow]? = nil, primaryOnly: Bool = false,
        displays: Set<CGDirectDisplayID>? = nil, bare: Bool = false, liveMirror: Bool = false, withWindows: Bool = false
    ) async -> [BarSnapshot] {
        guard !Task.isCancelled, let rect, rect.width > 8 else { return [] }
        if liveModeBlocksCaptures, !liveMirror { return [] }
        if let closed = menuClosedAt {
            let remaining = menuFadeHold - Date().timeIntervalSince(closed)
            if remaining > 0 {
                PelmetLog.log("ghost: capture waits \(Int(remaining * 1000))ms for the menu to fade")
                try? await Task.sleep(for: .milliseconds(Int(remaining * 1000)))
            }
        }
        guard !Task.isCancelled else { return [] }
        guard ScreenRecordingAccess.isGranted else {
            ScreenRecordingAccess.promptOnce()
            return []
        }
        guard let primary = NSScreen.screens.first else { return [] }

        var shots: [BarSnapshot] = []
        let windowList = onScreenWindows()
        // One lookup per call, shared by every display.
        var content: SCShareableContent?
        let excludingOwnWindows = excludingOwnWindows || bare
        let lookUpOwn = excludingOwnWindows && ownWindows == nil
        // Under Reduce Transparency the bar's fill is drawn in the Menubar
        // window too: left out, the picture is the wallpaper under a solid
        // bar (#185). The bar is filmed with its icons and painted with its
        // own fill instead.
        let opaqueBar = bare && NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        // With the menu bar background on, the blur is in that window too:
        // the window is filmed alone, which holds Apple's glyphs only, and
        // they are painted out.
        let blurredBar = bare && !opaqueBar && barHasBackground
        let kind = opaqueBar
            ? "ghost: Reduce Transparency is on — the empty bar is pictured as its fill"
            : blurredBar
                ? "ghost: the menu bar background is on — the empty bar is the Menubar window alone, Apple's glyphs painted out"
                : "ghost: the empty bar is pictured without the Menubar window"
        if bare, kind != lastBareKind {
            lastBareKind = kind
            PelmetLog.log(kind)
        }
        for screen in primaryOnly ? [primary] : NSScreen.screens {
            guard !Task.isCancelled else { break }
            guard let displayID = screen.directDisplayID, displays?.contains(displayID) ?? true,
                  let display = await scDisplay(for: displayID) else { continue }
            let bounds = CGDisplayBounds(displayID)  // CG top-left global
            // Bar heights differ per display (39pt notched builtin, 24pt
            // externals) — take each display's own band; visibleFrame can
            // collapse under full-screen apps, so fall back to the safe
            // area, then to the strip's. Cover the bar WINDOW's height
            // (visibleFrame band, 39pt on the notched builtin), not the
            // safe-area inset (38pt): the uncovered bottom row flashed
            // light on a cold reveal — a white line under the icons
            // (2026-09-07). Windows start below the bar window, so its
            // last row is still bar, never a window; a band more than
            // 2pt past the safe area is not the bar and is clamped.
            // Debug: `defaults write app.fif7y.Pelmet pelmet.debug.bandShort
            // -int 5` reads the safe area that many points short, to play a
            // MacBook whose bar window is taller than its safe area (#156)
            // on one where the two agree.
            let safeBand = max(screen.safeAreaInsets.top - CGFloat(UserDefaults.standard.integer(forKey: "pelmet.debug.bandShort")), 0)
            let visibleBand = screen.frame.maxY - screen.visibleFrame.maxY
            let ownBand = BarBand.height(safe: safeBand, visible: visibleBand, window: nil)
            // The bar window is the bar (`BarBand.height`). A visibleFrame
            // band taller than it films a row of what lies under the bar,
            // and the picture pass keyed that row as ink: a line under every
            // tile (#81, a Mac Studio whose main display is external). A
            // safe area shorter than it (40pt under a 45pt bar, a MacBook
            // with an Island, #156) left the bar's own window taller than
            // the band, so it was left out of the picture as a foreign
            // surface, and the icons with it.
            let barBand = ownBand > 0
                ? BarBand.height(safe: safeBand, visible: visibleBand, window: GlassPanel.drawnBarHeight(of: screen, in: windowList))
                : ownBand
            if barBand != ownBand {
                let line = "ghost: display \(displayID) band \(Int(ownBand))pt (safe area \(Int(safeBand)), visible frame \(Int(visibleBand))) \(barBand < ownBand ? "cut" : "raised") to its bar window's \(Int(barBand))pt"
                if line != lastBandClampLine {
                    lastBandClampLine = line
                    PelmetLog.log(line)
                }
            }
            let bandHeight = barBand > 0 ? barBand : rect.maxY
            // Right-anchored translation onto this display, padded so the
            // snapshot's background is continuous with the bar around it.
            let translatedX = rect.minX + (screen.frame.maxX - primary.frame.maxX)
            var globalX = max(bounds.minX, translatedX - capturePadding)
            // Never picture the notch: nothing Pelmet manages lives in the
            // cutout, and a notch overlay app's surface hugs it inside the
            // band (Sconce's rest halo baked into the empty-bar picture and
            // floated over every hover reveal for 15 minutes, 2026-09-12).
            if let cutoutRight = screen.auxiliaryTopRightArea?.minX {
                globalX = max(globalX, cutoutRight + 2)
            }
            let width = min(rect.maxX + (screen.frame.maxX - primary.frame.maxX) + capturePadding - globalX, bounds.maxX - globalX)
            guard width > 8, bandHeight > 0 else { continue }
            // sourceRect is display-local top-left; the bar spans the top band.
            let capture = CGRect(x: globalX - bounds.minX, y: 0, width: width, height: bandHeight)
            // Another app's surface over the band (a notch panel wider than
            // the cutout, a HUD) is not the bar — leave it out of the picture.
            // The SCWindow lookup is the slow call, so only pay it on a hit.
            let foreign = foreignBandWindows(
                intersecting: CGRect(x: globalX, y: bounds.minY, width: width, height: bandHeight),
                bandHeight: bandHeight, in: windowList
            )
            var excluded: [SCWindow] = excludingOwnWindows ? ownWindows ?? [] : []
            if !foreign.isEmpty || lookUpOwn || bare {
                let ids = Set(foreign.map(\.id))
                let me = ProcessInfo.processInfo.processIdentifier
                if content == nil {
                    content = try? await ScreenCaptures.windows()
                }
                let systemBars = bare ? content?.windows.filter { Self.isSystemBar($0) && $0.frame.intersects(bounds) } ?? [] : []
                // Without WindowServer's bar left out the picture holds the
                // icons out now, and a held bar would show them.
                if bare, systemBars.isEmpty {
                    PelmetLog.log("ghost: no bar window on display \(displayID) — no bare picture")
                    continue
                }
                excluded += (opaqueBar ? [] : systemBars) + (content?.windows.filter {
                    ids.contains($0.windowID) || (lookUpOwn && $0.owningApplication?.processID == me)
                } ?? [])
                if !foreign.isEmpty {
                    PelmetLog.log("ghost: capture leaves out \(foreign.map(\.owner).joined(separator: ", ")) (\(excluded.count) window(s))")
                    sayLeftOut(Set(foreign.map(\.id)), display: displayID, bandHeight: bandHeight, in: windowList)
                }
            }
            if liveMirror, !withWindows {
                // A cover that stays up for minutes must not hold a window's
                // edge or the shadow it casts into the bar's last rows: the
                // picture is the bar over the wallpaper, no window in it.
                // What they cast now is drawn over it (`WindowShade`, #234).
                if content == nil {
                    content = try? await ScreenCaptures.windows()
                }
                // Notification Center's panel too: its shadow on the bar goes
                // when it closes, and is drawn while it is open
                // (`liveCoversPanelShade`).
                excluded += content?.windows.filter {
                    $0.owningApplication?.bundleIdentifier == ClockClickRelay.notificationCenterBundleID
                        && $0.windowLayer >= 20 && $0.frame.height > 300 && $0.frame.intersects(bounds)
                } ?? []
                let ordinary = ordinaryAppWindows(content?.windows ?? []).filter { $0.frame.intersects(bounds) }
                if !ordinary.isEmpty {
                    excluded += ordinary
                    PelmetLog.log("livemirror: picture leaves out \(ordinary.count) ordinary window(s) and every shadow")
                }
            }
            if liveMirror, withWindows {
                // A card, a menu or a banner under the bar is gone in a
                // moment, and its shadow with it.
                if content == nil { content = try? await ScreenCaptures.windows() }
                excluded += content?.windows.filter {
                    $0.windowLayer >= 20 && $0.frame.minY >= bounds.minY + bandHeight - 0.5 && $0.frame.intersects(bounds)
                } ?? []
            }
            // The display's own scale — a hardcoded ×2 half-sized the strip
            // on 1× externals.
            let scale = screen.backingScaleFactor
            if blurredBar {
                let frame = NSRect(x: globalX, y: screen.frame.maxY - bandHeight, width: width, height: bandHeight)
                if let empty = await emptyBlurredBar(in: frame, width: Int(capture.width * scale), height: Int(capture.height * scale), display: displayID) {
                    blurFallbacks.remove(displayID)
                    shots.append(BarSnapshot(image: empty, windowFrame: frame, takenAt: Date()))
                    continue
                }
                if blurFallbacks.insert(displayID).inserted {
                    PelmetLog.log("ghost: display \(displayID)'s Menubar window gives no empty blurred bar over the strip (not opaque, or its glyphs reach the edges) — pictured without it")
                }
            }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let config = SCStreamConfiguration()
            if liveMirror, !withWindows { config.ignoreShadowsDisplay = true }
            config.sourceRect = capture
            config.width = Int(capture.width * scale)
            config.height = Int(capture.height * scale)
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            // Flattened like the still: composited with alpha, the stream's
            // band came back ~0.5 luma brighter across the board (rounding
            // through the transparent bar); opaque it matches byte for byte.
            config.shouldBeOpaque = true
            guard var shot = await captureFrame(filter: filter, configuration: config) else {
                PelmetLog.log("ghost: strip capture failed on display \(displayID) — it runs uncovered")
                continue
            }
            if opaqueBar {
                // The icons are in this picture: without a flat fill to
                // paint them over, a held bar would show them.
                guard let empty = emptyOpaqueBar(shot) else {
                    PelmetLog.log("ghost: display \(displayID)'s bar holds no flat fill under Reduce Transparency — no bare picture")
                    continue
                }
                shot = empty
            }
            shots.append(BarSnapshot(
                image: shot,
                windowFrame: NSRect(
                    x: globalX, y: screen.frame.maxY - bandHeight,
                    width: width, height: bandHeight
                ),
                takenAt: Date()
            ))
        }
        if !shots.isEmpty { lastCaptureAt = Date() }
        return Task.isCancelled ? [] : shots
    }

    /// One frame from an SCStream, the display as it is shown. A
    /// `SCScreenshotManager` still composites the band WITHOUT the shadow
    /// the key window casts up into the bar's bottom rows (nor the window's
    /// top edge under the bar's last row), in every configuration tried,
    /// so its picture floated over the live bar read lighter or darker
    /// across the strip's bottom 12pt for the cover's whole hold (#25,
    /// measured 2026-09-15: +4 luma, +40 on the edge row; a stream frame
    /// matched a `screencapture` still to the pixel). ~90ms end to end
    /// against ~45ms for the still; the reveal's picture is precaptured, so
    /// none of it lands on the hover path.
    private static let captureQueue = DispatchQueue(label: "app.fif7y.Pelmet.ghost.capture")
    /// A quit closes these before the process goes.
    static let openCaptures = OpenCaptures()

    private static func captureFrame(filter: SCContentFilter, configuration: SCStreamConfiguration) async -> CGImage? {
        guard !Task.isCancelled, openCaptures.begin() else { return nil }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        let sink = FirstFrameSink()
        do {
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: captureQueue)
            try await ScreenCaptures.start(stream)
        } catch {
            openCaptures.end()
            PelmetLog.log("ghost: stream capture failed to start — \(error.localizedDescription)")
            return nil
        }
        let image = await sink.firstImage(timeout: .milliseconds(600))
        // The stop is ~20ms the caller never needs to wait for.
        Task {
            try? await stream.stopCapture()
            openCaptures.end()
        }
        return image
    }

    /// The Smooth exit slides the icons alone. SCK cannot hand them over
    /// (excluding the wallpaper window drops the bar's items too — they are
    /// drawn inside the WindowServer-owned Menubar window, probed
    /// 2026-09-08), so the glyphs are cut out by difference against the
    /// empty-bar capture taken at the last conceal settle: a pixel that
    /// matches the background is background. `punch` lists x-ranges
    /// cleared regardless —
    /// the chevron flips glyph between the two captures (absolute x, points,
    /// same origin as the strip frames). Where the captures don't overlap
    /// the strip stays opaque; a strip that differs almost everywhere
    /// (animated wallpaper) returns nil and the caller falls back to the
    /// agent's animation.
    static func iconsOnly(
        _ strips: [BarSnapshot], background: [BarSnapshot],
        punch: [ClosedRange<CGFloat>] = [], keep: ClosedRange<CGFloat>? = nil
    ) -> [BarSnapshot]? {
        var out: [BarSnapshot] = []
        for strip in strips {
            guard let bg = background.first(where: {
                abs($0.windowFrame.minY - strip.windowFrame.minY) < 1
                    && $0.windowFrame.intersects(strip.windowFrame)
            }) else {
                PelmetLog.log("ghost: cut-out skipped — no background under the strip @x=\(Int(strip.windowFrame.minX))")
                return nil
            }
            guard var cut = cutOut(strip: strip, background: bg, punch: punch) else { return nil }
            var frame = strip.windowFrame
            // Only the strip's own columns: a system icon at the picture's
            // edge that changed between the captures (AirPods state,
            // battery %) must not ride the slide — and a window that ends
            // at the strip's edge CLIPS the slide, so the icons emerge from
            // behind the chevron instead of crossing over it.
            if let keep {
                let dx = strip.windowFrame.minX - primaryOffset(of: strip, in: strips)
                let scale = CGFloat(cut.width) / strip.windowFrame.width
                let x0 = max(0, (keep.lowerBound + dx - strip.windowFrame.minX) * scale)
                let x1 = min(CGFloat(cut.width), (keep.upperBound + dx - strip.windowFrame.minX) * scale)
                guard x1 - x0 > 4 * scale,
                      let cropped = cut.cropping(to: CGRect(x: x0.rounded(), y: 0, width: (x1 - x0).rounded(), height: CGFloat(cut.height)))
                else {
                    PelmetLog.log("ghost: cut-out skipped — keep \(Int(keep.lowerBound))..\(Int(keep.upperBound)) maps to \(Int(x0))..\(Int(x1)) px on the strip @x=\(Int(strip.windowFrame.minX))")
                    return nil
                }
                cut = cropped
                frame = NSRect(
                    x: strip.windowFrame.minX + x0.rounded() / scale, y: frame.minY,
                    width: (x1 - x0).rounded() / scale, height: frame.height
                )
            }
            out.append(BarSnapshot(image: cut, windowFrame: frame, takenAt: strip.takenAt))
        }
        return out.isEmpty ? nil : out
    }

    /// The same pictures with `columns` (absolute x, points) made
    /// transparent — the empty-bar cover with the chevron cut out, so the
    /// real chevron (which flips at the swap) shows through instead of the
    /// picture's stale glyph.
    static func clearing(_ snaps: [BarSnapshot], columns: [ClosedRange<CGFloat>]) -> [BarSnapshot] {
        guard !columns.isEmpty else { return snaps }
        return snaps.map { snap in
            let w = snap.image.width, h = snap.image.height
            guard let px = rgba(snap.image, width: w, height: h) else { return snap }
            let scale = CGFloat(w) / snap.windowFrame.width
            for range in columns {
                let x0 = max(0, Int(((range.lowerBound - snap.windowFrame.minX) * scale).rounded()))
                let x1 = min(w, Int(((range.upperBound - snap.windowFrame.minX) * scale).rounded()))
                guard x1 > x0 else { continue }
                for y in 0..<h {
                    let row = px.pointer + y * px.stride
                    for x in x0..<x1 { (row + x * 4).update(repeating: 0, count: 4) }
                }
            }
            guard let image = px.context.makeImage() else { return snap }
            return BarSnapshot(image: image, windowFrame: snap.windowFrame, takenAt: snap.takenAt)
        }
    }

    /// The same pictures narrowed to `span` (absolute x in points, primary
    /// coordinates — every other display holds the right-anchored
    /// translation, as in `snapshotSet`), padded the way a capture of that
    /// span would have been so the background stays continuous.
    ///
    /// All or nothing: a picture that does not reach both ends of the span
    /// is dropped and the caller captures live. A cover with a gap at one
    /// end shows the round trip it exists to hide.
    static func cropped(_ snaps: [BarSnapshot], toPrimaryX span: ClosedRange<CGFloat>) -> [BarSnapshot] {
        guard !snaps.isEmpty, span.upperBound - span.lowerBound > 8,
              let primaryMaxX = NSScreen.screens.first?.frame.maxX
        else { return [] }
        var out: [BarSnapshot] = []
        for snap in snaps {
            let frame = snap.windowFrame
            guard let screen = NSScreen.screens.first(where: {
                $0.frame.intersects(frame)
            }) else { return [] }
            let shift = screen.frame.maxX - primaryMaxX
            guard let columns = cropColumns(
                span: (span.lowerBound + shift)...(span.upperBound + shift),
                frame: frame, imageWidth: snap.image.width
            ) else { return [] }
            let scale = CGFloat(snap.image.width) / frame.width
            guard let image = snap.image.cropping(to: CGRect(
                x: columns.lowerBound, y: 0,
                width: columns.count, height: snap.image.height
            )) else { return [] }
            out.append(BarSnapshot(
                image: image,
                windowFrame: NSRect(
                    x: frame.minX + CGFloat(columns.lowerBound) / scale, y: frame.minY,
                    width: CGFloat(columns.count) / scale, height: frame.height
                ),
                takenAt: snap.takenAt
            ))
        }
        return out
    }

    /// An opaque bar (Reduce Transparency) with no icon on it: `picture`,
    /// icons and all, painted over with the bar's own fill
    /// (`OpaqueBarFill`), in the picture's colour space so the fill
    /// matches the bar around it. Nil when the picture holds no flat bar.
    static func emptyOpaqueBar(_ picture: CGImage) -> CGImage? {
        let w = picture.width, h = picture.height
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard w > 0, h > 0, let ctx = picture.colorSpace.flatMap({
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: $0, bitmapInfo: info)
        }) ?? CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info),
              let data = ctx.data
        else { return nil }
        ctx.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        let stride = ctx.bytesPerRow
        guard let fill = OpaqueBarFill.fill(data.assumingMemoryBound(to: UInt8.self), width: w, height: h, bytesPerRow: stride) else { return nil }
        for y in 0..<h {
            let row = data + y * stride
            for x in 0..<w { row.storeBytes(of: fill, toByteOffset: x * 4, as: UInt32.self) }
        }
        return ctx.makeImage()
    }

    /// The bar under "Show menu bar background" with no icon on it:
    /// WindowServer's Menubar window over `frame` (global Cocoa points)
    /// filmed alone, `width`×`height` px, which is the blur with Apple's
    /// glyphs only, and those painted out (`BlurredBarFill`). Nil unless the
    /// film comes back that size and fully opaque, and its glyphs can be
    /// painted out.
    /// A window filmed alone comes tagged sRGB, yet its bytes are the
    /// display's, the same as a film of `display` (27.3, 2026-11-28): drawn
    /// as sRGB the picture came out 9 levels redder than the bar beside it.
    /// It takes the display's own profile instead, as a film of the
    /// display carries.
    static func emptyBlurredBar(in frame: NSRect, width w: Int, height h: Int, display: CGDirectDisplayID) async -> CGImage? {
        let space = CGDisplayCopyColorSpace(display)
        guard w > 0, h > 0, let filmed = await barGlyphs(in: frame, scale: CGFloat(w) / frame.width),
              abs(filmed.width - w) <= 1, abs(filmed.height - h) <= 1,
              let alone = filmed.copy(colorSpace: space)
        else { return nil }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        ctx.draw(alone, in: CGRect(x: 0, y: 0, width: w, height: h))
        let stride = ctx.bytesPerRow
        for y in 0..<h {
            for x in 0..<w where data[y * stride + x * 4 + 3] < 255 { return nil }
        }
        guard BlurredBarFill.eraseGlyphs(data, width: w, height: h, bytesPerRow: stride) else { return nil }
        return ctx.makeImage()
    }

    /// A cut-out picture with nothing in `spans` (global Cocoa x).
    static func cleared(_ snap: BarSnapshot, over spans: [ClosedRange<CGFloat>]) -> BarSnapshot {
        let w = snap.image.width, h = snap.image.height
        let scale = CGFloat(w) / snap.windowFrame.width
        guard !spans.isEmpty, let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: snap.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return snap }
        ctx.draw(snap.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for span in spans {
            ctx.clear(CGRect(x: (span.lowerBound - snap.windowFrame.minX) * scale, y: 0, width: (span.upperBound - span.lowerBound) * scale, height: CGFloat(h)))
        }
        guard let image = ctx.makeImage() else { return snap }
        return BarSnapshot(image: image, windowFrame: snap.windowFrame, takenAt: snap.takenAt)
    }

    /// The pixel columns of `span` inside a picture that floats at `frame`,
    /// padded the way `snapshotSet` pads a capture of that span. Nil when
    /// the picture does not reach both ends, or when what is left is too
    /// narrow to float. Pure geometry, so the crop is testable without a
    /// display (see `BarSnapshotCropTests`).
    static func cropColumns(span: ClosedRange<CGFloat>, frame: NSRect, imageWidth: Int) -> Range<Int>? {
        guard frame.width > 0, imageWidth > 0 else { return nil }
        // The leading side is clamped, not required: `snapshotSet` stops a
        // capture at the notch and the display edge, and a cover rect that
        // budgets for icons sliding in routinely starts off-screen (a blink
        // cover measured -430 on a bar starting at 0). A live capture of
        // that span would have been cut at the same place, so a picture
        // that starts there is not short — it is the same picture.
        let wantMinX = max(span.lowerBound - capturePadding, frame.minX)
        // The trailing side is required: it lands just short of the clock,
        // and a picture cut before it would leave the clock uncovered.
        let wantMaxX = span.upperBound + capturePadding
        guard wantMaxX <= frame.maxX + 0.5 else { return nil }
        let scale = CGFloat(imageWidth) / frame.width
        let x0 = max(0, Int(((wantMinX - frame.minX) * scale).rounded()))
        let x1 = min(imageWidth, Int(((wantMaxX - frame.minX) * scale).rounded()))
        guard x1 - x0 > 8 else { return nil }
        return x0..<x1
    }

    /// Snapshots on other displays are the primary strip translated
    /// right-anchored (snapshotSet); `keep` is given in primary coordinates.
    /// The primary strip is the one on the primary display — not the one
    /// nearest x=0: a display parked left of the primary put its strip at
    /// x=-864 against the primary's 1012, and `keep` mapped off the picture
    /// (2026-09-18, three displays).
    /// How far this strip sits from the primary's, by RIGHT edges: the
    /// translation is right-anchored, and only the primary capture's left
    /// edge can be clamped to the notch (snapshotSet). Measured by left
    /// edges, a primary strip clamped 124pt in put the keep crop 124pt too
    /// far left on the external display — Saturn, Snib and Sound fell off
    /// the picture and popped in at lift (2026-10-02).
    private static func primaryOffset(of strip: BarSnapshot, in strips: [BarSnapshot]) -> CGFloat {
        let primaryFrame = NSScreen.screens.first?.frame ?? .zero
        let primary = strips.first { primaryFrame.contains(CGPoint(x: $0.windowFrame.midX, y: primaryFrame.midY)) }
            ?? strips.min(by: { abs($0.windowFrame.minX) < abs($1.windowFrame.minX) })
        guard let primary else { return 0 }
        // The caller subtracts this from the strip's minX to get its offset.
        return strip.windowFrame.minX - (strip.windowFrame.maxX - primary.windowFrame.maxX)
    }

    private static func cutOut(
        strip: BarSnapshot, background bg: BarSnapshot, punch: [ClosedRange<CGFloat>]
    ) -> CGImage? {
        let overlap = strip.windowFrame.intersection(bg.windowFrame)
        guard overlap.width > 4 else {
            PelmetLog.log("ghost: cut-out skipped — strip and background don't overlap")
            return nil
        }
        let scale = CGFloat(strip.image.width) / strip.windowFrame.width
        guard abs(CGFloat(bg.image.width) / bg.windowFrame.width - scale) < 0.01 else {
            PelmetLog.log("ghost: cut-out skipped — strip and background scales differ")
            return nil
        }
        let w = strip.image.width, h = min(strip.image.height, bg.image.height)
        guard let a = rgba(strip.image, width: w, height: h),
              let b = rgba(bg.image, width: bg.image.width, height: h) else { return nil }
        let ax0 = Int(((overlap.minX - strip.windowFrame.minX) * scale).rounded())
        let bx0 = Int(((overlap.minX - bg.windowFrame.minX) * scale).rounded())
        let span = min(Int((overlap.width * scale).rounded()), w - ax0, bg.image.width - bx0)
        guard span > 0 else { return nil }
        var changed = 0
        for y in 0..<h {
            let arow = a.pointer + y * a.stride
            let brow = b.pointer + y * b.stride
            for i in 0..<span {
                let ap = arow + (ax0 + i) * 4
                let bp = brow + (bx0 + i) * 4
                let d = max(
                    abs(Int(ap[0]) - Int(bp[0])),
                    abs(Int(ap[1]) - Int(bp[1])),
                    abs(Int(ap[2]) - Int(bp[2]))
                )
                // Soft key: identical → gone, 26+ levels off → kept whole.
                let alpha = d <= 6 ? 0 : d >= 26 ? 255 : (d - 6) * 255 / 20
                if alpha == 255 { changed += 1 }
                if alpha < 255 {
                    ap[0] = UInt8(Int(ap[0]) * alpha / 255)
                    ap[1] = UInt8(Int(ap[1]) * alpha / 255)
                    ap[2] = UInt8(Int(ap[2]) * alpha / 255)
                    ap[3] = UInt8(alpha)
                }
            }
        }
        for range in punch {
            let x0 = max(0, Int(((range.lowerBound - strip.windowFrame.minX) * scale).rounded()))
            let x1 = min(w, Int(((range.upperBound - strip.windowFrame.minX) * scale).rounded()))
            guard x1 > x0 else { continue }
            for y in 0..<h {
                let row = a.pointer + y * a.stride
                for x in x0..<x1 { (row + x * 4).update(repeating: 0, count: 4) }
            }
        }
        let ratio = Double(changed) / Double(span * h)
        guard ratio < 0.6 else {
            PelmetLog.log("ghost: cut-out skipped — \(Int(ratio * 100))% of the strip differs from the background")
            return nil
        }
        return a.context.makeImage()
    }

    private struct Pixels {
        let context: CGContext
        let pointer: UnsafeMutablePointer<UInt8>
        let stride: Int
    }

    /// Premultiplied BGRA8 copy of `image`, `width`×`height` from its top-left.
    private static func rgba(_ image: CGImage, width: Int, height: Int) -> Pixels? {
        let stride = width * 4
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let data = context.data else { return nil }
        // Anchor the top rows: both captures share the bar's top edge.
        context.draw(image, in: CGRect(x: 0, y: height - image.height, width: image.width, height: image.height))
        return Pixels(context: context, pointer: data.assumingMemoryBound(to: UInt8.self), stride: stride)
    }

    /// The same picture with every column from `x` on (global Cocoa points,
    /// like `windowFrame`) replaced by a copy of the column just left of it:
    /// the bar's own background, nothing else. A picture of the concealed bar
    /// is taken while the capture indicator lights and moves the cluster at
    /// the bar's right end, so its last columns hold the « and the extras
    /// caught mid-slide (and the 6pt of padding past the requested edge holds
    /// what stood next to it). The cover stops left of where the « settled; a
    /// later cover from the same kept picture may reach further right (the
    /// indicator gone, the « back at its resting place) and must show bar,
    /// not those. Pixel-exact left of `x`: drawn in the picture's own colour
    /// space, no conversion.
    ///
    /// The column it repeats has to BE background. `x` comes from a read of
    /// the live bar taken before the shutter, and the capture indicator
    /// lights during the capture and slides the cluster at the bar's right
    /// end left (chevron 1599 → 1569, measured 2026-11-10) — so by the time
    /// the picture exists, that column can sit inside macOS's own pill.
    /// Repeated, the pill's black then runs to the picture's right edge and
    /// shows past the pill's own mirror as a flat tail, cut square by the
    /// cover's edge. So the column is checked and walked left off any ink.
    static func smeared(_ snap: BarSnapshot, from x: CGFloat) -> BarSnapshot {
        let w = snap.image.width, h = snap.image.height
        let scale = CGFloat(w) / snap.windowFrame.width
        let x0 = Int(((x - snap.windowFrame.minX) * scale).rounded(.down))
        guard x0 > 1, x0 < w else { return snap }
        let source = backgroundColumn(in: snap.image, at: x0 - 1, limit: Int(24 * scale))
        if source != x0 - 1 {
            PelmetLog.log("ghost: smear column \(x0 - 1 - source)px further left — the one at the edge held ink, not bar")
        }
        guard let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: snap.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let column = snap.image.cropping(to: CGRect(x: source, y: 0, width: 1, height: h))
        else { return snap }
        ctx.draw(snap.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .none
        ctx.draw(column, in: CGRect(x: x0, y: 0, width: w - x0, height: h))
        guard let out = ctx.makeImage() else { return snap }
        return BarSnapshot(image: out, windowFrame: snap.windowFrame, takenAt: snap.takenAt)
    }

    /// `snap` with the empty bar from `x` on: `empty` is the same stretch
    /// filmed `bare`, so what the picture caught there and mustn't keep is
    /// gone and the wallpaper goes on behind it. `smeared` does the same with
    /// one column repeated, which only passes on a plain wallpaper: on a
    /// patterned one it was a streaked block, another at every retake. Nil
    /// when the two films don't line up.
    static func emptied(_ snap: BarSnapshot, from x: CGFloat, with empty: BarSnapshot) -> BarSnapshot? {
        let w = snap.image.width, h = snap.image.height
        guard empty.windowFrame == snap.windowFrame, empty.image.width == w, empty.image.height == h else { return nil }
        let x0 = max(0, Int(((x - snap.windowFrame.minX) * CGFloat(w) / snap.windowFrame.width).rounded(.down)))
        guard x0 < w else { return snap }
        guard let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: snap.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let rest = empty.image.cropping(to: CGRect(x: x0, y: 0, width: w - x0, height: h))
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(snap.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(rest, in: CGRect(x: x0, y: 0, width: w - x0, height: h))
        return ctx.makeImage().map { BarSnapshot(image: $0, windowFrame: snap.windowFrame, takenAt: snap.takenAt) }
    }

    /// Whether `empty` shows the bar `snap` does, from the 16 columns left of
    /// `x`, where neither has an icon. With the menu bar background on, a
    /// film that couldn't leave the icons out is the wallpaper with no blur
    /// (7 levels off), and the wallpaper may change between two films.
    static func sameBar(_ empty: BarSnapshot, as snap: BarSnapshot, leftOf x: CGFloat) -> Bool {
        let w = snap.image.width, h = snap.image.height
        guard empty.windowFrame == snap.windowFrame, empty.image.width == w, empty.image.height == h,
              let a = rgba(snap.image, width: w, height: h), let b = rgba(empty.image, width: w, height: h) else { return false }
        let x1 = min(w, Int(((x - snap.windowFrame.minX) * CGFloat(w) / snap.windowFrame.width).rounded(.down)) - 1)
        guard x1 > 0 else { return true }
        var off = 0, count = 0
        for y in 0..<h {
            for cx in max(0, x1 - 16)..<x1 {
                for c in 0..<3 { off += abs(Int(a.pointer[y * a.stride + cx * 4 + c]) - Int(b.pointer[y * b.stride + cx * 4 + c])); count += 1 }
            }
        }
        if off > count * 3 { PelmetLog.log("ghost: the empty bar's film is \(off / count) levels off the picture — not used") }
        return off <= count * 3
    }

    /// Whether two films of one stretch show the same icons left of `x`: one
    /// that was sliding away in the first is elsewhere in the next, or gone.
    static func sameIcons(_ a: BarSnapshot, _ b: BarSnapshot, leftOf x: CGFloat) -> Bool {
        let w = a.image.width, h = a.image.height
        guard a.windowFrame == b.windowFrame, b.image.width == w, b.image.height == h,
              let p = rgba(a.image, width: w, height: h), let q = rgba(b.image, width: w, height: h) else { return true }
        let end = min(w, Int((x - a.windowFrame.minX) * CGFloat(w) / a.windowFrame.width))
        var moved = 0
        for cx in 0..<max(0, end) where (0..<h).contains(where: { y in
            (0..<3).reduce(0) { $0 + abs(Int(p.pointer[y * p.stride + cx * 4 + $1]) - Int(q.pointer[y * q.stride + cx * 4 + $1])) } > 90
        }) {
            moved += 1
            if moved > 4 { return false }
        }
        return true
    }

    /// The nearest column at or left of `x` that is bar background, within
    /// `limit` pixels. The bar's top rows are background wherever a cover
    /// reaches — a pill's capsule is inset a few points from the bar's top
    /// edge, an icon more — so a column whose middle departs from its own
    /// top holds ink. With nothing clean in reach `x` stands and the smear
    /// repeats what it always did, which is the old behaviour, not a worse
    /// one. Only the column the smear COPIES moves; where it starts does not,
    /// so this never erases a point more of the picture.
    private static func backgroundColumn(in image: CGImage, at x: Int, limit: Int) -> Int {
        let w = image.width, h = image.height
        guard h >= 8, x >= 0, x < w, let a = rgba(image, width: w, height: h) else { return x }
        func luma(_ cx: Int, _ cy: Int) -> Int {
            let p = a.pointer + cy * a.stride + cx * 4
            return (Int(p[2]) * 299 + Int(p[1]) * 587 + Int(p[0]) * 114) / 1000
        }
        // The pill's black reads ~30 below the bar under it; a wallpaper's
        // own gradient across 40pt of bar reads a few (measured 2026-11-10).
        func isBackground(_ cx: Int) -> Bool {
            let top = (luma(cx, 0) + luma(cx, 1) + luma(cx, 2)) / 3
            for cy in (h / 4)..<(h * 3 / 4) where abs(luma(cx, cy) - top) > 24 { return false }
            return true
        }
        var cx = x, walked = 0
        while cx > 0, walked < limit, !isBackground(cx) { cx -= 1; walked += 1 }
        return isBackground(cx) ? cx : x
    }

    /// Capture now and float immediately. Call `fadeOut()`/`dismiss()` once
    /// the swap beneath has been issued; a safety timeout fades regardless.
    static func begin(over rect: CGRect?, safety: TimeInterval = 0.5) async -> GhostSet? {
        begin(from: await snapshotSet(of: rect), safety: safety)
    }

    /// Float pre-captured snapshots — synchronous, zero capture latency.
    /// `holdsBar`: a bar kept looking concealed for a whole reveal (#88). It
    /// takes the clicks on it, so none lands on an icon it hides, without
    /// making Pelmet the active app.
    static func begin(
        from snaps: [BarSnapshot], safety: TimeInterval = 0.5, startHidden: Bool = false, holdsBar: Bool = false
    ) -> GhostSet? {
        guard !snaps.isEmpty else { return nil }
        // A cover orders in above every window at the bar's level, another
        // app's surface included: Sconce's notch glass lost its top 39pt
        // behind Pelmet's picture of the bar while it opened (2026-09-12).
        // With a foreign surface over the strip the cover slips in BELOW it
        // — the bar's own animation is still hidden, the surface still
        // draws on top. Per display: a notchless external carries Sconce's
        // rest bar at top center, permanently.
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return GhostSet(overlays: snaps.map { snap in
            let f = snap.windowFrame
            let cg = CGRect(x: f.minX, y: primaryMaxY - f.maxY, width: f.width, height: f.height)
            let foreign = foreignBandWindows(intersecting: cg, bandHeight: f.height)
            if !foreign.isEmpty {
                PelmetLog.log("ghost: cover under \(foreign.map(\.owner).joined(separator: ", ")) @x=\(Int(f.minX))")
            }
            return ConcealGhostOverlay(snapshot: snap, safety: safety, startHidden: startHidden, beneath: foreign.first?.id, holdsBar: holdsBar)
        })
    }

    private init(
        snapshot: BarSnapshot, safety: TimeInterval, startHidden: Bool = false, beneath: CGWindowID? = nil, holdsBar: Bool = false
    ) {
        let frame = snapshot.windowFrame
        let shot = snapshot.image
        Self.nextID += 1
        id = Self.nextID
        beneathID = beneath
        countsAsStrip = !holdsBar
        if holdsBar {
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.hidesOnDeactivate = false
            // Up for a whole reveal: on every Space of its display. Transient,
            // not stationary: a stationary one stayed in Mission Control, a
            // dark band over the Spaces bar (#108). The window server hides it
            // with the bar, and its stationary twin covers its way out and
            // back (`watchMissionControl`).
            panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            // A cut, not the window server's default: ordered in it grows ~5pt
            // and fades up over ~60ms, ordered out it shrinks 5pt and fades
            // over ~170ms (a held cover on the bar must neither dim the bar
            // under it nor move its edges). Measured, 2026-10-28.
            panel.animationBehavior = .none
            window = panel
            let catcher = HeldBarPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            catcher.hidesOnDeactivate = false
            catcher.collectionBehavior = panel.collectionBehavior
            catcher.animationBehavior = .none
            catcher.isOpaque = false
            catcher.backgroundColor = .clear
            catcher.level = .statusBar
            catcher.hasShadow = false
            // Born while the covers pass a click (a « click, a press), it
            // passes it too: live mode's settled cover went up 10-80ms before
            // the « click and swallowed it, 4 of 8 first-click misses (#150).
            catcher.ignoresMouseEvents = Self.everyCoverPassing
            if Self.everyCoverPassing { PelmetLog.log("ghost: a cover went up while the covers pass a click, it passes too") }
            self.catcher = catcher
        } else {
            window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.hasShadow = false
        imageView = NSImageView(
            image: NSImage(cgImage: shot, size: frame.size)
        )
        imageView.frame = NSRect(origin: .zero, size: frame.size)
        imageView.wantsLayer = true
        if startHidden { imageView.layer?.opacity = 0 }
        // A layer-hosting root: a layer added into the image view's own
        // (AppKit-managed) layer dropped out for single frames every
        // ~180ms (Gab's clicks at 60fps, 2026-09-22 15:16), a shade that
        // flickered. Sublayers of a root we own are left alone.
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.layer = CALayer()
        root.wantsLayer = true
        root.addSubview(imageView)
        window.contentView = root
        if let beneath {
            window.order(.below, relativeTo: Int(beneath))
        } else {
            window.orderFrontRegardless()
        }
        catcher?.order(.above, relativeTo: window.windowNumber)
        window.displayIfNeeded()
        if holdsBar {
            twin = Self.makeTwin(of: shot, frame: frame)
            twin?.order(.below, relativeTo: window.windowNumber)
            twinPicture = shot
            scheduleTwinShape()
        }
        if countsAsStrip { Self.activeStripCount += 1 }
        watchMoves()
        Self.register(self)
        if holdsBar, Self.missionWatch == nil { Self.watchMissionControl(every: Self.watchRest) }
        PelmetLog.log("ghost: \(holdsBar ? "held bar" : "strip") #\(id) up \(Int(frame.width))×\(Int(frame.height)) @x=\(Int(frame.minX)) safety \(Int(safety * 1000))ms")
        // Safety: never leave a stale cover if the caller's task dies.
        // Strong self on purpose: a cover nobody held any more (#52, a
        // shaded picture raised after its blink had been dismissed) was
        // freed with its window still ordered in, and a weak timer had
        // nothing left to fade. The window is what stays on screen, so
        // the timer must be what keeps the cover alive until it lifts.
        safetyEnd = Date().addingTimeInterval(safety)
        armSafety(after: safety)
    }

    /// Checks at least once a minute: the timer holds the cover, and a held
    /// bar's safety runs up to a day (`anchoredBarCeiling`), so a cover
    /// lifted early kept its window and picture until then.
    private func armSafety(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + min(delay, 60)) { [self] in
            guard !finished else { return }
            let left = safetyEnd.timeIntervalSinceNow
            if left > 0.01 {
                armSafety(after: left)
                return
            }
            PelmetLog.log("ghost: strip #\(id) safety fade")
            fadeOut()
        }
    }

    func keepUp(for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        if end > safetyEnd { safetyEnd = end }
    }

    func passClicks(_ through: Bool) {
        catcher?.ignoresMouseEvents = through
    }

    /// Every live cover, one still fading out included, lets clicks through
    /// to the bar under it, or takes them again.
    static func liveCoversPassClicks(_ through: Bool) {
        for cover in registry.allObjects where cover.isLiveCover && !cover.finished {
            cover.passClicks(through)
        }
    }

    /// Every cover up, whatever raised it, for the length of a press. A
    /// held picture carries the same catcher a live cover does, and
    /// `unholdForPress` dismisses only the press display's own: the one
    /// fading out, the other displays' and the strip all still take the
    /// click, so the item never sees it (#142). Measured on 2026-11-11:
    /// 7 of 9 presses that went through a held picture showed nothing,
    /// against 0 of 11 on live mode's path, which already passes clicks.
    static func everyCoverPassesClicks(_ through: Bool) {
        everyCoverPassing = through
        for cover in registry.allObjects where !cover.finished {
            cover.passClicks(through)
        }
    }

    // MARK: Live mode

    var windowNumber: Int { window.windowNumber }
    /// Every window of this cover: the picture, its click catcher, its twin.
    var windowNumbers: [Int] { [window, catcher, twin].compactMap { $0?.windowNumber } }

    /// Live mode's cover (set by the live mirror). Everything under it is
    /// meant to be gone, as the real icons are: a ghost (the fading copy of an
    /// item Dimble hides) would stay above the cover and cross the mirror
    /// that slides in (Smooth, a re-hide, ~100 ms, measured 2026-10-28).
    var isLiveCover = false {
        didSet { if isLiveCover { followPanelShade(wipe: false, fade: 0) } }
    }

    // MARK: Live mode under Notification Center's panel

    /// The display whose bar sits under Notification Center's open panel.
    /// The panel's shadow darkens the bar above it (its last 400pt: 1 level
    /// at the top row to 6 at the bottom, measured 2026-12-29), and a live
    /// cover is a picture: it stood out as a lighter block for as long as
    /// the panel was open (Gab, 2026-12-29). Every live cover on that
    /// display wears the same shade the clock's cover does (`addPanelShade`),
    /// and one raised while the panel is open starts with it.
    private(set) static var panelShadeDisplay: CGDirectDisplayID?
    private var panelShade: CAGradientLayer?
    /// The picture was taken of the bar as it stood under the open panel
    /// (a retake's stand-in): it holds the shade, and gets none drawn. Set
    /// before `isLiveCover`. Shaded twice, it stood 5 levels too dark for
    /// the 2s of a retake (filmed 2026-12-29).
    var panelShadeInPicture = false

    static var liveCoverUp: Bool { registry.allObjects.contains { $0.isLiveCover && !$0.finished } }

    /// `wipe`: in with the panel's own slide (`wipeInFromRight`), `delay`
    /// from now; otherwise a short fade.
    static func liveCoversPanelShade(_ display: CGDirectDisplayID?, wipe: Bool = false, delay: CFTimeInterval = 0, fade: CFTimeInterval = 0.12) {
        panelShadeDisplay = display
        for cover in registry.allObjects where cover.isLiveCover && !cover.finished {
            cover.followPanelShade(wipe: wipe, delay: delay, fade: fade)
        }
    }

    private func followPanelShade(wipe: Bool, delay: CFTimeInterval = 0, fade: CFTimeInterval) {
        guard !finished, let root = window.contentView?.layer else { return }
        let screen = NSScreen.screens.first { $0.frame.intersects(window.frame) }
        guard let wanted = Self.panelShadeDisplay, let screen, screen.directDisplayID == wanted else {
            guard let shade = panelShade else { return }
            panelShade = nil
            CATransaction.begin()
            CATransaction.setAnimationDuration(fade)
            CATransaction.setCompletionBlock { shade.removeFromSuperlayer() }
            shade.opacity = 0
            CATransaction.commit()
            return
        }
        guard panelShade == nil, !panelShadeInPicture else { return }
        let shade = CAGradientLayer()
        shade.frame = root.bounds
        shade.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        // Layer space is bottom-up: the darker end is the bar's bottom row.
        shade.colors = [CGColor(gray: 0, alpha: 0.11), CGColor(gray: 0, alpha: 0.035)]
        shade.startPoint = CGPoint(x: 0.5, y: 0); shade.endPoint = CGPoint(x: 0.5, y: 1)
        shade.zPosition = 1000
        // Only above the panel: a soft left edge where its own ends.
        let edge = AppTiming.panelEdgeSoftness
        let insets = wipe ? AppTiming.panelEntranceInsets : [AppTiming.panelEntranceInsets.last ?? 382]
        let mask = CAGradientLayer()
        mask.frame = CGRect(x: 0, y: 0, width: screen.frame.width + window.frame.width + edge, height: window.frame.height)
        mask.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1)]
        mask.locations = [0, NSNumber(value: Double(min(1, edge / max(mask.frame.width, 1)))), 1]
        mask.startPoint = CGPoint(x: 0, y: 0.5); mask.endPoint = CGPoint(x: 1, y: 0.5)
        func x(_ inset: CGFloat) -> CGFloat { screen.frame.maxX - inset - window.frame.minX - edge / 2 }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        mask.transform = CATransform3DMakeTranslation(x(insets[insets.count - 1]), 0, 0)
        shade.mask = mask
        root.addSublayer(shade)
        if insets.count >= 2 {
            let slide = CAKeyframeAnimation(keyPath: "transform.translation.x")
            slide.values = insets.map { x($0) }
            slide.calculationMode = .linear
            slide.duration = (1.0 / 60) * Double(insets.count - 1)
            slide.beginTime = mask.convertTime(CACurrentMediaTime(), from: nil) + delay
            slide.fillMode = .backwards
            mask.add(slide, forKey: "pelmetPanelShade")
        } else if fade > 0 {
            let come = CABasicAnimation(keyPath: "opacity")
            come.fromValue = 0; come.toValue = 1; come.duration = fade
            shade.add(come, forKey: "pelmetPanelShadeIn")
        }
        CATransaction.commit()
        panelShade = shade
    }

    /// A live cover is up over `rect` (global Cocoa points).
    static func liveCover(over rect: NSRect) -> Bool {
        registry.allObjects.contains { $0.isLiveCover && !$0.finished && $0.window.isVisible && $0.window.frame.intersects(rect) }
    }

    /// Any cover is up over `rect` (global Cocoa points): what is under it
    /// shows the cover's picture, not itself (the logo's dots wait, #207).
    static func cover(over rect: NSRect) -> Bool {
        registry.allObjects.contains { !$0.finished && $0.window.isVisible && $0.window.frame.intersects(rect) }
    }

    /// Shortens the cover from the right, in place: the picture stays where it
    /// is and the window just ends sooner (a new window for a shorter cover
    /// left a gap of three frames, and the layers in it had to move).
    func clip(toMaxX x: CGFloat) {
        guard !finished else { return }
        var frame = window.frame
        guard x < frame.maxX, x > frame.minX else { return }
        // An end on the move is cut where the window now ends.
        if movingEnd != nil || endRider != nil {
            endGeneration += 1
            movingEnd = nil
            dropEndMask(imageView.layer?.mask, after: Self.endMaskLinger)
            endRider?.removeFromSuperlayer()
            endRider = nil
        }
        frame.size.width = x - frame.minX
        window.setFrame(frame, display: true)
        catcher?.setFrame(frame, display: false)
        twin?.setFrame(frame, display: false)
        // The « moved, and the icons with it: the twin's cut is stale.
        if twin != nil {
            twinCovers = false
            syncTwin()
            scheduleTwinShape()
        }
    }

    /// A cover's end on the move: the stretch of the picture's mask past
    /// the end that stays, fading.
    private var movingEnd: CALayer?
    private var endGeneration = 0
    /// A picture moving over the stretch a cut is waiting on (`clip(toMaxX:after:removing:)`).
    private var endRider: CALayer?
    /// The mask stays this long after the window took its new frame: gone
    /// in the same beat, the stretch it hid could show whole for a frame.
    private static let endMaskLinger: TimeInterval = 0.1

    /// How much of an end on the move covers now (1 all of it, 0 none), nil
    /// when none is moving.
    var tailCover: CGFloat? {
        guard !finished, let tail = movingEnd else { return nil }
        return CGFloat((tail.presentation() ?? tail).opacity)
    }

    /// The picture right of `x` (global) fades from covering `start` to
    /// `target` (1 whole, 0 gone) over the move's time: the icons under a
    /// live cover stand in place already, so the cover over them is what
    /// fades (#154). Ending at 0 the window ends at `x`, as `clip(toMaxX:)`
    /// leaves it, and the clicks and the twin go at once (what shows is the
    /// bar's from the first frame). An end already moving goes on from where
    /// it is, in a time cut to what is left. Returns that time, 0 for a cut.
    @discardableResult
    func moveEnd(
        pastX x: CGFloat, from start: CGFloat? = nil, to target: CGFloat,
        as move: AnimationRecipe.Move, curve: CAMediaTimingFunction
    ) -> CFTimeInterval {
        guard !finished else { return 0 }
        let from = start ?? tailCover ?? (1 - target)
        let frame = window.frame
        let whole: CFTimeInterval
        switch move {
        case .pop: whole = 0
        case .fade(let d), .slide(_, let d): whole = d
        }
        let scale = max(window.backingScaleFactor, 1)
        let kept = ((x - frame.minX) * scale).rounded() / scale
        let width = frame.width - kept
        let duration = whole * Double(abs(target - from))
        endGeneration += 1
        let generation = endGeneration
        movingEnd = nil
        endRider?.removeFromSuperlayer()
        endRider = nil
        guard duration > 0.02, kept > 0, width > 0.5, let picture = imageView.layer else {
            endSettled(generation, at: x, cut: target == 0, mask: imageView.layer?.mask)
            return 0
        }
        if target == 0 { endClicks(at: x) }
        let mask = CALayer(), stays = CALayer(), tail = CALayer()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            self?.endSettled(generation, at: x, cut: target == 0, mask: mask)
        }
        mask.frame = picture.bounds
        stays.backgroundColor = CGColor(gray: 0, alpha: 1)
        stays.frame = CGRect(x: 0, y: 0, width: kept, height: frame.height)
        tail.backgroundColor = CGColor(gray: 0, alpha: 1)
        tail.frame = CGRect(x: kept, y: 0, width: width, height: frame.height)
        mask.addSublayer(stays)
        mask.addSublayer(tail)
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = target
        anim.duration = duration
        anim.timingFunction = curve
        tail.add(anim, forKey: "pelmetEnd")
        tail.opacity = Float(target)
        picture.mask = mask
        CATransaction.commit()
        movingEnd = tail
        return duration
    }

    /// The clicks and the twin end at `x` now, ahead of the window: what a
    /// move uncovers is the bar's from its first frame.
    private func endClicks(at x: CGFloat) {
        var short = window.frame
        guard x < short.maxX, x > short.minX else { return }
        short.size.width = x - short.minX
        catcher?.setFrame(short, display: false)
        twin?.setFrame(short, display: false)
        if twin != nil {
            twinCovers = false
            syncTwin()
            scheduleTwinShape()
        }
    }

    /// The window ends at `x` once the picture moving over the stretch past
    /// it has arrived, `delay` from now: `layer` is that picture (the icons
    /// under a live cover, sliding out from behind the «), and it goes with
    /// the stretch. The cover stays whole beneath it until then, so the
    /// icons are seen once, in the picture, and the real ones take over in
    /// place.
    func clip(toMaxX x: CGFloat, after delay: CFTimeInterval, removing layer: CALayer) {
        guard !finished else { layer.removeFromSuperlayer(); return }
        endGeneration += 1
        let generation = endGeneration
        movingEnd = nil
        dropEndMask(imageView.layer?.mask, after: 0)
        endRider?.removeFromSuperlayer()
        endRider = layer
        endClicks(at: x)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.endGeneration, !self.finished else { return }
            self.endRider = nil
            self.clip(toMaxX: x)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.endMaskLinger) { layer.removeFromSuperlayer() }
        }
    }

    /// A layer over the picture and under everything else on it (the pills'
    /// mirrors), in the picture's own coordinates.
    func insertLayer(_ layer: CALayer) {
        guard let root = window.contentView?.layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let picture = imageView.layer, picture.superlayer === root {
            root.insertSublayer(layer, above: picture)
        } else {
            root.insertSublayer(layer, at: 0)
        }
        CATransaction.commit()
    }

    /// The end has arrived: the window takes its frame, then the mask goes.
    private func endSettled(_ generation: Int, at x: CGFloat, cut: Bool, mask: CALayer?) {
        guard generation == endGeneration, !finished else { return }
        movingEnd = nil
        if cut { clip(toMaxX: x) }
        dropEndMask(mask, after: cut ? Self.endMaskLinger : 0)
    }

    private func dropEndMask(_ mask: CALayer?, after delay: TimeInterval) {
        guard let mask else { return }
        let drop = { [weak self] in
            guard let self, self.movingEnd == nil, let picture = self.imageView.layer, picture.mask === mask else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            picture.mask = nil
            CATransaction.commit()
        }
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: drop) } else { drop() }
    }

    /// Directly below another cover: the one above stays what is seen while
    /// this one is already up beneath it (a hand-over with no gap).
    func order(beneath other: ConcealGhostOverlay) {
        guard !finished else { return }
        window.order(.below, relativeTo: other.windowNumber)
        catcher?.order(.above, relativeTo: window.windowNumber)
        syncTwin()
    }
    var windowFrame: NSRect { window.frame }

    /// Every click on the picture goes to `hook` (global Cocoa point).
    func setClickHook(_ hook: ((NSPoint, NSEvent) -> Void)?) {
        catcher?.clickHook = hook
    }

    /// A layer over the picture, in the picture's own coordinates.
    func addLayer(_ layer: CALayer) {
        guard let root = window.contentView?.layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.addSublayer(layer)
        CATransaction.commit()
    }

    /// Out of the way (the real bar shows) or back over it, no animation.
    func setShown(_ shown: Bool) {
        guard !finished else { return }
        if !shown {
            window.orderOut(nil)
            catcher?.orderOut(nil)
            twin?.alphaValue = 0
            return
        }
        orderBelowForeign()
        // The watch stops when no held bar is on screen (this one was the
        // last): back, it is watched again, Show Desktop included.
        if twin != nil, Self.missionWatch == nil { Self.watchMissionControl(every: Self.watchRest) }
    }

    /// The live cover's rule: directly below every foreign surface over its
    /// strip (Sconce's notch glass and the like), found fresh each time (their
    /// window numbers change when they redraw), the lowest of them when there
    /// are several. Nothing foreign over the strip: in front. Returns the
    /// surface it went below.
    @discardableResult
    func orderBelowForeign() -> (owner: String, id: CGWindowID)? {
        guard !finished else { return nil }
        let f = window.frame
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        let cg = CGRect(x: f.minX, y: primaryMaxY - f.maxY, width: f.width, height: f.height)
        let foreign = Self.foreignBandWindows(intersecting: cg, bandHeight: f.height)
        defer {
            catcher?.order(.above, relativeTo: window.windowNumber)
            syncTwin()
        }
        if let lowest = foreign.last {
            beneathID = lowest.id
            window.order(.below, relativeTo: Int(lowest.id))
            return lowest
        }
        beneathID = nil
        window.orderFrontRegardless()
        return nil
    }

    /// Every cover alive (the live mirror's, a reveal's strip, a held bar, a
    /// finished picture), weakly: the live-mode rule keeps all of them below
    /// the foreign surfaces, whoever made them.
    private static let registry = NSHashTable<ConcealGhostOverlay>.weakObjects()
    /// `everyCoverPassesClicks` is holding: a cover made now starts passing.
    private static var everyCoverPassing = false
    static func register(_ overlay: ConcealGhostOverlay) { registry.add(overlay); onNewCover?() }
    /// Told whenever a cover is made: the live mirror checks the order at
    /// once and again shortly after, not at its next idle tick.
    static var onNewCover: (() -> Void)?
    /// A held cover left the screen or came back without Dimble's doing:
    /// Mission Control, a Space, a full-screen app.
    static var onCoverLeft: (() -> Void)?
    static var coverCount: Int { registry.allObjects.filter { !$0.finished }.count }
    /// One cover over another: a transition is on. A cover on each display is
    /// none, though counted as one it had the window list read 20 times a
    /// second for as long as live mode ran, 6% of a core (2026-12-26).
    static var coversStack: Bool { stacked(registry.allObjects.filter { !$0.finished }.map(\.window.frame)) }
    nonisolated static func stacked(_ frames: [CGRect]) -> Bool {
        frames.indices.contains { i in
            frames[(i + 1)...].contains { let over = $0.intersection(frames[i]); return over.width > 1 && over.height > 1 }
        }
    }

    /// Puts every cover that sits above a foreign surface back below it;
    /// says which it moved.
    static func keepBelowForeign(maxAge: TimeInterval = 0) -> [String] {
        let covers = registry.allObjects.filter { !$0.finished }
        guard !covers.isEmpty, let list = onScreenWindows(maxAge: maxAge) else { return [] }
        var moved: [String] = []
        for cover in covers {
            guard let above = cover.foreignBelowMe(in: list) else { continue }
            let now = cover.orderBelowForeign()
            moved.append("#\(cover.id) was above \(above.owner) \(above.id), now below \(now.map { "\($0.owner) \($0.id)" } ?? "?")")
        }
        return moved
    }

    /// A foreign surface over the strip that has slipped below this cover
    /// (a click on the cover orders it in front of its level), by the
    /// window server's front-to-back `list`.
    func foreignBelowMe(in list: [[String: Any]]) -> (owner: String, id: CGWindowID)? {
        guard window.isVisible, !finished else { return nil }
        let f = window.frame
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        let cg = CGRect(x: f.minX, y: primaryMaxY - f.maxY, width: f.width, height: f.height)
        let foreign = Self.foreignBandWindows(intersecting: cg, bandHeight: f.height, in: list)
        guard !foreign.isEmpty else { return nil }
        func index(_ id: CGWindowID) -> Int? {
            list.firstIndex { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
        }
        guard let picture = index(CGWindowID(window.windowNumber)) else { return nil }
        // A click leaves the catcher up there, over what should get the next one.
        let mine = catcher.flatMap { index(CGWindowID($0.windowNumber)) }.map { min($0, picture) } ?? picture
        return foreign.first { (index($0.id) ?? -1) > mine }
    }

    // MARK: Mission Control

    /// On its way out of Mission Control the window server brings the bar
    /// back at once but fades a transient window in over ~280 ms: every
    /// icon a held bar hides showed through it for ~150 ms (measured
    /// 2026-10-28). Each held bar has a stationary twin of its picture,
    /// invisible (a stationary window is what stayed over the Spaces bar),
    /// that goes opaque the moment the held bar is listed on screen again
    /// (the bar's first frame, measured) and clears once the fade is done.
    /// On the way in (Mission Control, App Exposé) the held bar is cut
    /// ~40 ms after their first frame while the bar fades out over the next
    /// ~250 ms, the icons at full contrast for ~120 ms, and nothing tells
    /// the app sooner than the held bar's own listing, ~300 ms in (measured
    /// 2026-10-31). So a twin cut to the icons stays opaque beneath its held
    /// bar all along, unseen, covers that fade, and clears once the held bar
    /// is off screen: by then the bar is gone, and what is left over the
    /// Spaces bar is the picture's own few pixels.
    /// Looked at every 100 ms while held bars are up, every 8 ms while one
    /// is away. With no input for `inputRest` (Mission Control opens and
    /// closes from input) every second and 100 ms, and for input every
    /// 300 ms: a wakeup costs more than the look, and this watch was half of
    /// live mode's CPU and all of Dimble's at rest (2026-12-26). `wakeWatch`
    /// ends the rest at once: the window server tells a held bar it left or
    /// came back as soon as the list does.
    private static var missionWatch: Timer?
    private static var watchEvery: TimeInterval = 0
    static let inputRest: TimeInterval = 3
    private static let watchIdle: TimeInterval = 0.3
    private static var restLookedAt = Date.distantPast
    private static var occlusionWatch: NSObjectProtocol?
    private static var awayHeld: Set<Int> = []
    private static let watchRest: TimeInterval = 0.1
    private static let watchAway: TimeInterval = 0.008
    private static let twinHold: TimeInterval = 0.4
    /// Show Desktop opened or closed while a held bar is up. Every window
    /// slides away, macOS shades the bar differently while it lasts, and
    /// nothing says so: no notification, and a trackpad gesture or a bare F11 is no
    /// signal `BackdropWatch` hears. The held picture stood out as a
    /// rectangle until the next click (#204). WindowManager shows this
    /// window for as long as it lasts (measured 2026-12-12), looked for on
    /// the watch below.
    private static let showDesktopShade = "ShowDesktopOverlay"
    static var showDesktopChanged: (() -> Void)?
    private static var showDesktopUp = false
    private static var showDesktopLookedAt = Date.distantPast
    /// A look reads the whole window list (~0.4 ms), the watch one window.
    private static let showDesktopLook: TimeInterval = 0.3
    /// After the held bar goes up: the icons it hides are out by then
    /// (a reveal's slide is 320 ms), and the hold's own capture still has
    /// the capture indicator lit.
    private static let twinShapeDelay: TimeInterval = 1.0
    /// Whether a twin films the bar for a cut now (`shapeTwin`): while a
    /// picture keeps the capture indicator lit, and for a twin that filmed
    /// before, not within `twinRefilmGap` of that film. Each film lights the
    /// indicator again and the bar shifts 3pt as it goes out, which the
    /// agent watch reads as icons that moved: with the hold reckoned from
    /// the twin's own film, it filmed again every 2 s for up to 70 s,
    /// WindowServer +26 s a minute (2026-12-06). Between films the cut
    /// follows the icons (`fillIcons`).
    static func twinFilms(recut: Bool, lastCapture: Date?, lastFilm: Date?, now: Date) -> Bool {
        let lit = lastCapture.map { now.timeIntervalSince($0) < AppTiming.captureIndicatorHold } ?? false
        guard recut, let lastFilm else { return lit }
        return lit && now.timeIntervalSince(lastFilm) >= twinRefilmGap
    }
    /// Past the indicator's ~3 s and the agent watch's 2 s read gap, twice
    /// over: no film's own light lasts to the next.
    static let twinRefilmGap: TimeInterval = 10
    /// Pixels kept around each glyph's ink.
    private static let twinSpread = 2
    /// MenuBarAgent tells AX when an item comes or goes (`AXLayoutChanged`,
    /// `AXUIElementDestroyed` on its app element; not when one changes
    /// width; measured on 27.2, 2026-10-31). A new item lands at the bar's
    /// left end, under a held bar, and one that leaves moves every icon
    /// left of it: either way a twin's cut stops matching, and in live mode
    /// nothing else reads the bar to say so. Watched while held bars are up.
    private static var agentWatch: (observer: AXObserver, pid: pid_t)?
    /// The observer asked for AXUIElementDestroyed.
    private static var destroyedAsked: AXObserver?
    private static var agentReadPending = false
    private static var agentReadAt = Date.distantPast
    /// For the bar to settle before it is read.
    private static let agentSettle: TimeInterval = 0.5
    /// Between two reads (a walk, plus a converge when the items changed):
    /// a pill that kept the agent busy costs one every 2 s at most.
    private static let agentReadGap: TimeInterval = 2

    private static func makeTwin(of shot: CGImage, frame: NSRect) -> NSWindow {
        let twin = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        twin.hidesOnDeactivate = false
        twin.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        twin.animationBehavior = .none
        twin.isOpaque = false
        twin.backgroundColor = .clear
        twin.level = .statusBar
        twin.hasShadow = false
        twin.ignoresMouseEvents = true
        twin.alphaValue = 0
        let view = NSImageView(image: NSImage(cgImage: shot, size: frame.size))
        view.frame = NSRect(origin: .zero, size: frame.size)
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.addSubview(view)
        twin.contentView = root
        return twin
    }

    private func dropTwin() {
        catcher?.orderOut(nil)
        catcher = nil
        twin?.orderOut(nil)
        twin = nil
        twinPicture = nil
    }

    /// Where the bar's icons stand now (AppState: the «'s window and every
    /// item's AX frame). A twin cut to the icons only serves while they
    /// stand where they stood at the cut.
    static var iconFrames: (() -> [CGRect])?
    /// Reads the bar afresh, and `iconFrames` with it (AppState: a walk).
    static var refreshIconFrames: (() async -> Void)?

    /// A frame's left edge and width, in half points.
    static func layoutKey(_ frame: CGRect) -> Int {
        Int((frame.minX * 2).rounded()) * 10_000 + Int((frame.width * 2).rounded())
    }
    private static func iconLayout() -> [Int]? {
        iconFrames.map { $0().map(layoutKey).sorted() }
    }

    /// The latest call wins: a cut waits out the icons settling.
    private func scheduleTwinShape() {
        twinShapeGeneration += 1
        let generation = twinShapeGeneration
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.twinShapeDelay))
            guard let self, generation == twinShapeGeneration else { return }
            // The cut's stamp from the bar as it stands, not the snapshot
            // from before live mode let the hidden icons back.
            await Self.refreshIconFrames?()
            await shapeTwin()
        }
    }

    private func setTwinPicture(_ image: CGImage) {
        guard let twin, let picture = twinPicture else { return }
        let scale = window.backingScaleFactor
        let size = NSSize(width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale)
        (twin.contentView?.subviews.first as? NSImageView)?.image = NSImage(cgImage: image, size: size)
    }

    /// Cuts the twin down to the icons the held bar hides, plus a couple of
    /// pixels. Whole, it snapped opaque over the Spaces bar still sliding
    /// out of the band at a Mission Control close: with many Desktops their
    /// names showed cut off at the cover's edge for ~120 ms, a block on a
    /// light wallpaper (#108, 2026-10-30). The icons are WindowServer's
    /// Menubar window filmed alone, glyphs on clear. It films empty while
    /// Mission Control is up, so this runs once the held bar has settled.
    /// Only while the capture indicator is already lit: a capture that
    /// lights it shifts the bar 3pt, which re-holds, which would capture
    /// again. Nor again soon after its own film, whose light this would
    /// take for another picture's (`twinFilms`). A miss keeps the twin
    /// whole, or keeps its cut, following the icons (`fillIcons`).
    private func shapeTwin() async {
        guard twin != nil, !finished, let picture = twinPicture, !Self.listedOnScreen([self]).isEmpty else { return }
        let layout = Self.iconLayout()
        let films = Self.twinFilms(recut: twinFilmedAt != nil, lastCapture: Self.lastCaptureAt, lastFilm: twinFilmedAt, now: Date())
        // The icons moved since the cut: with no new picture to be had the
        // cut follows them, with one it stays until the new one lands.
        if twinLayout != nil, twinLayout != layout, !films { fillIcons() }
        if twinLayout != nil, twinLayout == layout {
            // Cut right (a clip that moved no icon, or a cut that followed).
            twinCovers = true
            syncTwin()
            return
        }
        func miss(_ why: String) {
            PelmetLog.log("ghost: held bar #\(id) twin \(twinLayout != nil ? "keeps its cut" : "stays whole") — \(why)")
            guard twinLayout != nil else { return }
            fillIcons()
            twinCovers = twinLayout != nil
            syncTwin()
        }
        guard films else {
            let since = twinFilmedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            return miss(Self.captureIndicatorLit ? "it filmed the bar \(since)s ago" : "the capture indicator is out")
        }
        guard let glyphs = await Self.barGlyphs(in: window.frame, scale: window.backingScaleFactor) else {
            return miss("no picture of the bar's icons")
        }
        twinFilmedAt = Date()
        guard twin != nil, !finished, twinPicture === picture else { return }
        guard let layout, let frames = Self.iconFrames?(), Self.iconLayout() == layout else {
            return miss("the icons moved while they were filmed")
        }
        guard let shaped = Self.iconShaped(picture, glyphs: glyphs, spread: Self.twinSpread) else {
            return miss("no icons under it")
        }
        setTwinPicture(shaped.image)
        twinLayout = layout
        twinCut = (glyphs, frames)
        twinCovers = true
        syncTwin()
        PelmetLog.log("ghost: held bar #\(id) twin cut to its icons (\(Int(shaped.share * 100))% of the picture), under it from now on")
    }

    private func wholeTwin() {
        guard let picture = twinPicture else { return }
        setTwinPicture(picture)
        twinLayout = nil
        twinCut = nil
        twinCovers = false
        syncTwin()
    }

    /// Keeps a cut twin over the icons when an item came, went or moved
    /// since the cut: cut afresh when `twinFilms` lets it, the cut
    /// following them otherwise (`shapeTwin`).
    private func followIcons() async {
        guard twinLayout != nil, !finished, Self.iconLayout() != twinLayout else { return }
        await shapeTwin()
    }

    /// The cut kept over icons that came or moved, with no new picture (one
    /// would light the capture indicator), from the glyphs filmed at the
    /// cut: an icon that moved with the rest of the run (the shift most of
    /// them share, same width) gets its ink copied to where it stands now,
    /// any other new frame is filled across the rows the glyphs' ink spans.
    /// Old ink stays: a frame missing from a walk is no proof its icon left
    /// (Dimble's own « drops out of some walks and was cleared while still
    /// drawn), and what stays is bar, unseen under the held bar. Whole when
    /// that cannot serve.
    private func fillIcons() {
        guard twinLayout != nil, !finished, let cut = twinCut, let picture = twinPicture,
              let frames = Self.iconFrames?(), let layout = Self.iconLayout(), layout != twinLayout else { return }
        // The walk's frames are the main display's: another display's bar
        // has the same icons from its right edge.
        let primary = NSScreen.screens.first?.frame.maxX ?? 0
        let shift = (window.screen?.frame.maxX ?? primary) - primary
        let scale = window.backingScaleFactor, left = window.frame.minX
        let plan = Self.followPlan(cut: cut.frames, now: frames, scale: scale) { frame in
            let lo = max(0, Int(((frame.minX + shift - left) * scale).rounded(.down)))
            let hi = min(picture.width, Int(((frame.maxX + shift - left) * scale).rounded(.up)))
            return lo..<max(lo, hi)
        }
        guard let shaped = Self.iconShaped(picture, glyphs: cut.glyphs, spread: Self.twinSpread,
                                           moving: plan.moves, filling: plan.fills) else {
            wholeTwin()
            PelmetLog.log("ghost: held bar #\(id) twin whole — the icons moved past what its cut can follow")
            return
        }
        setTwinPicture(shaped.image)
        twinLayout = layout
        PelmetLog.log("ghost: held bar #\(id) twin follows the icons — since the cut \(plan.moves.count) moved, \(plan.fills.count) new, \(plan.gone) gone (\(Int(shaped.share * 100))% of the picture)")
    }

    /// What `fillIcons` does to the cut's glyphs, display-free: `columns`
    /// places a frame in the picture. A frame the cut did not see moves the
    /// ink of one it saw when they share a width and the shift two or more
    /// such pairs agree on (one pair is as likely another icon, whose ink
    /// would not fit); any other is filled. `gone`: frames the cut saw that
    /// are neither here nor moved.
    static func followPlan(cut: [CGRect], now frames: [CGRect], scale: CGFloat, columns: (CGRect) -> Range<Int>)
        -> (moves: [(columns: Range<Int>, by: Int)], fills: [Range<Int>], gone: Int) {
        func half(_ v: CGFloat) -> Int { Int((v * 2).rounded()) }
        let before = Set(cut.map(layoutKey)), now = Set(frames.map(layoutKey))
        let gone = cut.filter { !now.contains(layoutKey($0)) }
        let new = frames.filter { !before.contains(layoutKey($0)) }
        let shifts = new.flatMap { frame in
            gone.filter { half($0.width) == half(frame.width) }.map { half(frame.minX) - half($0.minX) }
        }
        let dx = Dictionary(grouping: shifts, by: { $0 }).max { $0.value.count < $1.value.count }
            .flatMap { $0.value.count >= 2 ? $0.key : nil }
        var moves: [(columns: Range<Int>, by: Int)] = [], fills: [Range<Int>] = []
        for frame in new {
            if let dx, let from = gone.first(where: { half($0.width) == half(frame.width) && half(frame.minX) - half($0.minX) == dx }) {
                moves.append((columns(from), Int((CGFloat(dx) / 2 * scale).rounded())))
            } else {
                fills.append(columns(frame))
            }
        }
        return (moves, fills, gone.count - moves.count)
    }

    /// The twin directly below its held bar: opaque while it is cut to the
    /// icons and the held bar is on screen, clear otherwise. Whole, it would
    /// sit over the Spaces bar as a block.
    private func syncTwin() {
        guard let twin, !finished else { return }
        let covers = twinCovers && window.isVisible && !Self.awayHeld.contains(id)
        if covers { twin.order(.below, relativeTo: window.windowNumber) }
        twin.alphaValue = covers ? 1 : 0
    }

    /// WindowServer's Menubar window over `frame` (global Cocoa points),
    /// filmed alone: the bar's glyphs on clear, whatever covers them.
    static func barGlyphs(in frame: NSRect, scale: CGFloat) async -> CGImage? {
        guard let content = try? await ScreenCaptures.windows() else { return nil }
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        let cg = CGRect(x: frame.minX, y: primaryMaxY - frame.maxY, width: frame.width, height: frame.height)
        guard let bar = content.windows.first(where: { isSystemBar($0) && $0.frame.intersects(cg) }) else { return nil }
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: cg.minX - bar.frame.minX, y: cg.minY - bar.frame.minY, width: cg.width, height: cg.height)
        config.width = Int((cg.width * scale).rounded())
        config.height = Int((cg.height * scale).rounded())
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = false
        let image = await captureFrame(filter: SCContentFilter(desktopIndependentWindow: bar), configuration: config)
        if image != nil { lastCaptureAt = Date() }
        return image
    }

    /// `picture` kept only where `glyphs` has ink, spread `spread` px each
    /// way, clear elsewhere, and the share of it kept. Drawn in the
    /// picture's own colour space, so what is kept matches the held bar
    /// pixel for pixel. Nil with no ink, or with ink over most of it (not
    /// a bar of icons).
    static func iconShaped(
        _ picture: CGImage, glyphs: CGImage, spread: Int,
        moving moves: [(columns: Range<Int>, by: Int)] = [], filling columns: [Range<Int>] = []
    ) -> (image: CGImage, share: Double)? {
        let w = picture.width, h = picture.height
        guard let ink = rgba(glyphs, width: w, height: h),
              let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: picture.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = ctx.data
        else { return nil }
        ctx.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Pixel columns (`fillIcons`): their ink copied `by` px over, or
        // inked across the rows the glyphs' own ink spans.
        if !(moves.isEmpty && columns.isEmpty) {
            var source = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                let row = ink.pointer + y * ink.stride
                for x in 0..<w { source[y * w + x] = row[x * 4 + 3] }
            }
            for y in 0..<h {
                let row = ink.pointer + y * ink.stride
                for move in moves {
                    for x in move.columns where (0..<w).contains(x + move.by) {
                        row[(x + move.by) * 4 + 3] = max(row[(x + move.by) * 4 + 3], source[y * w + x])
                    }
                }
            }
            let rows = (0..<h).filter { y in (0..<w).contains { source[y * w + $0] > 8 } }
            if let top = rows.first, let bottom = rows.last {
                for y in top...bottom {
                    let row = ink.pointer + y * ink.stride
                    for x in columns.joined() { row[x * 4 + 3] = 255 }
                }
            }
        }
        // A square max filter, rows then columns.
        var wide = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = ink.pointer + y * ink.stride
            for x in 0..<w where row[x * 4 + 3] > 8 {
                for dx in max(0, x - spread)...min(w - 1, x + spread) { wide[y * w + dx] = true }
            }
        }
        var keep = wide
        for y in 0..<h {
            for x in 0..<w where wide[y * w + x] {
                for dy in max(0, y - spread)...min(h - 1, y + spread) { keep[dy * w + x] = true }
            }
        }
        let px = data.assumingMemoryBound(to: UInt8.self)
        var kept = 0
        for i in 0..<(w * h) {
            if keep[i] { kept += 1 } else { (px + i * 4).update(repeating: 0, count: 4) }
        }
        let share = Double(kept) / Double(w * h)
        guard kept > 0, share < 0.6, let image = ctx.makeImage() else { return nil }
        return (image: image, share: share)
    }

    private static func watchMissionControl(every interval: TimeInterval) {
        missionWatch?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { checkHeldBars(interval) }
        }
        // macOS runs it with other timers: fewer wakeups.
        if interval == watchIdle { timer.tolerance = 0.05 }
        watchEvery = interval
        RunLoop.main.add(timer, forMode: .common)
        missionWatch = timer
        if occlusionWatch == nil {
            occlusionWatch = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { note in
                let window = (note.object as? NSWindow).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    if registry.allObjects.contains(where: { $0.twin != nil && ObjectIdentifier($0.window) == window }) { wakeWatch(); onCoverLeft?() }
                }
            }
        }
        watchAgent()
    }

    private static func watchAgent() {
        guard agentWatch == nil else {
            hearDestroyed()
            return
        }
        guard let agent = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == PelmetBundle.agentID })
        else { return }
        var observer: AXObserver?
        let made = AXObserverCreate(agent.processIdentifier, { _, element, _, _ in
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            MainActor.assumeIsolated { ConcealGhostOverlay.agentChanged(pid: pid) }
        }, &observer)
        guard made == .success, let observer else { return }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard AXObserverAddNotification(observer, app, kAXLayoutChangedNotification as CFString, nil) == .success else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        agentWatch = (observer, agent.processIdentifier)
        // Each notification has HIServices run a block of its own for every
        // app in the bar: two at once took ~500 of the 512 threads a process
        // may have, and a main thread needing one right then never got it
        // (Dimble hung, 2026-11-24 12:57). So one at a time, and the observer
        // stays for as long as this agent runs.
        hearDestroyed()
    }

    /// The second notification, 3s after the first: the new cover's twin
    /// reads the bar 1s in. A busy agent can refuse it, and the next cover
    /// put up while none is asks again.
    private static func hearDestroyed() {
        guard let watch = agentWatch, destroyedAsked !== watch.observer else { return }
        destroyedAsked = watch.observer
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard agentWatch?.observer === watch.observer else { return }
            let app = AXUIElementCreateApplication(watch.pid)
            let heard = AXObserverAddNotification(watch.observer, app, kAXUIElementDestroyedNotification as CFString, nil)
            guard heard != .success, heard != .notificationAlreadyRegistered else { return }
            destroyedAsked = nil
            PelmetLog.log("ghost: agent watch refused a notification (AXError \(heard.rawValue))")
        }
    }

    private static func unwatchAgent() {
        guard let agentWatch else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(agentWatch.observer), .defaultMode)
        self.agentWatch = nil
    }

    /// Reads the bar afresh once it has settled, and lets every cut twin
    /// follow its icons. One read covers every change before it.
    private static func agentChanged(pid: pid_t) {
        // The observer hears other apps' elements too.
        guard pid == agentWatch?.pid, !agentReadPending else { return }
        agentReadPending = true
        let wait = max(agentSettle, agentReadGap - Date().timeIntervalSince(agentReadAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            agentReadPending = false
            guard registry.allObjects.contains(where: { $0.twinLayout != nil && !$0.finished }) else { return }
            agentReadAt = Date()
            Task {
                await refreshIconFrames?()
                for cover in registry.allObjects { await cover.followIcons() }
            }
        }
    }

    private static func checkHeldBars(_ interval: TimeInterval, woken: Bool = false) {
        let nobody = LiveMirror.secondsSinceInput() >= inputRest
        if nobody, !woken, interval == watchIdle, Date().timeIntervalSince(restLookedAt) < 0.95 { return }
        restLookedAt = Date()
        let held = registry.allObjects.filter { $0.twin != nil && !$0.finished && $0.window.isVisible }
        guard !held.isEmpty else {
            missionWatch?.invalidate()
            missionWatch = nil
            awayHeld = []
            showDesktopUp = false
            return
        }
        lookForShowDesktop(nobody: nobody)
        // MenuBarAgent restarted: watch the new one.
        if let watch = agentWatch, kill(watch.pid, 0) != 0, errno == ESRCH {
            unwatchAgent()
            watchAgent()
        }
        awayHeld.formIntersection(held.map(\.id))
        let listed = listedOnScreen(held)
        for cover in held {
            if !listed.contains(cover.id) {
                if awayHeld.insert(cover.id).inserted {
                    let covered = cover.twinCovers
                    cover.twin?.alphaValue = 0
                    PelmetLog.log("ghost: held bar #\(cover.id) off screen (Mission Control or the like)\(covered ? " — its twin covered the bar's fade, now clear" : "")")
                }
            } else if awayHeld.remove(cover.id) != nil {
                cover.showTwin()
            }
        }
        let want = nobody ? (awayHeld.isEmpty ? watchIdle : watchRest) : (awayHeld.isEmpty ? watchRest : watchAway)
        if want != interval { watchMissionControl(every: want) }
    }

    /// Something says the held bars may be about to leave: they are looked
    /// at now, and at the usual pace from here.
    static func wakeWatch() {
        guard missionWatch != nil, watchEvery != watchAway else { return }
        checkHeldBars(watchEvery, woken: true)
        if missionWatch != nil, watchEvery == watchIdle { watchMissionControl(every: watchRest) }
    }

    private static func lookForShowDesktop(nobody: Bool) {
        guard Date().timeIntervalSince(showDesktopLookedAt) >= (nobody ? inputRest : showDesktopLook) else { return }
        showDesktopLookedAt = Date()
        // Live mode reads the same windows for Mission Control.
        let up = LiveMirror.windowManagerShows([showDesktopShade], maxAge: 0.2)
        guard up != showDesktopUp else { return }
        showDesktopUp = up
        PelmetLog.log("ghost: Show Desktop \(up ? "opened" : "closed") under a held bar")
        showDesktopChanged?()
    }

    /// The covers the window server has on screen, asked for in one call.
    private static func listedOnScreen(_ covers: [ConcealGhostOverlay]) -> Set<Int> {
        var numbers = covers.map { UnsafeRawPointer(bitPattern: UInt(CGWindowID($0.window.windowNumber))) }
        guard let ids = CFArrayCreate(nil, &numbers, numbers.count, nil),
              let infos = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return [] }
        let up = Set(infos.compactMap { info -> Int? in
            info[kCGWindowIsOnscreen as String] as? Bool == true ? info[kCGWindowNumber as String] as? Int : nil
        })
        return Set(covers.filter { up.contains($0.window.windowNumber) }.map(\.id))
    }

    private func showTwin() {
        guard let twin, (imageView.layer?.opacity ?? 1) > 0.99 else { return }
        // Icons that moved under a twin cut to them would show beside it.
        let stale = twinLayout != nil && Self.iconLayout() != twinLayout
        if stale { fillIcons() }
        twin.order(.below, relativeTo: window.windowNumber)
        twin.alphaValue = 1
        let kind = twinLayout != nil ? "its twin, cut to the icons," : stale ? "its whole twin (the icons moved past its cut)" : "its whole twin"
        PelmetLog.log("ghost: held bar #\(id) back — \(kind) covers the window server's fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.twinHold) { [weak self] in self?.syncTwin() }
    }

    /// One decrement per overlay, however it ends.
    private func standDown() {
        guard !stoodDown else { return }
        stoodDown = true
        if countsAsStrip { Self.activeStripCount -= 1 }
        for token in moveWatch { NotificationCenter.default.removeObserver(token) }
        moveWatch = []
    }

    /// macOS moves a cover's windows down the desktop when the displays
    /// change. 80-900 ms after a dock, an undock or a wake, every cover, twin
    /// and catcher jumped at once (the built-in's from y 0 to y 832, every
    /// time) and stayed there until live mode took it down: a picture of the
    /// bar in the middle of the screen for 0.4-2.9 s (Gab, 2026-11-29,
    /// dimble-tools/dockrec). Dimble never moves a cover off its bar, so a
    /// move that does is put back where the window last sat on its own
    /// display's bar, or the cover comes down when that spot is gone.
    private func watchMoves() {
        for w in [window, catcher, twin].compactMap({ $0 }) {
            let spot = Self.globalCG(w.frame)
            if barDisplay == nil { barDisplay = Self.display(underBar: spot) }
            if barDisplay != nil { barSpot[w.windowNumber] = spot }
            moveWatch.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: w, queue: nil
            ) { [weak self, weak w] _ in
                MainActor.assumeIsolated {
                    guard let self, let w else { return }
                    self.moved(w)
                }
            })
        }
        Self.watchScreens()
    }

    /// A move the window server makes that AppKit hears late, or never,
    /// posts no `didMoveNotification` in time: after a display change every
    /// cover is also checked where the server has it, at once and while
    /// the burst settles (the jumps came 80-900 ms after the change).
    private static var screensWatch: NSObjectProtocol?
    private static func watchScreens() {
        guard screensWatch == nil else { return }
        screensWatch = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                for delay in [0, 0.15, 0.5, 1, 2] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        MainActor.assumeIsolated {
                            for cover in registry.allObjects where !cover.stoodDown { cover.checkServer() }
                        }
                    }
                }
            }
        }
    }

    /// Off its bar where the server has it: down. Not put back — AppKit may
    /// still hold the frame on the bar, and a `setFrame` to it is a no-op.
    private func checkServer() {
        guard let barDisplay else { return }
        for w in [window, catcher, twin].compactMap({ $0 }) {
            guard let server = Self.serverFrame(of: w) else { continue }
            if Self.display(underBar: server) == barDisplay {
                barSpot[w.windowNumber] = server
                continue
            }
            let part = w === window ? "picture" : w === twin ? "twin" : "catcher"
            let app = Self.globalCG(w.frame)
            PelmetLog.log("ghost: #\(id) \(part) at \(Int(server.minX)),\(Int(server.minY)) in the server (AppKit \(Int(app.minX)),\(Int(app.minY))) after the display change, off its bar — the cover comes down")
            takeDown()
            return
        }
    }

    private func takeDown() {
        if finished {
            window.orderOut(nil)
            dropTwin()
        } else {
            dismiss()
        }
    }

    /// AppKit's frame, not the window server's: a move AppKit makes (an AX
    /// request, its own re-placing) posts this before the server has it,
    /// and the server's old frame read as still on the bar (2026-11-29,
    /// `dockrec/nudge`: three windows moved 832pt down, not one line).
    private func moved(_ w: NSWindow) {
        guard !puttingBack, !stoodDown, let barDisplay else { return }
        let now = Self.globalCG(w.frame)
        let part = w === window ? "picture" : w === twin ? "twin" : "catcher"
        let to = "\(Int(now.minX)),\(Int(now.minY))"
        let server = Self.serverFrame(of: w).map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "none"
        let display = Self.display(underBar: now)
        if display != nil, display == barDisplay {
            barSpot[w.windowNumber] = now
            PelmetLog.log("ghost: #\(id) \(part) moved to \(to) (server \(server)), still on its bar")
            return
        }
        if Date().timeIntervalSince(Self.lastMoveStack) > 5 {
            Self.lastMoveStack = Date()
            // "3  AppKit  0x… -[NSWindow _setFrame:…] + 120": the module and
            // the symbol, which an ObjC one splits on its space. Dimble's own
            // frames are stripped and the notification's are noise: what is
            // left names the system code that moved it.
            let skip: Set<String> = ["Dimble", "CoreFoundation", "Foundation", "libswiftCore.dylib", "libswift_Concurrency.dylib"]
            let stack = Thread.callStackSymbols.compactMap { line -> String? in
                let p = line.split(separator: " ")
                guard p.count > 3, !skip.contains(String(p[1])) else { return nil }
                return "\(p[1]) " + p[3...].prefix { $0 != "+" }.joined(separator: " ")
            }.prefix(8)
            PelmetLog.log("ghost: cover moved by \(stack.joined(separator: " < "))")
        }
        if let was = barSpot[w.windowNumber], Self.display(underBar: was) == barDisplay {
            puttingBack = true
            w.setFrame(Self.globalCG(was), display: false)
            puttingBack = false
            if Self.display(underBar: Self.globalCG(w.frame)) == barDisplay {
                PelmetLog.log("ghost: #\(id) \(part) moved by macOS to \(to) (server \(server)), put back at \(Int(was.minX)),\(Int(was.minY))")
                return
            }
        }
        PelmetLog.log("ghost: #\(id) \(part) moved by macOS to \(to) (server \(server)), off its bar — the cover comes down")
        takeDown()
    }

    /// Cocoa global ↔ CG global (top-left origin on the primary display):
    /// the same flip both ways.
    private static func globalCG(_ r: CGRect) -> CGRect {
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: r.minX, y: primaryMaxY - r.maxY, width: r.width, height: r.height)
    }

    /// Where the window server has `w`, global CG points.
    private static func serverFrame(of w: NSWindow) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.windowNumber)) as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The display whose bar `frame` (global CG points) sits on: its top on
    /// the display's top edge, its middle over the display.
    private static func display(underBar frame: CGRect) -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { id in
            let b = CGDisplayBounds(id)
            return abs(frame.minY - b.minY) <= 2 && frame.midX >= b.minX && frame.midX < b.maxX
        }
    }

    func addPanelShade() {
        guard !finished, let root = window.contentView?.layer else { return }
        let shade = CAGradientLayer()
        shade.frame = root.bounds
        // Layer space is bottom-up: the darker end is the bar's bottom row.
        shade.colors = [CGColor(gray: 0, alpha: 0.11), CGColor(gray: 0, alpha: 0.035)]
        shade.startPoint = CGPoint(x: 0.5, y: 0); shade.endPoint = CGPoint(x: 0.5, y: 1)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.addSublayer(shade)
        CATransaction.commit()
    }

    /// A wipe from the right that replays Notification Center's own
    /// slide: the root layer takes a mask whose soft left edge (`edge`
    /// points, the panel's blurred leading edge under the glass) sits at
    /// `insets[i]` points in from the display's right edge at frame `i`,
    /// starting `delay` seconds from now. The picture carries the exact
    /// look of the bar under the panel; the mask carries its motion.
    func wipeInFromRight(insets: [CGFloat], frame: CFTimeInterval, delay: CFTimeInterval, edge: CGFloat) {
        guard !finished, insets.count >= 2, let root = window.contentView?.layer,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(window.frame) }) else { return }
        let width = window.frame.width
        let mask = CAGradientLayer()
        mask.frame = CGRect(x: 0, y: 0, width: width * 2 + edge, height: window.frame.height)
        mask.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1)]
        mask.locations = [0, NSNumber(value: Double(min(1, edge / max(mask.frame.width, 1)))), 1]
        mask.startPoint = CGPoint(x: 0, y: 0.5); mask.endPoint = CGPoint(x: 1, y: 0.5)
        // Layer x of the soft edge's left end for a panel edge `inset` in.
        func x(_ inset: CGFloat) -> CGFloat { screen.frame.maxX - inset - window.frame.minX - edge / 2 }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        mask.transform = CATransform3DMakeTranslation(x(insets[0]), 0, 0)
        root.mask = mask
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = insets.map { x($0) }
        anim.calculationMode = .linear
        anim.duration = frame * Double(insets.count - 1)
        anim.beginTime = mask.convertTime(CACurrentMediaTime(), from: nil) + delay
        anim.fillMode = .backwards
        mask.add(anim, forKey: "pelmetWipe")
        mask.transform = CATransform3DMakeTranslation(x(insets[insets.count - 1]), 0, 0)
        CATransaction.commit()
    }

    /// Drop the cover with no animation — the Instant reveal style: whatever
    /// landed beneath simply is, from one frame to the next. Idempotent.
    func dismiss() {
        guard !finished else { return }
        finished = true
        window.orderOut(nil)
        dropTwin()
        standDown()
    }

    /// Ease-out into rest, ease-in away — the agent's own curves.
    func animate(_ move: AnimationRecipe.Move, entering: Bool) {
        guard !finished, let layer = imageView.layer else { return }
        // Slides keep the agent's own curves (ease-out in, ease-in away);
        // fades run symmetric so the whole duration reads as a crossfade.
        let slideCurve: (Float, Float, Float, Float) = entering ? (0.16, 1, 0.3, 1) : (0.55, 0, 0.8, 0.4)
        let fadeCurve: (Float, Float, Float, Float) = (0.42, 0, 0.58, 1)
        let curve = { if case .slide = move { return slideCurve } else { return fadeCurve } }()
        // The start state must be ON the layer before the animation reads
        // its "from" — a picture floated with startHidden may not have had
        // a layer yet when its opacity was zeroed.
        if entering, case .pop = move {} else if entering { layer.opacity = 0 }
        switch move {
        case .pop:
            return
        case .fade(let duration):
            if entering {
                AlphaFade.run(imageView, to: 1, duration: duration, controlPoints: curve)
            } else {
                fadeOut(duration: duration, controlPoints: curve)
            }
        case .slide(let dx, let duration):
            let rest = layer.position.x
            let away = rest + dx
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.fromValue = entering ? away : rest
            slide.toValue = entering ? rest : away
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(controlPoints: curve.0, curve.1, curve.2, curve.3)
            layer.add(slide, forKey: "pelmetSlide")
            layer.position.x = entering ? rest : away
            if entering {
                // Opaque early so the travel itself reads, not just a fade.
                AlphaFade.run(imageView, to: 1, duration: min(duration, 0.14), controlPoints: curve)
            } else {
                fadeOut(duration: duration)
            }
        }
    }

    /// Fade the cover out — ease-in (holds visibility, then accelerates away),
    /// the mirror of the show fade's ease-out. Idempotent. `slide` adds a
    /// drift toward the chevron (the Smooth exit's tuck-away).
    static let dismissDuration: CFTimeInterval = 0.16

    func fadeOut(
        duration: CFTimeInterval = ConcealGhostOverlay.dismissDuration, slide: Bool = false,
        controlPoints: (Float, Float, Float, Float) = (0.55, 0, 0.8, 0.4)
    ) {
        guard !finished else { return }
        finished = true
        // A held bar on its way out is the bar beneath: clicks go through.
        dropTwin()
        if slide, let layer = imageView.layer {
            let shift = min(imageView.bounds.width * 0.5, 80)
            let anim = CABasicAnimation(keyPath: "position.x")
            anim.fromValue = layer.position.x
            anim.toValue = layer.position.x + shift
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.8, 0.4)
            layer.add(anim, forKey: "pelmetSlideOut")
            layer.position.x += shift
        }
        // Strong self: the completion is the count's decrement — a weak
        // capture could leak activeStripCount high and suppress per-item
        // ghosts forever.
        AlphaFade.run(imageView, to: 0, duration: duration, controlPoints: controlPoints) { [window, self] in
            window.orderOut(nil)
            self.standDown()
        }
    }
}

/// Hands the first complete frame to one waiter, copied out of the
/// pixel buffer byte for byte, tagged with the buffer's own colour space
/// (the display profile) so it draws unmanaged, as the still did. Top-level
/// on purpose: nested in the @MainActor overlay it inherited the actor and
/// SCK's callback on the capture queue tripped the isolation check, and
/// the target's MainActor default isolation did the same for a top-level
/// class until `nonisolated`.
nonisolated private final class FirstFrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CGImage?, Never>?
    private var pending: CGImage?
    private var done = false

    func firstImage(timeout: Duration) async -> CGImage? {
        await withCheckedContinuation { cont in
            lock.lock()
            if let pending {
                lock.unlock()
                cont.resume(returning: pending)
                return
            }
            continuation = cont
            lock.unlock()
            Task { try? await Task.sleep(for: timeout); self.finish(nil) }
        }
    }

    private func finish(_ image: CGImage?) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        if let cont = continuation {
            done = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: image)
        } else {
            if pending == nil { pending = image }
            lock.unlock()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sampleBuffer.imageBuffer else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: raw),
           status != .complete, status != .idle {
            return
        }
        finish(Self.cgImage(from: buffer))
    }

    private static func cgImage(from buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let data = Data(bytes: base, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        // The frame is tagged with the display's own profile ("Color LCD");
        // the picture must carry the same tag or AppKit matches it as
        // device/sRGB on the way to the window (+6 red, +4 blue, measured).
        let space = (CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) as! CGColorSpace?)
            ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
