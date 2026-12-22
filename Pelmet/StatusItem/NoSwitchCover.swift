// NoSwitchCover.swift
// macOS 27.4 (#224): with the assertion refused, Dimble hides an icon by
// switching its app off in System Settings › Menu Bar, and macOS gives a
// switch only to an app it tracks. On some Macs the Accessibility indicator
// (AXVisualSupportAgent) has none, and a switch added for an app macOS
// doesn't track is never applied (measured on 27.3 with a stand-in icon,
// 2026-12-20: the write lands, MenuBarAgent hears it, the icon stays).
//
// So while such an icon is meant to be hidden, a picture of the empty bar
// sits over it: the icon is gone, its place stays a blank. The picture is
// the bar without its glyphs (`snapshotSet(bare:)`), taken once and again
// only when what's behind the bar changes: a film lights the capture
// indicator, so never at a reveal. The cover takes clicks, as a held picture
// does, so none reaches the icon it hides; a press from the panel passes
// through it like every other cover.
//
// The main display only: on another display the icon still shows.

import AppKit
import PelmetEngine

@MainActor
final class NoSwitchCover {
    /// The wanted-hidden bundles with no switch (the engine's
    /// `.unswitchable`).
    private(set) var bundles: Set<String> = []
    private var cover: ConcealGhostOverlay.GhostSet?
    private var spans: [ClosedRange<CGFloat>] = []
    private var picture: ConcealGhostOverlay.BarSnapshot?
    private var pictureBackdrop: [Int] = []
    private var pictureScreen: NSRect = .zero
    private var raising: Task<Void, Never>?
    /// What the raise in flight is for: an update asking the same lets it
    /// finish (a second one would film again, a second capture indicator).
    private var raisingFor: (spans: [ClosedRange<CGFloat>], backdrop: [Int])?
    private var outOfSight = false
    private var spaceWatch: NSObjectProtocol?
    private var noPictureSaid = false
    /// Why the picture is filmed again whatever the backdrop reads.
    private var stale: String?

    /// The cover's windows. A picture shown as the bar keeps them in: the
    /// icon under them is not on the bar the user sees.
    var windowNumbers: Set<Int> { Set((cover?.members ?? []).flatMap(\.windowNumbers)) }

    /// Long, and topped up at every update: the cover stays as long as the
    /// icon is meant to be hidden, not for a reveal's length.
    private static let safety: TimeInterval = 3600

    /// The engine's set changed, or the bar was read again (icons move as
    /// others are switched off and on). `items`: the walk's, less the ones
    /// the native « holds (their frames are phantoms, `ApplyPass.primaryFrames`).
    func update(bundles: Set<String>? = nil, items: [ObservedItem]) {
        if let bundles { self.bundles = bundles }
        guard let screen = NSScreen.screens.first else { return clear("no display") }
        let band = Self.bandHeight(of: screen)
        let frames = self.bundles.isEmpty ? [] : items.filter { $0.id.bundleID.map(self.bundles.contains) ?? false }.compactMap(\.frame)
        let want = Self.spans(of: frames, primaryWidth: screen.frame.width, bandHeight: band)
        guard !want.isEmpty else { return clear(self.bundles.isEmpty ? "none wanted hidden" : "not on the main display's bar") }
        watchSpaces()
        checkSight()
        // The main display's band, in the engine's top-left coordinates.
        let rect = CGRect(x: screen.frame.minX, y: 0, width: screen.frame.width, height: band)
        // What the bar's glass shows: the windows behind it, the wallpaper,
        // light or dark. Dimble's own windows aren't in it.
        let backdrop = ConcealGhostOverlay.backdropSignature(of: rect, primaryOnly: true) + ConcealGhostOverlay.surfaceSignature()
        // One the system took down (its safety ran out, a display change)
        // is raised again, not topped up.
        if cover?.isUp == true, stale == nil, Self.same(want, spans), screen.frame == pictureScreen, backdrop == pictureBackdrop {
            for overlay in cover?.members ?? [] { overlay.keepUp(for: Self.safety) }
            return
        }
        if let asked = raisingFor, Self.same(asked.spans, want), asked.backdrop == backdrop { return }
        raising?.cancel()
        raisingFor = (want, backdrop)
        raising = Task { [weak self] in await self?.raise(want, rect: rect, backdrop: backdrop, on: screen) }
    }

    /// Show Desktop opened or closed: its shade darkens the bar, and the
    /// picture is the bar from before (#224). No walk comes with it and the
    /// backdrop reads the same, so the film is asked for here, once the
    /// shade has settled (as the held bars wait).
    func backdropChanged(_ reason: String) {
        guard cover != nil, !spans.isEmpty, let screen = NSScreen.screens.first else { return }
        stale = reason
        let want = spans
        let rect = CGRect(x: screen.frame.minX, y: 0, width: screen.frame.width, height: Self.bandHeight(of: screen))
        raising?.cancel()
        // An update in the wait asks the same and leaves this one to finish.
        raisingFor = (want, ConcealGhostOverlay.backdropSignature(of: rect, primaryOnly: true) + ConcealGhostOverlay.surfaceSignature())
        raising = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppTiming.heldBackdropSettle))
            guard !Task.isCancelled else { return }
            let backdrop = ConcealGhostOverlay.backdropSignature(of: rect, primaryOnly: true) + ConcealGhostOverlay.surfaceSignature()
            await self?.raise(want, rect: rect, backdrop: backdrop, on: screen)
        }
    }

    private func raise(_ want: [ClosedRange<CGFloat>], rect: CGRect, backdrop: [Int], on screen: NSScreen) async {
        // A newer update owns `raisingFor` once this one is cancelled.
        defer { if !Task.isCancelled { raisingFor = nil } }
        if picture == nil || stale != nil || backdrop != pictureBackdrop || screen.frame != pictureScreen {
            // A full-screen app has the bar: its window would be filmed. The
            // next walk with the bar drawn films it.
            guard !outOfSight else { return }
            let shot = await ConcealGhostOverlay.snapshotSet(of: rect, primaryOnly: true, bare: true).first
            guard !Task.isCancelled else { return }
            guard let shot else {
                if !noPictureSaid {
                    noPictureSaid = true
                    PelmetLog.log("noswitch: no picture of the empty bar (Screen Recording?) — \(Self.describe(want)) left showing")
                }
                // An old cover stands where the icons were: it may be over a
                // neighbour now.
                return clear("no picture")
            }
            noPictureSaid = false
            PelmetLog.log("noswitch: filmed the empty bar (\(picture == nil ? "first" : stale ?? (screen.frame != pictureScreen ? "display changed" : "backdrop changed")))")
            stale = nil
            picture = shot
            pictureBackdrop = backdrop
            pictureScreen = screen.frame
        }
        guard !Task.isCancelled, let picture else { return }
        // `cropped` adds its capture margin on each side: taken off first, so
        // the cover ends where the icon does and no neighbour is clipped.
        let pieces = want.flatMap {
            ConcealGhostOverlay.cropped([picture], toPrimaryX: Self.inset($0, by: ConcealGhostOverlay.capturePadding))
        }
        guard !pieces.isEmpty, let set = ConcealGhostOverlay.begin(from: pieces, safety: Self.safety, holdsBar: true) else {
            return clear("the picture doesn't reach \(Self.describe(want))")
        }
        let old = cover
        cover = set
        spans = want
        if outOfSight { for overlay in set.members { overlay.setShown(false) } }
        PelmetLog.log("noswitch: covering \(Self.describe(want)) for \(bundles.sorted()) (\(set.ids))")
        // Until the new one is on screen.
        if let old { DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { old.dismiss() } }
    }

    private func clear(_ why: String) {
        raising?.cancel()
        raising = nil
        raisingFor = nil
        spans = []
        guard let old = cover else { return }
        cover = nil
        old.dismiss()
        PelmetLog.log("noswitch: cover down — \(why)")
    }

    /// A full-screen app has the bar: the cover would be a block at the top
    /// of its window, as live mode's was (2026-11-23). Read again after each
    /// Space change.
    private func watchSpaces() {
        guard spaceWatch == nil else { return }
        spaceWatch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { MainActor.assumeIsolated { self?.checkSight() } }
        }
    }

    private func checkSight() {
        guard let screen = NSScreen.screens.first else { return }
        let gone = LiveMirror.barOutOfSight(on: screen)
        guard gone != outOfSight else { return }
        outOfSight = gone
        for overlay in cover?.members ?? [] { overlay.setShown(!gone) }
        if cover != nil { PelmetLog.log("noswitch: cover \(gone ? "hidden — no bar drawn (a full-screen app)" : "back — the bar is drawn")") }
    }

    // MARK: Pure

    /// The main display's bar height: the bar window's band, never less
    /// than the status bar's own.
    static func bandHeight(of screen: NSScreen) -> CGFloat {
        max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
    }

    /// Where to cover, in the main display's x (top-left global): each icon
    /// on its bar, icons next to each other as one span. An icon off the
    /// main display, below its bar or with no width is left out; one too
    /// narrow to picture is widened to 10pt about its middle.
    nonisolated static func spans(of frames: [CGRect], primaryWidth: CGFloat, bandHeight: CGFloat) -> [ClosedRange<CGFloat>] {
        let on = frames
            .filter { $0.width > 0 && $0.minX >= -0.5 && $0.maxX <= primaryWidth + 0.5 && $0.minY < bandHeight }
            .map { frame -> ClosedRange<CGFloat> in
                guard frame.width < 10 else { return frame.minX...frame.maxX }
                return (frame.midX - 5)...(frame.midX + 5)
            }
            .sorted { $0.lowerBound < $1.lowerBound }
        var out: [ClosedRange<CGFloat>] = []
        for span in on {
            if let last = out.last, span.lowerBound <= last.upperBound + 2 {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// `span` less `margin` on each side, never narrower than the 9pt a
    /// crop needs.
    nonisolated static func inset(_ span: ClosedRange<CGFloat>, by margin: CGFloat) -> ClosedRange<CGFloat> {
        let room = max(0, (span.upperBound - span.lowerBound - 9) / 2)
        let cut = min(margin, room)
        return (span.lowerBound + cut)...(span.upperBound - cut)
    }

    nonisolated static func same(_ a: [ClosedRange<CGFloat>], _ b: [ClosedRange<CGFloat>]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0.lowerBound - $1.lowerBound) < 0.5 && abs($0.upperBound - $1.upperBound) < 0.5 }
    }

    private static func describe(_ spans: [ClosedRange<CGFloat>]) -> String {
        spans.map { "\(Int($0.lowerBound))..\(Int($0.upperBound))" }.joined(separator: ", ")
    }
}
