// LiveMirror.swift
// Live mode (the "Show Live Activities" setting, on by default): while a Live
// Activity runs, the pill shows beside the « and the hidden icons stay hidden.
//
// MenuBarAgent takes the pill off the bar under any hide assertion, so live
// mode holds none: the assertion goes (`engine.holdLift`), the icons it hid
// come back onto the bar, and a picture of the concealed bar, taken just
// before, covers [left limit, «) on every display. Right of the « the bar is
// live: with no assertion Sound, Battery and the like come back there and
// push the « left, so the cover's end follows it.
//
// The pill is drawn by Dimble, from one still: the pill's frame and its
// children are read over AX (MenuBarAgent, subrole AXLiveActivity); a still
// of the pill (Pelmet's own windows and foreign surfaces left out) keeps its
// capsule and its logos, the text children are blanked out of it and drawn
// live by Dimble at their AX frames. An AXObserver on the pill's elements
// says when a text or the layout changes, with a slow poll behind it. The
// still is retaken only when the image children change (count, description,
// relative frames) or the pill's width does. A click on the mirror is an AX
// press on the real pill. A click on the « lifts the cover (the real bar,
// hidden icons and pill, shows) and a second one, or ten seconds, puts it
// back. When the activity ends the assertion comes back under the cover,
// which lifts once the bar beneath has settled
// (`TransitionCoordinator.endLive`).
//
// It never asks for Screen Recording: without it live mode waits and the
// pill stays off the bar. Turning the setting off leaves live mode the way
// an ended activity does. Every step logs with a `livemirror:` prefix.

import AppKit
import ApplicationServices
import notify
import PelmetCore
import PelmetEngine
import QuartzCore
import ScreenCaptureKit

// MARK: - The pill over AX

/// One copy of the pill in MenuBarAgent's tree (one per display).
nonisolated struct PillCopy: @unchecked Sendable {
    let element: AXUIElement
    /// CG global, top-left origin.
    let frame: CGRect
    /// Read on its own (`PillProbe.text`), for the copies that need it.
    var text = ""
    let name: String
    /// Which of the agent's bars this copy came from (see `copies`).
    let bar: Int
    /// From the agent's menu bar, which is the active display's.
    let menuBar: Bool
    /// macOS's own pill, not an app's activity: mirrored like the rest, but
    /// never listed in Settings and never turned off there.
    var system = false
    /// The pill's AX identifier (`live-activity-pill-<bundle>`): what an
    /// off-by-default pill is known by (`LiveActivityDefaults`).
    var identifier = ""
}


/// One element under the pill.
nonisolated struct ElementBox: @unchecked Sendable { let list: [AXUIElement] }
/// The bar's element for the icon live mode ends its covers at (`lineLeft`).
nonisolated struct LineItem: @unchecked Sendable { let element: AXUIElement; let frame: CGRect? }

nonisolated struct PillNode: @unchecked Sendable {
    let element: AXUIElement
    let role: String
    /// AXIdentifier, else AXDescription.
    let key: String
    let value: String
    /// CG global.
    let frame: CGRect
    let isLeaf: Bool
    /// How deep in the pill: 0 for its own children.
    var level = 0
}

nonisolated struct PillTree: @unchecked Sendable {
    let pill: AXUIElement
    let frame: CGRect
    let nodes: [PillNode]

    /// A leaf that covers the pill (its hit area, "Expanded"): not content.
    func isBackdrop(_ node: PillNode) -> Bool {
        node.isLeaf && node.role != "AXStaticText" && node.frame.width >= frame.width * 0.9 && node.frame.height >= frame.height * 0.9
    }
    var texts: [PillNode] { textNodes.sorted { $0.frame.minX < $1.frame.minX } }
    /// What `PillProbe.text` reads, as deep as it reads.
    var text: String {
        nodes.filter { $0.role == "AXStaticText" && !$0.value.isEmpty && $0.level < PillProbe.textLevels }.map(\.value).joined(separator: " ")
    }
    /// The texts in tree order (what the quick read walks).
    var textNodes: [PillNode] { nodes.filter { $0.role == "AXStaticText" && $0.frame.width > 0 } }
    /// The same tree with the texts' values replaced, in tree order: what a
    /// quick read (the pill's frame and each value, a handful of reads
    /// against the whole tree's hundred) found.
    func patched(with values: [String]) -> PillTree {
        var i = 0
        let out = nodes.map { node -> PillNode in
            guard node.role == "AXStaticText", node.frame.width > 0, i < values.count else { return node }
            defer { i += 1 }
            return PillNode(element: node.element, role: node.role, key: node.key, value: values[i], frame: node.frame, isLeaf: node.isLeaf, level: node.level)
        }
        return PillTree(pill: pill, frame: frame, nodes: out)
    }
    /// Logos and glyphs: every other leaf with a frame.
    var images: [PillNode] {
        nodes.filter { $0.isLeaf && $0.role != "AXStaticText" && $0.frame.width > 0 && !isBackdrop($0) }.sorted { $0.frame.minX < $1.frame.minX }
    }
    /// A part read nowhere near the pill. For a moment in a pill's first
    /// seconds macOS has one at the screen's corner (about 1 reading in 10,
    /// measured 2026-12-24).
    func isStray(_ node: PillNode) -> Bool {
        node.frame.width > 0 && !node.frame.intersects(frame.insetBy(dx: -60, dy: -20))
    }
    var hasStrayPart: Bool { nodes.contains(where: isStray) }
    /// What the pill looks like: its frame joined with the hit area's.
    var visual: CGRect {
        nodes.filter { isBackdrop($0) && !isStray($0) }.reduce(frame) { $0.union($1.frame) }
    }
    /// What `PillSettle` watches: the pill's visual, and where each text sits in it.
    var shape: [Double] {
        let v = visual
        return ([v.minX, v.width, v.height] + textNodes.flatMap { [$0.frame.minX - v.minX, $0.frame.width] }).map(Double.init)
    }
    /// What forces a new still: the image children and the pill's width.
    struct Look {
        var width: CGFloat
        var items: [(key: String, rect: CGRect)]

        /// Why `self` needs a new still after `old`, or nil: the pill's width,
        /// the image children (count, key) or a relative frame moved by more
        /// than a point (AX frames drift by half a point as the bar shifts).
        func change(from old: Look) -> String? {
            if abs(width - old.width) > 1 { return "pill width \(fmt(old.width)) → \(fmt(width))" }
            if items.count != old.items.count { return "image children \(old.items.count) → \(items.count)" }
            for (new, was) in zip(items, old.items) {
                if new.key != was.key { return "image child \(was.key) → \(new.key)" }
                let r = new.rect, o = was.rect
                if abs(r.minX - o.minX) > 1 || abs(r.minY - o.minY) > 1 || abs(r.width - o.width) > 1 || abs(r.height - o.height) > 1 {
                    return "\(new.key) frame \(fmt(o.minX)),\(fmt(o.minY)),\(fmt(o.width))x\(fmt(o.height)) → \(fmt(r.minX)),\(fmt(r.minY)),\(fmt(r.width))x\(fmt(r.height))"
                }
            }
            return nil
        }
        private func fmt(_ v: CGFloat) -> String { String(format: "%.1f", v) }
    }
    var look: Look {
        Look(width: frame.width, items: images.map { ($0.key, CGRect(x: $0.frame.minX - frame.minX, y: $0.frame.minY - frame.minY, width: $0.frame.width, height: $0.frame.height)) })
    }
}

/// What the readings before and after a still say of one pill in it.
/// Where a display's cover starts. Every x can be below 0: a display left of
/// the primary.
nonisolated enum CoverStart {
    /// No conceal measured yet (macOS's menu bar couldn't be read when Dimble
    /// opened): the count of hidden icons is a guess too, 3 for 14, and the
    /// cover came up 492 pt wide on every display (2026-12-24). It takes half
    /// the display then. Not more: on a display that isn't the active one
    /// the menus' end isn't known.
    static func left(byCount: CGFloat, strip: CGFloat?, held: CGFloat?, middle: CGFloat, floor: CGFloat) -> CGFloat {
        guard strip != nil || held != nil else { return max(min(byCount, middle), floor) }
        return max([byCount, strip, held].compactMap { $0 }.min() ?? floor, floor)
    }

    /// An app's menus, from the left edge of whatever bar they are on. AX
    /// has them where the app was the active one last, and its menu bar on the
    /// active display, so neither says where that edge is. The Apple menu
    /// does: it starts 10 pt in.
    static func fromLeftEdge(_ menus: [CGRect]) -> [ClosedRange<CGFloat>] {
        let edge = (menus.first?.minX ?? 0) - 10
        return menus.map { ($0.minX - edge)...($0.maxX - edge) }
    }

    /// Where the menus of a bar that isn't the active one end, as drawn with
    /// the Hidden icons and the pills out (`icons`: the icons' left edge
    /// without a pill; all from the bar's left edge). The icons come first
    /// there: where the menus don't all fit beside them, macOS draws the app's
    /// name alone. With less room to spare than a cover allows for the pills
    /// it may do either, and `floor` stands for the menus, right of the name.
    static func drawn(menus: [ClosedRange<CGFloat>], icons: CGFloat, width: CGFloat) -> CGFloat {
        guard let all = menus.last?.upperBound, let name = menus.prefix(2).last?.upperBound else { return 0 }
        return all + 360 <= icons ? all : min(all, max(name, floor(display: 0, width: width, icons: icons)))
    }

    /// The furthest left a cover may start where the menus can't be read: 30%
    /// of the display's width stands for them. With many icons on a narrow
    /// display that was right of the « itself, no cover fit, and live mode
    /// stayed off on every display (1080 pt wide, 897 pt of icons, #232). So
    /// where that leaves no room for the Hidden icons (`icons`, their left
    /// edge) and the pills, the cover may reach the display's edge, like the bar
    /// held there at rest: the dimmed menus under it don't show.
    static func floor(display: CGFloat, width: CGFloat, icons: CGFloat) -> CGFloat {
        min(display + width * 0.3, max(icons - pillRoom, display + 8))
    }

    /// Two pills and their gaps, 62 pt each without a text.
    private static let pillRoom: CGFloat = 150

    /// Whether there is no room for a cover from `left` to `right`. macOS has
    /// none for a Hidden icon there either. `back`: for a display that had no
    /// room. It takes a retake, so there has to be room for an icon, and its
    /// pictures light the capture indicator, which takes 13 pt of it.
    static func isCrowded(left: CGFloat, right: CGFloat, back: Bool = false) -> Bool {
        right - left < 2 * ConcealGhostOverlay.capturePadding + (back ? 32 : 0)
    }

    /// For a pill left of the cover: past it, within the picture and right of
    /// the menus.
    static func left(ofPill pill: CGFloat, picture: CGFloat, menus: CGFloat?) -> CGFloat {
        max(pill - 12, picture, menus.map { $0 + 4 } ?? picture)
    }

    /// Whether a new cover from `left` would reach further than the one up. At
    /// the picture's end or the menus' it can't, and the same cover was built
    /// again at every read, 22 times a minute, for as long as the pill stood
    /// there (2026-12-26).
    static func grows(from cover: CGFloat, to left: CGFloat) -> Bool { left < cover - 0.5 }
}

/// When a display's pills are looked for again. By the clock, not by the
/// loop's rounds: with three displays a round took up to 5 s, and a new
/// activity was found on one display in 1.5 s and on the others in 13 and
/// 20 (2026-12-24).
nonisolated enum PillLook {
    /// After an activity starts or ends: its pill came 2.4 s after the log line.
    static let eager: TimeInterval = 6
    static let rest: TimeInterval = 4

    static func due(now: Date, last: Date, eagerUntil: Date) -> Bool {
        now < eagerUntil || now.timeIntervalSince(last) >= rest
    }
}

nonisolated enum StillCheck {
    private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }

    /// It stood still: the picture goes with this reading.
    case still(PillTree)
    /// Its place or its texts moved: the picture is no good.
    case moved(String)
    /// It stood at one place while its art changed.
    case artChanged(String)

    static func of(_ before: PillTree, _ after: PillTree) -> StillCheck {
        if abs(after.frame.minX - before.frame.minX) > 1.5 || abs(after.frame.minY - before.frame.minY) > 1.5 {
            return .moved("moved \(Int(before.frame.minX)) → \(Int(after.frame.minX))")
        }
        // A part read at the screen's corner is a bad reading, no move, when
        // the parts it has in place stand where the other one has them. The
        // picture was cut for `before`, so what it covers must match too.
        if before.hasStrayPart != after.hasStrayPart, abs(after.frame.width - before.frame.width) <= 1 {
            let (bad, good) = before.hasStrayPart ? (before, after) : (after, before)
            guard near(before.visual, after.visual) else { return .moved("its hit area had no place yet") }
            for part in bad.images + bad.textNodes where !bad.isStray(part) {
                guard (good.images + good.textNodes).contains(where: { $0.role == part.role && $0.key == part.key && near($0.frame, part.frame) })
                else { return .artChanged("a part changed") }
            }
            return .still(good)
        }
        // A text with no place can't be blanked where it stands.
        if before.textNodes.contains(where: before.isStray) { return .moved("a text has no place yet") }
        // The capsule can stand still while its logos and numbers move
        // inside it: the texts would be blanked where they no longer are.
        let slid = !PillSettle.alike(after.shape, before.shape)
        if let why = after.look.change(from: before.look) { return slid ? .moved(why) : .artChanged(why) }
        return slid ? .moved("its texts or logos slid") : .still(before)
    }
}

/// One drawn text: its value and its frame (CG global).
nonisolated struct TextBit: Equatable, @unchecked Sendable {
    var value: String
    var frame: CGRect
}

/// "m:ss" and "h:mm:ss" texts, the clocks of a timer pill.
nonisolated enum ClockText {
    /// The seconds a clock text shows; nil for anything that is not one.
    static func seconds(_ text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } })
        else { return nil }
        let n = parts.compactMap { Int($0) }
        guard n.count == parts.count else { return nil }
        return n.count == 2 ? n[0] * 60 + n[1] : n[0] * 3600 + n[1] * 60 + n[2]
    }

    /// `total` seconds in the form `like` uses (hours only when it has them).
    static func text(_ total: Int, like: String) -> String {
        let s = max(0, total)
        if like.split(separator: ":").count == 3 || s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// How one pill's clock text moves: which text it is, which way, and when
/// it last changed, so the mirror reads it just after each change instead
/// of on a poll, and carries it on by itself while the pill is not there.
nonisolated struct ClockState {
    /// Which of the pill's texts (in left-to-right order) is the clock.
    var index: Int?
    /// +1 counting up, -1 counting down, 0 not seen moving by a second.
    var dir = 0
    /// The clock's text and seconds at `tick`.
    var text = ""
    var seconds = 0
    /// When that value appeared on the real pill (an estimate), and whether
    /// the estimate is good to ~30 ms (a locked clock is read on it).
    var tick: Date?
    var locked = false
    /// The change a locked read is waiting for, and when the next read is due.
    var due: Date?
    var next: Date?

    /// The clock text `now`, counted on from `tick`; nil when its direction
    /// is not known.
    func extrapolated(at now: Date) -> String? {
        guard dir != 0, let tick else { return nil }
        let n = max(0, Int(floor(now.timeIntervalSince(tick) + 0.001)))
        return ClockText.text(seconds + dir * n, like: text)
    }
}

nonisolated enum PillProbe {
    static let identifierPrefix = PillID.activity
    /// macOS 27.3 moved Apple's camera and mic pill onto this same machinery
    /// — `av-module-pill-<uuid>`, same shape, same lane — and stopped taking
    /// it off the bar under an assertion. Mirrored like any other pill, or
    /// the held cover paints over the privacy indicator until a reveal.
    static let systemPillPrefix = PillID.module
    /// Every distinct pill on a display, left to right: macOS shows one pill
    /// per running activity, each with its own AX element (and a copy per bar).
    /// `held`: the elements live mode's mirrors hold, so a slot's stack keeps
    /// the newcomer (`PillStack`).
    static func pills(in bounds: CGRect, held: [AXUIElement] = []) -> [PillCopy] {
        let here = copies(in: bounds).filter { bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        // Every bar holds its own element for the same pill, and they don't all
        // keep up: one bar window's copy opened a card macOS never drew, and
        // stayed 38 pt behind after a move, a second mirror for 9 s. The list
        // of one bar decides, the first in `copies`' order.
        let bar = here.first?.bar
        let listed = here.filter { $0.bar == bar }
        // A bar window keeps a swapped-out pill's element for 1-4 s at the
        // frame of the one that replaced it: one slot, not two pills.
        let kept = PillStack.keep(listed.map { copy in
            PillStack.Copy(minX: copy.frame.minX, width: copy.frame.width,
                           held: held.contains { CFEqual($0, copy.element) })
        }).map { listed[$0] }
        if kept.count < listed.count {
            PelmetLog.log("livemirror: \(listed.count - kept.count) stacked pill copy(ies) dropped on the display at x=\(Int(bounds.minX)) — \(listed.count) listed, \(kept.count) slot(s)")
        }
        return kept.sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Every element read gets its own short messaging timeout: the one set on
    /// the application element is not inherited by the children (the default
    /// is 6 s), and a stalled MenuBarAgent must not hold a read for minutes.
    static let axTimeout: Float = 0.6

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(element, axTimeout)
        var value: AnyObject?
        return axCopyAttribute(element, name as CFString, &value) == .success ? value : nil
    }

    /// Several attributes in one request (`axCopyAttributes`).
    static func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject?] {
        AXUIElementSetMessagingTimeout(element, axTimeout)
        return axCopyAttributes(element, names)
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        let read = attributes(element, [kAXPositionAttribute, kAXSizeAttribute])
        return frame(position: read[0], size: read[1])
    }

    private static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    /// The compact text the pill shows: its static texts, two levels down.
    static let textLevels = 4
    static func text(of element: AXUIElement) -> String {
        text(in: (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [], depth: textLevels)
    }

    private static func text(in children: [AXUIElement], depth: Int) -> String {
        var parts: [String] = []
        for child in children {
            let read = attributes(child, [kAXRoleAttribute, kAXValueAttribute] + (depth > 1 ? [kAXChildrenAttribute] : []))
            if read[0] as? String == "AXStaticText" {
                if let value = read[1] as? String, !value.isEmpty { parts.append(value) }
            } else if depth > 1 {
                let inner = text(in: (read[2] as? [AXUIElement]) ?? [], depth: depth - 1)
                if !inner.isEmpty { parts.append(inner) }
            }
        }
        return parts.joined(separator: " ")
    }

    enum Quick { case same, values([String]), reread }

    /// The cheap read of a pill whose tree is in hand: its frame and each
    /// text's value (three or four reads, against the whole tree's hundred).
    /// The values may have moved (a clock ticking); a moved or restructured
    /// pill takes the full read.
    static func quick(_ tree: PillTree, of element: AXUIElement) -> Quick {
        guard CFEqual(tree.pill, element), let frame = frame(of: element),
              abs(frame.minX - tree.frame.minX) < 0.05, abs(frame.minY - tree.frame.minY) < 0.05, abs(frame.width - tree.frame.width) < 0.05
        else { return .reread }
        let nodes = tree.textNodes
        var values: [String] = []
        for node in nodes {
            guard let value = attribute(node.element, kAXValueAttribute) as? String else { return .reread }
            values.append(value)
        }
        return values == nodes.map(\.value) ? .same : .values(values)
    }

    /// Frames of every element with this identifier in the agent's tree
    /// (CG global): the clock, once per bar copy.
    static func frames(ofIdentifier wanted: String) -> [CGRect] {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
        else { return [] }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.6)
        var found: [CGRect] = []
        func walk(_ element: AXUIElement, _ depth: Int) {
            let id = attribute(element, kAXIdentifierAttribute) as? String
            if id == wanted {
                if let frame = frame(of: element), frame.width > 0 { found.append(frame) }
                return
            }
            guard depth > 0, !PillID.isPill(id) else { return }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(child, depth - 1) }
        }
        walk(app, 8)
        return found
    }

    /// The pill's children: texts, logos, the hit area. Nil when it is gone.
    /// MenuBarAgent's AX application element, and the debug pill host's (the
    /// harness, `pelmet.debug.pillHost`) when set: both show pills.
    static func agentApps() -> [AXUIElement] {
        var ids = LiveActivityStatus.debugHostOnly ? [] : [PelmetBundle.agentID]
        if let host = LiveActivityStatus.debugHost { ids.append(host) }
        return ids.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            .map { AXUIElementCreateApplication($0.processIdentifier) }
    }

    /// The right edge of the app menus the menu-bar-owning app `pid` shows
    /// inside `bounds` (a display), or nil when it shows none there. A cover
    /// must start right of it: a menu under a picture is neither live nor
    /// clickable.
    static func menusRight(pid: pid_t, in bounds: CGRect) -> CGFloat? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        guard let bar = attribute(app, kAXMenuBarAttribute) else { return nil }
        var right: CGFloat?
        for item in (attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            guard let f = frame(of: item), f.width > 0, bounds.contains(CGPoint(x: f.midX, y: f.midY)) else { continue }
            right = max(right ?? f.maxX, f.maxX)
        }
        return right
    }

    /// The same on a display that isn't the active one (`CoverStart.drawn`,
    /// `icons`: where its Hidden icons begin). Its bar keeps the menus of the
    /// app used there last, dimmed, and AX gives that app's frames on the
    /// active bar only. A hit test names the app, and every bar draws an app's
    /// menus at the same distance from its left edge (`fromLeftEdge`).
    /// Not for a point under one of Dimble's own windows: our own process
    /// answers a hit test on this thread.
    static func dimmedMenusRight(in bounds: CGRect, icons: CGFloat) -> CGFloat? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(bounds.minX + nameInset.x), Float(bounds.minY + nameInset.y), &element) == .success,
              let element, [kAXMenuBarRole, kAXMenuBarItemRole].contains(attribute(element, kAXRoleAttribute) as? String)
        else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        guard let bar = attribute(app, kAXMenuBarAttribute) else { return nil }
        let menus = ((attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? []).compactMap(frame(of:)).filter { $0.width > 0 }
        return menus.isEmpty ? nil : bounds.minX + CoverStart.drawn(menus: CoverStart.fromLeftEdge(menus), icons: icons - bounds.minX, width: bounds.width)
    }

    /// Inside the app's name in the menu bar, from a display's top left: past
    /// the Apple menu, and under the top row, where MenuBarAgent answers for
    /// the whole bar (#147).
    static let nameInset = CGPoint(x: 60, y: 12)

    /// MenuBarAgent's AX application element.
    static func agentApp() -> AXUIElement? {
        NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
            .map { AXUIElementCreateApplication($0.processIdentifier) }
    }

    /// Whether the expanded card is on screen: a MenuBarAgent window below
    /// the bar (the bar's own sits at y 0) holding a live-activity group.
    /// The card's window stays listed for the whole collapse (~0.8 s).
    static func cardIsOpen() -> Bool { cardProbe().open }

    /// The top edge (CG global) of the display `frame` sits on: a bar is at
    /// y 0 on the primary and above or below it on any other display, so
    /// "below the bar" is measured from its own display's top.
    static func displayTop(of frame: CGRect) -> CGFloat {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return 0 }
        let point = CGPoint(x: frame.midX, y: frame.minY + 1)
        let bounds = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        return (bounds.first { $0.contains(point) } ?? bounds.first { $0.minX <= frame.midX && frame.midX < $0.maxX })?.minY ?? 0
    }

    /// The same read with what it saw: whose card is open (the group's
    /// AXDescription is its pill's, "Sports"), and the agent's windows with
    /// their frames, a star on the one holding the live-activity group.
    static func cardProbe() -> (open: Bool, owners: [String], detail: String) {
        let apps = agentApps()
        guard !apps.isEmpty else { return (false, [], "no agent") }
        func owner(_ element: AXUIElement, _ depth: Int) -> String? {
            if (attribute(element, kAXSubroleAttribute) as? String) == "AXLiveActivity" {
                return (attribute(element, kAXDescriptionAttribute) as? String) ?? ""
            }
            guard depth < 4 else { return nil }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let found = owner(child, depth + 1) { return found }
            }
            return nil
        }
        var owners: [String] = []
        var parts: [String] = []
        var status = "ok"
        for app in apps {
            AXUIElementSetMessagingTimeout(app, 0.6)
            var raw: AnyObject?
            let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
            if error != .success { status = "err \(error.rawValue)" }
            for window in (raw as? [AXUIElement]) ?? [] {
                guard let frame = frame(of: window) else { parts.append("?"); continue }
                // The harness's card is a plain window titled for its pill.
                let harness = (attribute(window, kAXTitleAttribute) as? String).flatMap { $0.hasPrefix("harness-card-") ? String($0.dropFirst(13)) : nil }
                let who = frame.minY >= displayTop(of: frame) + 20 ? (owner(window, 0) ?? harness) : nil
                if let who { owners.append(who) }
                parts.append("\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))\(who.map { "*\($0)" } ?? "")")
            }
        }
        return (!owners.isEmpty, owners, "ax \(status), \(parts.count) window(s) [\(parts.joined(separator: "; "))]")
    }

    /// Presses the pill that sits in `bounds`, looked up fresh (the element
    /// in hand may be a copy the agent has since replaced); the one in hand
    /// is the fallback. Returns what happened, for the log, and the fresh copy.
    /// `opens`: the press is there to open the card (`twins`).
    static func press(in bounds: CGRect, named: String?, kept: AXUIElement?, opens: Bool) -> (result: String, fresh: PillCopy?) {
        let all = pills(in: bounds)
        // `named` is a mirror's key, so two activities of one app each press
        // their own pill; a bare description (an open card's owner is one)
        // still finds the first pill of that name.
        // The mirror's own element when it is still on the bar: a mirror's
        // key follows its pill (`PillMatch`), not always bar order.
        let fresh = kept.flatMap { kept in all.first { CFEqual($0.element, kept) } }
            ?? named.flatMap { want in PillKeys.index(of: want, in: all.map(\.name)).map { all[$0] } }
            ?? (named == nil ? all.first : nil)
        var notes: [String] = []
        if let fresh {
            AXUIElementSetMessagingTimeout(fresh.element, axTimeout)
            let error = AXUIElementPerformAction(fresh.element, kAXPressAction as CFString)
            if error == .success {
                let more = opens ? twins(of: fresh, among: all, in: bounds) : []
                for twin in more {
                    AXUIElementSetMessagingTimeout(twin.element, axTimeout)
                    AXUIElementPerformAction(twin.element, kAXPressAction as CFString)
                }
                return ("success (fresh pill\(more.isEmpty ? "" : ", \(more.count + 1) copies"))", fresh)
            }
            notes.append("fresh pill error \(error.rawValue)")
        } else {
            notes.append("no pill found")
        }
        if let kept {
            AXUIElementSetMessagingTimeout(kept, axTimeout)
            let error = AXUIElementPerformAction(kept, kAXPressAction as CFString)
            notes.append(error == .success ? "kept pill success" : "kept pill error \(error.rawValue)")
        }
        return (notes.joined(separator: ", "), fresh)
    }

    /// The same pill in the display's other bar windows, pressed with it. The
    /// menu bar's copy opens the card, but only the active display has one.
    /// The main display has two bar windows, and one of them takes a press
    /// and opens nothing: with another display active its pills opened no
    /// card at all (2026-12-24). Nothing tells which one it is, and pressing
    /// both opens one card, 8 times in 8.
    private static func twins(of pill: PillCopy, among pills: [PillCopy], in bounds: CGRect) -> [PillCopy] {
        guard !pill.menuBar else { return [] }
        let named = pills.filter { $0.name == pill.name }
        guard let rank = named.firstIndex(where: { CFEqual($0.element, pill.element) }) else { return [] }
        let others = copies(in: bounds).filter {
            $0.name == pill.name && bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }
        return Dictionary(grouping: others, by: \.bar).values.compactMap { bar in
            // Another count of that name: which one it is would be a guess.
            guard bar.count == named.count, !bar.contains(where: { CFEqual($0.element, pill.element) }) else { return nil }
            return bar.sorted { $0.frame.minX < $1.frame.minX }[rank]
        }
    }

    static func readTree(_ pill: AXUIElement) -> PillTree? {
        guard let frame = frame(of: pill), frame.width > 0 else { return nil }
        var nodes: [PillNode] = []
        // A stalled agent answers each read after the timeout: the whole tree
        // gets 1.5 s, then it is read as unreadable (the loop must not hang).
        let deadline = Date().addingTimeInterval(1.5)
        // A node per element, each read in one request.
        func walk(_ kids: [AXUIElement], _ depth: Int) {
            for child in kids {
                guard Date() < deadline else { return }
                let read = attributes(child, [kAXRoleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                              kAXPositionAttribute, kAXSizeAttribute] + (depth < 6 ? [kAXChildrenAttribute] : []))
                let role = (read[0] as? String) ?? ""
                let id = (read[1] as? String) ?? ""
                let kids = depth < 6 ? (read[6] as? [AXUIElement]) ?? [] : []
                nodes.append(PillNode(element: child, role: role, key: id.isEmpty ? (read[2] as? String) ?? "" : id,
                                      value: role == "AXStaticText" ? (read[3] as? String) ?? "" : "",
                                      frame: Self.frame(position: read[4], size: read[5]) ?? .zero, isLeaf: kids.isEmpty, level: depth))
                walk(kids, depth + 1)
            }
        }
        walk((attribute(pill, kAXChildrenAttribute) as? [AXUIElement]) ?? [], 0)
        if Date() >= deadline { return nil }
        return PillTree(pill: pill, frame: frame, nodes: nodes)
    }

    /// Every pill in the agent's tree.
    /// `bounds`: only that display's bar windows (each one's frame says which
    /// it is on), so its pills don't wait on every bar's items. The menu bar
    /// is always read: its copy is the live one. Places and names only: what
    /// a pill shows is slow to read (`PillID`).
    static func copies(in bounds: CGRect? = nil) -> [PillCopy] {
        var found: [PillCopy] = []
        var index = 0
        for app in agentApps() {
            AXUIElementSetMessagingTimeout(app, 0.6)
            // The pills are the bars' own children (app > bar > item): the
            // items' own children are never read. The menu bar first: it's the
            // one the system keeps current, the bar windows are a copy each.
            let bars = ((attribute(app, kAXChildrenAttribute) as? [AXUIElement]) ?? []).map { bar in
                let read = attributes(bar, [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute])
                return (element: bar, isMenuBar: read[0] as? String == kAXMenuBarRole, frame: frame(position: read[1], size: read[2]))
            }.filter { bar in
                guard let bounds, !bar.isMenuBar, let frame = bar.frame, frame.width > 0 else { return true }
                return frame.intersects(bounds)
            }
            for bar in bars.filter(\.isMenuBar) + bars.filter({ !$0.isMenuBar }) {
                index += 1
                collect(bar.element, bar: index, menuBar: bar.isMenuBar, depth: 1, into: &found)
            }
        }
        return found
    }

    /// The pill whose column holds this point (CG global), from the bars of
    /// that point's display.
    static func pill(at point: CGPoint) -> PillCopy? {
        var display = CGDirectDisplayID(), count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 else { return nil }
        return copies(in: CGDisplayBounds(display)).first { BarHit.pillHolds(point, pills: [$0.frame]) }
    }

    /// The item drawn at this place on the main display's bar: a bar's own
    /// child, as the engine reads them. An item's children are its app's
    /// elements, and a hung app would answer in 0.6 s each. The menu bar
    /// first, as in `copies`: the bar windows can lag behind it.
    static func barItem(minX: CGFloat, width: CGFloat) -> AXUIElement? {
        for app in agentApps() {
            AXUIElementSetMessagingTimeout(app, 0.6)
            let bars = (attribute(app, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            let isMenuBar = { (attribute($0, kAXRoleAttribute) as? String) == kAXMenuBarRole }
            for bar in bars.filter(isMenuBar) + bars.filter({ !isMenuBar($0) }) {
                let items = (attribute(bar, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                if let item = items.first(where: {
                    frame(of: $0).map { abs($0.minX - minX) < 0.5 && abs($0.width - width) < 0.5 } ?? false
                }) { return item }
            }
        }
        return nil
    }

    private static func collect(_ element: AXUIElement, bar: Int, menuBar: Bool, depth: Int, into found: inout [PillCopy]) {
        // One request per element. An item's children are never asked for:
        // they are its app's, and a hung app would answer in 0.6 s.
        let read = attributes(element, [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute]
            + (depth > 0 ? [kAXChildrenAttribute] : []))
        if let id = read[0] as? String, id.hasPrefix(identifierPrefix) || id.hasPrefix(systemPillPrefix) {
            if let frame = frame(position: read[2], size: read[3]), frame.width > 0 {
                found.append(PillCopy(element: element, frame: frame, name: (read[1] as? String) ?? id,
                                      bar: bar, menuBar: menuBar, system: id.hasPrefix(systemPillPrefix), identifier: id))
            }
            return
        }
        guard depth > 0 else { return }
        for child in (read[4] as? [AXUIElement]) ?? [] {
            collect(child, bar: bar, menuBar: menuBar, depth: depth - 1, into: &found)
        }
    }
}

/// The blank an Always Hidden icon among the Hidden ones leaves under live
/// mode, closed (`LiveMirror.gapPlan`): `run` from the leftmost Hidden icon to
/// the last stray's right end, `width` the strays' own widths, and each other
/// icon in the run, where it stands and where it is drawn, as if the strays
/// weren't there. The cover then ends at `run`'s end, the slid icons drawn
/// in it, the pills left of them.
nonisolated struct GapPlan: Equatable, Sendable {
    struct Slide: Equatable, Sendable {
        let id: ItemID
        let from: CGFloat
        let to: CGFloat
        let width: CGFloat
    }
    let run: ClosedRange<CGFloat>
    let width: CGFloat
    let icons: [Slide]
    /// Where the slid icons begin.
    var start: CGFloat { run.lowerBound + width }

    /// The same plan `dx` points over: the bar slid as a whole (the « moved).
    func moved(by dx: CGFloat) -> GapPlan {
        GapPlan(run: (run.lowerBound + dx)...(run.upperBound + dx), width: width,
                icons: icons.map { Slide(id: $0.id, from: $0.from + dx, to: $0.to + dx, width: $0.width) })
    }

    /// The same icons in the same places, within half a point.
    func same(as other: GapPlan) -> Bool {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.5 }
        return near(run.lowerBound, other.run.lowerBound) && near(run.upperBound, other.run.upperBound)
            && near(width, other.width) && icons.count == other.icons.count
            && zip(icons, other.icons).allSatisfy { $0.id == $1.id && near($0.from, $1.from) && near($0.to, $1.to) && near($0.width, $1.width) }
    }

    /// The same plan wherever the bar stands: the same icons, the same sizes.
    func sameShape(as other: GapPlan) -> Bool {
        same(as: other.moved(by: run.lowerBound - other.run.lowerBound))
    }
}

// MARK: - Live mode

@MainActor
final class LiveMirror {
    /// The "Show Live Activities" setting, or a call: with the setting off
    /// live mode still runs for the call's pill, and for it alone (#235).
    private var enabled: Bool { appState?.liveModeWanted ?? false }
    /// Live mode is wanted for its own reasons (the setting and a running
    /// activity) or for a card one of Dimble's items opened (`openCard`).
    private var desired: Bool { (wanted && enabled) || card != nil }
    /// A card opened from one of Dimble's items, held open (`openCard`).
    private struct CardHold { let identifier: String; let started = Date() }
    private var card: CardHold?
    /// Why the last card hold ended, for the exit that follows it.
    private var cardEnded: String?
    private var cardWatch: Task<Void, Never>?
    /// From a click's `openCard` until its hold is set: a second click in
    /// between (a double-click) is left to the first.
    private var cardOpening = false

    private static let pollInterval = Duration.milliseconds(250)
    /// Nobody at the Mac and every pill standing still: half as often.
    private static let pollIdle = Duration.milliseconds(500)
    /// The AX fallback read, in ticks: the observer is the way in, this is the net.
    private static let fallbackEvery = 8
    /// Points the mirror keeps clear of the cover's right end.
    private static let gap: CGFloat = 3
    /// Between two mirrors when the real pills' own gap can't be measured.
    private static let pillGap: CGFloat = 8
    private static let coverSafety: TimeInterval = 3600
    private static let liftedCoverReturn: TimeInterval = 10

    /// One real pill's mirror: the still with its texts blanked, and the
    /// texts drawn over it from AX, in a container inside the cover.
    private final class PillMirror {
        let key: String
        var copy: PillCopy
        var tree: PillTree?
        var look: PillTree.Look?
        /// The texts as drawn, and the AX texts as of the last still (a change
        /// in them is what the text-triggered snapshot compares against).
        var texts: [String] = []
        var snapTexts: [String]?
        var textChangedAt: Date?
        /// The AX texts this pill read on the pass before: a timer that is
        /// counting changes them every pass, a paused one never does.
        var tickTexts: [String]?
        /// When a text change was last logged, and how many came since: a
        /// ticking timer is one line every 10 s, not one a second.
        var textLoggedAt = Date.distantPast
        var textHeld = 0
        /// A changed look waits until two reads half a second apart agree: the
        /// pill slides when the capture indicator lights or goes out, and a
        /// still taken mid-slide has a cut edge.
        var lookCandidate: (look: PillTree.Look, since: Date)?
        /// Where the pill stood when it was first seen (or last moved) while it
        /// has no still: the first still waits until it has stood there 0.2 s,
        /// a pill still sliding in was caught half-way by the first capture.
        var placeCandidate: (frame: CGRect, since: Date, first: Date)?
        /// Shown as it was while its art kept changing, a clean picture owed:
        /// how many it has taken since. 0 for a pill with none owed.
        var rough = 0
        /// A read is drawn once the pill stands still (`PillSettle`).
        var settle = PillSettle()
        var misses = 0
        /// Discovery passes that did not find it (two in a row end it).
        var absent = 0
        /// No room left of the « for it.
        var dropped = false
        /// Turned off in Settings. Its mirror is kept — live mode has to know
        /// a pill is there, and holds the cover over it — but never drawn,
        /// never in a still and never read for a clock: `dropped` in every
        /// way except the count of pills there are to mirror.
        var hidden = false
        /// macOS's camera and mic pill, left out until Hidden comes out
        /// (`SettingsStore.capturePill`). Not drawn, but filmed: a reveal
        /// shows it at once.
        var withheld = false
        /// What macOS's pill was last up for. It outlasts the session by a
        /// moment, and one that had neither (a shared screen) shows.
        var source: SettingsStore.CaptureSource?
        let firstSeen = Date()
        let container = CALayer()
        let base = CALayer()
        var textLayers: [CATextLayer] = []
        /// The pill's own frame when they were last laid out.
        var textsVisual: CGRect?
        var attached = false
        /// CG global: the pill's visual; Cocoa global: where its mirror stands.
        var visual: CGRect?
        var global: NSRect?
        /// Drawn from memory (the kept still, the last texts) while its real
        /// pill is not on the bar yet: nothing is read for it, nothing is
        /// pressed, and it is adopted by the pill's discovery.
        var provisional = false
        /// Whether the container is meant to be on screen (the end state of
        /// its motion).
        var shown = false
        /// The texts as last drawn, with their frames: what a memory keeps.
        var bits: [TextBit] = []
        /// The raw text values as last drawn, and when the pill was last read.
        var values: [String] = []
        var lastRead: Date?
        var clock = ClockState()
        /// A read of this mirror's pill is under way (the clock loop's).
        var reading = false

        init(key: String, copy: PillCopy) {
            self.key = key; self.copy = copy
            container.addSublayer(base)
            container.isHidden = true
        }
    }

    /// One display's share of live mode.
    private final class Side {
        let id: CGDirectDisplayID
        let screen: NSScreen
        var scDisplay: SCDisplay
        /// A display set to show every icon (round 7c): the bar stays anchored
        /// out on it, Hidden icons included. Live mode covers only what the
        /// assertion hides there (the Always Hidden run and the pills' spot),
        /// which ends at `runEdge`, the left edge of the Hidden icons.
        var showsAll = false
        var runEdge: CGFloat?
        var alwaysRun: ClosedRange<CGFloat>?
        var runNote = ""
        /// The Always Hidden icons macOS draws on this bar, and the patches
        /// over those right of the cover's end (`coverStrays`).
        var alwaysDrawn: [CGRect] = []
        /// Whose frame each of `alwaysDrawn` is: those among the Hidden icons
        /// are told to the keeper (`SectionGrouper.liveModeStrays`).
        var alwaysDrawnIDs: [ItemID] = []
        /// The Control Center controls macOS draws on this bar, from the same
        /// walk: no section and no keeper, they get patched like Always Hidden
        /// strays wherever a reveal leaves them past the cover's end. macOS
        /// hides them under every hide, so outside live mode no reveal shows
        /// them (2026-12-04).
        var controlsDrawn: [CGRect] = []
        /// The leftmost Hidden icon in the same walk as `alwaysDrawn`: what
        /// the keeper is told is judged against it, never against the
        /// cover's end, which an always-show bar doesn't re-measure each
        /// tick (a Hidden app quitting slides the icons, not the end).
        var drawnHiddenEdge: CGFloat?
        var patch:(set: ConcealGhostOverlay.GhostSet, spans: [ClosedRange<CGFloat>], drawnAt: Date)?
        var strayNote = ""
        /// Every icon the last walk read on this bar, and how many walks
        /// there have been: the keeper hears each one once (`coverStrays`).
        var walked: [(id: ItemID, frame: CGRect)] = []
        var walks = 0
        var toldWalk = 0
        /// When that walk was, and where the « stood then: a film for its
        /// plan is only taken soon after, and kept only if the « didn't
        /// move with it (the capture indicator, up to 27.2).
        var walkedAt = Date.distantPast
        /// Where the pills stood at the net's last walk (`tickSide`).
        var walkedPillsAt: [CGFloat] = []
        var walkChevron: CGFloat?
        /// The blank a stray leaves, closed (`GapPlan`): the last walk's plan,
        /// and the Hidden icons left of the strays filmed live and drawn slid
        /// right in the cover, which then ends past them. Only while the plan
        /// it was filmed for is the walk's.
        var gapWanted: GapPlan?
        var gap: (plan: GapPlan, layer: CALayer, filmedAt: Date)?
        var gapFilming = false
        /// A plan that couldn't be filmed or drawn, and when (`canFilmGap`).
        var gapFailed: (plan: GapPlan, at: Date)?
        /// What MenuBarAgent's icons among the slid ones said when filmed
        /// (`refreshGap`).
        var gapSaid: [String: String] = [:]
        var gapNote = ""
        /// The walk's plan, and the first walk that read it so: a film only
        /// once walks `gapSteady` apart agree (one can be taken as the « moves).
        var gapSeen: (plan: GapPlan, at: Date)?
        /// The last closed gap a walk dropped: back without a film when a
        /// walk reads the same icons again (the one that dropped it was
        /// taken as the « moved).
        var gapKept: (plan: GapPlan, layer: CALayer, filmedAt: Date)?
        /// The gap's layer on the cover shown now, and since when it may
        /// show (Hidden's move out arriving).
        var gapAttached: CALayer?
        var gapHeldUntil: Date?
        /// When Hidden's move out arrives on a hiding bar: the gap closes after.
        var endArrives: Date?
        /// The gap went while the cover was over it: the cover ends at the
        /// Hidden icons again at the next `coverStrays`. `gapMoved`: the bar
        /// slid as a whole beneath it, the cover's end follows.
        var gapShrink = false
        var gapMoved = false
        var picture: ConcealGhostOverlay.BarSnapshot?
        /// The icons standing under the cover, cut out of the bar: what a
        /// Smooth reveal slides out from behind the « (#154). `edge`: the
        /// Hidden run's left edge when they were filmed.
        /// `chevron` is where the « stood in that film: the icons ride the «,
        /// so the picture is placed by how far the « has moved since.
        /// `out`: filmed with Hidden out, at a reveal that had no picture
        /// (an icon may stand pressed in it): the next settle films again.
        var icons: (picture: ConcealGhostOverlay.BarSnapshot, edge: CGFloat, chevron: CGFloat, generation: Int, out: Bool)?
        var iconsTask: Task<Void, Never>?
        /// A film is under way: nothing calls it off (`scheduleIcons`).
        var filming = false
        /// The picture of the icons on its way back behind the «.
        var leavingIcons: CALayer?
        /// The copy of the icons out on their own stays up until then: a
        /// cover's end on its way out still hides the real ones.
        var aloneHeldUntil: Date?
        var cover: ConcealGhostOverlay.GhostSet?
        /// Everything of live mode's on this bar: the cover and its patches.
        var covers: [ConcealGhostOverlay.GhostSet] { [cover, patch?.set].compactMap { $0 } }
        var coverMinX: CGFloat = 0
        var coverMaxX: CGFloat = 0
        /// The right edge of the frontmost app's menus on this display (nil:
        /// none shown): no cover starts left of it. Below 0 on a display
        /// left of the primary.
        var menusRight: CGFloat?
        /// One mirror per running activity, in the order macOS shows the pills
        /// (left to right).
        var mirrors: [PillMirror] = []
        var needsDiscovery = false
        /// When a graphic refresh was last asked for.
        var refreshTriedAt = Date.distantPast
        /// When its pills were last looked for.
        var lookedAt = Date.distantPast
        /// The last pills kept off bar order by `PillMatch`, logged once.
        var offRankNote = ""
        var droppedNote = ""
        var placedNote = ""
        var snapping = false
        var snapshots = 0
        /// While seeded mirrors wait for their pills: where the « will stand
        /// once the extras are back (the mirrors are laid out to it).
        var predictedRight: CGFloat?
        /// The icons the concealed bar shows out on their own beside the «
        /// (a show rule's Battery): where they ran when the picture was
        /// taken, and that run cut from it into a layer of the cover, laid
        /// out against the « like the mirrors. They keep beside it when it
        /// moves (an extra coming or going), and the mirrors stand left of
        /// them, where macOS puts the pills.
        var aloneRun: ClosedRange<CGFloat>?
        var alone: CALayer? {
            didSet {
                aloneClean = alone?.contents.map { $0 as! CGImage }
                aloneShaded = nil
            }
        }
        /// `alone` as it was cut, with no window's shade on it, and which
        /// shade its contents have, for where on the bar.
        var aloneClean: CGImage?
        /// `alone` holds the icons' ink and nothing of the bar under them:
        /// the cover's own shade shows through it.
        var aloneInk = false
        var aloneShaded: (at: Date, x: CGFloat)?
        var aloneAttached = false
        /// The icons in that run: their AX identifier, where the layer has
        /// them (x from the run's left end, points) and what they said. A
        /// Battery's percentage moves on while live mode lasts.
        var aloneItems: [(id: String, x: CGFloat, width: CGFloat, said: String)] = []
        /// The run holds one of Dimble's own (a Time Machine item while a
        /// backup runs): it stays the picture's cut. Drawn again from the
        /// live icons it would hold Apple's alone (`refreshAlone`).
        var aloneHoldsOwn = false
        var aloneDrawnAt = Date.distantPast
        var aloneFresh = false
        /// Where macOS's own camera and mic pill stood when the picture was
        /// taken. Up to 27.2 the assertion took it off the bar with the rest,
        /// so the picture was bare; on 27.3 it stays, and the picture holds a
        /// copy of it that outlives the camera. The picture is smeared from
        /// here, and the mirror draws the pill instead.
        var systemPillEdge: CGFloat?
        /// When the picture was taken, and under which backdrop.
        var pictureAt = Date()
        /// What the windows under this bar cast on it now, drawn over the
        /// picture wherever it is shown (`followShade`), and for which.
        var shade: WindowShade?
        var shadeKey: ShadeKey?
        var shadeAt = Date.distantPast
        var shading = false
        /// When it was last filmed, at most `shadeFilmsMost` in `shadeFilmsSpan`.
        var shadeFilms: [Date] = []
        /// The cover may still be on the move: no other in its place yet.
        var moves = Date.distantPast
        /// When what is on screen from the picture was last another.
        var drawnAt: Date { max(pictureAt, shadeAt) }
        var pictureGeneration = 0
        /// The stand-in (`pictureGeneration` -1) was taken under Notification
        /// Center's open panel: it holds the panel's shade.
        var standInUnderPanel = false
        var pictureHoldsPanelShade: Bool { pictureGeneration == -1 && standInUnderPanel }
        /// The last still of any kind: the slow graphic refresh counts from it.
        var lastSnapshotAt = Date()
        /// Since when stills have been dropped for a screen still moving
        /// (`snapshot`): past 2.5 s the pill animates for good and is taken.
        var screenMovingSince: Date?
        /// Whether this display held the focused window when that still was
        /// taken. macOS draws the menu bar's contents dimmed on every display
        /// without it, and a still keeps whichever look it caught.
        var activeAtSnapshot = false
        /// The snapshot time the last "skipped" line was written for: one line
        /// per rate-limit window, not one per read.
        var skippedWindow: Date?
        /// The one trailing snapshot waiting for the rate limit to pass.
        var trailing: Task<Void, Never>?
        /// A still this display owes once the open card goes: why it was
        /// wanted, kept so the line that finally takes it says what for.
        var owedStill: String?
        /// When a pill's text last moved here, and whether the one short
        /// refresh that follows the text going quiet has been taken.
        var textMovedAt = Date()
        var quietRefreshed = false

        init(id: CGDirectDisplayID, screen: NSScreen, scDisplay: SCDisplay) {
            self.id = id; self.screen = screen; self.scDisplay = scDisplay
        }
        var scale: CGFloat { screen.backingScaleFactor }
        var bounds: CGRect { CGDisplayBounds(id) }
    }

    private weak var appState: AppState?
    private var sides: [Side] = []
    private(set) var isActive = false
    private var entering = false, exiting = false
    private var wanted = false
    /// What the watcher last said, whatever the setting: turning the setting
    /// on picks it up (`settingChanged`).
    private var reported = (running: false, count: 0)
    /// Set while live mode stands down because every pill it drew is turned
    /// off in Settings (`PillsOffStandDown`); `wanted` stays false until it
    /// ends.
    private var pillsOff: PillsOffStandDown?
    /// Set while live mode stays away because the bar of `display` ran out
    /// of room for it (`NoRoomHold`), and how many times in a row it did.
    private var noRoom: (hold: NoRoomHold, display: CGDirectDisplayID)?
    private var noRoomStrikes = 0
    /// The « moved: whether Dimble's icon went behind macOS's « is still to
    /// be read (`leaveIfNoRoom`), and not before when: an agent that doesn't
    /// answer is asked less and less often.
    private var roomUnread = false
    private var roomReadAt = Date.distantPast, roomReadWait: TimeInterval = 1
    /// How long every pill has been off: the stand-down waits `noPillGrace`
    /// of it, so a new activity's late pill lands first.
    private var allOffClock = PillsOffStandDown.Clock()
    private var loop: Task<Void, Never>?
    private var lastChevron: NSRect?
    /// Icon off: the line stands past the picture, and the last time that
    /// had the pictures taken again (`retakeForLine`), with the place they
    /// still ended short of.
    private var lineShort = false
    private var lineRetake: (x: CGFloat?, at: Date)?
    /// A show rule changed the bar while live mode was starting or handing
    /// over, or with a card open, so its retake waits: a tick takes it.
    /// Without it a backup that ends then leaves its icon beside the « for
    /// the activity.
    private var ruleRetakeOwed = false
    /// Icon off: the bar's element for the line's icon (`lineLeft`).
    private var lineElement: LineItem?
    private var lineMisses = 0
    private var coverLifted = false
    /// Hidden is out under live mode (a hover or the «): the covers end at
    /// the Always Hidden icons, the assertion stays down, nothing on the bar
    /// moves. `outSince`: when the pointer left the bar. `displays`: the
    /// bars it is out on, the one it was asked on, as a reveal outside live
    /// mode (2026-11-03, a hover on the built-in showed the BenQ's too).
    private struct HiddenOut { let reason: RevealReason; var outSince: Date?; var displays: Set<CGDirectDisplayID> }
    private var hiddenOut: HiddenOut? {
        // No reveal runs, so the « takes its revealed face from here (#107).
        didSet {
            if (oldValue == nil) != (hiddenOut == nil) { appState?.chevronFaceChanged() }
            if oldValue?.displays != hiddenOut?.displays { withholdSystemPill() }
        }
    }
    /// The covers end at the Always Hidden icons: Hidden is out, live.
    var hiddenIsOut: Bool { hiddenOut != nil }
    private func isOut(_ side: Side) -> Bool { hiddenOut?.displays.contains(side.id) ?? false }
    private var liftedReturn: Task<Void, Never>?
    private var lastBlockedWhy = ""
    private var lastSummaryAt = Date()
    private var tickCount = 0
    private var tickStep = 1
    private var activityCount = 0
    private var lookEagerlyUntil = Date.distantPast
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var orderKeeper: Task<Void, Never>?
    /// A reveal asked after the assertion dropped, while live mode starts:
    /// run once it has settled (or, if the start gives up, at once).
    enum Replay { case toggle, reveal, toggleAll }
    private var pendingReveal: (reason: RevealReason, sections: Set<PelmetCore.Section>, how: Replay)?
    private var themeObserver: NSObjectProtocol?
    private var wallpaperWatch: DispatchSourceFileSystemObject?
    /// A cover retake waiting out a burst of focus changes between displays.
    private var dimRetake: Task<Void, Never>?
    private var activateObserver: NSObjectProtocol?
    /// Before the assertion drops nothing is held: a reveal that comes then
    /// goes first and the start stands down (`standDown`). After it, the
    /// reveal waits for the start to settle.
    /// Dimble's own Hidden extras come and go with it, under the covers
    /// (`ExtrasManager.holdForLive`).
    private var assertionDropped = false {
        didSet { if oldValue != assertionDropped { appState?.holdExtrasForLive(assertionDropped) } }
    }
    private var standDown = false
    /// The displays changed while a start or a retake ran.
    private var displaysChangedWhileEntering = false
    /// No pill to mirror for a while: live mode leaves, and does not come
    /// back for a while (longer each time in a row).
    private var noPillSince: Date?
    private var emptyStrikes = 0
    /// The hide list as the mirrors last took it, so a settings change that
    /// left it alone costs no layout pass.
    private var appliedHidden: Set<String> = []
    private var appliedSetting: Bool?
    /// What keeps macOS's pill out of sight, as last applied (`applyCapturePill`).
    /// All of it: a pill outlasts its session, and its setting can change then.
    private var appliedCapturePill: (source: SettingsStore.CaptureSource?, settings: [Bool]) = (nil, [])
    /// Clears a finished session's hold on the pill (`applyCapturePill`).
    private var captureEnd: Task<Void, Never>?
    /// Displays whose Hidden icons were asked for and still being measured:
    /// a withheld pill waits for them, not for the asking.
    private var comingOut: Set<CGDirectDisplayID> = []
    /// The ones in a row on an unlocked screen, where the bar could be read.
    private var noPillStrikesAwake = 0
    private var retryNotBefore = Date.distantPast
    /// Why live mode holds off until `retryNotBefore`, for the log.
    private var holdOffWhy = ""
    /// Starts called off for a reason that would call off the next one too
    /// (`abort(holdOff:)`), in a row: each waits longer, up to two minutes.
    private var abortStrikes = 0
    /// Displays whose bar macOS isn't drawing: a full-screen app has it (or
    /// the bar hides itself). A cover there sat over the app — a full-screen
    /// video kept a block at the top for 13 s, until no pill read as every
    /// pill turned off (Gab, 2026-11-23) — and with the assertion down the
    /// bar coming down on a hover there shows every hidden icon. Live mode
    /// steps aside on those displays alone (`stoodAside`): stepping aside
    /// everywhere kept a reporter's Now Playing pill off all afternoon, Brave
    /// full screen on one display of two (#156, 2026-11-26).
    private var barlessDisplays: Set<CGDirectDisplayID> = []
    private var barlessReadAt = Date.distantPast
    /// Displays whose bar was drawn again since the last read without it
    /// (`barsBackSince`): a start waits for it to stay `barBackSettle` if a
    /// Space change brought it (leaving full screen), else
    /// `barBackQuietSettle` (a hover brings a full-screen app's bar down too,
    /// and live mode starting under the pointer moves the icons there), or
    /// for it to go again.
    private var barsBack: Set<CGDirectDisplayID> = []
    private var barsBackSince: Date?
    /// Displays this run left out for having no bar at the start: no side,
    /// no cover, no mirrors. Their bar coming back would show every hidden
    /// icon there, so live mode leaves when it does (`barGoneWhy`), or as the
    /// pointer reaches their top (`watchStoodAside`).
    private var stoodAside: Set<CGDirectDisplayID> = []
    /// The displays whose menus leave no room for a cover (`leaveOutCrowded`).
    private var crowded: [Side] = []
    private var asideWatch: Task<Void, Never>?
    private var outWatch: Task<Void, Never>?
    /// The left-out display whose top the pointer reached this run.
    private var asideHit: CGDirectDisplayID?
    /// The pointer this close to the top of a display brings a full-screen
    /// app's bar down; within `barRevealBand` the bar may still be down.
    static let barRevealEdge: CGFloat = 3
    static let barRevealBand: CGFloat = 50
    private var lastSpaceChange = Date.distantPast
    /// The frontmost window went full screen with the Space change (AX):
    /// the band only shows ~0.5 s after the covers are back on the new Space
    /// (topwin, 2026-11-23), this says it at once. Counted for a few seconds,
    /// until the band takes over.
    private var fullScreenHint: (display: CGDirectDisplayID, at: Date)?
    private var barWatch: Task<Void, Never>?
    static let barBackSettle: TimeInterval = 2
    static let barBackQuietSettle: TimeInterval = 10
    static let noPillGrace: TimeInterval = 10
    /// Times in a row with no pill before an activity from before this launch
    /// counts as over. One could be a moment the bar couldn't be read.
    static let noPillStrikes = 2

    /// A reveal the live mirror handed the bar to (`beginHandOver`): the
    /// pill and the mirror are away, the cover stays up until the reveal's
    /// swap has landed (`revealLanded`), and live mode comes back by the
    /// loop once the re-hide has rested.
    private var handingOver = false
    private var kicking = false
    private var released = false
    private var handOverWatchdog: Task<Void, Never>?
    private var lastHoverNote = Date.distantPast

    /// Counts what makes a picture of the bare bar untrue (a Space, the
    /// appearance, the displays), also while live mode is off.
    private var backdropGeneration = 0 {
        // Over a wallpaper too dark to show a shade, none was found.
        didSet { shades = [:] }
    }
    /// The wallpaper and appearance (`ConcealGhostOverlay.surfaceSignature`)
    /// at the last look. The bar is translucent, so a picture taken over one
    /// wallpaper is a lighter or darker band over another, and macOS sends
    /// nothing when a wallpaper turns: the cover kept a picture from before
    /// the switch to dark until Dimble quit (#165).
    private var lastSurface: [Int]?
    private var surfaceCheckedAt = Date.distantPast
    /// The mirrors are on their way out (an exit, a hand-over): a layout
    /// leaves their visibility alone.
    private var mirrorsLeaving = false
    private var clockLoop: Task<Void, Never>?
    /// A retake is under way (the pictures again, the mirrors staying).
    private var retaking = false
    /// Bumped as live mode starts changing the bar under its cover (enter,
    /// retake, hand-over, exit, abort): a picture pass filmed through the
    /// cover drops what it took across one.
    private(set) var changes = 0
    var isChanging: Bool { entering || exiting || handingOver || retaking }

    /// What a hand-over to a reveal takes along, so the return can draw the
    /// mirrors at once: each pill's size, texts and clock, where the « stood,
    /// and the pictures of the bare bar.
    private struct Remembered {
        var key: String
        var name: String
        var identifier: String
        var system: Bool
        var visual: CGRect
        var bits: [(value: String, rel: CGRect)]
        var clock: ClockState
    }
    private struct Memory { var chevronMinX: CGFloat; var pills: [Remembered] }
    private var remembered: [CGDirectDisplayID: Memory] = [:]
    private struct KeptPicture { var picture: ConcealGhostOverlay.BarSnapshot; var generation: Int; var at: Date }
    private var keptPictures: [CGDirectDisplayID: KeptPicture] = [:]
    /// The picture of the icons outlives a reveal as well: the same icons
    /// come back under the cover, and the first hover after a click on the
    /// « or "Show Always Hidden Too" slid nothing and faded (#154).
    /// `iconsLayer` checks it against the bar it finds.
    private var keptIcons: [CGDirectDisplayID: (picture: ConcealGhostOverlay.BarSnapshot, edge: CGFloat, chevron: CGFloat, generation: Int, out: Bool)] = [:]
    /// A kept picture of the bare bar serves a return this long (the
    /// backdrop's changes it can know of are counted by `backdropGeneration`).
    static let pictureMaxAge: TimeInterval = 180

    /// The last still of each display, kept across a reveal (not across the
    /// end of live mode): reused when the pill's look is unchanged, so the
    /// return to live mode takes no second capture.
    private struct KeptStill { var look: PillTree.Look; var image: CGImage; var at: Date; var texts: [String] }
    private var kept: [String: KeptStill] = [:]
    private func keptKey(_ side: Side, _ mirror: PillMirror) -> String { keptKey(side, key: mirror.key) }
    private func keptKey(_ side: Side, key: String) -> String { "\(side.id)|\(key)" }
    /// Drawn graphics (a ring, a bar) usually move with the pill's text. A
    /// text change takes a new still, at most once per interval per display
    /// (a ticking countdown must not keep the capture dot lit); changes inside
    /// the window coalesce into one trailing snapshot. Kept across live mode.
    static let textSnapshotInterval: TimeInterval = 30
    /// How long a changed look must hold still before a new still is taken.
    static let lookSettle: TimeInterval = 0.45
    /// The same with a part read at the screen's corner: mostly a bad reading
    /// that is gone by the next, and each one took a picture (2026-12-24).
    static let straySettle: TimeInterval = 3
    /// A pill with no still waits until it stands still this long.
    static let firstSettle: TimeInterval = 0.2
    /// One shown as it was while its art kept changing: 2 s, then twice as
    /// long each time, or art that never settles keeps the capture dot lit.
    static func roughSettle(_ taken: Int) -> TimeInterval { min(60, pow(2, Double(taken))) }
    /// A pill with a graphic area (a ring, a bar, a logo) gets a new still at
    /// least this often even when nothing the AX tree shows has changed: a
    /// progress bar can move without a text. One capture (~0.28 s of the dot,
    /// ~50 ms of work) per interval, none when a text-triggered still came.
    static let graphicRefresh: TimeInterval = 300
    /// A pill with pictures and no text has nothing that can ask for a new
    /// still: its width holds, and its image children keep their keys (Now
    /// Playing's artwork is one unnamed picture whatever is playing, where a
    /// score's carries the score). So its artwork is whatever was playing up
    /// to `graphicRefresh` ago, and a track change goes unseen for minutes.
    /// The pills that do carry text keep the slow beat, their own triggers
    /// catch them well before it.
    static let pictureOnlyRefresh: TimeInterval = 45
    private var textSnapAt: [CGDirectDisplayID: Date] = [:]

    init(appState: AppState) { self.appState = appState }

    // MARK: Entry points

    /// A conceal landed (the re-hide after a reveal): live mode that waits to
    /// come back looks now, not at the loop's next quarter second.
    func kick() {
        guard desired, loop != nil, !isActive, !entering, !exiting, !handingOver, !kicking else { return }
        kicking = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.kicking = false }
            guard self.desired, !self.isActive, !self.entering else { return }
            if await self.cannotEnter() == nil {
                self.lastBlockedWhy = ""
                await self.enter()
            }
        }
    }

    /// macOS's word that something started or stopped playing (`notify.h`),
    /// asked for once the watcher first reports.
    private var playbackToken = NOTIFY_TOKEN_INVALID
    /// The hold-off running is the one for no pill, and the start it ended
    /// for was playback's (it counts no strike toward the missing-pills
    /// verdict: a pause asks for it as much as a play).
    private var noPillHold = false, playbackTry = false

    private func watchPlayback() {
        guard playbackToken == NOTIFY_TOKEN_INVALID else { return }
        notify_register_dispatch("com.apple.MediaRemote.nowPlayingApplicationIsPlayingDidChange", &playbackToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playbackChanged() }
        }
    }

    /// Something started or paused playing (macOS says so for both, with no
    /// word on which). Under the assertion a resumed Now Playing draws no
    /// pill and changes no count, so nothing else tells live mode to look
    /// again: it stayed away for the whole hold-off, or for good once it
    /// stood down for the pills turned off (#156). The start this asks for
    /// finds the pill, or leaves the way it did before.
    private func playbackChanged() {
        guard enabled, reported.running else { return }
        if let down = pillsOff {
            // Every activity had its pill up, all off: none can come back.
            guard down.pillMayReturn else { return }
            pillsOff = nil
            PelmetLog.log("livemirror: playback changed — the stand-down for pills turned off ends")
            follow(running: true, count: reported.count, why: "activity ended")
        } else if noPillHold, Date() < retryNotBefore {
            retryNotBefore = .distantPast
            noPillHold = false
            playbackTry = true
            PelmetLog.log("livemirror: playback changed — the hold-off for no pill ends")
        }
    }

    func activitiesChanged(running: Bool, count: Int = 0) {
        watchPlayback()
        reported = (running, count)
        if let down = pillsOff {
            pillsOff = down.after(running: running, count: count)
            if pillsOff == nil {
                PelmetLog.log("livemirror: \(running ? "another activity started" : "no activity runs") — the stand-down for pills turned off ends")
            }
        }
        // With the setting off the watcher may still run (the item follows
        // it): live mode takes no part.
        follow(running: running && enabled && pillsOff == nil, count: enabled ? count : 0, why: "activity ended")
    }

    /// The setting changed (`AppState.settingsChanged`, so often): turned
    /// on, live mode picks up what the watcher last said; turned off, it
    /// leaves the way an ended activity does.
    func settingChanged() {
        // A pill turned on or off changes no `wanted`: the mirrors take the
        // list and the layout drops or picks the pill up again. Only when the
        // list itself moved — this runs on every toggle in Settings. (One
        // turned back on while live mode stands down for them does, below.)
        let off = appState?.settings.hiddenLiveActivities ?? []
        // (Show Live Activities turned on or off during a call moves no
        // `wanted` either, and every other pill comes or goes with it.)
        if off != appliedHidden || appState?.settings.showLiveActivities != appliedSetting {
            PelmetLog.log("livemirror: pills turned off [\(off.sorted().joined(separator: ", "))]")
            applyHiddenActivities()
            if isActive { for side in sides { layoutMirrors(side) } }
        }
        applyCapturePill()
        // Smooth just chosen with live mode up: the icons are filmed for
        // it now, not at the next cover.
        if isActive, case .slide = AnimationRecipe.recipe(for: appState?.settings.revealAnimation ?? .smooth).entrance {
            for side in sides where side.icons == nil && !side.showsAll { scheduleIcons(side) }
        }
        var standDownEnded = false
        if let down = pillsOff {
            pillsOff = enabled ? down.after(hidden: off) : nil
            if pillsOff == nil, enabled {
                standDownEnded = true
                PelmetLog.log("livemirror: a pill turned off is back on — the stand-down ends")
            }
        }
        // A display's "Hides icons" / "Shows all icons" changed (Settings ›
        // Displays): each side read it once, at the start, so the change
        // waited for an unrelated re-enter, 31 s to 2.5 min (Gab,
        // 2026-11-20). Live mode leaves and re-enters on it, as for a
        // display change; a start in flight leaves once it has settled.
        if let appState, isActive, !exiting, (sides + crowded).contains(where: {
            $0.showsAll != (appState.settings.behavior(forDisplayUUID: $0.screen.displayUUIDString) == .alwaysShowAll)
        }) {
            if entering {
                displaysChangedWhileEntering = true
            } else {
                PelmetLog.log("livemirror: a display's icons setting changed — leaving live mode, it re-enters")
                Task { [weak self] in await self?.exit("a display's icons setting changed") }
            }
        }
        let running = enabled && reported.running && pillsOff == nil
        guard running != wanted else { return }
        if !standDownEnded { PelmetLog.log("livemirror: the setting turned \(enabled ? "on" : "off")") }
        follow(running: running, count: enabled ? reported.count : 0, why: "setting turned off")
    }

    private func follow(running: Bool, count: Int, why: String) {
        if running != wanted { PelmetLog.log("livemirror: activities \(running ? "running" : "none") — wanted \(running)") }
        wanted = running
        // An activity started or ended: the pills are looked for every tick for
        // a few seconds (its pill shows a moment after the log line).
        if count != activityCount {
            if isActive { PelmetLog.log("livemirror: activities \(activityCount) → \(count), looking for the pills") }
            // (`noPillSince`: a call that began late in the count had live mode
            // leave 1.5s into it, and hold off for a minute.)
            if count > activityCount { retryNotBefore = .distantPast; noPillSince = nil; noPillHold = false; emptyStrikes = 0; noPillStrikesAwake = 0; abortStrikes = 0 }
            activityCount = count
            allOffClock.reset()
            lookEagerlyUntil = Date().addingTimeInterval(PillLook.eager)
        }
        // (Nothing runs and no loop: nothing to start, or to stop again.)
        if loop == nil, running { startLoop() }
        // The last activity ended: the mirror leaves now, not at the loop's
        // next tick (`exit` ignores a second call).
        if !running, card == nil, isActive, !entering, !exiting, !handingOver {
            Task { @MainActor [weak self] in await self?.exit(why) }
        }
    }

    /// A reveal asked for while live mode has the bar. Every reveal that
    /// needs the bar (the «, a hover, the hotkey, Apply, the editor, a
    /// policy, an item asked for in the bar) hands it to the normal reveal:
    /// the pill and the mirror go, the cover stays up while the one swap
    /// lands, and live mode comes back after the re-hide. A reveal that
    /// opens the panel needs no hand-over: the bar stays as it is. A hover on
    /// the mirror itself is no reveal (the pointer is on its way to a click).
    /// While live mode starts: before the assertion drops the reveal goes
    /// first and the start stands down; after it the reveal waits for the
    /// start to settle.
    func intercepts(reveal reason: RevealReason, sections: Set<PelmetCore.Section> = [.hidden], how: Replay = .reveal) -> Bool {
        guard isActive else { return false }
        if handingOver || exiting { return false }
        if entering {
            if !assertionDropped {
                standDown = true
                appState?.transitions.liveModeActive = false
                PelmetLog.log("livemirror: reveal(\(reason)) asked while live mode prepares — nothing held yet, the start stands down and the reveal runs")
                return false
            }
            pendingReveal = (reason, sections, how)
            PelmetLog.log("livemirror: reveal(\(reason)) asked while live mode starts — it runs once live mode has settled")
            return true
        }
        if opensPanel(reason) {
            if Date().timeIntervalSince(lastHoverNote) > 2 {
                lastHoverNote = Date()
                PelmetLog.log("livemirror: reveal(\(reason)) opens the panel — no hand-over, live mode stays")
            }
            return false
        }
        if reason == .hover, pointerOnMirror() {
            if Date().timeIntervalSince(lastHoverNote) > 2 {
                lastHoverNote = Date()
                PelmetLog.log("livemirror: hover on the mirror — no reveal, the pointer is on its way to a click")
            }
            return true
        }
        // Hidden asked for by a hover, the « or a ⌘-drag: the bar is out
        // already, only the covers hide it. They end at the Always Hidden
        // icons instead of handing the bar to a reveal, whose assertion would
        // take the timer, the extras and the pills off (mid-drag too) and
        // reflow everything right of the «.
        if sections == [.hidden], [.hover, .statusItem, .barDrag].contains(reason), how != .toggleAll, !coverLifted {
            // On a display that shows every icon Hidden is out already: a
            // hover or a drag asks nothing, the « opens Always Hidden there (#96).
            if appState?.pointerDisplayBehavior == .alwaysShowAll {
                if reason != .statusItem { return true }
                hiddenOut = nil
                beginHandOver(reason)
                return false
            }
            if let out = hiddenOut {
                // Another display's bar: Hidden comes out there too.
                if let side = pointerSide(), !side.showsAll, !out.displays.contains(side.id) {
                    Task { @MainActor in await self.showHidden(reason) }
                } else if reason == .statusItem {
                    Task { @MainActor in await self.hideHidden("the « again") }
                }
                return true
            }
            Task { @MainActor in await self.showHidden(reason) }
            return true
        }
        if hiddenOut != nil { hiddenOut = nil }
        beginHandOver(reason)
        return false
    }

    /// The covers end at the Always Hidden icons: Hidden shows, live.
    private func showHidden(_ reason: RevealReason) async {
        guard isActive, !entering, !exiting, !handingOver else { return }
        // On the bar it was asked on, or on every hiding one when the
        // pointer is on none (an AX press of the «).
        let here = pointerSide().flatMap { $0.showsAll ? nil : $0 }
        let targets = (here.map { [$0] } ?? sides.filter { !$0.showsAll }).filter { !isOut($0) }
        guard !targets.isEmpty else { return }
        let ids = Set(targets.map(\.id))
        comingOut.formUnion(ids)
        defer { comingOut.subtract(ids); withholdSystemPill() }
        if hiddenOut == nil { hiddenOut = HiddenOut(reason: reason, outSince: nil, displays: []) }
        hiddenOut?.displays.formUnion(ids)
        watchHiddenOut()
        let started = Date()
        var fresh = true
        for side in targets {
            await measureRunEdge(side, fresh: fresh)
            fresh = false
            guard hiddenOut != nil, isActive, !exiting, !handingOver else { return }
            comingOut.remove(side.id)
            withholdSystemPill()
            guard let edge = side.runEdge, edge > side.coverMinX + 40, edge < side.coverMaxX else {
                PelmetLog.log("livemirror: display \(side.id) Hidden edge \(side.runEdge.map { "\(Int($0))" } ?? "-") outside the cover \(Int(side.coverMinX))..\(Int(side.coverMaxX)) — left covered")
                layoutMirrors(side)  // a withheld pill still comes out
                continue
            }
            // Past the slid icons when the blank beside a stray was filmed
            // for this very walk (an earlier hover, or Hidden in).
            let end = gapApplies(side).map { $0.plan.run.upperBound } ?? edge
            _ = buildCover(side, left: side.coverMinX, right: min(end, side.coverMaxX) - 1, why: "hidden out")
        }
        PelmetLog.log("livemirror: reveal(\(reason)) — Hidden out under live mode on display(s) \(targets.map(\.id).sorted()) in \(Int(-started.timeIntervalSinceNow * 1000))ms, the assertion stays down")
    }

    /// Hidden out under live mode goes back once the pointer has been off the
    /// bar for the re-hide delay, with no button down (a ⌘-drag may pass
    /// below the bar). Not in the loop: its round of pill reads takes 5 s
    /// with two activities on three displays, and Hidden stayed out for 10
    /// (2026-12-24).
    private func watchHiddenOut() {
        guard outWatch == nil else { return }
        outWatch = Task { @MainActor [weak self] in
            defer { self?.outWatch = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.isActive, let out = self.hiddenOut, let appState = self.appState else { return }
                guard !self.entering, !self.exiting, !self.handingOver else { continue }
                if Self.pointerInBar() || NSEvent.pressedMouseButtons != 0 {
                    self.hiddenOut?.outSince = nil
                } else if let since = out.outSince {
                    if Date().timeIntervalSince(since) >= max(0.2, appState.settings.rehideDelay) { await self.hideHidden("the pointer left the bar") }
                } else {
                    self.hiddenOut?.outSince = Date()
                }
            }
        }
    }

    /// The covers reach the « again: Hidden is hidden.
    private func hideHidden(_ why: String) async {
        guard let out = hiddenOut else { return }
        hiddenOut = nil
        guard isActive, !entering, !exiting, !handingOver, let chevron = lastChevron else { return }
        for side in sides where !side.showsAll && out.displays.contains(side.id) {
            buildCover(side, left: side.coverMinX, right: coverEnd(chevron, on: side) - 1, why: "hidden back")
        }
        PelmetLog.log("livemirror: Hidden back under the covers (\(why))")
    }

    /// A reveal waits for the start to settle.
    var revealWaits: Bool { pendingReveal != nil }

    /// Hide asked for by name (a link, a Shortcuts action): the reveal that
    /// waits for the start to settle goes, or the icons came out 3s after
    /// the Hide (2026-11-24 10:29:05), and Hidden out under the covers goes
    /// back. The rest is the caller's `concealNow`.
    func hideAsked() {
        if let waiting = pendingReveal, waiting.reason != .settingsPreview {
            pendingReveal = nil
            PelmetLog.log("livemirror: the reveal(\(waiting.reason)) asked while live mode starts is off — Hide")
        }
        if hiddenOut != nil { Task { @MainActor in await self.hideHidden("Hide") } }
    }

    /// An Apply pass is over: its reveal, still waiting, would leave both
    /// sections out (2026-11-24 10:46:44).
    func passOver() {
        if pendingReveal?.reason == .settingsPreview { pendingReveal = nil }
    }

    /// The live display under the pointer.
    private func pointerSide() -> Side? {
        let point = NSEvent.mouseLocation
        return sides.first { NSMouseInRect(point, $0.screen.frame, false) }
    }

    /// The pointer is in a menu bar (the top 40 pt of any display).
    private static func pointerInBar() -> Bool {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.contains { NSMouseInRect(point, $0.frame, false) && point.y >= $0.frame.maxY - 40 }
    }

    /// The reveal goes to the panel (its "Show hidden icons in"), not the bar.
    private func opensPanel(_ reason: RevealReason) -> Bool {
        guard let appState else { return false }
        return RevealRouting.destination(for: reason, target: appState.revealDecision(for: reason).target) == .panel
    }

    /// The reveal asked while live mode was starting, run now.
    private func runPendingReveal(_ why: String) {
        guard let appState, let p = pendingReveal else { return }
        pendingReveal = nil
        PelmetLog.log("livemirror: running the reveal(\(p.reason)) asked while live mode started (\(why))")
        switch p.how {
        case .toggle: appState.toggle(reason: p.reason, sections: p.sections)
        case .reveal: appState.reveal(p.sections, reason: p.reason)
        case .toggleAll: appState.toggleAll(reason: p.reason)
        }
    }

    /// The Live Activities item's own click (the existing lift): in live
    /// mode it only lifts the cover and puts it back.
    func interceptsItemClick() -> Bool {
        guard isActive, !handingOver else { return isActive }
        toggleCover("item")
        return true
    }

    private func pointerOnMirror() -> Bool { isOnMirror(NSEvent.mouseLocation) }

    /// A hover at `point` (screen coordinates) reveals nothing: it is on a
    /// pill, on its way to a click (`intercepts`). The panel opens from there
    /// too, the bar staying as it is.
    func refusesHover(at point: NSPoint) -> Bool {
        isActive && isOnMirror(point) && !opensPanel(.hover)
    }

    private func isOnMirror(_ point: NSPoint) -> Bool {
        sides.contains { side in
            side.mirrors.contains { !$0.dropped && !$0.container.isHidden && ($0.global?.insetBy(dx: -6, dy: -6).contains(point) ?? false) }
        }
    }

    private func beginHandOver(_ reason: RevealReason?) {
        let named = reason.map { "reveal(\($0))" } ?? "a reveal"
        handingOver = true
        changes &+= 1
        released = false
        liftedReturn?.cancel()
        if coverLifted {
            coverLifted = false
            setCoversShown(true, why: "hand-over")
        }
        PelmetLog.log("livemirror: \(named) — the bar goes to the normal reveal, pill and mirror away, cover up")
        rememberAll()
        // The mirrors leave the way the bar's own items do (the reveal
        // animation's exit), under the cover that stays up.
        mirrorsLeaving = true
        for side in sides {
            side.trailing?.cancel()
            side.trailing = nil
            for mirror in side.mirrors { present(mirror, false) }
        }
        let mouse: Bool = { switch reason { case .click?, .doubleClick?, .statusItem?: true; default: false } }()
        Task { @MainActor in await self.closeCard(why: named, mouseDismisses: mouse) }
        handOverWatchdog?.cancel()
        handOverWatchdog = Task { @MainActor [weak self] in
            // The reveal should take the bar within moments. A reveal that is
            // under way (asked, moving, out) is late, not missing: it gets up
            // to 8 s; with none under way 3 s is enough to call it off.
            var waited = 0.0
            while waited < 8 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
                guard let self, !Task.isCancelled, self.handingOver, !self.released else { return }
                if waited >= 3, !(self.appState?.isTransitioning ?? false), !(self.appState?.isRevealed ?? false) { break }
            }
            guard let self, !Task.isCancelled, self.handingOver, !self.released else { return }
            PelmetLog.log("livemirror: no reveal came for the hand-over in \(Int(waited))s — live mode carries on")
            self.handingOver = false
            self.mirrorsLeaving = false
            for side in self.sides { self.layoutMirrors(side) }
        }
    }

    /// What the mirrors and the pictures were when the bar went to a reveal.
    private func rememberAll() {
        remembered = [:]
        keptPictures = [:]
        keptIcons = [:]
        for side in sides {
            if let picture = side.picture, side.pictureGeneration == backdropGeneration {
                keptPictures[side.id] = KeptPicture(picture: picture, generation: side.pictureGeneration, at: side.pictureAt)
            }
            if let icons = side.icons, icons.generation == backdropGeneration { keptIcons[side.id] = icons }
            guard let chevron = lastChevron else { continue }
            let pills = side.mirrors.filter { !$0.dropped && $0.visual != nil && $0.base.contents != nil }.map { m -> Remembered in
                let v = m.visual!
                return Remembered(key: m.key, name: m.copy.name, identifier: m.copy.identifier, system: m.copy.system, visual: v,
                                  bits: m.bits.map { ($0.value, $0.frame.offsetBy(dx: -v.minX, dy: -v.minY)) }, clock: m.clock)
            }
            remembered[side.id] = Memory(chevronMinX: coverEnd(chevron, on: side), pills: pills)
        }
    }

    /// The coordinator's reveal is about to take the engine: live mode's
    /// hold ends with no swap of its own, so the reveal's is the only one.
    func releaseForReveal() async {
        guard isActive, !entering, !exiting, !released, let appState else { return }
        if !handingOver {
            // A reveal took the bar after the hand-over gave up (or with no
            // hand-over asked): the hold ends for it all the same.
            PelmetLog.log("livemirror: a reveal is taking the bar with no hand-over under way — handing over now")
            beginHandOver(nil)
        }
        patchesLeave()
        released = true
        handOverWatchdog?.cancel()
        ConcealGhostOverlay.liveModeBlocksCaptures = false
        if underAnchor {
            // Anchored, Hidden is out already: a reveal of it touches no
            // section and runs no swap of its own, so nothing else would put
            // the assertion back (the pill and every hidden icon stayed on
            // the bars, 2026-10-28). The hold ends with a swap of its own,
            // under the cover that is still up.
            await appState.engine.holdLift(false)
            PelmetLog.log("livemirror: hold released — anchored, the assertion goes back in a swap of its own")
        } else {
            await appState.engine.releaseLiftHold()
            PelmetLog.log("livemirror: hold released — the reveal's assertion is the swap")
        }
    }

    /// The reveal's swap has landed: the pill is gone for good, live mode
    /// is over until the re-hide. The cover comes down once the bar rests
    /// beneath it (under the reveal's own cover, which lifts after).
    func revealLanded() async {
        guard handingOver, released, let appState else { return }
        let covers = sides.filter { !$0.showsAll }.compactMap(\.cover)
        // A display that shows every icon has no held bar to take over: the
        // assertion's return fades its Always Hidden icons out natively
        // (60 fps burst 2026-10-28: ten icons, still visible 30 ms after the
        // cover was down), so its cover stays until they are gone.
        let runCovers = sides.filter(\.showsAll).compactMap(\.cover)
        sides = []
        isActive = false
        handingOver = false
        released = false
        lastChevron = nil
        resetRunState()
        appState.transitions.liveModeActive = false
        PelmetLog.log("livemirror: reveal landed — live mode is off until the re-hide")
        Task { @MainActor in
            let started = Date()
            await appState.waitUntilQuiesced(interval: 0.15, deadline: 2, poll: .milliseconds(30))
            for cover in covers { cover.dismiss() }
            PelmetLog.log("livemirror: hand-over cover down at \(Int(-started.timeIntervalSinceNow * 1000))ms")
            guard !runCovers.isEmpty else { return }
            // Unless the reveal brought the Always Hidden icons out: then
            // they are meant to show.
            if !appState.currentRevealedSections.contains(.alwaysHidden) {
                let deadline = Date().addingTimeInterval(AppTiming.clockBlinkCoverDeadline)
                while Date() < deadline, await appState.engine.concealedItemsStillVisible() {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                let gone = Int(-started.timeIntervalSinceNow * 1000)
                try? await Task.sleep(for: .seconds(AppTiming.exitCoverHold))
                PelmetLog.log("livemirror: show-all display cover held for the Always Hidden icons' fade — gone at \(gone)ms")
            }
            for cover in runCovers { cover.dismiss() }
            PelmetLog.log("livemirror: show-all display cover down at \(Int(-started.timeIntervalSinceNow * 1000))ms")
        }
    }

    /// What a run leaves behind when it ends, however it ends.
    private func resetRunState() {
        mirrorsLeaving = false
        hiddenOut = nil
        retaking = false
        missionControlUp = false
        assertionDropped = false
        standDown = false
        noPillSince = nil
        stoodAside = []
        crowded = []
        asideHit = nil
        asideWatch?.cancel()
        asideWatch = nil
    }

    // MARK: The card

    /// The expanded card is closed by an AX press on the pill again (the
    /// second press collapses it, ~0.8s), or by the click outside it. Cancel
    /// actions are unsupported on the card, the pill and its window (error
    /// -25206) and an Escape posted to MenuBarAgent's pid does nothing.
    /// Presses the real pill `name` (a mirror's own) on `side`, looked up
    /// fresh; no name presses the first mirror's. `name` is a mirror's key
    /// ("Sports #2"), which tells two activities of one app apart, or the
    /// bare AX description an open card reports as its owner, which cannot.
    @discardableResult
    private func pressPill(_ why: String, side: Side? = nil, name: String? = nil, opens: Bool = false) async -> String {
        guard let side = side ?? sides.first(where: { !$0.mirrors.isEmpty }) ?? sides.first else { return "no display" }
        let bounds = side.bounds
        let mirror = side.mirrors.first { name == nil || $0.key == name }
            ?? side.mirrors.first { name == nil || $0.copy.name == name }
            ?? side.mirrors.first
        let kept = ElementBox(list: mirror.map { [$0.copy.element] } ?? [])
        let wanted = name ?? mirror?.key
        let started = Date()
        let (result, fresh) = await Task.detached(priority: .userInitiated) { PillProbe.press(in: bounds, named: wanted, kept: kept.list.first, opens: opens) }.value
        if let fresh, let mirror {
            // Looked up without its text: the last one read stands.
            var copy = fresh
            copy.text = mirror.copy.text
            mirror.copy = copy
        }
        let text = "\(result) in \(Int(-started.timeIntervalSinceNow * 1000))ms"
        PelmetLog.log("livemirror: card — AX press on the pill \"\(wanted ?? "?")\" (\(why)) → \(text)")
        return text
    }

    private func cardProbe() async -> (open: Bool, owners: [String], detail: String) {
        await Task.detached(priority: .userInitiated) { PillProbe.cardProbe() }.value
    }

    /// Closes the card if it is open. `mouseDismisses`: a click started this,
    /// and the click is already an outside interaction that collapses the
    /// card; a press now would interrupt that collapse and leave it open.
    private func closeCard(why: String, mouseDismisses: Bool) async {
        let probe = await cardProbe()
        guard probe.open else { return }
        let owner = probe.owners.first { !$0.isEmpty }
        let started = Date()
        if mouseDismisses {
            PelmetLog.log("livemirror: card open (\(why)) — the click closes it")
        } else {
            PelmetLog.log("livemirror: card open (\(why)) — closing it")
            await pressPill(why, name: owner)
        }
        for _ in 0..<14 {
            try? await Task.sleep(for: .milliseconds(100))
            if !(await cardProbe()).open {
                PelmetLog.log("livemirror: card closed \(Int(-started.timeIntervalSinceNow * 1000))ms after (\(why))")
                return
            }
        }
        PelmetLog.log("livemirror: card still open 1.4s after (\(why))\(mouseDismisses ? " — pressing the pill" : "")")
        if mouseDismisses { await pressPill(why, name: owner) }
    }

    private func startLoop() {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.backdropGeneration += 1
                    self.keptPictures = [:]
                    self.noRoom = nil
                    guard self.isActive, !self.exiting else { return }
                    // A start or a retake in flight built its sides and covers
                    // for the old displays: it finishes, then leaves
                    // (`leaveForDisplayChange`).
                    if self.entering {
                        self.displaysChangedWhileEntering = true
                        PelmetLog.log("livemirror: displays changed while live mode starts — it leaves once the start has settled")
                        return
                    }
                    PelmetLog.log("livemirror: displays changed — leaving live mode, it re-enters")
                    await self.exit("displays changed")
                }
            }
        }
        if spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.lastSpaceChange = Date()
                    self?.barlessReadAt = .distantPast
                    self?.watchBarAfterSpaceChange()
                    self?.backdropGeneration += 1
                    await self?.backdropMayHaveChanged("the Space changed")
                }
            }
        }
        if themeObserver == nil {
            themeObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
            ) { [weak self] _ in Task { @MainActor in self?.backdropGeneration += 1; await self?.backdropMayHaveChanged("the appearance changed") } }
        }
        if wallpaperWatch == nil { watchWallpaperIndex() }
        if activateObserver == nil {
            // The menus on the left are the frontmost app's: a longer set
            // under a cover would be a picture of nothing.
            activateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in Task { @MainActor in await self?.menusMayHaveChanged() } }
        }
        startOrderKeeper()
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let desired = self.desired
                if self.entering || self.exiting || self.handingOver {
                    // a step is running
                } else if !desired, !self.isActive {
                    // Nothing to mirror and nothing held: no loop, no keeper,
                    // no observers until an activity starts again.
                    self.stopLoop()
                    return
                } else if desired, !self.isActive {
                    if let why = await self.cannotEnter() {
                        if why != self.lastBlockedWhy { self.lastBlockedWhy = why; PelmetLog.log("livemirror: waiting to enter — \(why)") }
                    } else {
                        self.lastBlockedWhy = ""
                        self.allOffClock.reset()
                        await self.enter()
                    }
                } else if !desired, self.isActive {
                    let why = self.cardEnded.map { "the card hold ended (\($0))" } ?? (self.enabled ? "activity ended" : "setting turned off")
                    self.cardEnded = nil
                    await self.exit(why)
                } else if self.isActive, !ScreenRecordingAccess.isGranted {
                    await self.exit("no Screen Recording")
                } else if self.isActive, let gone = self.barGoneWhy(maxAge: 1) {
                    await self.exit(gone)
                } else if self.isActive {
                    await self.tick()
                    // Every pill off for the whole grace, not one tick: right
                    // after a start the only pill up can be one turned off
                    // while the new activity's pill is still on its way.
                    let allOff = self.isActive && self.card == nil && !self.entering && !self.exiting && !self.handingOver
                        && self.hiddenOut == nil && self.pendingReveal == nil && self.everyPillOff()
                    if self.allOffClock.due(allOff: allOff, now: Date(), grace: Self.noPillGrace) {
                        self.standDownForPillsOff()
                        await self.exit("every pill is turned off")
                    }
                }
                let rest = self.nextPoll()
                try? await Task.sleep(for: rest, tolerance: rest >= Self.pollInterval ? .milliseconds(50) : .zero)
                // The net is counted in quarter seconds.
                self.tickStep = rest == Self.pollIdle ? 2 : 1
            }
        }
    }

    /// The loop's rest: quick while a pill waits for its first still or a
    /// changed look settles (the still follows within a tick of being
    /// ready), otherwise the usual quarter second.
    private func nextPoll() -> Duration {
        guard isActive, !entering, !exiting, !handingOver else { return Self.pollInterval }
        let waiting = sides.contains { $0.mirrors.contains { !$0.dropped && !$0.provisional && ($0.placeCandidate != nil && $0.rough == 0 || $0.lookCandidate != nil) } }
        if waiting { return .milliseconds(60) }
        let moving = sides.contains { $0.mirrors.contains { !$0.provisional && ($0.settle.moving || $0.clock.next == nil && ($0.textChangedAt.map { Date().timeIntervalSince($0) < 5 } ?? false)) } }
        let still = !moving && card == nil && hiddenOut == nil && pendingReveal == nil && !retaking && noPillSince == nil && Self.secondsSinceInput() >= ConcealGhostOverlay.inputRest
        return still ? Self.pollIdle : Self.pollInterval
    }

    /// Everything `startLoop` started, ended: idle live mode costs nothing.
    private func stopLoop() {
        PelmetLog.log("livemirror: idle — loop, order keeper and observers stopped")
        loop?.cancel(); loop = nil
        orderKeeper?.cancel(); orderKeeper = nil
        ConcealGhostOverlay.onNewCover = nil
        ConcealGhostOverlay.onCoverLeft = nil
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        if let o = spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); spaceObserver = nil }
        if let o = activateObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); activateObserver = nil }
        if let o = themeObserver { DistributedNotificationCenter.default().removeObserver(o); themeObserver = nil }
        wallpaperWatch?.cancel(); wallpaperWatch = nil
        clockLoop?.cancel(); clockLoop = nil
        kept = [:]; remembered = [:]; keptPictures = [:]
        cardEnded = nil
        noRoom = nil
        noRoomStrikes = 0
        resetRunState()
    }

    /// The bar is out for a reason of its own: a reveal, a section out
    /// beyond the anchor, an anchor on its way. A display that shows every
    /// icon keeps Hidden out on every bar (`TransitionCoordinator.anchored`)
    /// and holds the displays that conceal under pictures of the bare bar:
    /// that alone is no reason to wait. Live mode covers those displays
    /// itself and leaves the one that shows all as it is.
    private var barIsOut: Bool {
        guard let appState else { return true }
        if appState.isRevealed { return true }
        let out = appState.currentRevealedSections
        if out.isEmpty { return false }
        let t = appState.transitions
        return !(t.anchored && t.anchorTarget && out == t.anchoredSections && t.anchoredSections == [.hidden])
    }

    /// Hidden is out on every bar for a display that shows all icons.
    private var underAnchor: Bool { appState?.transitions.anchored ?? false }

    private func cannotEnter() async -> String? {
        guard let appState else { return "no app state" }
        if card == nil, Date() < retryNotBefore { return holdOffWhy }
        if card == nil, let display = noRoom?.display {
            // The chevron's window follows the active display: only its place
            // on the bar that ran out of room says anything about it.
            let chevron = appState.hiddenLineFrame.flatMap { frame in
                NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }?.directDisplayID == display ? frame : nil
            }
            guard let why = noRoom?.hold.ends(count: activityCount, chevronX: barIsOut ? nil : chevron?.minX, at: Date()) else {
                return "no room for the pills beside Dimble's icon — waiting for an activity to end or an icon to leave"
            }
            PelmetLog.log("livemirror: \(why) — the bar is tried again")
            noRoom = nil
        }
        if !ScreenRecordingAccess.isGranted { return "no Screen Recording" }
        // Nothing to film when every display shows all its icons (`enter`
        // would only call the start off, again and again).
        let conceals = NSScreen.screens.contains {
            appState.settings.behavior(forDisplayUUID: $0.displayUUIDString) != .alwaysShowAll
        }
        if !conceals { return "no display conceals — every display shows all its icons" }
        if barIsOut { return "the bar is out" }
        if appState.isTransitioning { return "a transition runs" }
        if appState.panelShowsReveal { return "the panel is up" }
        if appState.liftHoldReason != nil { return "a lift has the bar" }
        if appState.transitions.coversInFlight { return "a cover is still up" }
        // Its covers would go up over the pass's reveal, and the pass would
        // film nothing and conceal under them.
        if appState.transitions.passInFlight { return "a picture pass has the bar" }
        // With the icon off the line is a Visible icon's edge (`AppState.hiddenLineFrame`, #229).
        if appState.hiddenLineFrame == nil {
            return appState.settings.showStatusItem ? "no chevron window" : "no Visible icon to end the covers at"
        }
        if !(await appState.engine.holdsAssertion) { return "no assertion held — the pill shows on its own" }
        let gone = readBarless(maxAge: 0.5)
        if !gone.isEmpty {
            let screens = NSScreen.screens.compactMap { screen in
                screen.directDisplayID.map { (id: $0, conceals: appState.settings.behavior(forDisplayUUID: screen.displayUUIDString) != .alwaysShowAll) }
            }
            guard Self.leftOut(barless: gone, screens: screens, separateSpaces: NSScreen.screensHaveSeparateSpaces) != nil else {
                return "no bar drawn on display \(Self.list(gone)) (a full-screen app)"
            }
            // Its bar may be down under the pointer: a start would cover the
            // others and leave it showing every hidden icon.
            if let id = Self.pointerAtTop(NSEvent.mouseLocation, of: Self.frames(gone), within: Self.barRevealBand) {
                return "the pointer is at the top of display \(id), which has no bar drawn — its bar may be down"
            }
        }
        if !barsBack.isEmpty {
            let since = barsBackSince ?? .distantPast
            let withSpace = abs(since.timeIntervalSince(lastSpaceChange)) < 3
            let settle = withSpace ? Self.barBackSettle : Self.barBackQuietSettle
            guard Date().timeIntervalSince(since) >= settle else {
                return "display \(Self.list(barsBack))'s bar is back\(withSpace ? " with the Space" : ", no Space change (a hover?)") — waiting \(Int(settle))s for it to stay"
            }
            barsBack = []
        }
        return nil
    }

    /// The displays a start leaves out (those with no bar drawn), or nil
    /// when live mode can't run anywhere: no display that conceals has a
    /// bar, or without separate Spaces (only the main display has a bar).
    nonisolated static func leftOut(barless: Set<CGDirectDisplayID>, screens: [(id: CGDirectDisplayID, conceals: Bool)], separateSpaces: Bool) -> Set<CGDirectDisplayID>? {
        guard !barless.isEmpty else { return [] }
        guard separateSpaces, screens.contains(where: { $0.conceals && !barless.contains($0.id) }) else { return nil }
        return barless.intersection(screens.map(\.id))
    }

    /// The display among `screens` whose top `band` points hold `point`
    /// (global Cocoa coordinates), or nil.
    nonisolated static func pointerAtTop(_ point: NSPoint, of screens: [(id: CGDirectDisplayID, frame: NSRect)], within band: CGFloat) -> CGDirectDisplayID? {
        screens.first { point.x >= $0.frame.minX && point.x < $0.frame.maxX && point.y <= $0.frame.maxY && $0.frame.maxY - point.y <= band }?.id
    }

    private static func frames(_ ids: Set<CGDirectDisplayID>) -> [(id: CGDirectDisplayID, frame: NSRect)] {
        NSScreen.screens.compactMap { screen in screen.directDisplayID.flatMap { ids.contains($0) ? (id: $0, frame: screen.frame) : nil } }
    }

    private static func list(_ ids: Set<CGDirectDisplayID>) -> String {
        ids.sorted().map(String.init).joined(separator: ", ")
    }

    // MARK: Geometry

    private var primaryHeight: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }
    private var primaryMaxX: CGFloat { NSScreen.screens.first?.frame.maxX ?? 0 }

    /// The chevron's left edge on `side`'s display: its window's offset from
    /// its own display's right edge, translated (the bars mirror right-anchored).
    private func chevronMinX(_ chevron: NSRect, on side: Side) -> CGFloat {
        let home = NSScreen.screens.first { NSMouseInRect(NSPoint(x: chevron.midX, y: chevron.midY), $0.frame, false) } ?? side.screen
        return chevron.minX + (side.screen.frame.maxX - home.frame.maxX)
    }

    /// Where a cover on `side` ends: the « on a display that conceals; on one
    /// that shows every icon, the left edge of the Hidden icons (they stay
    /// out, the cover is only over what the assertion hides left of them).
    private func coverEnd(_ chevron: NSRect, on side: Side) -> CGFloat {
        if side.showsAll || isOut(side), let edge = side.runEdge { return gapApplies(side)?.plan.run.upperBound ?? edge }
        return chevronMinX(chevron, on: side)
    }

    /// A closed gap that belongs on this bar now: its cover ends at the Hidden
    /// icons, and at the edge it was filmed against (an always-show bar's
    /// edge is read with the « and its walks can be newer).
    private func gapApplies(_ side: Side) -> (plan: GapPlan, layer: CALayer, filmedAt: Date)? {
        guard let gap = side.gap, side.showsAll || isOut(side), let edge = side.runEdge,
              abs(edge - gap.plan.run.lowerBound) < 1 else { return nil }
        return gap
    }

    /// A display that shows every icon: the left edge of its Hidden icons
    /// (the leftmost visible one when it has none) and the span of the Always
    /// Hidden icons, from a fresh walk of the agent's bar for that display.
    /// `edge` false: the Always Hidden icons alone (`coverStrays`), the cover
    /// stays where it ends.
    private func measureRunEdge(_ side: Side, fresh: Bool = true, edge: Bool = true) async {
        guard let appState else { return }
        if fresh { _ = await appState.engine.freshSnapshot() }
        let copies = await appState.engine.barCopies()
        let controls = await appState.engine.barControls()
        let model = appState.settings.sectionModel
        let bounds = side.bounds
        let alone = await appState.engine.itemsShownAlone().union(appState.ownItemsOutOnRule())
        var hiddenAt: [(x: CGFloat, held: Bool)] = [], droppedAt: [CGFloat] = [], visible: CGFloat?
        var always: ClosedRange<CGFloat>?
        var drawn: [CGRect] = []
        var drawnIDs: [ItemID] = []
        var walked: [(id: ItemID, frame: CGRect)] = []
        var read = false
        // A hiding bar's icon left of its cover is not in the run the cover
        // hides. With macOS's own « open the Hidden icons stand left of the
        // notch, shown by it, and their edge there (572, the cover from 1012)
        // left every reveal covered until the « shut (2026-11-20).
        let from = !side.showsAll && side.cover != nil ? side.coverMinX : -CGFloat.greatestFiniteMagnitude
        // An icon behind macOS's « is shown by it, so it stands at the «.
        // Its frame is a stack that reaches left into the pill before the «
        // (Folder Peek 1144..1181, the « 1163..1181, AV Controls 1102..1148),
        // and a reveal ended the cover inside that pill: its right cap showed
        // past the cover (2026-11-20).
        let toggles = await Task.detached { OverflowToggle.toggleFrames(onDisplay: bounds) }.value
        for (id, rects) in copies {
            guard var r = rects.first(where: { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.midX >= from }) else { continue }
            read = true
            let held = toggles.first { min($0.maxX, r.maxX) - max($0.minX, r.minX) > 4 }
            if let held {
                r = CGRect(x: held.minX, y: r.minY, width: held.width, height: r.height)
            }
            walked.append((id, r))
            switch model.section(of: id) {
            case .hidden where appState.isDroppedWhenHiding(id): droppedAt.append(r.minX)
            case .hidden: hiddenAt.append((r.minX, held != nil))
            case .visible: visible = min(visible ?? r.minX, r.minX)
            case .alwaysHidden:
                always = min(always?.lowerBound ?? r.minX, r.minX)...max(always?.upperBound ?? r.maxX, r.maxX)
                // One a show rule or a press brought out is meant to show,
                // one behind macOS's « is not drawn where it stands.
                // A press keys what it holds out by section key, the walk by
                // the bar's own id: either one.
                if held == nil, !alone.contains(id), !alone.contains(id.sectionKey) { drawn.append(r); drawnIDs.append(id) }
            }
        }
        let hidden = Self.hiddenEdge(hiddenAt, dropped: droppedAt, always: drawn, showsAll: side.showsAll)
        // An unreadable bar tells nothing: what was read stands. (On a bar
        // that shows every icon no edge is the «: a cover over every Hidden
        // icon, and the picture now reaches that far.)
        if edge, read || !side.showsAll {
            side.runEdge = hidden ?? visible
            side.alwaysRun = always
        }
        if read || !copies.isEmpty && !side.showsAll, !Task.isCancelled {
            side.alwaysDrawn = drawn
            side.alwaysDrawnIDs = drawnIDs
            // The agent lists a control once per bar window, and the active
            // display has two: one per place.
            var places: Set<Int> = []
            side.controlsDrawn = controls.map(\.frame).filter {
                bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.midX >= from && places.insert(Int($0.minX.rounded())).inserted
            }
            side.drawnHiddenEdge = hidden
            side.walked = walked
            side.walks &+= 1
            side.walkedAt = Date()
            side.walkChevron = appState.hiddenLineFrame?.minX
            noteGapPlan(side, edgeRead: edge && (read || !side.showsAll))
        }
    }

    /// Where the Hidden icons begin: the leftmost one. Not one `held` behind
    /// macOS's « with Always Hidden icons between it and the first Hidden one
    /// drawn: a hover ended the cover at that « and left their whole width
    /// blank (OpenClip at the «, 243 pt to Fizz, 2026-12-23). A bar that shows
    /// every icon keeps the « in reach.
    /// `dropped`: Hidden icons no other reveal shows (`isDroppedWhenHiding`).
    /// Apply can't move them, so one with Always Hidden icons between it and
    /// the rest stays covered, on every bar: a hover showed it with their
    /// width blank beside it (OpenClip Dev, 217 pt, 2026-12-24).
    nonisolated static func hiddenEdge(_ hidden: [(x: CGFloat, held: Bool)], dropped: [CGFloat], always: [CGRect], showsAll: Bool) -> CGFloat? {
        let edge = hiddenEdge(hidden, always: always, showsAll: showsAll)
        let beside = dropped.filter { x in !always.contains { $0.midX > x && $0.midX < edge ?? .infinity } }.min()
        return [edge, beside].compactMap { $0 }.min()
    }

    nonisolated static func hiddenEdge(_ hidden: [(x: CGFloat, held: Bool)], always: [CGRect], showsAll: Bool) -> CGFloat? {
        guard let first = hidden.map(\.x).min(), !showsAll,
              let drawn = hidden.filter({ !$0.held }).map(\.x).min(), first < drawn,
              always.contains(where: { $0.midX > first && $0.midX < drawn }) else { return hidden.map(\.x).min() }
        return drawn
    }

    /// The last walk's `GapPlan`, and a closed gap filmed for another one
    /// gone: the bar beneath moved, the slid icons would stand wrong or over
    /// an icon (`coverStrays` ends the cover at the Hidden icons again).
    /// `edgeRead`: the walk read the cover's end too, and its caller ends
    /// the cover there: a bar that slid as a whole (the « moved) keeps its
    /// slid icons, moved with it.
    private func noteGapPlan(_ side: Side, edgeRead: Bool) {
        let plan = Self.closesGap ? side.drawnHiddenEdge.flatMap { edge in
            Self.gapPlan(side.walked, strays: Self.strayIDs(side.alwaysDrawnIDs, side.alwaysDrawn, past: edge), edge: edge)
        } : nil
        side.gapWanted = plan
        if let plan {
            if !(side.gapSeen.map { $0.plan.same(as: plan) } ?? false) { side.gapSeen = (plan, side.walkedAt) }
        } else {
            side.gapSeen = nil
        }
        // A stray with no plan: what the walk read around it, once per change.
        if plan == nil, Self.closesGap, let edge = side.drawnHiddenEdge,
           case let strays = Self.strayIDs(side.alwaysDrawnIDs, side.alwaysDrawn, past: edge), !strays.isEmpty {
            let end = side.alwaysDrawn.map(\.maxX).max() ?? edge
            let near = side.walked.filter { $0.frame.maxX > edge - 40 && $0.frame.minX < end + 40 }.sorted { $0.frame.minX < $1.frame.minX }
            let note = near.map { "\($0.id.rawValue.split(separator: ":").last ?? "") \(Int($0.frame.minX))..\(Int($0.frame.maxX))" }.joined(separator: ", ")
            if note != side.gapNote {
                side.gapNote = note
                PelmetLog.log("livemirror: display \(side.id) the blank beside [\(strays.map(\.rawValue).joined(separator: ", "))] stays — the walk from the Hidden edge \(Int(edge)): \(note)")
            }
        }
        if side.gap == nil, let plan, let kept = side.gapKept, kept.plan.sameShape(as: plan),
           Date().timeIntervalSince(kept.filmedAt) < Self.graphicRefresh {
            side.gapKept = nil
            side.gap = (plan, kept.layer, kept.filmedAt)
            side.gapMoved = true
            recheckGap(side)
            PelmetLog.log("livemirror: display \(side.id) the icons beside the stray read as before — the slid icons back, no film")
            return
        }
        if edgeRead, let gap = side.gap, let plan, gap.plan.moved(by: plan.run.lowerBound - gap.plan.run.lowerBound).same(as: plan) {
            if !gap.plan.same(as: plan) {
                side.gapMoved = true
                recheckGap(side)
            }
            side.gap = (plan, gap.layer, gap.filmedAt)
            return
        }
        guard let gap = side.gap, !(plan.map { gap.plan.same(as: $0) } ?? false) else { return }
        side.gap = nil
        side.gapKept = gap
        if side.gapAttached != nil {
            side.gapShrink = true
            recheckGap(side)
        }
        PelmetLog.log("livemirror: display \(side.id) the icons under the closed gap moved (\(plan.map { "\(Int($0.run.lowerBound))..\(Int($0.run.upperBound))" } ?? "no stray")) — the slid icons go")
    }

    /// The blank a stray leaves is closed unless `pelmet.closeStrayGap` is
    /// false: then each stray gets a patch and nothing moves.
    private static var closesGap: Bool { UserDefaults.standard.object(forKey: "pelmet.closeStrayGap") as? Bool ?? true }

    /// A walk moved or dropped the closed gap: the cover's end follows once
    /// the move under way has arrived, whoever walked (`coverStrays`).
    private func recheckGap(_ side: Side) {
        let wait = max(0, side.endArrives?.timeIntervalSinceNow ?? 0) + 0.02
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak side] in
            guard let self, let side, self.isActive, side.gapShrink || side.gapMoved else { return }
            self.coverStrays(side)
        }
    }

    /// Whether a film for `plan` may be taken now: soon after the walk it
    /// came from, with the « where that walk had it, once walks `gapSteady`
    /// apart agree on it, and not within `graphicRefresh` of a failed one
    /// for the same icons wherever they stood (30 s for others: walks that
    /// disagree don't film again and again).
    private func canFilmGap(_ side: Side, _ plan: GapPlan) -> Bool {
        guard !side.gapFilming, !coverLifted, !missionControlUp, Date().timeIntervalSince(side.walkedAt) < 1.5, chevronStill(side),
              let seen = side.gapSeen, seen.plan.same(as: plan), side.walkedAt.timeIntervalSince(seen.at) >= Self.gapSteady
        else { return false }
        guard let failed = side.gapFailed else { return true }
        let since = Date().timeIntervalSince(failed.at)
        return since > Self.graphicRefresh || !failed.plan.sameShape(as: plan) && since > 30
    }
    private static let gapSteady: TimeInterval = 1

    /// The « where the last walk had it: the bar hasn't slid since.
    private func chevronStill(_ side: Side) -> Bool {
        guard let stood = side.walkChevron, let now = appState?.hiddenLineFrame?.minX else { return true }
        return abs(now - stood) < 0.5
    }

    /// The spans of the Always Hidden icons that reach past `end`, where the
    /// cover stops: nothing is over them. Side by side ones are one span,
    /// and a span is wide enough to crop.
    nonisolated static func strays(_ always: [CGRect], past end: CGFloat) -> [ClosedRange<CGFloat>] {
        var out: [ClosedRange<CGFloat>] = []
        for r in always.filter({ $0.maxX > end + 4 }).sorted(by: { $0.minX < $1.minX }) {
            if let last = out.last, r.minX - last.upperBound < 2 {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, r.maxX)
            } else {
                out.append(r.minX...r.maxX)
            }
        }
        return out.map { span in
            let short = max(0, 24 - (span.upperBound - span.lowerBound)) / 2
            return (span.lowerBound - short)...(span.upperBound + short)
        }
    }

    /// Which of `ids` (`frames` in the same order) reach past `end`: the
    /// icons `strays` makes the spans of.
    nonisolated static func strayIDs(_ ids: [ItemID], _ frames: [CGRect], past end: CGFloat) -> [ItemID] {
        zip(ids, frames).filter { $0.1.maxX > end + 4 }.map(\.0)
    }

    /// The strays' blank closed: every other icon from `edge` (the leftmost
    /// Hidden one) to the last stray slides right by the widths of the strays
    /// right of it, where macOS puts it once they're hidden. `icons` is the
    /// whole walk of the bar, the strays in it. Nil with no stray, or unless
    /// the run is wholly icons the walk read, side by side (gaps up to 4pt,
    /// overlaps up to 2): an icon it missed would sit hidden under the cover.
    /// MenuBarAgent's icons read without the room macOS keeps around them
    /// (Battery 4934..4960 between Bitwarden ending at 4926 and Snib from
    /// 4968, the LG, 2026-11-26): the slot they leave is that much wider.
    /// An app's own icon reads with its room, side by side with the next.
    nonisolated static func padded(_ id: ItemID) -> Bool {
        id.rawValue.hasPrefix("status:com.apple.MenuBarAgent::")
    }

    nonisolated static func gapPlan(_ icons: [(id: ItemID, frame: CGRect)], strays: [ItemID], edge: CGFloat) -> GapPlan? {
        let stray = Set(strays)
        guard let last = icons.filter({ stray.contains($0.id) }).max(by: { $0.frame.maxX < $1.frame.maxX }),
              last.frame.maxX > edge + 4 else { return nil }
        let end = last.frame.maxX
        let run = icons.filter { $0.frame.maxX > edge + 2 && $0.frame.minX < end - 2 }.sorted { $0.frame.minX < $1.frame.minX }
        guard let first = run.first, abs(first.frame.minX - edge) <= 2,
              run.allSatisfy({ $0.frame.minX >= edge - 2 && $0.frame.maxX <= end + 2 })
        else { return nil }
        // The icon right of the last stray, its slot's end. None: the stray
        // ends the run, and only one read with its room can.
        let next = icons.filter { $0.frame.minX >= end - 2 && $0.frame.minX <= end + 20 }.min { $0.frame.minX < $1.frame.minX }
        let row = run + (next.map { [$0] } ?? [])
        // Where each icon's slot meets the next one's: the room between them
        // is MenuBarAgent's, half each when both are, and only that room:
        // a wider space may hold an icon the walk missed.
        var cuts: [CGFloat] = []
        for (a, b) in zip(row, row.dropFirst()) {
            let gap = b.frame.minX - a.frame.maxX
            let pa = padded(a.id), pb = padded(b.id)
            guard gap >= -2, gap <= 4 + (pa ? 8 : 0) + (pb ? 8 : 0) else { return nil }
            cuts.append(pa == pb ? a.frame.maxX + gap / 2 : pa ? b.frame.minX : a.frame.maxX)
        }
        if next == nil {
            guard !padded(last.id) else { return nil }
            cuts.append(end)
        }
        func slot(_ i: Int) -> CGFloat { cuts[i] - (i == 0 ? run[0].frame.minX : cuts[i - 1]) }
        let slides = run.indices.filter { !stray.contains(run[$0].id) }.map { i in
            let by = run.indices.filter { $0 > i && stray.contains(run[$0].id) }.reduce(0) { $0 + slot($1) }
            return GapPlan.Slide(id: run[i].id, from: run[i].frame.minX, to: run[i].frame.minX + by, width: run[i].frame.width)
        }
        guard !slides.isEmpty else { return nil }
        let width = run.indices.filter { stray.contains(run[$0].id) }.reduce(0) { $0 + slot($1) }
        return GapPlan(run: edge...cuts[run.count - 1], width: width, icons: slides)
    }

    /// The cover on a bar whose Hidden icons are out ends at the leftmost of
    /// them, and macOS draws every icon right of there: an Always Hidden one
    /// that ended up among them showed (Battery between two Hidden icons, on
    /// the LG all through a call and on the MacBook at each hover,
    /// 2026-11-25). A patch of the same picture goes over each, beneath the
    /// cover: an end on its way out or back passes over it, and a mirror in
    /// the cover is never under it. `leaving`: whatever live mode is doing.
    private func coverStrays(_ side: Side, leaving: Bool = false) {
        // On the way out the patches stay as they are (`patchesLeave`), and a
        // bar live mode has let go of gets none.
        guard leaving || !exiting && !handingOver, sides.contains(where: { $0 === side }) else { return }
        let open = side.cover != nil && assertionDropped && (side.showsAll || isOut(side))
        // A closed gap went with the bar beneath: the cover ends at the
        // Hidden icons again (this runs once more from `buildCover`).
        if side.gapShrink {
            side.gapShrink = false
            side.gapMoved = false
            if open, !leaving, let chevron = lastChevron {
                let right = coverEnd(chevron, on: side) - 1
                if side.coverMaxX > right + 0.5 {
                    _ = buildCover(side, left: side.coverMinX, right: right, why: "strays")
                    return
                }
            }
        }
        if side.gapMoved {
            side.gapMoved = false
            if open, !leaving, !entering, gapApplies(side) != nil, let chevron = lastChevron {
                if abs(side.coverMaxX - (coverEnd(chevron, on: side) - 1)) <= 0.5 {
                    layoutMirrors(side)
                } else if applyGap(side, slide: false) {
                    return
                }
            }
        }
        // A Control Center control past the end gets the same patch: no
        // reveal outside live mode shows one (macOS hides them under every
        // hide), so none shows here either (2026-12-04).
        let controlsPast = open ? side.controlsDrawn.filter { $0.maxX > side.coverMaxX + 4 } : []
        let alwaysPast = open && side.alwaysDrawn.contains { $0.maxX > side.coverMaxX + 4 }
        let who = [alwaysPast ? "Always Hidden" : nil, controlsPast.isEmpty ? nil : "\(controlsPast.count) Control Center control(s)"]
            .compactMap { $0 }.joined(separator: " and ")
        var spans = open ? Self.strays(side.alwaysDrawn + side.controlsDrawn, past: side.coverMaxX) : []
        // The patch only hides it, a blank where it stands: the keeper puts
        // it back once live mode lets go of the bar, which at rest it can't
        // tell is out of place (2026-11-26).
        // Judged against the Hidden icons of the same walk, never the cover's
        // end, and told each walk once, an empty one too: two in a row that
        // find it back in place take the carry back. Not while live mode
        // starts: the bar is still being laid out.
        if open, !entering, side.toldWalk != side.walks, let edge = side.drawnHiddenEdge {
            side.toldWalk = side.walks
            appState?.grouper.liveModeStrays(Self.strayIDs(side.alwaysDrawnIDs, side.alwaysDrawn, past: edge), on: side.id)
        }
        // The blank itself closes once the icons left of it are filmed
        // (`filmGap`; again now and then, `refreshGap`). A hiding bar's are
        // filmed while Hidden is in (`prefilmGap`), never at a hover: a film
        // lights the capture indicator.
        if open, side.showsAll, !leaving, !retaking, !entering, side.gap == nil, let plan = side.gapWanted,
           canFilmGap(side, plan), let edge = side.runEdge, abs(edge - plan.run.lowerBound) < 1,
           // A film of the run would take a control in it along, slid.
           !side.controlsDrawn.contains(where: { plan.run.contains($0.midX) }) {
            filmGap(side, plan)
        }
        let shift = side.screen.frame.maxX - primaryMaxX
        var pieces: [ConcealGhostOverlay.BarSnapshot] = []
        if let picture = side.picture.map({ side.shade?.over($0) ?? $0 }) {
            pieces = spans.flatMap { span in
                coverSpan(left: span.lowerBound, right: span.upperBound, shift: shift)
                    .map { ConcealGhostOverlay.cropped([picture], toPrimaryX: $0) } ?? []
            }
        }
        let note = spans.map { "\(Int($0.lowerBound))..\(Int($0.upperBound))" }.joined(separator: ", ")
        // Right of the « the picture has nothing to put over it.
        if pieces.count < spans.count, note != side.strayNote {
            PelmetLog.log("livemirror: display \(side.id) \(who) past the cover's end \(note) — \(spans.count - pieces.count) past the picture too, left as it is")
        }
        side.strayNote = note
        if pieces.isEmpty { spans = [] }
        let old = side.patch
        if let old, !spans.isEmpty, old.drawnAt == side.drawnAt, old.spans.count == spans.count,
           zip(old.spans, spans).allSatisfy({ abs($0.lowerBound - $1.lowerBound) < 0.5 && abs($0.upperBound - $1.upperBound) < 0.5 }) { return }
        side.patch = nil
        if !spans.isEmpty, let set = ConcealGhostOverlay.begin(from: pieces, safety: Self.coverSafety, holdsBar: true) {
            side.patch = (set, spans, side.drawnAt)
            for overlay in set.members {
                overlay.panelShadeInPicture = side.pictureHoldsPanelShade
                overlay.isLiveCover = true
                overlay.setClickHook { [weak self, weak side] point, event in
                    guard let self, let side else { return }
                    self.clicked(side, at: point, event: event)
                }
                if pressPassesClicks { overlay.passClicks(true) }
                if let cover = side.cover?.members.first { overlay.order(beneath: cover) }
                if coverLifted { overlay.setShown(false) }
            }
            PelmetLog.log("livemirror: display \(side.id) \(who) past the cover's end \(note) — patched (\(set.ids))")
        }
        guard let old else { return }
        guard side.cover != nil else { old.set.dismiss(); return }
        // Until the new patch is on screen, or the cover is whole again over
        // a hiding bar (its end fades back over this).
        let linger = side.patch == nil && !side.showsAll ? Self.patchLinger : 0.12
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) { old.set.dismiss() }
    }
    private static let patchLinger: TimeInterval = 0.6

    /// The assertion is about to come back: the Always Hidden icons leave,
    /// and the Hidden ones slide to where the patches are. A fade, and before
    /// the swap: once it has landed the main thread can stall for seconds on
    /// the agent, and a patch taken off by a timer then sat on the icon that
    /// had slid under it for 2 s (2026-11-25). All of it at the end: an icon
    /// fading beneath showed through an even one.
    private func patchesLeave() {
        for side in sides {
            side.alwaysDrawn = []
            side.alwaysDrawnIDs = []
            side.drawnHiddenEdge = nil
            // A closed gap stays drawn: the Hidden icons slide to where it
            // has them as the strays leave, and its cover goes as it goes.
            side.gapWanted = nil
            side.gapKept = nil
            for patch in side.patch?.set.members ?? [] { patch.fadeOut(duration: Self.patchLeave, controlPoints: (1, 0, 1, 0)) }
            side.patch = nil
        }
    }
    /// The icons beneath are gone in about 0.3 s (filmed 2026-11-25).
    private static let patchLeave: TimeInterval = 0.3

    /// Films the icons left of the strays where they stand (the assertion is
    /// down, every icon out, under the cover or not) and draws them slid
    /// right over the blank, where macOS puts them once the strays are
    /// hidden: their ink from the screen where the bar's own window has ink
    /// (`aloneImage`), on clear, over the cover's bare bar. Then the cover
    /// ends past them (`applyGap`). Filmed for a plan the walk no longer
    /// has, it is dropped; not filmed, nothing moves and the patch stays.
    private func filmGap(_ side: Side, _ plan: GapPlan) {
        side.gapFilming = true
        Task { @MainActor [weak self, weak side] in
            defer { side?.gapFilming = false }
            guard let self, let side else { return }
            let started = Date()
            let stood = self.appState?.hiddenLineFrame?.minX
            let cover = side.cover?.ids
            let ids = Set(plan.icons.compactMap { Self.axIdentifier($0.id) })
            let said = await Task.detached(priority: .userInitiated) { Self.agentItems(ids) }.value.mapValues(\.said)
            let image = await self.gapImage(side, plan)
            // The capture indicator's move, if any, comes this long after (`takeIcons`).
            if image != nil { try? await Task.sleep(for: .milliseconds(350)) }
            guard self.isActive, !self.entering, !self.exiting, !self.handingOver, self.assertionDropped,
                  self.sides.contains(where: { $0 === side }), side.cover != nil
            else { return }
            guard let wanted = side.gapWanted, wanted.same(as: plan) else {
                PelmetLog.log("livemirror: display \(side.id) the bar moved while the icons beside the stray were filmed — again at the next walk")
                return
            }
            // The film lit the capture indicator and the bar slid with it
            // (up to 27.2): the icons were caught part-way. Again once a
            // walk has the bar where it stands.
            if let stood, let now = self.appState?.hiddenLineFrame?.minX, abs(now - stood) > 0.5 {
                PelmetLog.log("livemirror: display \(side.id) the « moved \(Int(stood)) → \(Int(now)) while the icons beside the stray were filmed — again at the next walk")
                return
            }
            guard let image else {
                // A reveal (or Mission Control, a lift, a retake) came while
                // filming: not a failure, filmed again once the icons hide.
                // A cover rebuilt meanwhile (a hover come and gone) was in neither capture's leave-out list.
                if !(side.showsAll || !self.isOut(side)) || self.retaking || self.missionControlUp || self.coverLifted || side.cover?.ids != cover {
                    PelmetLog.log("livemirror: display \(side.id) the film of the icons beside the stray gave way to a reveal — again once they hide")
                    return
                }
                side.gapFailed = (plan, Date())
                PelmetLog.log("livemirror: display \(side.id) the icons beside the stray (\(Int(plan.run.lowerBound))..\(Int(plan.run.upperBound))) couldn't be filmed — the patch stays, nothing moves")
                return
            }
            side.gapSaid = said
            if let gap = side.gap, gap.plan.same(as: plan) {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                gap.layer.contents = image
                CATransaction.commit()
                side.gap = (plan, gap.layer, Date())
                return
            }
            let layer = CALayer()
            layer.contents = image
            layer.contentsScale = side.scale
            side.gap = (plan, layer, Date())
            side.gapKept = nil
            PelmetLog.log("livemirror: display \(side.id) icons beside the stray filmed in \(Int(-started.timeIntervalSinceNow * 1000))ms — [\(plan.icons.map { "\($0.id.rawValue) \(Int($0.from))→\(Int($0.to))" }.joined(separator: ", "))], the blank \(Int(plan.width))pt")
            self.applyGap(side)
        }
    }

    /// The slid icons over [`plan.start`, the run's end], clear between
    /// them; nil when the bar or its glyphs can't be filmed, or an icon
    /// shows no ink (missed by the film, it would be left hidden).
    private func gapImage(_ side: Side, _ plan: GapPlan) async -> CGImage? {
        // A cover can't end past its picture (a bar that shows every icon,
        // not under the anchor, is pictured to the Hidden icons only): no
        // film, which would light the capture indicator for nothing.
        func failed(_ why: String) -> CGImage? {
            PelmetLog.log("livemirror: display \(side.id) film beside the stray: \(why)")
            return nil
        }
        // The picture's frame and the plan are both in the display's own
        // global x.
        guard let picture = side.picture, picture.windowFrame.width > 0,
              picture.windowFrame.maxX >= plan.run.upperBound - 1
        else { return failed("the picture ends at \(side.picture.map { Int($0.windowFrame.maxX) } ?? -1), short of \(Int(plan.run.upperBound))") }
        let scale = side.scale
        let height = CGFloat(picture.image.height) / (CGFloat(picture.image.width) / picture.windowFrame.width)
        let rect = CGRect(x: plan.run.lowerBound, y: side.bounds.minY, width: plan.run.upperBound - plan.run.lowerBound, height: height)
        let excluded = await windowsToExclude(over: rect, on: side)
        // Never at a hover on a hiding bar, nor over Mission Control.
        guard isActive, assertionDropped, !entering, !exiting, !handingOver, !retaking, !missionControlUp, !coverLifted,
              side.showsAll || !isOut(side), sides.contains(where: { $0 === side }) else { return nil }
        let config = SCStreamConfiguration()
        let local = rect.offsetBy(dx: -side.bounds.minX, dy: -side.bounds.minY)
        config.sourceRect = local
        config.width = max(2, Int((local.width * scale).rounded()))
        config.height = max(2, Int((local.height * scale).rounded()))
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = true
        config.ignoreShadowsDisplay = true
        let cocoa = NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        guard let seen = try? await ScreenCaptures.still(SCContentFilter(display: side.scDisplay, excludingWindows: excluded), config)
        else { return failed("the bar's capture failed") }
        // The same strip with WindowServer's Menubar window left out too:
        // the bar with no icon on it, Apple's or anyone's. The icons are cut
        // out by difference, as the icons' film is (`takeIcons`): the
        // Menubar window filmed alone holds Apple's icons only (27.3,
        // 2026-11-26), not the others'.
        let bars = (try? await ScreenCaptures.windows())?
            .windows.filter { ConcealGhostOverlay.isSystemBar($0) && $0.frame.intersects(rect) } ?? []
        guard !bars.isEmpty else { return failed("the empty bar couldn't be filmed") }
        // Under Reduce Transparency that window holds the bar's fill too:
        // the empty bar is the fill painted over the icons (#185). With the
        // menu bar background on it holds the blur: filmed alone, Apple's
        // glyphs painted out.
        let bare: CGImage
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            guard let empty = ConcealGhostOverlay.emptyOpaqueBar(seen) else { return failed("the opaque bar holds no flat fill") }
            bare = empty
        } else if ConcealGhostOverlay.barHasBackground,
                  let empty = await ConcealGhostOverlay.emptyBlurredBar(in: cocoa, width: seen.width, height: seen.height, display: side.id) {
            bare = empty
        } else {
            guard let filmed = try? await ScreenCaptures.still(SCContentFilter(display: side.scDisplay, excludingWindows: excluded + bars), config)
            else { return failed("the empty bar couldn't be filmed") }
            bare = filmed
        }
        guard let glyphs = ConcealGhostOverlay.iconsOnly(
            [.init(image: seen, windowFrame: cocoa, takenAt: Date())],
            background: [.init(image: bare, windowFrame: cocoa, takenAt: Date())])?.first?.image
        else { return failed("the icons couldn't be cut from the empty bar") }
        let width = Int(((plan.run.upperBound - plan.start) * scale).rounded())
        let slots = plan.icons.map { icon in
            (source: Int(((icon.from - plan.run.lowerBound) * scale).rounded()),
             target: Int(((icon.to - plan.start) * scale).rounded()),
             width: Int((icon.width * scale).rounded()))
        }
        // Ink kept whole (26+ levels off the empty bar): a faint shift of
        // the whole strip is no icon.
        guard width > 0, Self.everySlotInked(glyphs, slots: slots, above: 250) else {
            let blank = zip(plan.icons, slots).filter { !Self.everySlotInked(glyphs, slots: [$0.1], above: 250) }.map { "\($0.0.id.rawValue) \(Int($0.0.from))" }
            return failed("no ink for [\(blank.joined(separator: ", "))] in the glyphs (\(glyphs.width)×\(glyphs.height)px)")
        }
        guard let clear = Self.clearColumn(height: seen.height, space: seen.colorSpace) else { return failed("no clear column") }
        return Self.aloneImage(column: clear, width: width, seen: seen, glyphs: glyphs, slots: slots)
    }

    /// A 1 px column of nothing: `aloneImage` over it paints the ink alone.
    nonisolated static func clearColumn(height: Int, space: CGColorSpace?) -> CGImage? {
        guard height > 0, let ctx = CGContext(
            data: nil, width: 1, height: height, bitsPerComponent: 8, bytesPerRow: 4,
            space: space ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: 1, height: height))
        return ctx.makeImage()
    }

    /// Whether `glyphs` has ink in each slot's source columns.
    nonisolated static func everySlotInked(_ glyphs: CGImage, slots: [(source: Int, target: Int, width: Int)], above: UInt8 = 24) -> Bool {
        let w = glyphs.width, h = glyphs.height
        guard w > 0, h > 0, let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return false }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(glyphs, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let px = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return slots.allSatisfy { slot in
            let lo = max(0, slot.source), hi = min(w, slot.source + slot.width)
            guard lo < hi else { return false }
            for y in 0..<h { for x in lo..<hi where px[(y * w + x) * 4 + 3] > above { return true } }
            return false
        }
    }

    /// The cover ends past the slid icons, drawn in it, and the pills slide
    /// right beside them. On a hiding bar not before Hidden's move out has
    /// arrived (that move is the cover's end). If the cover can't reach that
    /// far, nothing moves: it ends at the Hidden icons, the patch stays.
    /// `slide`: the icons slide in (not when the bar moved beneath them).
    /// True when a cover was built.
    @discardableResult
    private func applyGap(_ side: Side, slide: Bool = true) -> Bool {
        guard isActive, !entering, !exiting, !handingOver, assertionDropped, side.cover != nil,
              let gap = gapApplies(side), let chevron = lastChevron else { return false }
        if let arrives = side.endArrives, arrives > Date() {
            DispatchQueue.main.asyncAfter(deadline: .now() + arrives.timeIntervalSinceNow + 0.02) { [weak self, weak side] in
                guard let self, let side, side.gap?.layer === gap.layer else { return }
                self.applyGap(side, slide: slide)
            }
            return false
        }
        let right = coverEnd(chevron, on: side) - 1
        guard abs(side.coverMaxX - right) > 0.5 else { layoutMirrors(side); return false }
        guard buildCover(side, left: side.coverMinX, right: right, why: "strays slid"),
              side.coverMaxX >= gap.plan.run.upperBound - 1.5 else {
            side.gapFailed = (gap.plan, Date())
            side.gap = nil
            PelmetLog.log("livemirror: display \(side.id) the cover can't reach past the slid icons (to \(Int(right))) — the patch stays, nothing moves")
            let back = coverEnd(chevron, on: side) - 1
            if side.coverMaxX > back + 0.5 { _ = buildCover(side, left: side.coverMinX, right: back, why: "strays") } else { layoutMirrors(side) }
            return true
        }
        guard slide else {
            PelmetLog.log("livemirror: display \(side.id) the bar moved beneath the closed gap — cover to \(Int(side.coverMaxX)), the slid icons with it")
            return true
        }
        // The blank closes: the icons move in from where they stood, the
        // pills with them (`layoutMirrors` slides those the same 0.22 s).
        if let layer = side.gapAttached {
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.isAdditive = true
            slide.fromValue = -gap.plan.width
            slide.toValue = 0
            slide.duration = 0.22
            slide.timingFunction = Self.enterCurve
            layer.add(slide, forKey: "pelmetGap")
        }
        PelmetLog.log("livemirror: display \(side.id) the blank closed — cover to \(Int(side.coverMaxX)), the icons from \(Int(gap.plan.run.lowerBound)) drawn \(Int(gap.plan.width))pt right")
        return true
    }

    /// The slid icons are pictures. Filmed again when one of MenuBarAgent's
    /// among them says something else (read every 5 s, as the icons out on
    /// their own are), at most every 20 s, and after `graphicRefresh`
    /// whatever they say, as the cover's own picture is: each film lights
    /// the capture indicator. Not while Hidden is out on a hiding bar.
    private func refreshGap(_ side: Side) async {
        guard let gap = side.gap, let plan = side.gapWanted, gap.plan.same(as: plan), !side.gapFilming,
              side.showsAll || !isOut(side), isActive, assertionDropped, !entering, !exiting, !handingOver, !retaking,
              !coverLifted, side.cover != nil
        else { return }
        let age = Date().timeIntervalSince(gap.filmedAt)
        guard age > 20 else { return }
        let ids = Set(plan.icons.compactMap { Self.axIdentifier($0.id) })
        let said = await Task.detached(priority: .userInitiated) { Self.agentItems(ids) }.value.mapValues(\.said)
        let changed = said.filter { side.gapSaid[$0.key] != $0.value }.map(\.key)
        guard !changed.isEmpty || age > Self.graphicRefresh else { return }
        if Date().timeIntervalSince(side.walkedAt) > 1 { await measureRunEdge(side, fresh: true) }
        guard isActive, assertionDropped, !entering, !exiting, !handingOver, side.showsAll || !isOut(side),
              let now = side.gapWanted, now.same(as: plan), let edge = side.runEdge, abs(edge - plan.run.lowerBound) < 1,
              canFilmGap(side, now)
        else { return }
        PelmetLog.log("livemirror: display \(side.id) the slid icons filmed again — \(changed.isEmpty ? "\(Int(age))s old" : "changed: \(changed.sorted().joined(separator: ", "))")")
        filmGap(side, now)
    }

    /// The slid icon under `point` on the cover, nil when there's none.
    private func gapIcon(_ side: Side, at point: NSPoint) -> ItemID? {
        guard let layer = side.gapAttached, !layer.isHidden, let gap = side.gap, gap.layer === layer else { return nil }
        return gap.plan.icons.first { point.x >= $0.to && point.x < $0.to + $0.width }?.id
    }

    /// The icons sliding out from behind the « or back, with the blank
    /// closed: their picture with the gap's run cut away, and the slid icons
    /// where the cover draws them. One layer, over the whole cover.
    private func riding(_ icons: CALayer, gap: (plan: GapPlan, layer: CALayer, filmedAt: Date), on overlay: ConcealGhostOverlay) -> CALayer {
        let window = overlay.windowFrame
        let rider = CALayer()
        rider.frame = CGRect(x: 0, y: 0, width: window.width, height: window.height)
        let cut = max(0, gap.plan.run.upperBound - window.minX - icons.frame.minX)
        let mask = CALayer()
        mask.backgroundColor = CGColor(gray: 0, alpha: 1)
        mask.frame = CGRect(x: cut, y: 0, width: max(0, icons.bounds.width - cut), height: icons.bounds.height)
        icons.mask = mask
        rider.addSublayer(icons)
        rider.addSublayer(gapCopy(gap, in: window))
        return rider
    }

    /// `rider` cut where the icons out on their own begin: it slides out
    /// from behind them, and through their ink it would show.
    private func besideAlone(_ side: Side, _ rider: CALayer, on overlay: ConcealGhostOverlay) -> CALayer {
        guard side.aloneInk, let start = aloneStart(side) else { return rider }
        let window = overlay.windowFrame
        let held = CALayer()
        held.frame = CGRect(x: 0, y: 0, width: max(0, start - window.minX), height: window.height)
        held.masksToBounds = true
        held.addSublayer(rider)
        return held
    }

    /// The slid icons fading out on `overlay` (Hidden going back), beneath
    /// the mirrors that move over them.
    private func fadeGapOut(_ gap: (plan: GapPlan, layer: CALayer, filmedAt: Date), on overlay: ConcealGhostOverlay,
                            _ duration: CFTimeInterval, _ curve: CAMediaTimingFunction) {
        let copy = gapCopy(gap, in: overlay.windowFrame)
        overlay.insertLayer(copy)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { copy.removeFromSuperlayer() }
        copy.add(animation("opacity", from: 1, to: 0, duration, curve), forKey: "pelmetGapOut")
        copy.opacity = 0
        CATransaction.commit()
    }

    /// The slid icons as a layer of their own, where a cover at `window` draws them.
    private func gapCopy(_ gap: (plan: GapPlan, layer: CALayer, filmedAt: Date), in window: NSRect) -> CALayer {
        let copy = CALayer()
        copy.contents = gap.layer.contents
        copy.contentsScale = gap.layer.contentsScale
        copy.frame = CGRect(x: gap.plan.start - window.minX, y: 0, width: gap.plan.run.upperBound - gap.plan.start, height: window.height)
        return copy
    }

    /// The concealed bar's icons out on their own on `side` (a show rule's
    /// Battery, a press's item) sit beside the «, where the mirrors are
    /// laid out: their run to `right`, from a fresh walk, or nil when there
    /// are none. Under the anchor the bare picture holds no icon at all.
    private func measureAlone(_ side: Side, left: CGFloat, right: CGFloat) async {
        side.aloneRun = nil
        side.aloneHoldsOwn = false
        guard let appState, !underAnchor, !side.showsAll else { return }
        // Dimble's own, out on their rule (a backup runs, a Focus is on), are
        // keyed by section: the walk names them by the process that hosts them.
        let own = appState.ownItemsOutOnRule()
        var alone = await appState.engine.itemsShownAlone()
        guard !alone.isEmpty || !own.isEmpty else { return }
        // At rest first: read while a button of Dimble's own was still
        // leaving, the run stood up to a button's width left, and kept that
        // gap beside the « until the next retake (2026-12-16). A reveal asked
        // meanwhile doesn't wait, the start is called off for it.
        let by = Date().addingTimeInterval(2)
        while Date() < by, !standDown, pendingReveal == nil {
            if Date() > StatusItemFader.layoutRestsAt, await appState.engine.quiesced(for: AppTiming.liveAloneRest) { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        _ = await appState.engine.freshSnapshot()
        var copies = await appState.engine.barCopies()
        let bounds = side.bounds
        // One of Dimble's own on another display's bar is a stand-in, named
        // by its place against Dimble's own bar. While that bar still changes
        // (the rule's item coming out as live mode's hold takes another in)
        // the two disagree and the stand-in has no name: a backup starting
        // under live mode came out beside the « on the main display alone
        // (three displays, 2026-12-30). Read again until it has one.
        if !own.isEmpty {
            let unnamedHere: ([ItemID: [CGRect]]) -> Bool = { copies in
                copies.contains { id, frames in
                    own.contains(id.sectionKey) && !frames.isEmpty
                        && !frames.contains { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) }
                }
            }
            let started = Date()
            var reads = 0
            while unnamedHere(copies), -started.timeIntervalSinceNow < AppTiming.liveOwnCopyWait, !standDown, pendingReveal == nil {
                try? await Task.sleep(for: .milliseconds(150))
                _ = await appState.engine.freshSnapshot()
                copies = await appState.engine.barCopies()
                reads += 1
            }
            if reads > 0 {
                PelmetLog.log("livemirror: display \(side.id) one of Dimble's own had no name on this bar — \(unnamedHere(copies) ? "still none" : "named") after \(reads) more read(s), \(Int(-started.timeIntervalSinceNow * 1000))ms")
            }
        }
        let ownIDs = own.isEmpty ? [] : copies.keys.filter { own.contains($0.sectionKey) }
        alone.formUnion(ownIDs)
        let edge = alone.compactMap { id in
            copies[id]?.first { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) }?.minX
        }.filter { $0 > left + 40 && $0 < right }.min()
        guard let edge else { return }
        let ids = Set(alone.compactMap(Self.axIdentifier))
        let shift = side.screen.frame.maxX - primaryMaxX
        let read = await Task.detached(priority: .userInitiated) { Self.agentItems(ids) }.value
        // The run ends where the « stands now, read with the icons: the bar
        // can reflow as the activity starts (the « 1601 → 1567 between the
        // start and this read), and a run to the « it had at the start held
        // the « itself, a second « beside the real one all through live mode.
        let upper = min(right, (appState.hiddenLineFrame.map { chevronMinX($0, on: side) } ?? right + 1) - 1)
        guard upper > edge + 8 else { return }
        side.aloneRun = edge...upper
        side.aloneHoldsOwn = ownIDs.contains { id in
            copies[id]?.contains { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.minX >= edge - 1 && $0.minX < upper } ?? false
        }
        side.aloneItems = read.compactMap { id, item in
            let x = item.frame.minX + shift
            guard x >= edge - 1, x + item.frame.width <= upper + 1 else { return nil }
            return (id, x - edge, item.frame.width, item.said)
        }.sorted { $0.x < $1.x }
        // Drawn from the live icons as soon as live mode has them (the cut
        // is a picture, taken while the bar may still move). Not with one
        // of Dimble's own in the run: that draw knows Apple's icons only.
        side.aloneFresh = !side.aloneHoldsOwn
        PelmetLog.log("livemirror: display \(side.id) icons out on their own \(Int(edge))..\(Int(upper))\(upper < right ? " (the « moved to \(Int(upper + 1)))" : "")\(side.aloneHoldsOwn ? ", one of Dimble's own among them" : "") — they keep beside the «, the mirrors left of them")
    }

    /// Where macOS's own pill stands, read just before the picture is taken.
    /// The assertion is still up, so this is the one thing left on the bar
    /// the picture is not meant to hold. Read from AX, and only believed
    /// inside the cover: the pill's frame goes stale (it read 1039 while it
    /// drew at 1480), and a wrong edge would smear real icons away.
    private func measureSystemPill(_ side: Side, left: CGFloat, right: CGFloat) async {
        side.systemPillEdge = nil
        // (Under the anchor a display that shows every icon is filmed bare.)
        guard appState != nil, !side.showsAll || !underAnchor else { return }
        let bounds = side.bounds
        // This display's own copies, where they stand on it. Moved over by its
        // offset from the main one, none was ever inside a side display's
        // cover, and its picture kept the pill.
        let found = await Task.detached(priority: .userInitiated) {
            PillProbe.pills(in: bounds).filter(\.system)
        }.value
        guard let edge = found.map(\.frame.minX).filter({ $0 > left + 8 && $0 < right }).min()
        else {
            if !found.isEmpty {
                PelmetLog.log("livemirror: display \(side.id) macOS's own pill reads at \(found.map { Int($0.frame.minX) }) — outside the cover \(Int(left))..\(Int(right)), the picture keeps it")
            }
            return
        }
        side.systemPillEdge = edge
        PelmetLog.log("livemirror: display \(side.id) macOS's own pill is on the bare bar at \(Int(edge)) — left out of the picture, the mirror draws it")
    }

    /// The AX identifier a bar item's id ends with (`…::com.apple.menuextra.battery`).
    nonisolated private static func axIdentifier(_ id: ItemID) -> String? {
        guard let range = id.rawValue.range(of: "::") else { return nil }
        let tail = String(id.rawValue[range.upperBound...])
        return tail.isEmpty ? nil : tail
    }

    /// MenuBarAgent's bar items by AX identifier: what each says (value,
    /// description, title, width) and its frame, CG global, the main
    /// display's copy.
    nonisolated private static func agentItems(_ ids: Set<String>) -> [String: (said: String, frame: CGRect)] {
        guard !ids.isEmpty,
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first
        else { return [:] }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var out: CFTypeRef?
            return axCopyAttribute(element, name as CFString, &out) == .success ? out : nil
        }
        func children(_ element: AXUIElement) -> [AXUIElement] { value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        var found: [String: (said: String, frame: CGRect)] = [:]
        for window in children(app) {
            for group in children(window) {
                let read = axCopyAttributes(group, [kAXIdentifierAttribute, kAXChildrenAttribute])
                guard !PillID.isPill(read[0] as? String) else { continue }
                for item in read[1] as? [AXUIElement] ?? [] {
                    guard let id = value(item, kAXIdentifierAttribute) as? String, ids.contains(id), found[id] == nil,
                          let p = value(item, kAXPositionAttribute), let s = value(item, kAXSizeAttribute)
                    else { continue }
                    var origin = CGPoint.zero, size = CGSize.zero
                    guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { continue }
                    let texts = [kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute].compactMap { value(item, $0) as? String }
                    found[id] = ((texts + ["w\(Int(size.width.rounded()))"]).joined(separator: " | "), CGRect(origin: origin, size: size))
                }
            }
        }
        return found
    }

    /// The icons out on their own are a cut of the picture: what they show
    /// stays as it was when it was taken (Battery "19" twenty minutes on, at
    /// 10%), and it may hold a « that slid while it was taken. So the run is
    /// drawn from the live icons beneath the cover once live mode has them,
    /// then again whenever one says something else (their AX elements are
    /// read every 5 s):
    /// the picture's own bar background, each icon's ink from the screen
    /// where the bar alone has ink, laid out right to left from the « with
    /// the picture's gaps (a wider "100%" takes room on the left).
    private func refreshAlone(_ side: Side) async {
        // Debug: `-pelmet.debug.aloneRedraw YES` draws the run again every 5 s
        // with nothing changed, which must look like the cut it replaces.
        let redraw = UserDefaults.standard.bool(forKey: "pelmet.debug.aloneRedraw") || side.aloneFresh
        guard !side.aloneItems.isEmpty, side.alone != nil, !isOut(side), !coverLifted,
              !entering, !exiting, !handingOver, !retaking,
              side.aloneFresh || Date().timeIntervalSince(side.aloneDrawnAt) > (redraw ? 5 : 20)
        else { return }
        let ids = Set(side.aloneItems.map(\.id))
        let read = await Task.detached(priority: .userInitiated) { Self.agentItems(ids) }.value
        if side.aloneHoldsOwn {
            // One of Dimble's own is in the run (Time Machine on its rule,
            // #240), and the draw below knows Apple's icons only: the
            // pictures are taken again instead, every 2 minutes at most (a
            // battery's percentage changes every minute or two). Not while
            // a card is open, a retake closes it (#229).
            let said = side.aloneItems.compactMap { item in read[item.id].flatMap { $0.said != item.said ? "\(item.said) → \($0.said)" : nil } }
            guard !said.isEmpty, Date().timeIntervalSince(side.aloneDrawnAt) > 120, !(await cardProbe()).open else { return }
            side.aloneDrawnAt = Date()
            PelmetLog.log("livemirror: display \(side.id) icons out on their own: changed (\(said.joined(separator: ", "))) beside one of Dimble's own — the pictures are taken again")
            Task { @MainActor [weak self] in await self?.backdropMayHaveChanged("an icon out on its own changed", sparesCard: true) }
            return
        }
        let changed = side.aloneItems.filter { item in read[item.id].map { redraw || $0.said != item.said } ?? false }
        guard !changed.isEmpty else { return }
        let what = side.aloneFresh ? "live mode has them"
            : "changed (" + changed.map { "\($0.said) → \(read[$0.id]!.said)" }.joined(separator: ", ") + ")"
        side.aloneFresh = false
        side.aloneDrawnAt = Date()
        let started = Date()
        guard let picture = side.picture, let run = side.aloneRun,
              side.aloneItems.allSatisfy({ read[$0.id] != nil })
        else {
            PelmetLog.log("livemirror: display \(side.id) icons out on their own: \(what) — one isn't on the bar, kept as it is")
            return
        }
        let shift = side.screen.frame.maxX - primaryMaxX
        let live = side.aloneItems.map { read[$0.id]!.frame.offsetBy(dx: shift, dy: 0) }
        let height = CGFloat(picture.image.height) / (CGFloat(picture.image.width) / picture.windowFrame.width)
        let lo = floor(live.map(\.minX).min()!), hi = ceil(live.map(\.maxX).max()!)
        let rect = CGRect(x: lo, y: side.bounds.minY, width: hi - lo, height: height)
        let excluded = await windowsToExclude(over: rect, on: side)
        let config = SCStreamConfiguration()
        let local = rect.offsetBy(dx: -side.bounds.minX, dy: -side.bounds.minY)
        config.sourceRect = local
        config.width = max(2, Int((local.width * side.scale).rounded()))
        config.height = max(2, Int((local.height * side.scale).rounded()))
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = true
        config.ignoreShadowsDisplay = true
        let cocoa = NSRect(x: rect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.maxY, width: rect.width, height: rect.height)
        guard let seen = try? await ScreenCaptures.still(SCContentFilter(display: side.scDisplay, excludingWindows: excluded), config),
              let glyphs = await ConcealGhostOverlay.barGlyphs(in: cocoa, scale: side.scale),
              isActive, !exiting, !handingOver, side.aloneRun == run, let old = side.alone
        else {
            PelmetLog.log("livemirror: display \(side.id) icons out on their own: \(what) — the live icons couldn't be filmed, kept as it is")
            return
        }
        let items = side.aloneItems
        let (placed, moved) = Self.aloneLayout(items.map { ($0.x, $0.width) }, widths: live.map(\.width))
        let lower = run.lowerBound + moved
        let scale = CGFloat(picture.image.width) / picture.windowFrame.width
        let slots = live.indices.map { i in
            (source: Int(((live[i].minX - lo) * scale).rounded()), target: Int(((placed[i] - moved) * scale).rounded()),
             width: Int((live[i].width * scale).rounded()))
        }
        // The picture is bar background only from the run on to its right end.
        let column = side.aloneInk ? Self.clearColumn(height: seen.height, space: seen.colorSpace)
            : picture.image.cropping(to: CGRect(x: picture.image.width - 1, y: 0, width: 1, height: picture.image.height))
        guard lower < run.upperBound - 8, let column,
              let image = Self.aloneImage(column: column, width: Int(((run.upperBound - lower) * scale).rounded()),
                                          seen: seen, glyphs: glyphs, slots: slots)
        else { return }
        let layer = CALayer()
        layer.contents = image
        layer.contentsScale = old.contentsScale
        layer.bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width) / scale, height: picture.windowFrame.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        old.removeFromSuperlayer()
        CATransaction.commit()
        side.alone = layer
        side.aloneAttached = false
        side.aloneRun = lower...run.upperBound
        side.aloneItems = items.indices.map { i in (items[i].id, placed[i] - moved, live[i].width, read[items[i].id]!.said) }
        layoutMirrors(side)
        PelmetLog.log("livemirror: display \(side.id) icons out on their own: \(what) — drawn from the live icons in \(Int(-started.timeIntervalSinceNow * 1000))ms, \(Int(lower))..\(Int(run.upperBound))")
    }

    /// The icons laid out again at `widths`: right to left from the last
    /// one's right end, each gap as the picture had it, x from the run's
    /// left end. The run then starts `moved` further right (left when the
    /// icons grew).
    nonisolated static func aloneLayout(_ items: [(x: CGFloat, width: CGFloat)], widths: [CGFloat]) -> (placed: [CGFloat], moved: CGFloat) {
        guard let last = items.last, items.count == widths.count else { return (items.map(\.x), 0) }
        var right = last.x + last.width
        var placed: [CGFloat] = Array(repeating: 0, count: items.count)
        for i in items.indices.reversed() {
            placed[i] = right - widths[i]
            if i > 0 { right = placed[i] - (items[i].x - items[i - 1].x - items[i - 1].width) }
        }
        return (placed, placed[0] - items[0].x)
    }

    /// A run of `width` px of bar (`column` repeated) with each slot's ink:
    /// `seen` where `glyphs` has ink within 1 px, blended by that ink.
    nonisolated static func aloneImage(column: CGImage, width: Int, seen: CGImage, glyphs: CGImage,
                                       slots: [(source: Int, target: Int, width: Int)]) -> CGImage? {
        let height = column.height
        guard width > 0, seen.height == height, glyphs.height == height, glyphs.width == seen.width else { return nil }
        func context(_ w: Int) -> CGContext? {
            CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: column.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        guard let out = context(width), let seenCtx = context(seen.width), let inkCtx = context(glyphs.width) else { return nil }
        out.interpolationQuality = .none
        out.draw(column, in: CGRect(x: 0, y: 0, width: width, height: height))
        seenCtx.draw(seen, in: CGRect(x: 0, y: 0, width: seen.width, height: height))
        inkCtx.draw(glyphs, in: CGRect(x: 0, y: 0, width: glyphs.width, height: height))
        guard let o = out.data?.assumingMemoryBound(to: UInt8.self),
              let s = seenCtx.data?.assumingMemoryBound(to: UInt8.self),
              let g = inkCtx.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        let sw = seen.width
        for slot in slots {
            for y in 0..<height {
                for dx in 0..<slot.width {
                    let sx = slot.source + dx, tx = slot.target + dx
                    guard sx >= 0, sx < sw, tx >= 0, tx < width else { continue }
                    var ink = 0
                    for ny in max(0, y - 1)...min(height - 1, y + 1) {
                        for nx in max(0, sx - 1)...min(sw - 1, sx + 1) { ink = max(ink, Int(g[(ny * sw + nx) * 4 + 3])) }
                    }
                    guard ink > 0 else { continue }
                    let m = min(255, ink * 2)
                    let op = (y * width + tx) * 4, sp = (y * sw + sx) * 4
                    for c in 0..<4 { o[op + c] = UInt8(Int(o[op + c]) + (Int(s[sp + c]) - Int(o[op + c])) * m / 255) }
                }
            }
        }
        return out.makeImage()
    }

    /// `run` of `picture`, cut column for column into a layer.
    private static func cut(_ picture: ConcealGhostOverlay.BarSnapshot, run: ClosedRange<CGFloat>, contentsScale: CGFloat) -> CALayer? {
        let frame = picture.windowFrame
        let scale = CGFloat(picture.image.width) / frame.width
        let x0 = Int(((run.lowerBound - frame.minX) * scale).rounded())
        let x1 = Int(((run.upperBound - frame.minX) * scale).rounded())
        guard x0 > 0, x1 <= picture.image.width, x1 - x0 > 8,
              let image = picture.image.cropping(to: CGRect(x: x0, y: 0, width: x1 - x0, height: picture.image.height))
        else { return nil }
        let layer = CALayer()
        layer.contents = image
        layer.contentsScale = contentsScale
        layer.bounds = CGRect(x: 0, y: 0, width: CGFloat(x1 - x0) / scale, height: frame.height)
        return layer
    }

    /// Where a cover may start: far enough left for the hidden icons the
    /// last conceal measured (`CoverStart`) and the pill beside them, right
    /// of the notch and right of the frontmost app's menus (a menu under a
    /// picture is neither live nor clickable).
    private func coverLeft(for side: Side, right: CGFloat) -> CGFloat {
        let shift = side.screen.frame.maxX - primaryMaxX
        let t = appState?.transitions
        var left = CoverStart.left(
            byCount: right - CGFloat(appState?.snapshot?.concealed.count ?? 0) * 44 - 360,
            strip: t?.lastConcealedStripRect.map { min($0.minX, t?.widestStripMinX ?? $0.minX) + shift - 360 },
            // Under the anchor the hidden icons are out, and the pill and the
            // extras coming back push them left: the cover reaches past them.
            held: t?.heldRunLeft.map { $0 + shift - 360 },
            middle: side.screen.frame.midX,
            floor: menusFloor(side))
        if let notch = side.screen.auxiliaryTopRightArea?.minX { left = max(left, notch + 2) }
        return left
    }

    /// The furthest left a cover may start: right of the menus.
    private func menusFloor(_ side: Side) -> CGFloat {
        side.menusRight.map { $0 + 4 }
            ?? CoverStart.floor(display: side.screen.frame.minX, width: side.screen.frame.width, icons: iconsLeft(side))
    }

    /// The x range a cover's picture is cropped to (primary space, inside the
    /// picture's padding), nil when `left..right` is too narrow to hold one.
    /// A backwards `ClosedRange` traps, and a cover's edges can meet: the
    /// floor (the frontmost app's menus, the notch) against a « that moved
    /// left.
    private func coverSpan(left: CGFloat, right: CGFloat, shift: CGFloat) -> ClosedRange<CGFloat>? {
        let pad = ConcealGhostOverlay.capturePadding
        guard right - left >= 2 * pad else { return nil }
        return (left - shift + pad)...(right - shift - pad)
    }

    /// The menus `side` shows, read now: the frontmost app's on the active
    /// display, dimmed ones on any other.
    private func measureMenus(_ side: Side) async {
        let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
        let bounds = side.bounds
        let name = NSPoint(x: bounds.minX + PillProbe.nameInset.x, y: primaryHeight - bounds.minY - PillProbe.nameInset.y)
        let covered = NSApp.window(withWindowNumber: NSWindow.windowNumber(at: name, belowWindowWithWindowNumber: 0)) != nil
        let icons = iconsLeft(side)
        side.menusRight = await Task.detached(priority: .userInitiated) {
            pid.flatMap { PillProbe.menusRight(pid: $0, in: bounds) } ?? (covered ? nil : PillProbe.dimmedMenusRight(in: bounds, icons: icons))
        }.value
    }

    /// Where `side`'s Hidden icons begin with all of them out.
    private func iconsLeft(_ side: Side) -> CGFloat {
        if side.showsAll, let edge = side.runEdge { return edge }
        let t = appState?.transitions
        if let strip = t?.lastConcealedStripRect { return min(strip.minX, t?.widestStripMinX ?? strip.minX) + side.screen.frame.maxX - primaryMaxX }
        guard let chevron = lastChevron ?? appState?.hiddenLineFrame else { return side.screen.frame.maxX }
        return chevronMinX(chevron, on: side) - CGFloat(appState?.snapshot?.concealed.count ?? 0) * 44
    }

    /// Whether `side`'s menus leave no room for a cover. Not for a notched
    /// display: its menus stay left of the notch.
    private func isCrowded(_ side: Side, _ chevron: NSRect, back: Bool = false) -> Bool {
        guard side.screen.auxiliaryTopRightArea == nil else { return false }
        let end = side.showsAll ? side.runEdge ?? chevronMinX(chevron, on: side) : chevronMinX(chevron, on: side)
        return CoverStart.isCrowded(left: menusFloor(side), right: end - 1, back: back)
    }

    /// A display whose menus reach the « has no room for a Hidden icon or a
    /// pill either, macOS drops what doesn't fit beside them: it goes without
    /// a cover, and the others stay live. One such display called live mode
    /// off on all of them, and macOS's mic pill stood on every bar (1080 pt
    /// wide with 897 pt of icons, #232). As the active display macOS squeezes
    /// its menus instead, puts every icon behind its own « and draws the pills
    /// beside it, past any cover's reach: they show there for that long.
    private func leaveOutCrowded(_ chevron: NSRect) {
        let full = sides.filter { isCrowded($0, chevron) }
        guard !full.isEmpty else { return }
        for side in full {
            PelmetLog.log("livemirror: display \(side.id) left out — its menus end at \(side.menusRight.map { "\(Int($0))" } ?? "- (not read)"), no room for a cover left of \(Int(chevronMinX(chevron, on: side)))")
            for cover in side.covers { cover.dismiss() }
            side.cover = nil
            side.gapAttached = nil
            coverStrays(side, leaving: true)
            side.mirrors = []
            side.picture = nil
        }
        sides.removeAll { side in full.contains { $0 === side } }
        crowded += full
    }

    /// The menus were read again, or another display became the active one:
    /// one out of room loses its cover, one with room again gets it back.
    private func roomMayHaveChanged() async {
        for side in crowded { await measureMenus(side) }
        // The « after those waits: a retake may have moved it.
        guard isActive, !entering, !exiting, !handingOver, let chevron = lastChevron else { return }
        // Not the last display with a cover. Live mode would have to leave,
        // and start again at once where the bar at rest has more room.
        if sides.contains(where: { !$0.showsAll && !isCrowded($0, chevron) }) { leaveOutCrowded(chevron) }
        guard let back = crowded.first(where: { $0.menusRight != nil && !isCrowded($0, chevron, back: true) }) else { return }
        let why = "display \(back.id) has room for a cover again"
        Task { @MainActor [weak self] in await self?.backdropMayHaveChanged(why) }
    }

    /// Another app came to the front: its menus may reach under a cover.
    /// The cover starts right of them again.
    private func menusMayHaveChanged() async {
        try? await Task.sleep(for: .milliseconds(200))
        guard isActive, !entering, !exiting, !handingOver else { return }
        for side in sides {
            await measureMenus(side)
            guard isActive, !entering, !exiting, !handingOver, let menus = side.menusRight, menus + 4 > side.coverMinX,
                  !CoverStart.isCrowded(left: menus + 4, right: side.coverMaxX) else { continue }
            PelmetLog.log("livemirror: display \(side.id) menus reach \(Int(menus)), under the cover from \(Int(side.coverMinX)) — it starts right of them")
            buildCover(side, left: menus + 4, right: side.coverMaxX, why: "the frontmost app's menus")
        }
        await roomMayHaveChanged()
    }

    private func cocoa(_ rect: CGRect) -> NSRect {
        NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    // MARK: Enter

    /// `holdOff`: the reason will be there next time too (no display to film,
    /// no picture, no room for a cover), so the loop does not try again at
    /// once: 5 s, doubling each time in a row, to two minutes. A new activity
    /// or a start that goes through ends the hold-off. Without it (something
    /// took the bar meanwhile) the next quiet bar tries again.
    private func abort(_ why: String, dropAssertion: Bool = false, holdOff: Bool = false) async {
        PelmetLog.log("livemirror: enter aborted — \(why)")
        // A reason that will be there next time too: the card can't be held.
        if holdOff, card != nil { endCard("live mode couldn't start (\(why))") }
        changes &+= 1
        if holdOff {
            abortStrikes += 1
            let hold = min(120, 5 * pow(2, Double(abortStrikes - 1)))
            retryNotBefore = Date().addingTimeInterval(hold)
            noPillHold = false
            holdOffWhy = "the last start was called off (\(why)) — holding off \(Int(hold))s (a new activity ends the hold-off)"
        }
        for side in sides { for cover in side.covers { cover.dismiss() } }
        sides = []
        // The assertion goes back if it was let go (a start that gave up
        // after the drop must not leave the hidden icons showing).
        if dropAssertion || assertionDropped { await appState?.engine.holdLift(false) }
        ConcealGhostOverlay.liveModeBlocksCaptures = false
        appState?.transitions.liveModeActive = false
        isActive = false
        lastChevron = nil
        resetRunState()
        // A reveal swallowed while the start ran is the user's: it runs now
        // (not at some later start).
        if pendingReveal != nil {
            Task { @MainActor [weak self] in self?.runPendingReveal("the start was called off") }
        }
    }

    /// Why the start should not go on, or nil: something took the bar since
    /// `cannotEnter` looked (the picture and the settle take a second or two).
    private func prepIssue() -> String? {
        guard let appState else { return "no app state" }
        if standDown { return "a reveal came first" }
        if barIsOut { return "the bar came out" }
        if appState.isTransitioning { return "a transition started" }
        if appState.panelShowsReveal { return "the panel came up" }
        // Before the drop a start won't go under a left-out bar that may be
        // down; a retake (the assertion already down) leaves that to the
        // pointer watch.
        if let gone = barGoneWhy(maxAge: 0, pointerBand: retaking ? nil : Self.barRevealBand) { return gone }
        return nil
    }

    /// macOS isn't drawing `screen`'s bar: an app has it full screen, or it
    /// hides itself. MenuBarAgent's band says it on 27.3: up only while the
    /// bar is out of sight. The bar's own window stays listed at the top of
    /// a full-screen Space (2026-11-23, Chrome: the cover stayed), so it
    /// only counts when it's gone. `windows`: the on-screen list, read here
    /// when nil.
    static func barOutOfSight(on screen: NSScreen, windows: [[String: Any]]? = nil) -> Bool {
        guard let id = screen.directDisplayID else { return false }
        let top = CGDisplayBounds(id)
        let windows = windows ?? ConcealGhostOverlay.onScreenWindows()
        if ItemMover.hiddenBarCovers(CGPoint(x: top.midX, y: top.minY + 12), in: windows) { return true }
        // An app window over the whole display, the bar's rows too: an app
        // going full screen draws one from the first frame of the Space
        // slide (topwin2, 2026-11-23), before the band or AX say it. On the
        // desktop no window sits over the bar.
        if let windows, windows.contains(where: { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowOwnerPID as String] as? pid_t) != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: d)
            else { return false }
            return f.minX <= top.minX + 1 && f.minY <= top.minY + 1 && f.maxX >= top.maxX - 1 && f.maxY >= top.maxY - 1
        }) { return true }
        return GlassPanel.drawnBarHeight(of: screen, fresh: true, in: windows) == nil
    }

    /// Reads which displays' bars macOS isn't drawing (`barlessDisplays`),
    /// again when the last read is older than `maxAge`. Mission Control
    /// takes the bar away for a moment: a read then keeps the last one.
    @discardableResult
    private func readBarless(maxAge: TimeInterval) -> Set<CGDirectDisplayID> {
        let now = Date()
        guard now.timeIntervalSince(barlessReadAt) >= maxAge else { return barlessDisplays }
        barlessReadAt = now
        let windows = ConcealGhostOverlay.onScreenWindows()
        // Without separate Spaces only the main display has a bar.
        let screens = NSScreen.screensHaveSeparateSpaces ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
        var missing = Set(screens.compactMap { screen -> CGDirectDisplayID? in
            guard let id = screen.directDisplayID, Self.barOutOfSight(on: screen, windows: windows) else { return nil }
            return id
        })
        if let hint = fullScreenHint, now.timeIntervalSince(hint.at) < 4 { missing.insert(hint.display) }
        if !missing.isEmpty, missionControlUp || Self.missionControlIsUp() { return barlessDisplays }
        if missing != barlessDisplays {
            PelmetLog.log(missing.isEmpty
                ? "livemirror: every bar is drawn again"
                : "livemirror: no bar drawn on display \(Self.list(missing)) — a full-screen app has it, or it hides itself")
        }
        let back = barlessDisplays.subtracting(missing)
        if !back.isEmpty {
            barsBack.formUnion(back)
            barsBackSince = now
        }
        // One whose bar went again (a hover over): nothing to wait for there.
        barsBack.subtract(missing)
        let newlyBarless = !missing.subtracting(barlessDisplays).isEmpty
        barlessDisplays = missing
        // Whoever reads it first takes the cover down: the covers rejoin a
        // full-screen Space ~80 ms after the slide (topwin2, 2026-11-23),
        // and waiting for the watcher's AX read let them flash.
        if newlyBarless { dropCoversWhereNoBar("seen") }
        return missing
    }

    /// Why a start or a run can't go on, or nil: a display it covers lost
    /// its bar, or one it left out (`stoodAside`) has its bar drawn again,
    /// every hidden icon in it and no cover there.
    /// `pointerBand`: a start not yet past the drop also calls itself off
    /// while the pointer is that close to a left-out display's top (its bar
    /// may be down).
    private func barGoneWhy(maxAge: TimeInterval, pointerBand: CGFloat? = nil) -> String? {
        let gone = readBarless(maxAge: maxAge)
        let lost = gone.filter { id in sides.contains { $0.id == id } }
        if !lost.isEmpty { return "no bar drawn on display \(Self.list(lost)) (a full-screen app)" }
        let back = stoodAside.subtracting(gone)
        if !back.isEmpty { return "display \(Self.list(back))'s bar is drawn again, with no cover there" }
        if let id = asideHit { return "the pointer reached the top of display \(id), its bar comes down with no cover there" }
        if let band = pointerBand, let id = Self.pointerAtTop(NSEvent.mouseLocation, of: Self.frames(stoodAside), within: band) {
            return "the pointer is at the top of display \(id), which has no cover — its bar may be down"
        }
        return nil
    }

    /// While displays are left out: the pointer at the top of one brings
    /// its bar down, every hidden icon in it with the assertion down. The
    /// window list can't say it (a full-screen app's window still covers
    /// the bar's rows), so the pointer is read, every 50 ms, from the drop
    /// on. A start or a retake in flight is told (`asideHit`) and calls
    /// itself off at its next check; a run leaves at once. The next start
    /// waits `barBackQuietSettle`: reaching for a full-screen browser's
    /// tabs hits the top again and again.
    private func watchStoodAside() {
        guard asideWatch == nil, !stoodAside.isEmpty else { return }
        asideWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.isActive, !self.stoodAside.isEmpty else { return }
                guard !self.exiting, !self.handingOver else { continue }
                // Its bar drawn again, and still there 0.3 s on: the loop
                // sees that too, but only between two rounds of pill reads,
                // 7 s later with three displays (2026-12-24).
                let back = self.stoodAside.subtracting(self.barlessDisplays)
                if !back.isEmpty, !self.entering, Date().timeIntervalSince(self.barsBackSince ?? .distantPast) > 0.3 {
                    self.asideWatch = nil
                    await self.exit("display \(Self.list(back))'s bar is drawn again, with no cover there")
                    return
                }
                // A retake is on (leaving full screen changes the Space too) and
                // calls itself off, but only once its stand-ins are up: 3 s
                // with every icon on that bar. Hidden again now, under the
                // covers the others have.
                if !back.isEmpty, self.retaking, self.assertionDropped, Date().timeIntervalSince(self.barsBackSince ?? .distantPast) > 0.3 {
                    PelmetLog.log("livemirror: display \(Self.list(back))'s bar is drawn again during a retake — the assertion comes back now")
                    self.assertionDropped = false
                    self.patchesLeave()
                    await self.appState?.engine.holdLift(false)
                }
                if let id = Self.pointerAtTop(NSEvent.mouseLocation, of: Self.frames(self.stoodAside), within: Self.barRevealEdge) {
                    if self.asideHit == nil {
                        self.retryNotBefore = Date().addingTimeInterval(Self.barBackQuietSettle)
                        self.holdOffWhy = "the pointer was at the top of display \(id), which has no cover — holding off \(Int(Self.barBackQuietSettle))s"
                    }
                    self.asideHit = id
                }
                guard let id = self.asideHit, !self.entering else { continue }
                self.asideWatch = nil
                await self.exit("the pointer is at the top of display \(id), its bar comes down with no cover there")
                return
            }
        }
    }

    /// For 3 s after a Space change: the frontmost window's full screen (AX,
    /// read off the main thread) and the band, every 100 ms. Either one takes
    /// that display's cover down now, a start in flight included (it calls
    /// itself off at its next check), and the loop leaves.
    private func watchBarAfterSpaceChange() {
        barWatch?.cancel()
        fullScreenHint = nil
        barWatch = Task { @MainActor [weak self] in
            let until = Date().addingTimeInterval(3)
            while !Task.isCancelled, Date() < until {
                guard let self, self.isActive || self.entering else { return }
                // The window list first: it's quick, AX can take 160 ms. (A
                // display left out has no cover to drop: it says nothing.)
                if !self.readBarless(maxAge: 0).subtracting(self.stoodAside).isEmpty {
                    self.dropCoversWhereNoBar("the Space changed")
                    return
                }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let pid = front, pid != getpid(),
                   let display = await Task.detached(operation: { Self.fullScreenWindowDisplay(pid: pid) }).value {
                    if self.fullScreenHint == nil { PelmetLog.log("livemirror: the frontmost window is full screen on display \(display) (AX)") }
                    self.fullScreenHint = (display, Date())
                }
                if !self.readBarless(maxAge: 0).subtracting(self.stoodAside).isEmpty {
                    self.dropCoversWhereNoBar("the Space changed")
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The display of `pid`'s focused window when that window is full screen.
    nonisolated private static func fullScreenWindowDisplay(pid: pid_t) -> CGDirectDisplayID? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let ref = value, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let window = ref as! AXUIElement
        var full: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &full) == .success,
              (full as? Bool) == true else { return nil }
        var pos: CFTypeRef?, size: CFTypeRef?
        var origin = CGPoint.zero, extent = CGSize.zero
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pos) == .success, let pos,
           CFGetTypeID(pos) == AXValueGetTypeID() { AXValueGetValue(pos as! AXValue, .cgPoint, &origin) }
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success, let size,
           CFGetTypeID(size) == AXValueGetTypeID() { AXValueGetValue(size as! AXValue, .cgSize, &extent) }
        let centre = CGPoint(x: origin.x + extent.width / 2, y: origin.y + extent.height / 2)
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), count: UInt32 = 0
        guard CGGetDisplaysWithPoint(centre, 8, &ids, &count) == .success, count > 0 else { return CGMainDisplayID() }
        return ids[0]
    }

    /// The covers on displays macOS draws no bar on go now, whatever live
    /// mode is doing: nothing under them to keep, and they sat over a
    /// full-screen video (2026-11-23).
    private func dropCoversWhereNoBar(_ why: String) {
        for side in sides where barlessDisplays.contains(side.id) && side.cover != nil {
            side.cover?.dismiss()
            side.cover = nil
            side.gapAttached = nil
            coverStrays(side, leaving: true)
            PelmetLog.log("livemirror: display \(side.id) cover down at once — no bar drawn there (\(why))")
        }
    }

    private func enter() async {
        await enterOnce()
        strayWalksAfterStart()
        await leaveForDisplayChange()
    }

    /// The start's last walk is the settled bar: the keeper hears it, and a
    /// stray's blank is filmed to close, now rather than at the next walk.
    private func strayWalksAfterStart() {
        guard isActive, !entering, !exiting, !handingOver else { return }
        for side in sides { coverStrays(side) }
    }

    /// The displays changed while a start or a retake ran: its sides and
    /// covers are for the old ones. Live mode leaves; the loop starts it
    /// again on the new displays.
    private func leaveForDisplayChange() async {
        guard displaysChangedWhileEntering, !entering else { return }
        displaysChangedWhileEntering = false
        guard isActive, !exiting else { return }
        PelmetLog.log("livemirror: displays changed during the start — leaving live mode, it re-enters")
        backdropGeneration += 1
        keptPictures = [:]
        await exit("displays changed")
    }

    private func enterOnce() async {
        guard let appState, !isActive, !entering else { return }
        displaysChangedWhileEntering = false
        entering = true
        changes &+= 1
        defer { entering = false }
        // After a re-hide the bar may still be at its reflow.
        let quietFrom = Date()
        // A return from a reveal has its pictures kept: it needs the bar's rest less.
        await appState.waitUntilQuiesced(interval: keptPictures.isEmpty ? 0.2 : 0.08, deadline: 2, poll: .milliseconds(30))
        await readLine()
        let started = Date()
        func ms() -> Int { Int(-started.timeIntervalSinceNow * 1000) }
        guard let chevron = appState.hiddenLineFrame,
              let content = try? await ScreenCaptures.windows()
        else { PelmetLog.log("livemirror: enter refused — no chevron or no shareable content"); return }
        PelmetLog.log("livemirror: enter — \(appState.lineIsAnIcon ? "icon off, the line is the Visible icon" : "chevron") \(Int(chevron.minX))..\(Int(chevron.maxX)), \(NSScreen.screens.count) display(s), bar quiet after \(Int(started.timeIntervalSince(quietFrom) * 1000))ms")
        isActive = true
        standDown = false
        assertionDropped = false
        mirrorsLeaving = false
        lineRetake = nil
        lineMisses = 0
        appState.transitions.liveModeActive = true
        // A display with no bar drawn (a full-screen app) is left out: the
        // others still mirror their pills (`stoodAside`).
        stoodAside = NSScreen.screensHaveSeparateSpaces ? readBarless(maxAge: 0) : []
        asideHit = nil
        sides = NSScreen.screens.compactMap { screen in
            guard let id = screen.directDisplayID, let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            if stoodAside.contains(id) {
                PelmetLog.log("livemirror: display \(id) left out — no bar drawn there (a full-screen app)")
                return nil
            }
            // A display set to show every icon keeps its Hidden icons out; the
            // assertion dropping brings back what it hides there (the Always
            // Hidden icons, the pills): a cover over that alone, from the
            // left limit to the Hidden icons, with the mirrors in it.
            let side = Side(id: id, screen: screen, scDisplay: display)
            if let icons = keptIcons[id], Date().timeIntervalSince(icons.picture.takenAt) < Self.pictureMaxAge { side.icons = icons }
            if appState.settings.behavior(forDisplayUUID: screen.displayUUIDString) == .alwaysShowAll {
                side.showsAll = true
                PelmetLog.log("livemirror: display \(id) always shows — covers Always Hidden only (the Hidden icons stay out), live")
            } else {
                PelmetLog.log("livemirror: display \(id) conceals, live\(appState.transitions.anchored ? " (held under the anchor)" : "")")
            }
            return side
        }
        // Nothing to film when every display shows all its icons. (Or the
        // ones that conceal lost their bar since `cannotEnter` read: no
        // hold-off, the loop waits for a bar as it did then.)
        guard sides.contains(where: { !$0.showsAll }) else {
            if !stoodAside.isEmpty { await abort("no bar drawn on display \(Self.list(stoodAside)) (a full-screen app)"); return }
            await abort("no display to film", holdOff: true); return
        }
        for side in sides {
            if side.showsAll { await measureRunEdge(side) }
            await measureMenus(side)
            PelmetLog.log("livemirror: display \(side.id) menus end at \(side.menusRight.map { "\(Int($0))" } ?? "- (none shown)"), cover may start at \(Int(coverLeft(for: side, right: coverEnd(chevron, on: side) - 1)))")
        }
        if let issue = prepIssue() { await abort("\(issue) (before the picture)"); return }
        await goLive(chevron: chevron, started: started, retake: false)
    }

    /// Waits for the concealed bar to stand still with its assertion held.
    /// The icons are walked (`look`) only where an adoption window may have
    /// let them out: the walk is slow. Returns the assertion's last change,
    /// read before the bar is judged so one after it shows; nil when the bar
    /// doesn't settle.
    private func waitForConcealedBar(look: Bool, for side: Side) async -> Date? {
        guard let appState else { return nil }
        await appState.waitUntilQuiesced(interval: 0.2, deadline: 2, poll: .milliseconds(30))
        var swap = await appState.engine.lastSwap
        // Under the anchor the icons are out: the picture leaves them out.
        if underAnchor { return swap }
        let held = await appState.engine.holdsAssertion
        let lettingOut = await appState.engine.adoptionLettingOut
        // At a launch macOS can take seconds to act on a new assertion, its
        // menu bar unreadable meanwhile: two films in a row then showed the
        // same icons, still there, and the picture kept them.
        let isNew = !iconStays && swap != judgedSwap && Date().timeIntervalSince(swap) < 5
        let onlyNew = held && !lettingOut && !look
        if onlyNew, !isNew { return swap }
        barWaits += 1
        PelmetLog.log("livemirror: \(held ? "icons let out a moment ago may still be leaving" : "the assertion is down") — the picture waits")
        let deadline = Date().addingTimeInterval(AppTiming.concealedBarWait)
        var stillThereSince: Date?
        // A reveal asked meanwhile goes first (`abort` runs it), and a start
        // called off meanwhile has no picture left to wait for.
        while Date() < deadline, startStands(side), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(60))
            swap = await appState.engine.lastSwap
            guard await appState.engine.holdsAssertion, await appState.engine.quiesced(for: 0.2) else { stillThereSince = nil; continue }
            guard let left = await appState.engine.concealedItemsLeft() else { stillThereSince = nil; continue }
            if left { judgedSwap = swap; iconStays = false; return swap }
            if await appState.engine.adoptionLettingOut { stillThereSince = nil; continue }
            stillThereSince = stillThereSince ?? Date()
        }
        // A bar that can't be read tells nothing, and an icon macOS never
        // takes off stays in the picture: with no other doubt the start goes
        // on. After a launch they left up to 5 s in, on a bar that read.
        // The last walk can be slow: a change during it counts, settled first.
        guard onlyNew, startStands(side), !Task.isCancelled else { return nil }
        await appState.waitUntilQuiesced(interval: 0.2, deadline: 2, poll: .milliseconds(30))
        swap = await appState.engine.lastSwap
        guard startStands(side), !Task.isCancelled, await appState.engine.holdsAssertion,
              await appState.engine.quiesced(for: 0.2), await !appState.engine.adoptionLettingOut else { return nil }
        judgedSwap = swap
        iconStays = stillThereSince.map { Date().timeIntervalSince($0) > 7 } ?? false
        PelmetLog.log("livemirror: \(iconStays ? "a hidden icon stays on the bar" : "the bar can't be read") — the picture is taken as it stands")
        return swap
    }
    /// The assertion's change the bar was already judged under: the other
    /// displays don't walk it again.
    private var judgedSwap: Date?
    /// A hidden icon macOS doesn't take off this bar: a new assertion is no
    /// reason to wait for it again.
    private var iconStays = false
    /// How often a start or a retake waited for the icons to leave.
    private var barWaits = 0

    /// The Hidden icons slide out of the bar for a moment after the assertion
    /// is up, and nothing on AX says so: a picture taken then held them half
    /// way, over one another, for as long as live mode ran (at launch, with a
    /// Live Activity on). Filmed again until two films in a row show the same,
    /// while the bar settles anyway. An icon that stays is in both. `swap`:
    /// the assertion's change the first one was taken under; after another
    /// the bar may have held every icon, standing still, so the picture is
    /// taken again once they left.
    private func filmUntilStill(_ side: Side, of rect: CGRect?, since swap: Date?, right: CGFloat) async {
        guard let appState, let rect, var swap else { return }
        let left = rect.minX + side.screen.frame.maxX - primaryMaxX
        for _ in 0..<4 {
            let isStale = await appState.engine.lastSwap != swap
            if isStale {
                guard !underAnchor, !iconStays, startStands(side), let settled = await waitForConcealedBar(look: true, for: side), startStands(side) else { return }
                swap = settled
            }
            guard let was = side.picture, let now = await ConcealGhostOverlay.snapshotSet(
                of: rect, excludingOwnWindows: true, displays: [side.id], bare: false, liveMirror: true).first,
                startStands(side) else { return }
            guard await appState.engine.lastSwap == swap else { continue }
            let clear = [right, side.aloneRun?.lowerBound, side.systemPillEdge.map { $0 - 4 }].compactMap { $0 }.min()!
            if !isStale, ConcealGhostOverlay.sameIcons(now, was, leftOf: clear) { return }
            PelmetLog.log("livemirror: display \(side.id) the bar \(isStale ? "changed after" : "still moved in") its picture — filmed again")
            side.picture = now
            side.pictureAt = Date()
            if side.aloneRun != nil { await measureAlone(side, left: left, right: right) }
            await measureSystemPill(side, left: left, right: right)
        }
    }

    /// Whether the start `side` belongs to still goes on: a start called off
    /// drops its sides, a reveal is about to.
    private func startStands(_ side: Side) -> Bool {
        !standDown && pendingReveal == nil && sides.contains { $0 === side }
    }

    private func barChangedUnderPicture(since swap: Date, _ side: Side) async -> Bool {
        guard let appState, !underAnchor, await appState.engine.lastSwap != swap else { return false }
        PelmetLog.log("livemirror: display \(side.id) the bar changed while its picture was taken — again")
        return true
    }

    /// The pictures, the covers, the assertion and the pills: the start of
    /// live mode, or with `retake` the same again under a new backdrop with
    /// the mirrors staying on screen (they were made provisional, so the
    /// pills' own take them over as they come back).
    private func goLive(chevron first: NSRect, started: Date, retake: Bool) async {
        guard let appState else { return }
        if surfaceChanged() { PelmetLog.log("livemirror: the wallpaper or appearance changed since the last pictures — none kept") }
        lineShort = false
        ruleRetakeOwed = false
        var chevron = first
        func ms() -> Int { Int(-started.timeIntervalSinceNow * 1000) }

        // 1. The picture of the concealed bar, each display from its left
        // limit to the «. Taking it lights the system's capture indicator,
        // which moves the cluster: the « is read again once it has. A
        // picture kept from before a reveal serves while the backdrop is the
        // one it was taken on: no capture, no indicator, no wait.
        leaveOutCrowded(chevron)
        guard sides.contains(where: { !$0.showsAll }) else {
            await abort("no room for a cover on display \(Self.list(Set(crowded.map(\.id))))", holdOff: true); return
        }
        var captured = false
        var fresh: Set<CGDirectDisplayID> = []
        // What each picture was taken of, and which are the empty bar already.
        var filmed: [CGDirectDisplayID: CGRect] = [:]
        var filmedSince: [CGDirectDisplayID: Date] = [:]
        var bare: Set<CGDirectDisplayID> = []
        let waitsBefore = barWaits
        for side in sides {
            // A retake comes back to a bar whose Hidden icons may have moved.
            if side.showsAll, retake { await measureRunEdge(side) }
            var right = coverEnd(chevron, on: side) - 1
            var left = coverLeft(for: side, right: right)
            let shift = side.screen.frame.maxX - primaryMaxX
            guard let span = coverSpan(left: left, right: right, shift: shift) else {
                await abort("no room for a cover on display \(side.id) (\(Int(left))..\(Int(right)))", holdOff: true); return
            }
            // A kept picture holds no icon out on their own (they are cut
            // out of it): one is taken again while some are out.
            if !retake, let keep = keptPictures[side.id], keep.generation == backdropGeneration,
               Date().timeIntervalSince(keep.at) < Self.pictureMaxAge, await appState.engine.itemsShownAlone().isEmpty,
               appState.ownItemsOutOnRule().isEmpty,
               !ConcealGhostOverlay.cropped([keep.picture], toPrimaryX: span).isEmpty {
                side.picture = keep.picture
                side.pictureAt = keep.at
                side.pictureGeneration = keep.generation
                PelmetLog.log("livemirror: display \(side.id) picture kept from \(Int(Date().timeIntervalSince(keep.at)))s ago — no capture")
                continue
            }
            // The start read the bar a moment ago: a converge since (a show
            // rule's icon coming out at an unlock) may still be reflowing.
            // And an app that just launched gets the assertion dropped for up
            // to 2.5 s (`openAdoptionWindow`): a picture taken then holds
            // every icon, kept for as long as the picture is (2026-11-24, a
            // pill turned off in Settings stood at the far left, Claude
            // relaunching 3 s before). One the bar changed under is taken
            // again.
            var swap = Date.distantPast
            var tries = 0
            repeat {
                tries += 1
                guard tries <= 3, let settled = await waitForConcealedBar(look: tries > 1, for: side) else {
                    // A reveal comes back on its own; a bar that won't
                    // settle isn't filmed again at once, capture after capture.
                    await abort("the bar isn't concealed for its picture on display \(side.id)", holdOff: pendingReveal == nil && prepIssue() == nil)
                    return
                }
                swap = settled
                // Icons left while this start waited: where the ones that stay
                // out begin on this bar was read before, and a picture of that
                // stretch ends short of the cover.
                if side.showsAll, barWaits != waitsBefore {
                    await measureRunEdge(side)
                    right = coverEnd(chevron, on: side) - 1
                    left = coverLeft(for: side, right: right)
                }
                await measureAlone(side, left: left, right: right)
                await measureSystemPill(side, left: left, right: right)
                // To the « on a display that shows every icon: the bare bar,
                // what goes over an Always Hidden icon among the Hidden ones.
                let reach = side.showsAll && underAnchor ? max(right, chevronMinX(chevron, on: side) - 1) : right
                let rect = CGRect(x: left - shift, y: 0, width: reach - left, height: 40)
                filmed[side.id] = rect
                filmedSince[side.id] = swap
                let isBare = underAnchor
                if isBare { bare.insert(side.id) } else { bare.remove(side.id) }
                // Under the anchor the hidden icons are out on the bar: the bare
                // bar (the system's bar window left out) is the concealed bar.
                // Dimble's own windows are left out: a retake keeps the old cover
                // and its mirrors up over the bar, and filmed, the old picture
                // (a Battery a rule just took back) and the old mirror (a slice of
                // pill once the « moved) came back in the new one.
                side.picture = await ConcealGhostOverlay.snapshotSet(
                    of: rect, excludingOwnWindows: true, displays: [side.id], bare: isBare, liveMirror: true
                ).first
            } while await barChangedUnderPicture(since: swap, side)
            guard let picture = side.picture else { await abort("no picture of display \(side.id)", holdOff: true); return }
            side.pictureAt = Date()
            side.pictureGeneration = backdropGeneration
            captured = true
            fresh.insert(side.id)
            PelmetLog.log("livemirror: display \(side.id) picture \(Int(picture.windowFrame.minX))..\(Int(picture.windowFrame.maxX)) (wanted \(Int(left))..\(Int(right)))")
        }
        keptPictures = [:]
        PelmetLog.log("livemirror: pictures at \(ms())ms\(captured ? "" : " (kept)")")
        // The windows' shade while the bar settles: the covers come up with it.
        let shading = Task { @MainActor in await onEverySide(sides) { await self.readyShade($0) } }
        defer { shading.cancel() }
        // The same stretch with no icon on it, to put where a picture caught
        // what it mustn't keep (below).
        let line = chevron
        let emptying = Task { @MainActor in
            var empty: [CGDirectDisplayID: ConcealGhostOverlay.BarSnapshot] = [:]
            await onEverySide(sides.filter { fresh.contains($0.id) && !bare.contains($0.id) }) { side in
                await self.filmUntilStill(side, of: filmed[side.id], since: filmedSince[side.id], right: self.coverEnd(line, on: side) - 1)
                guard self.startStands(side) else { return }
                empty[side.id] = await ConcealGhostOverlay.snapshotSet(
                    of: filmed[side.id], excludingOwnWindows: true, displays: [side.id], bare: true, liveMirror: true).first
            }
            return empty
        }
        defer { emptying.cancel() }
        if captured {
            try? await Task.sleep(for: .milliseconds(350))
            await readLine()
            if let issue = prepIssue() { await abort("\(issue) (after the picture)"); return }
        }
        await shading.value
        let empty = await emptying.value
        let before = chevron
        chevron = appState.hiddenLineFrame ?? chevron
        lastChevron = chevron
        PelmetLog.log("livemirror: chevron \(Int(before.minX)) → \(Int(chevron.minX)) after the picture\(captured ? " (capture indicator)" : "")")
        // The capture indicator took room too.
        leaveOutCrowded(chevron)
        guard sides.contains(where: { !$0.showsAll }) else {
            await abort("no room for a cover on display \(Self.list(Set(crowded.map(\.id)))) (after the picture)", holdOff: true); return
        }
        for side in sides {
            // The capture indicator moved the cluster, the Hidden icons too.
            if side.showsAll, captured { await measureRunEdge(side) }
            let right = coverEnd(chevron, on: side) - 1
            // A picture taken just now holds the « and the extras mid-slide at
            // its right end (the capture indicator moves them while it is
            // taken): from where the cover ends it is bar background only, so
            // a cover that later reaches further right (a return, the
            // indicator gone) never shows a boot-state item there.
            // The icons out on their own beside the « are cut out of it the
            // same way, into the layer laid out against the « (`layoutMirrors`).
            if fresh.contains(side.id), let picture = side.picture {
                // Their ink alone where the empty bar was filmed: they stand
                // beside the « wherever it goes, the wallpaper stays put.
                let clear = [right, side.aloneRun?.lowerBound, side.systemPillEdge.map { $0 - 4 }].compactMap { $0 }.min()!
                let empty = empty[side.id].flatMap { ConcealGhostOverlay.sameBar($0, as: picture, leftOf: clear) ? $0 : nil }
                let ink = side.aloneRun == nil ? nil : empty.flatMap { ConcealGhostOverlay.iconsOnly([picture], background: [$0])?.first }
                side.alone = side.aloneRun.flatMap { Self.cut(ink ?? picture, run: $0, contentsScale: side.scale) }
                side.aloneInk = ink != nil
                side.aloneAttached = false
                var smearFrom = side.alone == nil ? right : min(right, side.aloneRun?.lowerBound ?? right)
                // macOS's own pill stayed on the bare bar: smear from its
                // left edge so the picture holds no camera of its own. Only
                // where the icons out on their own are drawn from their cut
                // or there are none — smearing over a run nothing redraws
                // would lose them. A few points of margin keep the column
                // the smear repeats clear of the pill itself.
                if let edge = side.systemPillEdge, side.aloneRun == nil || side.alone != nil {
                    smearFrom = min(smearFrom, edge - 4)
                }
                if !bare.contains(side.id) {
                    let emptied = empty.flatMap { ConcealGhostOverlay.emptied(picture, from: smearFrom, with: $0) }
                    if emptied == nil { PelmetLog.log("livemirror: display \(side.id) no film of the empty bar — one column repeated from \(Int(smearFrom))") }
                    side.picture = emptied ?? ConcealGhostOverlay.smeared(picture, from: smearFrom)
                }
            }
            guard buildCover(side, left: coverLeft(for: side, right: right), right: right, why: "enter") else {
                if barlessDisplays.contains(side.id) { await abort("no bar drawn on display \(side.id) (cover)"); return }
                await abort("cover won't crop on display \(side.id)", holdOff: true); return
            }
        }
        // As the bar stands, for `strayLook`. Before the last look at what may
        // call the start off: nothing suspends between that and the drop.
        let copies = sides.contains(where: \.showsAll) ? await appState.engine.barCopies() : [:]
        if let issue = prepIssue() { await abort("\(issue) (covers up)"); return }
        ConcealGhostOverlay.liveModeBlocksCaptures = true
        PelmetLog.log("livemirror: covers up at \(ms())ms — \(sides.map { "d\($0.id) \(Int($0.coverMinX))..\(Int($0.coverMaxX))" }.joined(separator: ", "))")
        for side in sides where side.showsAll {
            PelmetLog.log("livemirror: display \(side.id) always shows — cover \(Int(side.coverMinX))..\(Int(side.coverMaxX)) ends at the Hidden icons (\(side.runEdge.map { "from \(Int($0))" } ?? "no Hidden or visible icon found, the « ends it"))")
        }
        // A return from a reveal draws the mirrors now, from the kept stills.
        if !retake { for side in sides { seedMirrors(side) } }

        // 2. The assertion goes: the hidden icons come back under the cover,
        // the extras right of the « and the pill after them. From here a
        // reveal waits for the start to settle (the assertion is dropped as
        // far as the engine is concerned, and `abort` puts it back).
        assertionDropped = true
        // From the drop on, a left-out display's bar coming down shows every
        // hidden icon: the pointer is watched before the settle, not after.
        watchStoodAside()
        // The covers are up: the held windows (the anchor's) make way.
        appState.transitions.releaseHeldForLive()
        await appState.engine.holdLift(true)
        let dropped = ms()
        PelmetLog.log("livemirror: assertion down at \(dropped)ms")

        // 3. Wait for the « to stop moving and the pill (with its children) to be there.
        let by = Date().addingTimeInterval(4)
        let droppedAt = Date()
        var movedAt = Date(), seen = chevron
        var firstPill: Int?
        // An Always Hidden icon among the Hidden ones comes back with the
        // rest. The agent lays the bar out about 4 s after the drop and
        // answers no walk until then (2026-11-25), so the patch goes up at
        // the engine's own first reading that differs, not at the settle.
        // Sooner, where it last stood, it hid the icon still standing there.
        let strayLook = Task { [weak self] in
            var last = copies
            while !Task.isCancelled, let self, let engine = self.appState?.engine, self.sides.contains(where: \.showsAll) {
                let now = await engine.barCopies()
                if now != last, !Task.isCancelled {
                    last = now
                    for side in self.sides where side.showsAll {
                        await self.measureRunEdge(side, fresh: false, edge: false)
                        if !Task.isCancelled { self.coverStrays(side) }
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { strayLook.cancel() }
        func real(_ side: Side) -> Bool { side.mirrors.contains { !$0.provisional } }
        func waiting(_ side: Side) -> Bool { side.mirrors.contains { $0.provisional } }
        while Date() < by, desired {
            if let now = appState.hiddenLineFrame, abs(now.minX - seen.minX) > 0.5 {
                seen = now; movedAt = Date()
            }
            await onEverySide(sides.filter { !real($0) || waiting($0) }) { side in
                await self.discoverPills(side)
                if real(side) { firstPill = firstPill ?? ms() }
            }
            let still = Date().timeIntervalSince(movedAt) > 0.3
            // Every pill back, or some back and the others given 1.5 s.
            if sides.allSatisfy({ real($0) && !waiting($0) }), still { break }
            if sides.allSatisfy({ real($0) }), still, Date().timeIntervalSince(droppedAt) > 1.5 { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        strayLook.cancel()
        PelmetLog.log("livemirror: settled at \(ms())ms — chevron \(Int(chevron.minX)) → \(Int(seen.minX)), pill \(firstPill.map { "\($0)ms" } ?? "never seen")")
        // A mirror drawn from memory whose pill did not come back has nothing to mirror.
        for side in sides {
            for mirror in side.mirrors where mirror.provisional {
                PelmetLog.log("livemirror: display \(side.id) pill \"\(mirror.key)\" did not come back — its mirror leaves")
                retire(mirror)
            }
            side.mirrors.removeAll { $0.provisional }
            side.predictedRight = nil
        }

        await readLine()
        // A full-screen app took a bar while the pills came back: a cover
        // built now would sit over it.
        if let gone = barGoneWhy(maxAge: 0) { await abort("\(gone) (settled)"); return }
        // `watchStoodAside` brought it back under a retake, and the bar it was
        // for is gone again: nothing would let it go a second time.
        guard assertionDropped else { await abort("the assertion came back (settled)"); return }
        unreadRoom()
        if await leaveIfNoRoom() { return }
        // 4. The cover shrinks to the « where it is now; the pill is drawn.
        if let now = appState.hiddenLineFrame { lastChevron = now }
        var short = false
        if let chevron = lastChevron {
            for side in sides {
                if side.showsAll { await measureRunEdge(side) }
                let right = coverEnd(chevron, on: side) - 1
                if !buildCover(side, left: side.coverMinX, right: right, why: "settled"), !side.showsAll { short = true }
                if side.showsAll { noteRun(side) }
            }
        }
        await onEverySide(sides) { await self.refreshSide($0, why: "enter") }
        PelmetLog.log("livemirror: live at \(ms())ms (assertion down \(dropped)ms)\(stoodAside.isEmpty ? "" : ", display \(Self.list(stoodAside)) left out")\(crowded.isEmpty ? "" : ", no room on display \(Self.list(Set(crowded.map(\.id))))")")
        // With the icon off the line is read off the bar, and only a walk
        // with the Hidden icons back on it shows for sure which icon it is:
        // a picture that ends short of it is taken again (`tick`).
        if appState.lineIsAnIcon {
            if short { lineShort = true } else { lineRetake?.x = nil }
        }
        watchStoodAside()
        abortStrikes = 0
        lastSummaryAt = Date()
        noPillSince = Date()
        if pendingReveal != nil {
            entering = false
            runPendingReveal("live mode has settled")
        }
    }

    /// A return from a reveal: the mirrors go up with the covers, drawn from
    /// the kept stills and the last texts (a clock counted on to now), at the
    /// place the pills will stand once the extras are back. The real pills
    /// take them over as they show; a still taken meanwhile replaces the
    /// kept one in place.
    private func seedMirrors(_ side: Side) {
        guard let memory = remembered[side.id] else { return }
        remembered[side.id] = nil
        let now = Date()
        var made: [PillMirror] = []
        var bitsOf: [String: [TextBit]] = [:]
        for r in memory.pills {
            guard let still = kept[keptKey(side, key: r.key)],
                  now.timeIntervalSince(still.at) < (still.look.items.isEmpty ? 900 : Self.graphicRefresh) else { continue }
            // Its last texts: what tells its pill from another of the same name.
            let words = r.bits.map { $0.value }.joined(separator: " ")
            let mirror = PillMirror(key: r.key, copy: PillCopy(element: AXUIElementCreateSystemWide(), frame: r.visual, text: words, name: r.name, bar: 0, menuBar: false, system: r.system, identifier: r.identifier))
            mirror.provisional = true
            mirror.visual = r.visual
            mirror.base.contents = still.image
            mirror.base.contentsGravity = .resize
            mirror.look = still.look
            mirror.snapTexts = still.texts
            mirror.clock = r.clock
            var bits = r.bits.map { TextBit(value: $0.value, frame: $0.rel.offsetBy(dx: r.visual.minX, dy: r.visual.minY)) }
            if let i = r.clock.index, i < bits.count, r.clock.locked, let text = r.clock.extrapolated(at: now) { bits[i].value = text }
            bitsOf[r.key] = bits
            made.append(mirror)
        }
        guard !made.isEmpty else { return }
        side.mirrors.append(contentsOf: made)
        side.mirrors.sort { $0.copy.frame.minX < $1.copy.frame.minX }
        withholdSystemPill()
        side.predictedRight = memory.chevronMinX - 1
        layoutMirrors(side)
        for mirror in made {
            drawTexts(mirror, bits: bitsOf[mirror.key] ?? [], side: side, why: "memory", readAt: now, bridge: true)
            carryOn(mirror, now: now)
        }
        PelmetLog.log("livemirror: display \(side.id) mirrors from memory [\(made.map(\.key).joined(separator: ", "))] — the kept stills and the last texts, the pills' own come back")
    }

    /// A provisional mirror's clock is counted on by the clock loop.
    private func carryOn(_ mirror: PillMirror, now: Date) {
        guard mirror.clock.locked, let tick = mirror.clock.tick else { return }
        mirror.clock.next = tick.addingTimeInterval(floor(now.timeIntervalSince(tick) + 0.001) + 1)
        ensureClockLoop()
    }

    // MARK: Cover

    /// One line per change of a show-all display's run: what the cover is
    /// over (the Always Hidden icons, the pills' spot) and where the Hidden
    /// icons it leaves out begin.
    private func noteRun(_ side: Side) {
        let always = side.alwaysRun.map { "\(Int($0.lowerBound))..\(Int($0.upperBound))" } ?? "none found"
        let note = "\(Int(side.coverMinX))..\(Int(side.coverMaxX)) always \(always) edge \(side.runEdge.map { "\(Int($0))" } ?? "-")"
        guard note != side.runNote else { return }
        side.runNote = note
        PelmetLog.log("livemirror: display \(side.id) always shows — covers Always Hidden only \(always) (cover \(Int(side.coverMinX))..\(Int(side.coverMaxX)), the Hidden icons stay out from \(side.runEdge.map { "\(Int($0))" } ?? "-"))")
    }

    /// The cover over [`left`, `right`] (global Cocoa x) from the kept picture.
    /// The new one goes up before the old one comes down.
    @discardableResult
    /// `keepMirrors`: the mirrors stay in the cover they stand in (the exit's:
    /// they leave there, with the exit motion, while the new cover is already
    /// up beneath them), and that cover goes once they are gone.
    /// The bar as it is right now, to stand in while a retake runs (#136).
    /// `bare` leaves the WindowServer's bar window out, so what comes back
    /// is the empty bar pixel for pixel even with every icon still on it,
    /// and it needs none of the settling the proper picture waits for. Our
    /// own windows are left out too, so the cover standing over the bar
    /// doesn't film itself. If it doesn't come, the old cover stays up and
    /// the retake runs as it did before. It holds the windows' shade as it is
    /// now (#234), so it gets none drawn over it and is never kept.
    private func standInPicture(_ side: Side) async {
        guard let old = side.picture else { return }
        let shift = side.screen.frame.maxX - primaryMaxX
        let rect = CGRect(x: old.windowFrame.minX - shift, y: 0, width: old.windowFrame.width, height: 40)
        guard let fresh = await ConcealGhostOverlay.snapshotSet(
            of: rect, excludingOwnWindows: true, displays: [side.id], bare: true, liveMirror: true, withWindows: true
        ).first else {
            PelmetLog.log("livemirror: display \(side.id) has no stand-in picture — the old cover stays up for the retake")
            return
        }
        side.picture = fresh
        side.pictureAt = Date()
        side.pictureGeneration = -1
        side.standInUnderPanel = ClockClickRelay.panelDisplay() == side.id
        side.shade = nil
        side.shadeKey = nil
        side.shadeAt = Date()
        PelmetLog.log("livemirror: display \(side.id) stand-in picture \(Int(fresh.windowFrame.minX))..\(Int(fresh.windowFrame.maxX))")
    }

    private func buildCover(_ side: Side, left: CGFloat, right: CGFloat, why: String, keepMirrors: Bool = false) -> Bool {
        guard let picture = side.picture else { return false }
        defer { coverStrays(side) }
        // No bar drawn there: a cover would sit over the full-screen app. A
        // retake that started before the Space settled put one back for a
        // second after the first went (2026-11-23).
        if barlessDisplays.contains(side.id) {
            if side.cover != nil {
                side.cover?.dismiss()
                side.cover = nil
                PelmetLog.log("livemirror: display \(side.id) no cover (\(why)) — no bar drawn there")
            }
            return false
        }
        // The Hidden icons did not move (a display that shows every icon):
        // nothing to end or grow.
        if side.showsAll, why == "settled" || why == "chevron moved" || why == "strays" || why == "strays slid", side.cover != nil,
           abs(left - side.coverMinX) < 0.5, abs(right - side.coverMaxX) < 0.5 { return true }
        // A shorter cover with the same left edge is the cover itself, ended
        // sooner: no new window, nothing moves, no frame without a cover.
        if why == "settled" || why == "chevron moved" || why == "hidden out" || why == "strays", let current = side.cover?.members.first, abs(left - side.coverMinX) < 0.5,
           right < side.coverMaxX - 0.5, right > side.coverMinX + 40 {
            // Hidden comes out the way the user chose (#154), and a pill
            // it pushes moves in the same time.
            var played = ""
            if why == "hidden out", let end = endMove(entering: true) {
                var slid: CFTimeInterval = 0, took: CFTimeInterval
                side.leavingIcons?.removeFromSuperlayer()
                side.leavingIcons = nil
                // A closed gap comes out closed: the cover ends past the slid
                // icons, which come out with the rest (`showHidden`).
                let closed = gapApplies(side).flatMap { abs(right - ($0.plan.run.upperBound - 1)) < 0.5 ? $0 : nil }
                side.gapHeldUntil = nil
                if case .slide(let dx, let whole) = end.move {
                    // Smooth: the icons are in place under the cover, so a
                    // picture of them slides out from behind the «, as the
                    // bar's own do, and the cover ends once it has arrived.
                    if let icons = iconsLayer(side, from: closed.map { $0.plan.run.lowerBound - 1 } ?? right, to: aloneStart(side) ?? side.coverMaxX, on: current) {
                        let rider = closed.map { riding(icons, gap: $0, on: current) } ?? icons
                        let held = besideAlone(side, rider, on: current)
                        current.insertLayer(held)
                        rider.add(animation("position.x", from: rider.position.x + dx, to: rider.position.x, whole, end.curve), forKey: "pelmetIn")
                        rider.add(animation("opacity", from: 0, to: 1, min(whole, 0.14), end.curve), forKey: "pelmetInFade")
                        current.clip(toMaxX: right, after: whole, removing: held)
                        // The cover's own slid icons show once the ride has arrived.
                        if closed != nil {
                            let until = Date().addingTimeInterval(whole)
                            side.gapHeldUntil = until
                            DispatchQueue.main.asyncAfter(deadline: .now() + whole) { [weak side] in
                                guard let side, side.gapHeldUntil == until else { return }
                                side.gapHeldUntil = nil
                                CATransaction.begin(); CATransaction.setDisableActions(true)
                                side.gapAttached?.isHidden = false
                                CATransaction.commit()
                            }
                        }
                        slid = whole
                        took = whole
                        played = ", slid"
                    } else {
                        // No picture to slide: this one fades, and the icons
                        // are filmed now, as they stand out, so the next
                        // slides whenever it comes.
                        took = current.moveEnd(pastX: right, to: 0, as: .fade(whole), curve: Self.fadeCurve)
                        scheduleIcons(side, out: true)
                        played = ", faded for want of the icons' picture"
                    }
                } else {
                    took = current.moveEnd(pastX: right, to: 0, as: end.move, curve: end.curve)
                    if took > 0 { played = ", faded" }
                }
                side.coverMaxX = right
                side.endArrives = took > 0 ? Date().addingTimeInterval(took) : nil
                layoutMirrors(side, shift: (slid, end.curve), hold: took)
                // Faded: the slid icons fade in as the cover's end fades out.
                if closed != nil, slid == 0, took > 0, let layer = side.gapAttached {
                    layer.add(animation("opacity", from: 0, to: 1, took, Self.fadeCurve), forKey: "pelmetGapIn")
                }
                if closed != nil { played += ", the blank closed" }
            } else {
                // The cover ends at once here, so the mirrors it displaces
                // go at once too: sliding 0.22 s, the pill nearest the «
                // stood past the cover's new end and lost its right end for
                // a few frames (an icon that changed width moved the « 19 pt
                // left, filmed 2026-12-29, #222).
                let ended = right < side.coverMaxX - 0.5
                current.clip(toMaxX: right)
                side.coverMaxX = current.windowFrame.maxX
                layoutMirrors(side, shift: why == "hidden out" || ended ? (0, Self.enterCurve) : nil)
                if why != "hidden out" { scheduleIcons(side, rode: why == "chevron moved") }
            }
            if why != "enter" { PelmetLog.log("livemirror: cover #\(current.id) on display \(side.id) \(Int(side.coverMinX))..\(Int(side.coverMaxX)) (\(why), ended in place\(played))") }
            return true
        }
        let shift = side.screen.frame.maxX - primaryMaxX
        guard let span = coverSpan(left: left, right: right, shift: shift) else {
            PelmetLog.log("livemirror: cover on display \(side.id) can't be built for \(Int(left))..\(Int(right)) (\(why)) — too narrow")
            return false
        }
        guard let cropped = ConcealGhostOverlay.cropped([side.shade?.over(picture) ?? picture], toPrimaryX: span).first,
              let cover = ConcealGhostOverlay.begin(from: [cropped], safety: Self.coverSafety, holdsBar: true),
              let overlay = cover.members.first
        else {
            PelmetLog.log("livemirror: cover on display \(side.id) can't be built for \(Int(left))..\(Int(right)) (\(why)); picture \(Int(picture.windowFrame.minX))..\(Int(picture.windowFrame.maxX))")
            return false
        }
        let old = side.cover
        // Hidden goes back the way it came out, over the stretch the old
        // cover left open.
        var ride: (duration: CFTimeInterval, curve: CAMediaTimingFunction)?
        if why == "hidden back", old?.members.first != nil, let end = endMove(entering: false),
           abs(overlay.windowFrame.minX - side.coverMinX) < 0.5,
           side.coverMaxX > overlay.windowFrame.minX + 40, side.coverMaxX < overlay.windowFrame.maxX - 0.5 {
            // A closed gap goes back closed: its slid icons leave with the rest.
            let closed = side.gapAttached.flatMap { layer in side.gap.flatMap { $0.layer === layer ? $0 : nil } }
            if case .slide(let dx, let whole) = end.move {
                // Smooth: the picture of the icons slides back behind the «
                // over the new cover.
                if let icons = iconsLayer(side, from: closed.map { $0.plan.run.lowerBound - 1 } ?? side.coverMaxX, to: aloneStart(side) ?? overlay.windowFrame.maxX, on: overlay) {
                    let rider = closed.map { riding(icons, gap: $0, on: overlay) } ?? icons
                    let held = besideAlone(side, rider, on: overlay)
                    overlay.insertLayer(held)
                    side.leavingIcons?.removeFromSuperlayer()
                    side.leavingIcons = held
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    CATransaction.setCompletionBlock { [weak side] in
                        held.removeFromSuperlayer()
                        if side?.leavingIcons === held { side?.leavingIcons = nil }
                    }
                    rider.add(animation("position.x", from: rider.position.x, to: rider.position.x + dx, whole, end.curve), forKey: "pelmetOut")
                    rider.add(animation("opacity", from: 1, to: 0, whole, end.curve), forKey: "pelmetOutFade")
                    rider.opacity = 0
                    CATransaction.commit()
                    ride = (whole, end.curve)
                } else {
                    overlay.moveEnd(pastX: side.coverMaxX, from: 0, to: 1, as: .fade(whole), curve: Self.fadeCurve)
                    if let closed { fadeGapOut(closed, on: overlay, whole, Self.fadeCurve) }
                }
            } else {
                // From nothing: an old cover caught mid-fade still has its
                // own stretch fading beneath this one.
                let took = overlay.moveEnd(pastX: side.coverMaxX, from: 0, to: 1, as: end.move, curve: end.curve)
                if let closed, took > 0 { fadeGapOut(closed, on: overlay, took, end.curve) }
            }
        }
        side.cover = cover
        overlay.panelShadeInPicture = side.pictureHoldsPanelShade
        overlay.isLiveCover = true
        side.coverMinX = overlay.windowFrame.minX
        side.coverMaxX = overlay.windowFrame.maxX
        // A fading copy of an item Dimble hid (Shortcuts, Siri...) is above the
        // cover until its fade is over: it goes with the icons beneath the cover.
        let ghosts = StatusItemFader.cutGhosts(under: overlay.windowFrame)
        if ghosts > 0 { PelmetLog.log("livemirror: \(ghosts) fading item ghost(s) under the cover go with the icons beneath it (\(why))") }
        overlay.setClickHook { [weak self, weak side] point, event in
            guard let self, let side else { return }
            self.clicked(side, at: point, event: event)
        }
        if pressPassesClicks { overlay.passClicks(true) }
        if !keepMirrors {
            // The old cover stays until this one is on screen (below), with
            // a still of each mirror where it stood: moved here at once, the
            // pill was gone for a frame at every hover's hide (2026-11-20).
            if let from = old?.members.first {
                for mirror in side.mirrors where mirror.shown && mirror.attached && !mirror.container.isHidden {
                    if let still = Self.still(of: mirror.container, scale: side.scale) { from.addLayer(still) }
                }
                // The slid icons too, which move to this cover.
                if let layer = side.gapAttached, !layer.isHidden, let gap = side.gap, gap.layer === layer {
                    from.addLayer(gapCopy(gap, in: from.windowFrame))
                }
            }
            for mirror in side.mirrors { mirror.attached = false }
            side.aloneAttached = false
            side.gapAttached = nil
            layoutMirrors(side, shift: ride ?? (why == "hidden back" ? (0, Self.exitCurve) : nil))
        } else if let alone = side.alone, let clean = side.aloneClean, let run = side.aloneRun {
            // The icons out on their own leave with the mirrors: this cover
            // holds a copy where the picture had them, where the « is back
            // once the extras are gone.
            let copy = CALayer()
            copy.contents = side.aloneInk ? clean : side.shade?.over(clean, at: run) ?? clean
            copy.contentsScale = alone.contentsScale
            copy.frame = CGRect(x: run.lowerBound - overlay.windowFrame.minX, y: 0, width: alone.bounds.width, height: overlay.windowFrame.height)
            overlay.addLayer(copy)
        }
        if why != "enter" { PelmetLog.log("livemirror: cover #\(overlay.id) on display \(side.id) \(Int(side.coverMinX))..\(Int(side.coverMaxX)) (\(why))") }
        // (Another shade is no other bar: the icons' film stays good.)
        if why != "exit", why != "shade" { scheduleIcons(side, rode: why == "chevron moved") }
        if why != "shade" { side.moves = Date().addingTimeInterval(Self.coverMoves) }
        if coverLifted { overlay.setShown(false) } else { logOrder(overlay, why: "cover \(why)") }
        // The old cover stays until the new one is on screen: taken off at
        // once, the real pills showed for three frames (55 ms, measured on a
        // return, round 6). Overlap, never chain.
        if keepMirrors, let old, let from = old.members.first {
            overlay.order(beneath: from)
            let recipe = AnimationRecipe.recipe(for: appState?.settings.revealAnimation ?? .smooth)
            let leave: TimeInterval
            switch recipe.exit {
            case .pop: leave = 0
            case .fade(let d): leave = d
            case .slide(_, let d): leave = d
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + leave + 0.06) { old.dismiss() }
        } else if let old {
            // Beneath the new one, whatever that went below: put under a
            // foreign surface in the strip (screencapture, filming), the new
            // cover sat under the old, whose still of the moved mirror showed
            // beside it for 120 ms (2026-11-20).
            old.members.first?.order(beneath: overlay)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { old.dismiss() }
        }
        return true
    }

    /// The windows a still leaves out: Pelmet's own (the covers) and other
    /// apps' surfaces over the pill's spot (Sconce's notch glass draws its
    /// glyphs over it). The windows list needs a moment to name a window
    /// that just came up.
    private func windowsToExclude(over visual: CGRect, on side: Side) async -> [SCWindow] {
        let me = ProcessInfo.processInfo.processIdentifier
        let wanted = Set(sides.compactMap { $0.cover?.members.first?.windowNumber })
        let foreign = Set(ConcealGhostOverlay.foreignBandWindows(intersecting: visual, bandHeight: side.picture?.windowFrame.height ?? 39).map(\.id))
        let hostID = LiveActivityStatus.debugHost
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        var out: [SCWindow] = []
        for attempt in 0..<12 {
            let content = try? await ScreenCaptures.windows()
            let ordinary = Set(ConcealGhostOverlay.ordinaryAppWindows(content?.windows ?? []).map(\.windowID))
            out = content?.windows.filter { w in
                if w.owningApplication?.processID == me || foreign.contains(w.windowID) || ordinary.contains(w.windowID) { return true }
                // Harness runs only: the test pills sit over hidden icons the
                // real layout would have moved aside, and the icons are drawn
                // by the window server's "Menubar" window, above the pills'
                // windows. That window is left out of their still (the
                // capsules carry their own fill).
                guard let host = hostID, w.frame.intersects(visual) else { return false }
                if w.title == "Menubar" { return true }
                guard w.windowLayer >= barLevel, let app = w.owningApplication,
                      !app.bundleIdentifier.isEmpty, app.bundleIdentifier != host else { return false }
                return true
            } ?? []
            if wanted.isSubset(of: Set(out.map { Int($0.windowID) })) {
                if attempt > 0 { PelmetLog.log("livemirror: cover windows listed after \(attempt) retry(ies)") }
                break
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return out
    }

    // MARK: Motion

    static let enterCurve = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
    static let exitCurve = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.8, 0.4)
    static let fadeCurve = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)

    /// The move a cover's end makes when Hidden comes out (`entering`) or
    /// goes back, by the reveal style: nil is a cut (Instant, or a lifted
    /// cover, where there is nothing to see).
    private func endMove(entering: Bool) -> (move: AnimationRecipe.Move, curve: CAMediaTimingFunction)? {
        guard !coverLifted else { return nil }
        let recipe = AnimationRecipe.recipe(for: appState?.settings.revealAnimation ?? .smooth)
        switch entering ? recipe.entrance : recipe.exit {
        case .pop: return nil
        case .fade(let d): return (.fade(d), Self.fadeCurve)
        case .slide(let dx, let d): return (.slide(dx: dx, d), entering ? Self.enterCurve : Self.exitCurve)
        }
    }

    /// The icons under `side`'s cover are filmed once it has stood a moment
    /// (the latest call wins), or at once and with Hidden out (`out`) after
    /// a reveal that had no picture to slide. A film under way is left to
    /// finish: called off by each hover, a few quick ones in a row kept
    /// Smooth fading (#154).
    /// `rode`: the « moved and the icons with it, their picture too
    /// (`iconsLayer`), so the one there is serves. Beside an icon that
    /// changes width every other second (a network speed) each move asked
    /// for a walk, and a film as soon as the last was `iconsFresh` old (#236).
    private func scheduleIcons(_ side: Side, out: Bool = false, rode: Bool = false) {
        guard !side.filming else { return }
        if rode, let have = side.icons, !have.out, have.generation == backdropGeneration,
           Date().timeIntervalSince(have.picture.takenAt) < Self.iconsRidden { return }
        side.iconsTask?.cancel()
        side.iconsTask = Task { [weak self, weak side] in
            if !out { try? await Task.sleep(for: .seconds(1.2)) }
            guard !Task.isCancelled, let self, let side else { return }
            side.filming = true
            await self.takeIcons(side, out: out)
            side.filming = false
            await self.prefilmGap(side)
        }
    }

    /// A hiding bar's stray blank is filmed while Hidden is in, from the walk
    /// the icons' picture just took (or one of its own: Fade and Instant
    /// take no picture): the next hover comes out closed.
    private func prefilmGap(_ side: Side) async {
        func ready() -> Bool {
            !side.showsAll && !isOut(side) && isActive && !entering && !exiting && !handingOver && assertionDropped
                && !coverLifted && side.cover != nil && side.gapWanted != nil && !side.gapFilming && side.gap == nil
        }
        guard ready() else { return }
        // Walks `gapSteady` apart that agree, the last one fresh: up to two
        // more of its own (the icons' film may have moved the «).
        for _ in 0..<2 {
            if let plan = side.gapWanted, canFilmGap(side, plan) { break }
            let since = Date().timeIntervalSince(side.walkedAt)
            if since < Self.gapSteady { try? await Task.sleep(for: .seconds(Self.gapSteady - since + 0.05)) }
            guard !Task.isCancelled, ready() else { return }
            await measureRunEdge(side, fresh: true)
            guard !Task.isCancelled, ready() else { return }
        }
        guard let plan = side.gapWanted, canFilmGap(side, plan),
              let edge = side.runEdge, abs(edge - plan.run.lowerBound) < 1 else { return }
        filmGap(side, plan)
    }

    /// Films the icons where they stand under the cover (the assertion is
    /// down, so every one is out) and cuts them out against the bare bar
    /// over the same strip, as the live picture pass does. Only Smooth
    /// needs them. Taken when a cover settles, not at the reveal: a capture
    /// there would cost the reveal its time and light the capture
    /// indicator at every hover.
    private func takeIcons(_ side: Side, out: Bool = false) async {
        // Not while Hidden is out: the film lights the capture indicator and
        // walks the bar, and the cover's return asks again. Unless asked
        // (`out`): the reveal had no picture, and the next one needs it.
        guard case .slide = AnimationRecipe.recipe(for: appState?.settings.revealAnimation ?? .smooth).entrance, !side.showsAll, out || !isOut(side) else { return }
        guard isActive, assertionDropped, !entering, !exiting, !handingOver, !missionControlUp, !coverLifted, let picture = side.picture else {
            PelmetLog.log("livemirror: display \(side.id) icons under the cover not filmed — active \(isActive), assertion down \(assertionDropped), entering \(entering), exiting \(exiting), handing over \(handingOver), Mission Control \(missionControlUp), lifted \(coverLifted)")
            return
        }
        let generation = backdropGeneration
        // The edge first, from a fresh walk, and the « with it: the stamp is
        // where the icons stood, and against what, in the frame the film
        // takes next.
        await measureRunEdge(side, fresh: true)
        guard !Task.isCancelled, isActive, !exiting, !handingOver, out || !isOut(side), let edge = side.runEdge,
              let stood = appState?.hiddenLineFrame?.minX else { return }
        let strays = Self.strays(side.alwaysDrawn, past: edge)
        // One just taken is kept: a film lights the capture indicator, so
        // nothing that asks for one over and over gets more than this. Read
        // against the «: the same bar 3pt over is the same picture.
        if let have = side.icons, !have.out, have.generation == generation, abs((have.edge - have.chevron) - (edge - stood)) < 0.5,
           Date().timeIntervalSince(have.picture.takenAt) < Self.iconsFresh { return }
        let shift = side.screen.frame.maxX - primaryMaxX
        let rect = CGRect(x: picture.windowFrame.minX - shift, y: 0, width: picture.windowFrame.width, height: 40)
        var strip = await ConcealGhostOverlay.snapshotSet(of: rect, excludingOwnWindows: true, displays: [side.id], liveMirror: true)
        let bare = await ConcealGhostOverlay.snapshotSet(of: rect, excludingOwnWindows: true, displays: [side.id], bare: true, liveMirror: true)
        // Up to macOS 27.2 the capture indicator a film lights moves the
        // cluster about 3pt, the Hidden icons with it, and the film catches
        // them part-way there (`goLive` waits the same 350ms for its own
        // picture). Once the bar stands where the indicator put it the
        // icons are filmed again, and stamped with the « as it stands
        // then. On 27.3 the « stays put and the first film is the one
        // kept. The bare bar holds no icon, so it serves either film.
        var chevron = stood
        try? await Task.sleep(for: .milliseconds(350))
        if let now = appState?.hiddenLineFrame?.minX, abs(now - stood) > 0.5 {
            strip = await ConcealGhostOverlay.snapshotSet(of: rect, excludingOwnWindows: true, displays: [side.id], liveMirror: true)
            guard let after = appState?.hiddenLineFrame?.minX, abs(after - now) < 0.5 else {
                PelmetLog.log("livemirror: display \(side.id) icons under the cover not filmed — the « was still moving (\(Int(stood)) → \(Int(now)))")
                return
            }
            chevron = now
            PelmetLog.log("livemirror: display \(side.id) the « moved \(Int(stood)) → \(Int(now)) with the film (capture indicator) — icons filmed again")
        }
        guard !Task.isCancelled, isActive, assertionDropped, !exiting, !handingOver, !missionControlUp, generation == backdropGeneration,
              let cut = ConcealGhostOverlay.iconsOnly(strip, background: bare)?.first else {
            PelmetLog.log("livemirror: display \(side.id) has no picture of the icons under its cover (\(strip.count) strip, \(bare.count) bare) — Smooth fades until one is taken")
            return
        }
        let filmedEdge = edge + (chevron - stood)
        // An Always Hidden icon among them has no place in what slides out.
        let icons = ConcealGhostOverlay.cleared(cut, over: strays.map { ($0.lowerBound + chevron - stood)...($0.upperBound + chevron - stood) })
        side.icons = (icons, filmedEdge, chevron, generation, out)
        PelmetLog.log("livemirror: display \(side.id) icons under the cover filmed \(Int(cut.windowFrame.minX))..\(Int(cut.windowFrame.maxX)), Hidden from \(Int(filmedEdge)), « at \(Int(chevron))\(out ? " (Hidden out)" : "")")
    }

    /// A picture of the icons this old is taken again when a cover next
    /// settles (each time Hidden goes back, as the bar's own picture is
    /// taken at each settle) or a pill's still is: an icon that changed
    /// meanwhile (a timer's figure, Battery's) would slide out as it was.
    private static let iconsFresh: TimeInterval = 5
    /// While only the « moves. A bar that stands still keeps its film longer.
    private static let iconsRidden: TimeInterval = 60

    /// Where the icons out on their own begin, beside the «: their copy on
    /// the cover stands for them, so the picture of the icons stops there.
    private func aloneStart(_ side: Side) -> CGFloat? {
        guard side.alone != nil, let run = side.aloneRun, run.lowerBound > side.coverMinX + 40 else { return nil }
        return run.lowerBound
    }

    /// The filmed icons over [`from`, `to`] (global x) as a layer of
    /// `overlay`, standing where the real ones do; nil when there is no
    /// picture, or the bar has changed since it was taken.
    private func iconsLayer(_ side: Side, from: CGFloat, to: CGFloat, on overlay: ConcealGhostOverlay) -> CALayer? {
        guard let icons = side.icons, let chevron = appState?.hiddenLineFrame?.minX else { return nil }
        let frame = icons.picture.windowFrame, image = icons.picture.image
        // The icons ride the «: where it has moved since the film (the
        // capture indicator lit or gone out, up to macOS 27.2), they have
        // moved by as much, and so does their picture.
        let rode = chevron - icons.chevron
        guard icons.generation == backdropGeneration, abs(icons.edge + rode - 1 - from) < 1.5,
              from - rode >= frame.minX, to - rode <= frame.maxX + 1, to - from > 8, frame.width > 0 else {
            PelmetLog.log("livemirror: display \(side.id) picture of the icons is stale (Hidden from \(Int(icons.edge)), « \(Int(icons.chevron)) → \(Int(chevron)), wanted \(Int(from))..\(Int(to))) — this one fades")
            side.icons = nil
            return nil
        }
        let scale = CGFloat(image.width) / frame.width
        let x0 = ((from - rode - frame.minX) * scale).rounded()
        let x1 = min(CGFloat(image.width), ((to - rode - frame.minX) * scale).rounded())
        guard x1 - x0 > 8, let crop = image.cropping(to: CGRect(x: x0, y: 0, width: x1 - x0, height: CGFloat(image.height))) else { return nil }
        let window = overlay.windowFrame
        let layer = CALayer()
        layer.contents = crop
        layer.frame = CGRect(x: frame.minX + x0 / scale + rode - window.minX, y: frame.minY - window.minY, width: (x1 - x0) / scale, height: frame.height)
        return layer
    }

    private func animation(_ keyPath: String, from: CGFloat, to: CGFloat, _ duration: CFTimeInterval, _ curve: CAMediaTimingFunction) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: keyPath)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.timingFunction = curve
        return a
    }

    /// A mirror comes and goes the way the bar's own items do, by the
    /// reveal animation the user chose: Smooth slides it out from behind the
    /// « (96 pt over 0.32 s, easing out) and back in (64 pt over 0.24 s,
    /// easing in), the cover's window ends at the « so the slide is clipped
    /// there; Fade is opacity alone; Instant is none. Same style both ways,
    /// the exit no longer than the entrance, the opposite curve (Design
    /// Sense: the hide is designed, one motion verb per product).
    private func present(_ mirror: PillMirror, _ on: Bool, move forced: AnimationRecipe.Move? = nil) {
        let layer = mirror.container
        let recipe = AnimationRecipe.recipe(for: appState?.settings.revealAnimation ?? .smooth)
        func translation(_ l: CALayer?) -> CGFloat { CGFloat((l?.value(forKeyPath: "transform.translation.x") as? NSNumber)?.doubleValue ?? 0) }
        if on {
            guard !mirror.shown else { return }
            mirror.shown = true
            if let side = sides.first(where: { $0.mirrors.contains { $0 === mirror } }) {
                PelmetLog.log("livemirror: display \(side.id) shows \"\(mirror.key)\"")
            }
            let leaving = layer.animation(forKey: "pelmetOutFade") != nil
            let fromOpacity = leaving ? CGFloat(layer.presentation()?.opacity ?? 0) : 0
            let fromX = leaving ? translation(layer.presentation()) : nil
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "pelmetOutFade"); layer.removeAnimation(forKey: "pelmetOut")
            layer.isHidden = false
            layer.opacity = 1
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
            switch forced ?? recipe.entrance {
            case .pop: break
            case .fade(let d):
                layer.add(animation("opacity", from: fromOpacity, to: 1, d, Self.fadeCurve), forKey: "pelmetInFade")
            case .slide(let dx, let d):
                layer.add(animation("transform.translation.x", from: fromX ?? dx, to: 0, d, Self.enterCurve), forKey: "pelmetIn")
                layer.add(animation("opacity", from: fromOpacity, to: 1, min(d, 0.14), Self.enterCurve), forKey: "pelmetInFade")
            }
        } else {
            guard mirror.shown else { layer.isHidden = true; return }
            mirror.shown = false
            let duration: CFTimeInterval, dx: CGFloat, curve: CAMediaTimingFunction
            switch forced ?? recipe.exit {
            case .pop:
                CATransaction.begin(); CATransaction.setDisableActions(true)
                layer.isHidden = true
                CATransaction.commit()
                return
            case .fade(let d): duration = d; dx = 0; curve = Self.fadeCurve
            case .slide(let x, let d): duration = d; dx = x; curve = Self.exitCurve
            }
            let fromOpacity = CGFloat(layer.presentation()?.opacity ?? 1)
            let fromX = translation(layer.presentation())
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak mirror] in
                guard let mirror, !mirror.shown else { return }
                CATransaction.begin(); CATransaction.setDisableActions(true)
                mirror.container.removeAnimation(forKey: "pelmetOutFade"); mirror.container.removeAnimation(forKey: "pelmetOut")
                mirror.container.isHidden = true
                mirror.container.opacity = 1
                mirror.container.transform = CATransform3DIdentity
                CATransaction.commit()
            }
            layer.removeAnimation(forKey: "pelmetInFade"); layer.removeAnimation(forKey: "pelmetIn")
            layer.opacity = 0
            if dx != 0 { layer.transform = CATransform3DMakeTranslation(dx, 0, 0) }
            layer.add(animation("opacity", from: fromOpacity, to: 0, duration, curve), forKey: "pelmetOutFade")
            if dx != 0 { layer.add(animation("transform.translation.x", from: fromX, to: dx, duration, curve), forKey: "pelmetOut") }
            CATransaction.commit()
        }
    }

    // MARK: The mirrors

    /// Reads every pill's tree and brings the mirrors up to them: one new still
    /// of all the pills when a look or a text changed, the texts redrawn.
    private func refreshSide(_ side: Side, why: String, full: Bool = true) async {
        guard isActive, !exiting, !handingOver else { return }
        // The mirrors read are the ones held here: a discovery that runs
        // while the read waits may re-sort or drop mirrors, and a tree must
        // never be paired with another pill's mirror (by index). A mirror
        // drawn from memory has no pill to read yet.
        let read = side.mirrors.filter { !$0.provisional }
        guard !read.isEmpty else { return }
        let box = ElementBox(list: read.map(\.copy.element))
        // A pill whose picture is owed is read in full: the quick read keeps
        // its art as it was, and the picture was dropped for that again and
        // again. So is one whose last reading was a bad one. One that isn't
        // drawn (turned off, no room) is owed none.
        let before = read.map { !$0.dropped && ($0.look == nil || $0.tree?.hasStrayPart == true) ? nil : $0.tree }
        let trees = await Task.detached(priority: .userInitiated) { () -> [PillTree?] in
            zip(box.list, before).map { element, was in
                // The quick read (frame and texts) serves unless a full one is
                // asked for: a clock moving is no reason to read the tree.
                if !full, let was {
                    switch PillProbe.quick(was, of: element) {
                    case .same: return was
                    case .values(let values): return was.patched(with: values)
                    case .reread: break
                    }
                }
                return PillProbe.readTree(element)
            }
        }.value
        let readAt = Date()
        guard isActive, !exiting, !handingOver, trees.count == read.count else { return }
        var live: [(mirror: PillMirror, tree: PillTree)] = []
        for (mirror, tree) in zip(read, trees) {
            // Removed by a discovery meanwhile: nothing to bring up to date.
            guard side.mirrors.contains(where: { $0 === mirror }) else { continue }
            guard let tree else {
                mirror.misses += 1
                // macOS rebuilds a pill's element when its content changes
                // (a Sports pill, every couple of seconds before a game): the
                // fresh one is looked for at once, before three misses take
                // the mirror off the bar and the next discovery puts it back.
                if mirror.misses == 1 { side.needsDiscovery = true }
                if mirror.misses == 3 {
                    PelmetLog.log("livemirror: display \(side.id) pill \"\(mirror.key)\" unreadable — looking again")
                    side.needsDiscovery = true
                    mirror.container.isHidden = true
                    // `present(_, true)` returns early on a mirror it thinks is
                    // already shown, so hiding the layer without saying so here
                    // hides it for the rest of the pill's life. The reads come
                    // back whenever the agent does — a screen lock takes them
                    // away for a minute and gives them back (Gab, 2026-11-06).
                    mirror.shown = false
                }
                continue
            }
            mirror.misses = 0
            // macOS slides a pill's logos and numbers when they change, and
            // AX reports them half-way: numbers outside the pill, a width
            // jumping 68 → 178 pt and back. Such a read is not drawn; the
            // pill is read every tick until two reads agree.
            let wasMoving = mirror.settle.moving
            guard mirror.settle.read(tree.shape, now: readAt) else {
                if !wasMoving { PelmetLog.log("livemirror: display \(side.id) \"\(mirror.key)\" is moving — drawn once it stands still") }
                continue
            }
            mirror.tree = tree
            mirror.visual = tree.visual
            live.append((mirror, tree))
        }
        guard !live.isEmpty else { return }
        // A counting timer moves its text every pass; a paused one stops. The
        // slow refresh below leans on this: a pill whose text has gone quiet
        // is a picture, whatever AX still reports in it.
        for (mirror, tree) in live {
            let texts = tree.texts.map(\.value)
            if let was = mirror.tickTexts, was != texts {
                side.textMovedAt = Date()
                side.quietRefreshed = false
            }
            mirror.tickTexts = texts
        }
        // Wider than the cover starts: the pill lies left of it.
        if let leftmost = live.map(\.tree.frame.minX).min(), leftmost < side.coverMinX + 4, let picture = side.picture {
            let left = CoverStart.left(ofPill: leftmost, picture: picture.windowFrame.minX + ConcealGhostOverlay.capturePadding, menus: side.menusRight)
            if CoverStart.grows(from: side.coverMinX, to: left) {
                PelmetLog.log("livemirror: re-measure — pill left \(Int(leftmost)) is outside the cover \(Int(side.coverMinX))")
                buildCover(side, left: left, right: side.coverMaxX, why: "pill left of the cover")
            }
        }
        layoutMirrors(side)
        // A kept still of the same look stands in for a capture.
        for (mirror, tree) in live where mirror.look == nil && mirror.base.contents == nil && !mirror.dropped {
            guard let still = kept[keptKey(side, mirror)] else { continue }
            let age = Int(Date().timeIntervalSince(still.at))
            // A pill with a graphic area is not trusted past the refresh interval.
            if age < (tree.images.isEmpty ? 900 : Int(Self.graphicRefresh)), tree.look.change(from: still.look) == nil {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                mirror.base.contents = still.image
                mirror.base.contentsGravity = .resize
                CATransaction.commit()
                mirror.look = still.look
                mirror.snapTexts = still.texts
                PelmetLog.log("livemirror: still reused — \"\(mirror.key)\" is unchanged since \(age)s, no capture")
            }
        }
        var reasons: [String] = []
        var settling = false
        for (mirror, tree) in live {
            // A mirror with no room (dropped) is never drawn and never in a
            // still: waiting for its first still would take one capture per
            // tick for good.
            guard !mirror.dropped else { mirror.placeCandidate = nil; mirror.lookCandidate = nil; continue }
            let look = tree.look
            if let old = mirror.look, mirror.base.contents != nil {
                if let change = look.change(from: old) {
                    if let candidate = mirror.lookCandidate, candidate.look.change(from: look) == nil {
                        if Date().timeIntervalSince(candidate.since) >= (tree.hasStrayPart ? Self.straySettle : Self.lookSettle) { reasons.append(live.count > 1 ? "\(mirror.key) \(change)" : change) }
                        else { settling = true }
                    } else {
                        mirror.lookCandidate = (look, Date())
                        settling = true
                    }
                } else {
                    mirror.lookCandidate = nil
                }
            } else {
                // First still: the pill may still be sliding in (it returns
                // ~0.35 s after the assertion goes), so it must stand at one
                // place twice, 0.2 s apart; two seconds of moving is enough
                // waiting (a pill that animates for good).
                // One shown as it was waits longer, and holds up no other
                // pill's picture meanwhile.
                let place = tree.frame, now = Date(), owed = mirror.rough > 0
                let tag = live.count > 1 ? "\(mirror.key) " : ""
                if let c = mirror.placeCandidate {
                    if abs(c.frame.minX - place.minX) < 1.5, abs(c.frame.minY - place.minY) < 1.5 {
                        if now.timeIntervalSince(c.since) >= (mirror.rough > 0 ? Self.roughSettle(mirror.rough) : Self.firstSettle) { reasons.append("\(tag)first (\(why))") } else { settling = settling || !owed }
                    } else if mirror.rough == 0, now.timeIntervalSince(c.first) > 2 {
                        reasons.append("\(tag)first (\(why), still moving)")
                    } else {
                        mirror.placeCandidate = (place, now, c.first)
                        settling = settling || !owed
                    }
                } else {
                    mirror.placeCandidate = (place, now, now)
                    settling = settling || !owed
                }
            }
        }
        if reasons.isEmpty, !settling, !side.snapping, let text = textTrigger(side, live) { reasons.append(text) }
        // The bar's contents are dimmed on every display but the focused
        // one, and the still froze one or the other. Nothing else here sees
        // it: the pill keeps its width, its texts and its image children, so
        // without this the copy stays dim beside bright icons (or the other
        // way round) until the slow refresh below, up to five minutes.
        if reasons.isEmpty, !settling, !side.snapping, side.snapshots > 0,
           live.contains(where: { !$0.mirror.dropped && !$0.mirror.withheld }) {
            let active = Self.activeDisplayID() == side.id
            if active != side.activeAtSnapshot {
                reasons.append("display \(active ? "took" : "lost") the focus, the bar's dim went with it")
                scheduleDimRetake()
            }
        }
        let pictureOnly = live.contains { !$0.tree.images.isEmpty && $0.tree.texts.isEmpty && !$0.mirror.dropped }
        // A paused timer keeps its text, it just stops moving it: nothing
        // else here will ask for a still again (the control it wears while
        // paused holds its look still too), so five minutes is long enough
        // for a bad one to sit there. One short refresh after the text goes
        // quiet, then back to the slow one — a pill at rest need not be
        // filmed every 45 s for as long as it lasts.
        let quiet = !pictureOnly && !side.quietRefreshed
            && Date().timeIntervalSince(side.textMovedAt) >= Self.pictureOnlyRefresh
        let refreshAfter = pictureOnly || quiet ? Self.pictureOnlyRefresh : Self.graphicRefresh
        // One tried and dropped counts: art that never stands still would be
        // filmed on every pass.
        if reasons.isEmpty, !settling, !side.snapping,
           Date().timeIntervalSince(max(side.lastSnapshotAt, side.refreshTriedAt)) >= refreshAfter,
           live.contains(where: { !$0.tree.images.isEmpty && !$0.mirror.dropped && !$0.mirror.withheld }) {
            side.refreshTriedAt = Date()
            if quiet { side.quietRefreshed = true }
            reasons.append(pictureOnly
                ? "graphic refresh (\(Int(Self.pictureOnlyRefresh)) s, a picture with no text to change)"
                : quiet
                ? "graphic refresh (\(Int(Self.pictureOnlyRefresh)) s, the text stopped moving)"
                : "graphic refresh (\(Int(Self.graphicRefresh / 60)) min, no text or size change seen)")
        }
        // A pill whose card is open is not the pill the concealed bar shows:
        // macOS lights it and puts the card's control in it. A still taken
        // then is that look, frozen onto a bar at rest — and with a paused
        // timer nothing asks again, because its text and its control both
        // stand still. Hold the capture while the card is up, take it when
        // the card goes.
        // A pill still waiting for its first still is never held back: with
        // no still it is not drawn at all, and the cover paints it out.
        let awaitingFirst = live.contains { $0.mirror.base.contents == nil && !$0.mirror.dropped }
        if !settling, !side.snapping, !awaitingFirst, !reasons.isEmpty || side.owedStill != nil {
            let cardOpen = await Task.detached(priority: .userInitiated) { PillProbe.cardIsOpen() }.value
            if cardOpen {
                if !reasons.isEmpty, side.owedStill == nil {
                    let why = reasons.joined(separator: "; ")
                    side.owedStill = why
                    PelmetLog.log("livemirror: display \(side.id) snapshot held — a card is open, the pill is not at rest (\(why))")
                }
                reasons = []
            } else if let owed = side.owedStill {
                side.owedStill = nil
                reasons.append("the card closed (\(owed))")
            }
        }
        if !reasons.isEmpty, !settling, !side.snapping {
            side.snapping = true
            // The snapshot settles what is owed: nothing once a still is
            // taken at rest, this reason when a card came up during it.
            _ = await snapshot(side, live, reason: reasons.joined(separator: "; "))
            side.snapping = false
        }
        for (mirror, tree) in live {
            mirror.tree = tree
            drawTexts(mirror, bits: tree.texts.map { TextBit(value: $0.value, frame: $0.frame) }, side: side, why: why, readAt: readAt)
        }
        // A mirror with its first still is shown (it may have waited for it).
        layoutMirrors(side)
    }

    /// The pills' texts differ from the ones in the still: a reason to take
    /// a new still now, or nil (nothing changed, or the rate limit holds it
    /// back and a trailing snapshot is waiting). One limit per display, for
    /// every pill together.
    private func textTrigger(_ side: Side, _ live: [(mirror: PillMirror, tree: PillTree)]) -> String? {
        var parts: [String] = []
        for (mirror, tree) in live {
            guard let was = mirror.snapTexts else { continue }
            let now = tree.texts.map(\.value)
            guard now != was else { continue }
            let change = "\(was.joined(separator: " ")) → \(now.joined(separator: " "))"
            parts.append(live.count > 1 ? "\(mirror.key) \(change)" : change)
        }
        guard !parts.isEmpty else { return nil }
        let change = parts.joined(separator: ", ")
        let interval = Self.textSnapshotInterval
        if let last = textSnapAt[side.id], Date().timeIntervalSince(last) < interval {
            let wait = interval - Date().timeIntervalSince(last)
            if side.skippedWindow != last {
                side.skippedWindow = last
                PelmetLog.log("livemirror: snapshot skipped — rate limit (text \(change), next in \(Int(wait.rounded(.up)))s)")
            }
            if side.trailing == nil {
                side.trailing = Task { @MainActor [weak self, weak side] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard !Task.isCancelled, let self, let side else { return }
                    side.trailing = nil
                    await self.refreshSide(side, why: "trailing snapshot")
                }
            }
            return nil
        }
        textSnapAt[side.id] = Date()
        side.trailing?.cancel()
        side.trailing = nil
        return "text changed (\(change))"
    }

    /// The display macOS leaves undimmed: the one holding the frontmost app's
    /// front window. `NSScreen.main` is no use for this, it answers for our
    /// own key window and an agent has none (measured 2026-11-06: it never
    /// left the built-in while the focus crossed displays). Cached for a poll
    /// tick, so three sides asking cost one window list.
    nonisolated(unsafe) private static var activeDisplayAnswer: (id: CGDirectDisplayID?, at: Date) = (nil, .distantPast)
    /// A lone display is never dimmed, and a front app with no window
    /// (Finder with none open) says nothing: the last answer stands. Read
    /// as "no display is active", every switch to such an app and back
    /// retook the covers for a dim that had not changed, the hiding
    /// request back for 2 s each time (46 of a day's 48 retakes on one
    /// display, 2026-12-29).
    private static func activeDisplayID() -> CGDirectDisplayID? {
        if NSScreen.screens.count == 1, let only = NSScreen.screens.first?.directDisplayID { return only }
        if Date().timeIntervalSince(activeDisplayAnswer.at) < 0.2 { return activeDisplayAnswer.id }
        var found = activeDisplayAnswer.id
        // The list runs front to back, so the frontmost app's first layer-0
        // window is its front one. Its bounds are top-left, screens are not.
        if let front = NSWorkspace.shared.frontmostApplication,
           let list = ConcealGhostOverlay.onScreenWindows(maxAge: 0.2),
           let top = NSScreen.screens.first?.frame.maxY {
            for window in list where (window[kCGWindowLayer as String] as? Int) == 0 {
                guard (window[kCGWindowOwnerPID as String] as? pid_t) == front.processIdentifier,
                      let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                      let x = bounds["X"], let y = bounds["Y"],
                      let width = bounds["Width"], let height = bounds["Height"]
                else { continue }
                let rect = CGRect(x: x, y: y, width: width, height: height)
                var best: (id: CGDirectDisplayID, area: CGFloat)?
                for screen in NSScreen.screens {
                    guard let id = screen.directDisplayID else { continue }
                    let frame = screen.frame
                    let flipped = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
                    let overlap = rect.intersection(flipped)
                    let area = overlap.isNull ? 0 : overlap.width * overlap.height
                    if area > (best?.area ?? 0) { best = (id, area) }
                }
                found = best?.id
                break
            }
        }
        activeDisplayAnswer = (found, Date())
        return found
    }

    /// One still of all the pills on a display (their union, one capture, so
    /// two pills do not double the capture indicator), cropped per pill with
    /// that pill's texts blanked out.
    private func snapshot(_ side: Side, _ entries: [(mirror: PillMirror, tree: PillTree)], reason: String) async -> Bool {
        var shown = entries.filter { !$0.mirror.dropped }
        guard let first = shown.first else { return false }
        // The capture rect sits on whole points: a fractional edge (a pill at
        // y 7.5) makes ScreenCaptureKit widen the source to its pixel grid and
        // scale the content to fit, which compresses it ~3% sideways with a
        // black strip on the right, and the texts blanked by their AX frames
        // would be off by up to 5 pt (measured, 2026-10-28).
        let raw = shown.dropFirst().reduce(first.tree.visual) { $0.union($1.tree.visual) }
        let union = CGRect(x: floor(raw.minX), y: floor(raw.minY),
                           width: ceil(raw.maxX) - floor(raw.minX), height: ceil(raw.maxY) - floor(raw.minY))
        let started = Date()
        let excluded = await windowsToExclude(over: union, on: side)
        let filter = SCContentFilter(display: side.scDisplay, excludingWindows: excluded)
        let config = SCStreamConfiguration()
        let local = union.offsetBy(dx: -side.bounds.minX, dy: -side.bounds.minY)
        config.sourceRect = local
        config.width = max(2, Int((local.width * side.scale).rounded()))
        config.height = max(2, Int((local.height * side.scale).rounded()))
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = true
        config.ignoreShadowsDisplay = true
        let image: CGImage
        do { image = try await ScreenCaptures.still(filter, config) }
        catch {
            PelmetLog.log("livemirror: snapshot on display \(side.id) failed — \(error.localizedDescription)")
            return false
        }
        // Read again right after the capture: a pill that moved while it ran
        // (sliding in, the capture indicator) was caught half-way.
        let afterBox = ElementBox(list: shown.map(\.mirror.copy.element))
        let after = await Task.detached(priority: .userInitiated) { afterBox.list.map { PillProbe.readTree($0) } }.value
        // A pill that didn't stand still loses its own part of the picture,
        // not the others theirs: one starting up threw away every picture on
        // its display for 15 s (2026-12-24).
        var restless = Set<Int>()
        // Pills shown as they are for now, their picture still owed.
        var rough = Set<Int>()
        for (i, now) in after.enumerated() {
            guard let now else { continue }
            let mirror = shown[i].mirror
            let since = mirror.placeCandidate?.first ?? Date()
            let why: String
            switch StillCheck.of(shown[i].tree, now) {
            case .still(let tree):
                shown[i].tree = tree
                continue
            case .artChanged(let change):
                // Art that keeps changing would leave the pill out for as
                // long as it does, or have it filmed again and again after a
                // retake.
                if mirror.look == nil, mirror.rough == 0, Date().timeIntervalSince(since) > 2.5 {
                    PelmetLog.log("livemirror: display \(side.id) \"\(mirror.key)\" kept changing for 2.5 s (\(change)) — shown as it is for now")
                    rough.insert(i)
                    continue
                }
                why = change
            case .moved(let change): why = change
            }
            PelmetLog.log("livemirror: snapshot dropped — \"\(mirror.key)\" moved during the capture (\(why)), again once it stands still")
            mirror.placeCandidate = (now.frame, Date(), since)
            mirror.lookCandidate = nil
            if mirror.rough > 0 { mirror.rough += 1 }
            restless.insert(i)
        }
        if restless.count == shown.count { return false }
        // AX has a pill at its new place at once while the screen slides it
        // there. For ~2.5 s after the pills come back at a relaunch macOS
        // rebuilds them, and a still taken in a slide passed every AX check
        // with its numbers half-way: blanked where AX had them, they stayed
        // in the still beside the live ones ("103 103 99", Gab, 2026-11-18).
        // A second capture must show the same pixels, texts left out (a
        // timer ticking is no slide).
        try? await Task.sleep(for: .milliseconds(120))
        if let again = try? await ScreenCaptures.still(filter, config) {
            let scale = side.scale
            // Logos and glyphs are left out too: Now Playing's waveform
            // moves for as long as it plays (#164). A slide still shows,
            // as the pill's black between and around them moving.
            // So is all of a pill whose part of the picture isn't used.
            let holes = shown.indices.flatMap { i in
                let tree = shown[i].tree
                return restless.contains(i) || rough.contains(i) ? [tree.visual] : (tree.texts + tree.images).map(\.frame)
            }.map { frame in
                CGRect(x: (frame.minX - union.minX) * scale, y: (frame.minY - union.minY) * scale,
                       width: frame.width * scale, height: frame.height * scale).insetBy(dx: -3, dy: -3)
            }
            let changed = Self.changedPixels(image, again, outside: holes)
            if changed > Self.slidePixels {
                let since = side.screenMovingSince ?? Date()
                if Date().timeIntervalSince(since) < 2.5 {
                    if side.screenMovingSince == nil {
                        PelmetLog.log("livemirror: snapshot dropped — the pills are still moving on screen (\(changed) pixels changed in 120ms), again once they stand still")
                    }
                    side.screenMovingSince = since
                    for (mirror, tree) in shown {
                        mirror.placeCandidate = (tree.frame, Date(), mirror.placeCandidate?.first ?? Date())
                        mirror.lookCandidate = nil
                    }
                    return false
                }
                PelmetLog.log("livemirror: the pills kept moving on screen for 2.5 s (\(changed) pixels) — taken as they are")
            } else if let since = side.screenMovingSince {
                PelmetLog.log("livemirror: the pills stood still on screen after \(Int(Date().timeIntervalSince(since) * 1000))ms")
            }
        }
        // A card that opened while the capture ran lit the pill and put its
        // own control in it (Sports showed a "^"). AX keeps the pill's look
        // as it was, and the pill's Expanded image covers the whole capsule,
        // so neither check above sees it, and the hold before the capture
        // came too early: a click on the mirror presses the pill ~0.1 s
        // before its card shows. That still went into the kept stills and
        // came back on every return from a reveal until the 45 s refresh
        // (Gab, 2026-12-05). Ask again now: a pill with a still keeps it, one
        // with none takes this one for now, and the still is owed either way.
        let cardOpen = await Task.detached(priority: .userInitiated) { PillProbe.cardIsOpen() }.value
        if cardOpen {
            side.owedStill = reason
            if shown.allSatisfy({ $0.mirror.base.contents != nil }) {
                PelmetLog.log("livemirror: snapshot dropped — a card opened during the capture, again when it closes (\(reason))")
                return false
            }
            PelmetLog.log("livemirror: a card opened during the capture — pills with no still take it for now, again when it closes (\(reason))")
        } else {
            // Whatever it was taken for, the still is fresh: nothing is owed.
            side.owedStill = nil
        }
        side.screenMovingSince = nil
        side.snapshots += 1
        side.lastSnapshotAt = Date()
        side.activeAtSnapshot = Self.activeDisplayID() == side.id
        let scale = side.scale
        textSnapAt[side.id] = Date()
        for (i, (mirror, tree)) in shown.enumerated() where !restless.contains(i) {
            let v = tree.visual
            let pixels = CGRect(x: (v.minX - union.minX) * scale, y: (v.minY - union.minY) * scale,
                                width: v.width * scale, height: v.height * scale).integral
            if cardOpen, mirror.base.contents != nil { continue }
            guard let crop = image.cropping(to: pixels) else { continue }
            let rects = tree.texts.map { node in
                CGRect(x: (node.frame.minX - union.minX) * scale - pixels.minX, y: (node.frame.minY - union.minY) * scale - pixels.minY,
                       width: node.frame.width * scale, height: node.frame.height * scale)
            }
            let capsule = CGRect(x: (tree.frame.minX - union.minX) * scale - pixels.minX, y: (tree.frame.minY - union.minY) * scale - pixels.minY,
                                 width: tree.frame.width * scale, height: tree.frame.height * scale)
            let blanked = Self.cut(Self.blanked(crop, rects: rects), toCapsule: capsule)
            let had = mirror.base.contents
            CATransaction.begin(); CATransaction.setDisableActions(true)
            mirror.base.contents = blanked
            mirror.base.contentsGravity = .resize
            // A still replacing one that is on screen dissolves into it.
            if let had, mirror.shown {
                let fade = CABasicAnimation(keyPath: "contents")
                fade.fromValue = had
                fade.toValue = blanked
                fade.duration = 0.18
                mirror.base.add(fade, forKey: "pelmetStill")
            }
            CATransaction.commit()
            let texts = tree.texts.map(\.value)
            // With no look, the next pass asks for a first picture again.
            mirror.look = rough.contains(i) ? nil : tree.look
            mirror.rough = rough.contains(i) ? 1 : 0
            mirror.snapTexts = texts
            mirror.lookCandidate = nil
            mirror.placeCandidate = nil
            // An open card's look is never kept: a return from a reveal would bring it back.
            if !cardOpen, !rough.contains(i) { kept[keptKey(side, mirror)] = KeptStill(look: tree.look, image: blanked, at: Date(), texts: texts) }
        }
        PelmetLog.log("livemirror: snapshot #\(side.snapshots) — \(reason) [display \(side.id), \(image.width)×\(image.height)px, \(Int(-started.timeIntervalSinceNow * 1000))ms, \(excluded.count) window(s) left out, \(shown.count - restless.count) pill(s)]")
        // The capture indicator is lit already: the icons' picture is renewed with it.
        scheduleIcons(side)
        return true
    }

    /// The still with everything outside the pill's capsule (`rect`, pixels,
    /// top-left origin, fully round ends) made clear. The still is cut to the
    /// pill's visual, hit area included, which reaches 1–1.5 pt past the
    /// capsule: those edges and the four corners held the backdrop where the
    /// real pill stands, and the copy stands somewhere else, a box around the
    /// pill on any wallpaper that isn't flat (#120). The capsule's ink is the
    /// pill's AX frame, radius half its height (measured, 2026-10-31).
    nonisolated private static func cut(_ image: CGImage, toCapsule rect: CGRect) -> CGImage {
        let width = image.width, height = image.height
        guard rect.width > 4, rect.height > 4, let space = image.colorSpace,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return image }
        let flipped = CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
        let radius = min(rect.width, rect.height) / 2
        context.addPath(CGPath(roundedRect: flipped, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    /// The still with each rect (pixels, top-left origin) painted over from
    /// the bar above and below it, column by column.
    /// Pixels changed between two captures of one rect beyond this: a slide.
    /// A logo moving 2 pt changes ~80 at 2x.
    static let slidePixels = 24

    /// How many pixels differ (a channel by more than 40) between two
    /// captures of the same rect, the `holes` (image pixels, top-left
    /// origin) left out.
    nonisolated private static func changedPixels(_ a: CGImage, _ b: CGImage, outside holes: [CGRect]) -> Int {
        guard a.width == b.width, a.height == b.height else { return Int.max }
        let width = a.width, height = a.height, rowBytes = width * 4
        func bytes(_ image: CGImage) -> [UInt8]? {
            var data = [UInt8](repeating: 0, count: rowBytes * height)
            let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drawn ? data : nil
        }
        guard let pa = bytes(a), let pb = bytes(b) else { return 0 }
        var changed = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = y * rowBytes + x * 4
                guard abs(Int(pa[i]) - Int(pb[i])) > 40 || abs(Int(pa[i + 1]) - Int(pb[i + 1])) > 40 || abs(Int(pa[i + 2]) - Int(pb[i + 2])) > 40 else { continue }
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if !holes.contains(where: { $0.contains(point) }) { changed += 1 }
            }
        }
        return changed
    }

    nonisolated private static func blanked(_ image: CGImage, rects: [CGRect]) -> CGImage {
        let width = image.width, height = image.height
        guard let space = image.colorSpace,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = context.data
        else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let rowBytes = context.bytesPerRow
        let pixels = data.bindMemory(to: UInt8.self, capacity: rowBytes * height)
        for rect in rects {
            let x0 = max(0, Int(rect.minX.rounded(.down)) - 1), x1 = min(width, Int(rect.maxX.rounded(.up)) + 1)
            let y0 = max(0, Int(rect.minY.rounded(.down)) - 1), y1 = min(height, Int(rect.maxY.rounded(.up)) + 1)
            let top = max(0, y0 - 2), bottom = min(height - 1, y1 + 1)
            guard x1 > x0, y1 > y0 else { continue }
            for x in x0..<x1 {
                for y in y0..<y1 {
                    let t = y1 > y0 ? Double(y - y0) / Double(max(1, y1 - y0 - 1)) : 0
                    for c in 0..<4 {
                        let a = Double(pixels[top * rowBytes + x * 4 + c]), b = Double(pixels[bottom * rowBytes + x * 4 + c])
                        pixels[y * rowBytes + x * 4 + c] = UInt8(max(0, min(255, a + (b - a) * t)))
                    }
                }
            }
        }
        return context.makeImage() ?? image
    }

    /// One pill's texts, drawn by Dimble at their AX frames. A value that
    /// names a team ("Senators 1") shows its last word when the frame is
    /// the width of that alone. `readAt` is when the pill was read.
    private func drawTexts(_ mirror: PillMirror, bits all: [TextBit], side: Side, why: String, readAt: Date = Date(), bridge: Bool = false) {
        guard let visual = mirror.visual else { return }
        // A text outside the pill was caught sliding: never drawn there.
        let nodes = all.filter { $0.frame.midX >= visual.minX - 1 && $0.frame.midX <= visual.maxX + 1 }
        let values = nodes.map(\.value)
        if !bridge { noteClock(mirror, new: values, at: readAt) }
        // Drawn like this already.
        if nodes == mirror.bits, nodes.count == mirror.textLayers.count, visual == mirror.textsVisual {
            if !bridge { mirror.lastRead = readAt }
            return
        }
        mirror.textsVisual = visual
        CATransaction.begin(); CATransaction.setDisableActions(true)
        while mirror.textLayers.count > nodes.count { mirror.textLayers.removeLast().removeFromSuperlayer() }
        while mirror.textLayers.count < nodes.count {
            let layer = CATextLayer()
            layer.alignmentMode = .center
            layer.truncationMode = .none
            layer.isWrapped = false
            layer.contentsScale = side.scale
            layer.foregroundColor = NSColor.white.cgColor
            mirror.container.addSublayer(layer)
            mirror.textLayers.append(layer)
        }
        var shown: [String] = []
        for (node, layer) in zip(nodes, mirror.textLayers) {
            let size = max(6, node.frame.height / 1.15)
            let font = Self.font(size: size, forDigits: node.value.contains { $0.isNumber } && !node.value.contains(":"))
            let text = Self.displayText(node.value, width: node.frame.width, font: font)
            shown.append(text)
            layer.font = font
            layer.fontSize = size
            layer.string = text
            let lineHeight = ceil(font.ascender - font.descender)
            let relX = node.frame.minX - visual.minX
            let relY = node.frame.midY - visual.minY
            layer.frame = CGRect(x: relX - 6, y: visual.height - relY - lineHeight / 2 + 0.5, width: node.frame.width + 12, height: lineHeight)
        }
        CATransaction.commit()
        mirror.bits = nodes
        mirror.values = values
        if !bridge { mirror.lastRead = readAt }
        if shown != mirror.texts {
            if !mirror.texts.isEmpty {
                if Date().timeIntervalSince(mirror.textLoggedAt) >= 10 {
                    let more = mirror.textHeld > 0 ? ", \(mirror.textHeld) change(s) not logged before" : ""
                    PelmetLog.log("livemirror: display \(side.id) \"\(mirror.key)\" text \(mirror.texts) → \(shown) (seen by \(why)\(more))")
                    mirror.textLoggedAt = Date(); mirror.textHeld = 0
                } else { mirror.textHeld += 1 }
            }
            mirror.texts = shown
            mirror.textChangedAt = Date()
        }
    }

    nonisolated private static func font(size: CGFloat, forDigits: Bool) -> NSFont {
        if forDigits {
            let base = NSFont.systemFont(ofSize: size, weight: .bold)
            let condensed = base.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.width: -0.35]])
            return NSFont(descriptor: condensed, size: size) ?? base
        }
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
    }

    /// A flat copy of a mirror as it stands, texts and all, for a cover on
    /// its way out to hold while the mirror moves to the next one.
    private static func still(of layer: CALayer, scale: CGFloat) -> CALayer? {
        let size = layer.bounds.size
        guard size.width > 0, size.height > 0,
              let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        guard let image = ctx.makeImage() else { return nil }
        let copy = CALayer()
        copy.contents = image
        copy.contentsScale = scale
        copy.frame = layer.frame
        return copy
    }

    nonisolated private static func displayText(_ value: String, width: CGFloat, font: NSFont) -> String {
        PillText.shown(value, slot: width) { ($0 as NSString).size(withAttributes: [.font: font]).width }
    }

    /// The mirrors in the cover, right to left from the « (from the icons
    /// out on their own beside it) in the order macOS shows the pills (the
    /// rightmost nearest the «), with macOS's own gap between pills
    /// (measured from their AX frames). When they do not all fit, the most
    /// recently started ones stay; one that can't be whole isn't drawn.
    /// `shift`: the time and curve of a cover's end on the move, for the
    /// mirrors it displaces to keep beside it. A time of 0 puts them in
    /// place at once: a reveal or its hide with no slide chosen ends the
    /// cover at once, and a pill sliding 0.22 s after it went missing past
    /// the cover's new end, then slid in from behind the « (Instant, filmed
    /// 2026-11-20).
    /// `hold`: how long that move takes; the copy of the icons out on their
    /// own stays up for it (the cover still hides the real ones until then).
    private func layoutMirrors(_ side: Side, shift: (duration: CFTimeInterval, curve: CAMediaTimingFunction)? = nil, hold: CFTimeInterval = 0) {
        guard let overlay = side.cover?.members.first else { return }
        let window = overlay.windowFrame
        let placed = side.mirrors.filter { $0.visual != nil && $0.misses < 3 && !$0.hidden && !$0.withheld }
        var gaps: [CGFloat] = []
        for (a, b) in zip(placed, placed.dropFirst()) {
            let g = b.visual!.minX - a.visual!.maxX
            if g > 0, g < 60 { gaps.append(g) }
        }
        let gap = gaps.isEmpty ? Self.pillGap : gaps.sorted()[gaps.count / 2]
        var right = min(side.coverMaxX, side.predictedRight ?? .greatestFiniteMagnitude)
        // A closed gap: the slid icons at the cover's end, where the cover
        // reaches past them, and the pills (and the icons out on their own)
        // left of them as macOS puts those left of the Hidden icons.
        let closed = gapApplies(side).flatMap { side.coverMaxX >= $0.plan.run.upperBound - 1.5 ? $0 : nil }
        if let closed { right = min(right, closed.plan.start - 1) }
        var besideIcon = false
        if let alone = side.alone {
            // Beside the « only: a cover ended at the Hidden icons (a hover
            // under live mode) no longer reaches it.
            let beside = !isOut(side)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if !side.aloneAttached {
                alone.removeFromSuperlayer()
                overlay.addLayer(alone)
                side.aloneAttached = true
            }
            if !beside, hold > 0, !alone.isHidden {
                side.aloneHeldUntil = Date().addingTimeInterval(hold)
                DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self, weak side, weak alone] in
                    guard let self, let side, let alone, side.alone === alone, self.isOut(side),
                          side.aloneHeldUntil.map({ Date() >= $0.addingTimeInterval(-0.02) }) ?? true else { return }
                    side.aloneHeldUntil = nil
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    alone.isHidden = true
                    CATransaction.commit()
                }
            }
            if beside { side.aloneHeldUntil = nil }
            // Held: left where it stands until the cover's end has arrived.
            if beside || !(side.aloneHeldUntil.map { Date() < $0 } ?? false) {
                alone.isHidden = !beside
                alone.frame = CGRect(x: right - alone.bounds.width - window.minX, y: 0, width: alone.bounds.width, height: window.height)
            }
            shadeAlone(side, at: alone.frame.minX + window.minX)
            CATransaction.commit()
            if beside { right -= alone.bounds.width }
            besideIcon = beside
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let attached = side.gapAttached, attached !== closed?.layer {
            attached.removeFromSuperlayer()
            side.gapAttached = nil
        }
        if let closed {
            if side.gapAttached == nil {
                closed.layer.removeFromSuperlayer()
                overlay.addLayer(closed.layer)
                side.gapAttached = closed.layer
            }
            closed.layer.frame = CGRect(x: closed.plan.start - window.minX, y: 0, width: closed.plan.run.upperBound - closed.plan.start, height: window.height)
            closed.layer.isHidden = side.gapHeldUntil.map { Date() < $0 } ?? false
        }
        CATransaction.commit()
        // An icon next to the last pill keeps the gap pills keep from each other.
        right -= besideIcon ? gap : Self.gap
        // The pill nearest the cover's end, standing just before that end on
        // the real bar, is drawn where macOS draws it. A hover that ends the
        // cover at macOS's « put it 3 pt off that tight-framed «, where
        // macOS keeps 15 (2026-11-20). (Not beside slid icons: the real pill
        // stands left of the stray too.)
        if !besideIcon, closed == nil, let lead = placed.last?.visual, lead.maxX <= side.coverMaxX, lead.maxX > right - 30 {
            right = lead.maxX
        }
        let margin: CGFloat = 4
        let left = side.coverMinX + margin
        let kept = PillFit.keep(placed.map { .init(width: $0.visual!.width, since: $0.firstSeen) }, gap: gap, room: right - side.coverMinX, margin: margin)
        let fit = kept.map { placed[$0] }
        let dropped = placed.indices.filter { !kept.contains($0) }.map { placed[$0] }
        let note = dropped.map(\.key).sorted().joined(separator: ", ")
        if note != side.droppedNote {
            side.droppedNote = note
            if !note.isEmpty { PelmetLog.log("livemirror: display \(side.id) no room for every mirror (\(Int(right - left))pt) — dropped [\(note)], kept [\(fit.map(\.key).joined(separator: ", "))]") }
        }
        var x = right
        CATransaction.begin(); CATransaction.setDisableActions(true)
        // Turned off: never placed, so `dropped` is set here rather than by
        // the loop below, and whatever was on screen goes.
        for mirror in side.mirrors where mirror.hidden {
            mirror.dropped = true
            mirror.global = nil
            if !(handingOver || mirrorsLeaving) { present(mirror, false) }
        }
        for mirror in side.mirrors where mirror.withheld {
            mirror.dropped = false
            guard !(handingOver || mirrorsLeaving) else { continue }
            // Hidden goes back under a new cover: the pill leaves on it.
            if mirror.shown, !mirror.attached, let global = mirror.global {
                mirror.container.removeFromSuperlayer()
                mirror.container.frame = CGRect(x: global.minX - window.minX, y: global.minY - window.minY, width: global.width, height: global.height)
                overlay.addLayer(mirror.container)
                mirror.attached = true
            }
            mirror.global = nil
            present(mirror, false)
        }
        for mirror in placed.reversed() {
            guard let visual = mirror.visual else { continue }
            let wasDropped = mirror.dropped
            mirror.dropped = !fit.contains { $0 === mirror }
            // The clock loop ends when no timed pill is drawn.
            if wasDropped, !mirror.dropped, mirror.clock.next != nil { ensureClockLoop() }
            let leaving = handingOver || mirrorsLeaving
            guard !mirror.dropped else {
                mirror.global = nil
                if !leaving { present(mirror, false) }
                continue
            }
            x -= visual.width
            let cg = cocoa(visual)
            let global = NSRect(x: x, y: cg.minY, width: visual.width, height: visual.height)
            let was = mirror.global
            mirror.global = global
            mirror.container.frame = CGRect(x: global.minX - window.minX, y: global.minY - window.minY, width: visual.width, height: visual.height)
            mirror.base.frame = mirror.container.bounds
            if !mirror.attached {
                mirror.container.removeFromSuperlayer()
                overlay.addLayer(mirror.container)
                mirror.attached = true
            }
            // A mirror that moves on screen (the « shifted, a pill came or
            // went) slides to its place instead of jumping.
            if let was, mirror.shown, !leaving, (shift?.duration ?? 1) > 0,
               abs(was.minX - global.minX) > 0.5, abs(was.minX - global.minX) < 400 {
                let slide = CABasicAnimation(keyPath: "position.x")
                slide.isAdditive = true
                slide.fromValue = was.minX - global.minX
                slide.toValue = 0
                slide.duration = shift?.duration ?? 0.22
                slide.timingFunction = shift?.curve ?? Self.enterCurve
                mirror.container.add(slide, forKey: "pelmetShift")
            }
            if !leaving { present(mirror, !missionControlUp && mirror.base.contents != nil) }
            x -= gap
        }
        CATransaction.commit()
        let placedNote = placed.filter { !$0.dropped }.compactMap { m in m.global.map { "\(m.key) \(Int($0.minX))..\(Int($0.maxX))" } }.joined(separator: ", ")
        if placedNote != side.placedNote {
            side.placedNote = placedNote
            PelmetLog.log("livemirror: display \(side.id) mirrors [\(placedNote)] in the cover \(Int(side.coverMinX))..\(Int(side.coverMaxX)), gap \(Int(gap))pt")
        }
    }

    // MARK: Watching the pills

    /// Finds the pills on a display and keeps the mirrors to them: a mirror
    /// per pill, a new one when an activity starts, gone after two passes
    /// that do not find it. The net is read every 2 s.
    private func discoverPills(_ side: Side) async {
        side.needsDiscovery = false
        side.lookedAt = Date()
        let bounds = side.bounds
        let heldBox = ElementBox(list: side.mirrors.map(\.copy.element))
        let found = await Task.detached(priority: .userInitiated) { PillProbe.pills(in: bounds, held: heldBox.list) }.value
        // A pill already mirrored is counted by its name: its tree is not read
        // again every pass. One not seen before is read, and counts when it
        // shows a text or a logo (a copy with neither is no pill to mirror).
        let known = Set(side.mirrors.filter { !$0.provisional }.map { $0.copy.name })
        let unknown = found.filter { !known.contains($0.name) }
        let box = ElementBox(list: unknown.map(\.element))
        let trees = await Task.detached(priority: .userInitiated) { () -> [PillTree?] in box.list.map { PillProbe.readTree($0) } }.value
        let seenBefore = found.filter { known.contains($0.name) }
        // A text only tells pills of one name apart, and reading it is slow
        // while the pill moves (2 s with three displays, 2026-12-24): the
        // last tree has it, or the name is enough.
        let inHand = side.mirrors.filter { !$0.provisional }
        var usable = seenBefore.map { copy in
            var copy = copy
            copy.text = inHand.first { CFEqual($0.copy.element, copy.element) }?.tree?.text ?? ""
            return copy
        }
        let shared = usable.indices.filter { i in
            usable[i].text.isEmpty && !inHand.contains { CFEqual($0.copy.element, usable[i].element) }
                && (found.filter { $0.name == usable[i].name }.count > 1 || inHand.filter { $0.copy.name == usable[i].name }.count > 1)
        }
        if !shared.isEmpty {
            let box = ElementBox(list: shared.map { usable[$0].element })
            let texts = await Task.detached(priority: .userInitiated) { box.list.map { PillProbe.text(of: $0) } }.value
            for (i, text) in zip(shared, texts) { usable[i].text = text }
        }
        for (copy, tree) in zip(unknown, trees) {
            guard let tree, !tree.texts.isEmpty || !tree.images.isEmpty else { continue }
            var copy = copy
            copy.text = tree.text
            usable.append(copy)
        }
        usable.sort { $0.frame.minX < $1.frame.minX }
        let before = side.mirrors.map(\.key)
        // Each pill to its own mirror (`PillMatch`): two games of one app
        // share a name and an identifier, and bar order alone gave one
        // game's pill to the other's mirror whenever a read missed one.
        let held = side.mirrors
        let matches = PillMatch.assign(
            usable.map { copy in
                PillMatch.Found(name: copy.name, text: copy.text, midX: copy.frame.midX,
                                same: held.firstIndex { !$0.provisional && CFEqual($0.copy.element, copy.element) })
            },
            to: held.map { PillMatch.Held(name: $0.copy.name, text: $0.copy.text, midX: $0.copy.frame.midX) })
        let rank = PillKeys.keys(for: usable.map(\.name))
        var keys = Set(held.map(\.key))
        var seen = Set<String>()
        var offRank: [String] = []
        for (i, (copy, match)) in zip(usable, matches).enumerated() {
            guard let match else {
                let key = PillMatch.newKey(copy.name, taken: keys)
                keys.insert(key); seen.insert(key)
                side.mirrors.append(PillMirror(key: key, copy: copy))
                continue
            }
            let mirror = held[match]
            seen.insert(mirror.key)
            if mirror.key != rank[i] { offRank.append("pill \(i + 1) of \(usable.count) (\"\(copy.text)\") stays \"\(mirror.key)\", not \"\(rank[i])\"") }
            let last = mirror.copy.text
            mirror.copy = copy
            if copy.text.isEmpty { mirror.copy.text = last }
            mirror.absent = 0
            if mirror.provisional {
                mirror.provisional = false
                mirror.tree = nil
                PelmetLog.log("livemirror: display \(side.id) pill \"\(mirror.key)\" is back — its mirror, drawn from memory, takes it over")
            }
        }
        let note = offRank.joined(separator: "; ")
        if note != side.offRankNote {
            side.offRankNote = note
            if !note.isEmpty { PelmetLog.log("livemirror: display \(side.id) off bar order — \(note)") }
        }
        for mirror in side.mirrors where !seen.contains(mirror.key) && !mirror.provisional { mirror.absent += 1 }
        let gone = side.mirrors.filter { $0.absent >= 2 }
        for mirror in gone { retire(mirror) }
        side.mirrors.removeAll { $0.absent >= 2 }
        // A read that missed a pill leaves its mirror at the old place, and
        // the others may have slid past it meanwhile: sorting then swapped
        // two mirrors for one read and back on the next (2026-11-18). The
        // order changes only on a read that saw every pill.
        if !side.mirrors.contains(where: { $0.absent > 0 }) {
            side.mirrors.sort { $0.copy.frame.minX < $1.copy.frame.minX }
        }
        applyHiddenActivities()
        let after = side.mirrors.map(\.key)
        if before != after {
            PelmetLog.log("livemirror: pills [\(before.joined(separator: ", "))] → [\(after.joined(separator: ", "))] (display \(side.id))")
            side.droppedNote = ""
            layoutMirrors(side)
        }
    }

    /// Settings' list of pills not to draw, applied to every display's
    /// mirrors, and the names Settings lists back (bar order, leftmost
    /// first). Called whenever the mirrors change and whenever the setting
    /// does, so one turned off goes within a tick.
    private func applyHiddenActivities() {
        seedDefaults()
        let off = appState?.settings.hiddenLiveActivities ?? []
        appliedHidden = off
        appliedSetting = appState?.settings.showLiveActivities
        // A card hold runs whatever the setting, with the pills as they are.
        let settingOn = card != nil || appState?.settings.showLiveActivities ?? false
        var names: [String] = []
        for side in sides {
            for mirror in side.mirrors {
                // macOS's own pill has settings of its own (`withholdSystemPill`)
                // and stays out of the list Settings offers.
                guard !mirror.copy.system else { continue }
                mirror.hidden = card?.identifier != mirror.copy.identifier
                    && LiveActivities.pillIsOff(mirror.copy.identifier, name: mirror.copy.name, turnedOff: off, settingOn: settingOn)
                if !names.contains(mirror.copy.name) { names.append(mirror.copy.name) }
                // A pill with no description goes by its identifier (`collect`).
                if mirror.copy.identifier == ExtrasManager.nowPlayingPillIdentifier, mirror.copy.name != mirror.copy.identifier {
                    appState?.nowPlayingPillNamed(mirror.copy.name)
                }
            }
        }
        withholdSystemPill()
        appState?.liveActivityNamesChanged(names)
        noteSystemPill(sides.contains { side in
            side.mirrors.contains { $0.copy.system && $0.misses < 3 }
        })
    }

    /// A setting changed, or the camera or mic went on or off.
    func applyCapturePill() {
        let source = appState?.captureSource
        guard let settings = appState?.settings else { return }
        let camera = settings.capturePill(.camera), mic = settings.capturePill(.mic)
        let now = [camera.off, camera.waits, mic.off, mic.waits]
        guard (source, now) != appliedCapturePill else { return }
        appliedCapturePill = (source, now)
        captureEnd?.cancel()
        // Still up well after the camera and mic went off, the pill is for
        // something else (a shared screen), and that one always shows.
        captureEnd = source != nil ? nil : Task { [weak self] in
            try? await Task.sleep(for: AppTiming.capturePillLinger)
            guard let self, !Task.isCancelled else { return }
            let left = sides.flatMap(\.mirrors).filter { $0.copy.system && $0.source != nil }
            guard !left.isEmpty else { return }
            for mirror in left { mirror.source = nil }
            PelmetLog.log("livemirror: macOS's own pill is up with the camera and mic off — it shows")
            withholdSystemPill()
            if isActive { for side in sides { layoutMirrors(side) } }
        }
        let pill = source.map(settings.capturePill) ?? (off: false, waits: false)
        PelmetLog.log("livemirror: macOS's own pill (\(source.map { "\($0)" } ?? "nothing on")) \(pill.off ? "is turned off" : pill.waits ? "stays out until a reveal" : "shows")")
        withholdSystemPill()
        if isActive { for side in sides { layoutMirrors(side) } }
        appState?.systemPillSettingChanged()
    }

    /// macOS's camera and mic pill by its own settings (#232), the camera's
    /// while it's on. Turned off, it is never drawn. "Show while revealed"
    /// has it out with the Hidden icons, on the bars they are out on, and
    /// always on one that shows every icon. The real one stays under the
    /// cover either way, as live mode holds it for as long as the pill is
    /// there (`PillsOffStandDown`). macOS's dot for the mic is above every
    /// cover.
    private func withholdSystemPill() {
        guard let appState else { return }
        let source = appState.captureSource
        for side in sides {
            for mirror in side.mirrors where mirror.copy.system {
                mirror.source = source ?? mirror.source
                let pill = mirror.source.map(appState.settings.capturePill) ?? (off: false, waits: false)
                mirror.hidden = pill.off
                mirror.withheld = pill.waits && !side.showsAll && (!isOut(side) || comingOut.contains(side.id))
            }
        }
    }

    /// An off-by-default pill showing for the first time is turned off in
    /// Settings, once (`LiveActivityDefaults`): from then on the switch is
    /// the user's. Its name is macOS's, so whatever the language.
    private func seedDefaults() {
        guard let appState else { return }
        let seen = sides.flatMap(\.mirrors).map { (identifier: $0.copy.identifier, name: $0.copy.name) }
        let new = LiveActivityDefaults.toTurnOff(seen: seen, seeded: appState.settings.seededLiveActivityDefaults)
        guard !new.isEmpty else { return }
        for pill in new {
            appState.settings.hiddenLiveActivities.insert(pill.name)
            appState.settings.seededLiveActivityDefaults.insert(pill.identifier)
        }
        PelmetLog.log("livemirror: off by default, turned off once [\(new.map(\.name).joined(separator: ", "))]")
        appState.settingsChanged()
    }

    /// Every pill live mode has here is one Settings turned off. Not
    /// filtered on `dropped`: the layout drops every turned-off mirror too,
    /// and one dropped for room alone is still a pill wanted.
    private func everyPillOff() -> Bool {
        PillsOffStandDown.everyPillOff(pillsUp.map { (off: $0.hidden, system: $0.copy.system) })
    }

    /// The pills live mode has here, settled ones only.
    private var pillsUp: [PillMirror] { sides.flatMap(\.mirrors).filter { !$0.provisional && $0.misses < 3 } }

    private func unreadRoom() {
        roomUnread = true
        roomReadAt = .distantPast
        roomReadWait = 1
    }

    /// Live mode may leave for want of room: not while Hidden or the card is
    /// out, nor with a reveal waiting for the start to settle (`exit` would
    /// drop it). The room is read again after.
    private var mayLeaveForRoom: Bool {
        isActive && !exiting && !handingOver && card == nil && hiddenOut == nil && pendingReveal == nil
    }

    /// Live mode lets the hidden icons and every pill back onto the bar. On
    /// a notched Mac two pills can be one too many: macOS then puts Dimble's
    /// own icon behind its «, where the cover doesn't reach, and the « and a
    /// cut-off pill stood in the bar for up to two minutes (#211). The bar
    /// goes back to its hidden icons instead, with no pill, until there is
    /// room (`NoRoomHold`).
    ///
    /// True when the caller stops: live mode left, or a retake or a reveal
    /// took the bar while it was read.
    private func leaveIfNoRoom() async -> Bool {
        guard let appState, mayLeaveForRoom else { return false }
        let run = changes
        roomUnread = false
        var room = await appState.notchRoom()
        if changes == run, case .none = room {
            // A reflow parks it there for a moment (`checkChevronTrap`).
            try? await Task.sleep(for: .milliseconds(500))
            if changes == run { room = await appState.notchRoom() }
        }
        guard changes == run else {
            roomUnread = true
            return true
        }
        switch room {
        case .unread:
            roomUnread = true
            roomReadAt = Date().addingTimeInterval(roomReadWait)
            roomReadWait = min(30, roomReadWait * 2)
            return false
        case .enough:
            noRoom = nil
            noRoomStrikes = 0
            return false
        case .none(let toggle, let display):
            guard mayLeaveForRoom else {
                roomUnread = true
                return false
            }
            noRoomStrikes += 1
            noRoom = (NoRoomHold(count: activityCount, strike: noRoomStrikes, now: Date()), display)
            PelmetLog.log("livemirror: no room — Dimble's icon is behind macOS's « at \(Int(toggle.minX))..\(Int(toggle.maxX)) on display \(display), \(activityCount) activities, \(pillsUp.count) pill(s) up")
            await exit("no room for the pills beside Dimble's icon")
            return true
        }
    }

    /// Live mode leaves and stays down for the activities running now: a
    /// cover with no pill on it holds the bar for nothing.
    private func standDownForPillsOff() {
        let seen = Set(pillsUp.map(\.copy.name))
        pillsOff = PillsOffStandDown(count: activityCount, seen: seen, pills: pillsUp.count)
        allOffClock.reset()
        PelmetLog.log("livemirror: every pill is turned off for \(Int(Self.noPillGrace))s [\(seen.sorted().joined(separator: ", "))] — it stands down until another activity starts or one of those is turned back on")
        wanted = false
    }

    /// Whether macOS's own pill was mirrored the last time it was looked at.
    private var appliedSystemPill = false

    private func noteSystemPill(_ on: Bool) {
        guard on != appliedSystemPill else { return }
        appliedSystemPill = on
        PelmetLog.log("livemirror: macOS's own pill \(on ? "is mirrored here" : "is gone")")
        appState?.systemPillMirrorChanged(on)
    }

    /// A mirror that is done leaves with the exit motion, then its layer goes.
    private func retire(_ mirror: PillMirror) {
        present(mirror, false)
        let layer = mirror.container
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { layer.removeFromSuperlayer() }
    }

    // MARK: Clocks

    /// A read starts this long before the instant a clock is due (the read
    /// itself takes a few milliseconds, so it lands just after the tick); one
    /// that finds the old value tries again every `clockRetry`.
    private static let clockLead: TimeInterval = -0.010
    private static let clockRetry: TimeInterval = 0.012

    /// A pill's texts were read: which one is a clock, which way it counts
    /// and, from reads close together, when it ticks (so the next reads wait
    /// for it instead of polling). A text that moves by a second twice,
    /// a second apart, is a clock; a score that moved once is not.
    private func noteClock(_ mirror: PillMirror, new values: [String], at readAt: Date) {
        var c = mirror.clock
        let old = mirror.values
        defer { mirror.clock = c; if c.next != nil { ensureClockLoop() } }
        guard let i = values.indices.first(where: { ClockText.seconds(values[$0]) != nil }) else { c = ClockState(); return }
        if c.index != i { c = ClockState(); c.index = i }
        let b = ClockText.seconds(values[i])!
        let gap = mirror.lastRead.map { readAt.timeIntervalSince($0) } ?? 99
        let was = old.count == values.count ? ClockText.seconds(old[i]) : nil
        if let a = was, a != b {
            let delta = b - a
            let est = readAt.addingTimeInterval(-min(gap, 1) / 2)
            if gap > 0.3 {
                // Reads far apart say nothing of the instant. A locked clock
                // keeps its phase through a resync of a few seconds.
                if c.locked, let prev = c.tick, abs(delta) <= 5 { c.tick = prev.addingTimeInterval(floor(readAt.timeIntervalSince(prev))) }
                else if abs(delta) == 1 { c.dir = delta; c.tick = nil; c.locked = false }
                else { c = ClockState(); c.index = i }
            } else if abs(delta) == 1 {
                if c.dir == delta, let prev = c.tick {
                    let step = est.timeIntervalSince(prev), n = step.rounded()
                    if n >= 1, abs(step - n) < (gap <= 0.06 ? 0.3 : 0.35) {
                        if gap <= 0.06 { c.tick = est; c.locked = true }
                        else if c.locked, abs(step - n) < 0.12 { c.tick = prev.addingTimeInterval(n) }
                        else { c.tick = est; c.locked = false }
                    } else { c.tick = est; c.locked = false }
                } else {
                    c.dir = delta; c.tick = est; c.locked = false
                }
            } else { c = ClockState(); c.index = i }
        }
        c.text = values[i]
        c.seconds = b
        // The next read.
        guard c.dir != 0, let tick = c.tick else { c.next = nil; c.due = nil; return }
        if c.locked {
            let k = floor(readAt.timeIntervalSince(tick)) + 1
            c.due = tick.addingTimeInterval(k)
            c.next = c.due!.addingTimeInterval(Self.clockLead)
        } else {
            c.due = nil
            c.next = max(readAt.addingTimeInterval(0.04), tick.addingTimeInterval(0.72))
        }
    }

    /// Times the reads of the clocks that have a phase, and carries a clock
    /// on while its pill is not there. Ends when nothing is timed.
    private func ensureClockLoop() {
        guard clockLoop == nil else { return }
        clockLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { break }
                if self.handingOver || self.exiting {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                let timed = self.sides.flatMap { side in side.mirrors.compactMap { $0.clock.next != nil && !$0.dropped ? (side, $0) : nil } }
                guard !timed.isEmpty else { break }
                let now = Date().addingTimeInterval(0.002)
                for (side, mirror) in timed where (mirror.clock.next ?? .distantFuture) <= now { await self.clockStep(side, mirror) }
                let next = self.sides.flatMap(\.mirrors).compactMap { $0.dropped ? nil : $0.clock.next }.min()
                let wait = next.map { max(0.004, min(1.0, $0.timeIntervalSinceNow)) } ?? 0.05
                try? await Task.sleep(for: .seconds(wait))
            }
            self?.clockLoop = nil
        }
    }

    /// One clock read that is due: a quick read of the pill (the pill's
    /// frame and its texts), or, for a mirror whose pill is not there, the
    /// clock counted on from its last tick.
    private func clockStep(_ side: Side, _ mirror: PillMirror) async {
        guard side.mirrors.contains(where: { $0 === mirror }) else { return }
        let now = Date()
        if mirror.provisional {
            let c = mirror.clock
            guard c.locked, let tick = c.tick, let i = c.index, i < mirror.bits.count, let text = c.extrapolated(at: now) else { mirror.clock.next = nil; return }
            if mirror.bits[i].value != text {
                var bits = mirror.bits
                bits[i].value = text
                drawTexts(mirror, bits: bits, side: side, why: "carried on", readAt: now, bridge: true)
            }
            mirror.clock.next = tick.addingTimeInterval(floor(now.timeIntervalSince(tick) + 0.001) + 1)
            return
        }
        guard let tree = mirror.tree, !mirror.reading else { mirror.clock.next = now.addingTimeInterval(0.1); return }
        mirror.reading = true
        mirror.clock.next = nil
        let box = ElementBox(list: [mirror.copy.element])
        let result = await Task.detached(priority: .userInitiated) { PillProbe.quick(tree, of: box.list[0]) }.value
        mirror.reading = false
        guard isActive, !exiting, !handingOver, !mirror.provisional, side.mirrors.contains(where: { $0 === mirror }) else { return }
        let readAt = Date()
        switch result {
        case .values(let v):
            let patched = tree.patched(with: v)
            mirror.tree = patched
            drawTexts(mirror, bits: patched.texts.map { TextBit(value: $0.value, frame: $0.frame) }, side: side, why: "clock", readAt: readAt)
        case .same:
            mirror.lastRead = readAt
        case .reread:
            await refreshSide(side, why: "clock", full: true)
        }
        // Nothing set the next read: this one found no change.
        guard mirror.clock.next == nil, mirror.clock.dir != 0, let tick = mirror.clock.tick else { return }
        var c = mirror.clock
        if c.locked, let due = c.due {
            if readAt.timeIntervalSince(due) > 0.4 { c.locked = false; c.due = nil; c.next = readAt.addingTimeInterval(0.04) }
            else { c.next = readAt.addingTimeInterval(Self.clockRetry) }
        } else if readAt.timeIntervalSince(tick) > 2.6 {
            c = ClockState(); c.index = mirror.clock.index
        } else {
            c.next = readAt.addingTimeInterval(0.04)
        }
        mirror.clock = c
    }

    // MARK: Clicks

    private func clicked(_ side: Side, at point: NSPoint, event: NSEvent) {
        // An icon drawn slid over a stray's blank opens, where it really
        // stands beneath the cover: the press clicks through (`ItemPress`).
        if let id = gapIcon(side, at: point) {
            let secondary = event.type == .rightMouseDown
            if !secondary {
                for ms in [0, 20, 60, 120] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in self?.enforceOrder("click +\(ms)ms") }
                }
            }
            PelmetLog.log("livemirror: \(secondary ? "right " : "")click at \(Int(point.x)),\(Int(point.y)) on display \(side.id) — on \(id.rawValue), slid beside a stray: opened")
            appState?.openItemMenu(id, button: secondary ? .secondary : .primary, display: side.id)
            return
        }
        let visible = side.mirrors.filter { !$0.dropped && $0.global != nil }
        // The rest of the cover is empty bar, and its menu lives there too. A
        // real pill has no right-click, so neither has its mirror.
        if event.type == .rightMouseDown {
            let onMirror = visible.contains { !$0.container.isHidden && $0.global!.insetBy(dx: -2, dy: -4).contains(point) }
            PelmetLog.log("livemirror: right click at \(Int(point.x)),\(Int(point.y)) on display \(side.id) — \(onMirror ? "on a mirror, nothing to do" : "empty bar")")
            if !onMirror { ConcealGhostOverlay.onHeldBarRightClick?(point) }
            return
        }
        // The click raised the see-through catcher: back under Sconce at once.
        for ms in [0, 20, 60, 120] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in self?.enforceOrder("click +\(ms)ms") }
        }
        // Only pills Settings keeps out of sight, or with no room: the bar
        // looks empty there.
        let noneToDraw = !side.mirrors.isEmpty && side.mirrors.allSatisfy { $0.hidden || $0.withheld || $0.dropped }
        guard !visible.isEmpty || noneToDraw else {
            PelmetLog.log("livemirror: click at \(Int(point.x)),\(Int(point.y)) on display \(side.id) — no mirror yet, swallowed")
            return
        }
        guard let mirror = visible.first(where: { !$0.container.isHidden && $0.global!.insetBy(dx: -2, dy: -4).contains(point) }) else {
            let span = visible.compactMap(\.global).reduce(NSRect.null) { $0.union($1) }
            PelmetLog.log("livemirror: click at \(Int(point.x)),\(Int(point.y)) on display \(side.id) — outside the mirrors (\(span.isNull ? "none drawn" : "\(Int(span.minX))..\(Int(span.maxX))")), an empty-bar click")
            ConcealGhostOverlay.onHeldBarClick?(side.id, event.clickCount)
            return
        }
        guard !mirror.provisional else {
            PelmetLog.log("livemirror: click on \"\(mirror.key)\" — its pill is not back yet, swallowed")
            return
        }
        let id = side.id
        // The key is what presses THIS pill rather than another of the same
        // name; the card reports the bare description as its owner, so the
        // "is it already open" comparisons keep using that.
        let key = mirror.key
        let name = mirror.copy.name
        Task { @MainActor in
            let at = Date()
            // The card's state is read from AX on every click, never kept; the
            // open card's group is named for its pill.
            let probe = await self.cardProbe()
            if probe.open {
                let own = probe.owners.contains(name) || probe.owners.allSatisfy(\.isEmpty)
                if own {
                    // The click is already an outside interaction for the card
                    // and collapses it; a press on top interrupts that.
                    PelmetLog.log("livemirror: click — \"\(mirror.key)\" card open=true action=close result=the click closes it, no press (display \(id); \(probe.detail))")
                    await self.confirmCardClosed(from: at, side: side, key: key, name: name)
                    return
                }
                // Another pill's card is open: the click collapses it, then this one opens.
                PelmetLog.log("livemirror: click — \"\(mirror.key)\" while \(probe.owners) is open, action=close it first (the click does), then press")
                var closed = false
                for _ in 0..<14 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if !(await self.cardProbe()).open { closed = true; break }
                }
                if !closed { PelmetLog.log("livemirror: card \(probe.owners) still open 1.4s after — pressing \"\(mirror.key)\" anyway") }
            }
            let result = await self.pressPill("mirror click", side: side, name: key, opens: true)
            PelmetLog.log("livemirror: click — \"\(mirror.key)\" card open=false action=press result=\(result) (display \(id); \(probe.detail))")
            var last = probe
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(100))
                last = await self.cardProbe()
                if last.owners.contains(name) || (last.open && last.owners.allSatisfy(\.isEmpty)) {
                    PelmetLog.log("livemirror: card \"\(name)\" opened \(Int(-at.timeIntervalSinceNow * 1000))ms after the click")
                    return
                }
            }
            PelmetLog.log("livemirror: card \"\(name)\" did not open within 1.2s of the press — \(last.detail)")
        }
    }

    private func confirmCardClosed(from start: Date, side: Side, key: String, name: String) async {
        var last = ""
        for _ in 0..<14 {
            try? await Task.sleep(for: .milliseconds(100))
            let probe = await cardProbe()
            last = probe.detail
            if !probe.open || !probe.owners.contains(name) && !probe.owners.allSatisfy(\.isEmpty) {
                PelmetLog.log("livemirror: card closed \(Int(-start.timeIntervalSinceNow * 1000))ms after the click (\(probe.detail))")
                return
            }
        }
        PelmetLog.log("livemirror: card still open 1.4s after the click — pressing the pill (\(last))")
        let result = await pressPill("click fallback", side: side, name: key)
        PelmetLog.log("livemirror: click — card open=true action=press (fallback) result=\(result)")
    }

    // MARK: Cover order

    private func logOrder(_ overlay: ConcealGhostOverlay, why: String) {
        let below = overlay.orderBelowForeign()
        PelmetLog.log("livemirror: cover order — \(below.map { "below \($0.owner) \($0.id)" } ?? "in front, no foreign surface over the strip") (\(why))")
    }

    /// Every cover shown again ends directly below the foreign surfaces.
    private func setCoversShown(_ shown: Bool, why: String) {
        for side in sides {
            guard let overlay = side.cover?.members.first else { continue }
            overlay.setShown(shown)
            if shown { logOrder(overlay, why: why) }
            for patch in side.patch?.set.members ?? [] {
                patch.setShown(shown)
                if shown { patch.order(beneath: overlay) }
            }
        }
    }

    /// The window server's order, not ours: a cover that sits above a
    /// foreign surface (a click orders it in front of its level; a strip made
    /// while Sconce's window was being redrawn) goes back below it.
    private func enforceOrder(_ why: String, maxAge: TimeInterval = 0) {
        orderedAt = Date()
        let lines = ConcealGhostOverlay.keepBelowForeign(maxAge: maxAge)
        guard !lines.isEmpty else { return }
        // Mission Control reorders the covers every pass: one line per 5 s.
        orderFixes += lines.count
        guard Date().timeIntervalSince(orderLoggedAt) >= 5 else { return }
        orderLoggedAt = Date()
        PelmetLog.log("livemirror: cover order — corrected \(orderFixes) time(s), last: \(lines.last ?? "") (\(why))")
        orderFixes = 0
    }
    private var orderLoggedAt = Date.distantPast
    private var orderFixes = 0
    private var orderedAt = Date.distantPast

    /// A cover (a reveal's strip, a held bar) was just made: its order is
    /// checked now, and twice more while the window server settles, instead
    /// of waiting out the keeper's idle second.
    private func coverMade() {
        guard isActive || handingOver || entering else { return }
        Task { @MainActor [weak self] in
            for delay in [0, 40, 120] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay == 40 ? 40 : 80)) }
                self?.enforceOrder("new cover")
            }
        }
    }

    /// Covers are checked about every second, every 0.25 s while the user is
    /// at the Mac (Sconce opens over them), every 50ms while a transition
    /// runs. Mission Control is watched on its own, faster rest (`keeperRest`).
    private func startOrderKeeper() {
        guard orderKeeper == nil else { return }
        ConcealGhostOverlay.onNewCover = { [weak self] in self?.coverMade() }
        ConcealGhostOverlay.onCoverLeft = { [weak self] in self?.lookForMissionControl() }
        orderKeeper = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let busy = ConcealGhostOverlay.coversStack || self.entering || self.exiting || self.handingOver
                if self.isActive { self.watchMissionControl() }
                let every: TimeInterval = busy ? 0.05 : !self.isActive ? 1.0 : Self.secondsSinceInput() < 3 ? 0.25 : 1.2
                if ConcealGhostOverlay.coverCount > 0, Date().timeIntervalSince(self.orderedAt) >= every - 0.01,
                   !self.coverLifted || ConcealGhostOverlay.coverCount > 1 {
                    self.enforceOrder(busy ? "transition" : "keeper")
                }
                let rest = self.keeperRest(busy: busy)
                if rest >= .milliseconds(400) {
                    // Nobody is at the machine: the windows are listed every
                    // 1.2 s, but the input clock (one cheap call) is looked at
                    // every 0.3 s, and the first input starts the quick
                    // watch. Mission Control doesn't wait for either: it takes
                    // the covers off the screen (`onCoverLeft`).
                    for _ in 0..<(self.isActive ? 4 : 3) {
                        try? await Task.sleep(for: .milliseconds(300), tolerance: .milliseconds(50))
                        if Self.secondsSinceInput() < 0.3 { ConcealGhostOverlay.wakeWatch(); break }
                    }
                } else {
                    try? await Task.sleep(for: rest)
                }
            }
        }
    }

    nonisolated static func secondsSinceInput() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// How long the keeper rests. Mission Control opens from a key, a swipe or
    /// a hot corner, all input, so while the user has touched the Mac in the
    /// last 3 s the window server is asked every 80 ms (a call is ~0.2 ms),
    /// and every 1.2 s otherwise (a scripted open has no input before it, but
    /// takes the covers away: `lookForMissionControl`).
    private func keeperRest(busy: Bool) -> Duration {
        if busy { return .milliseconds(50) }
        guard isActive else { return .milliseconds(1000) }
        return Self.secondsSinceInput() < 3 ? .milliseconds(80) : .milliseconds(1200)
    }

    /// Mission Control is up while the window server shows its "Spaces Bar"
    /// (or the Expose shield): the real bar is gone and a pill mirror would
    /// float on top of the Spaces bar, so the mirrors are hidden while it is
    /// up and back the moment it is gone. The covers STAY: the real bar comes
    /// back during Mission Control's closing animation (~0.45 s before its
    /// windows are gone), and a cover that had stepped aside let every hidden
    /// icon show for that long (measured, build 23).
    private var missionControlUp = false
    static func missionControlIsUp() -> Bool { windowManagerShows(["Spaces Bar", "ExposeShieldWindow"]) }

    /// Whether WindowManager has a window with one of these names on screen.
    /// `maxAge`: a read that recent will do.
    static func windowManagerShows(_ titles: Set<String>, maxAge: TimeInterval = 0) -> Bool {
        if maxAge > 0, Date().timeIntervalSince(managerWindows.at) < maxAge { return !managerWindows.names.isDisjoint(with: titles) }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else { return false }
        let ownerKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque(), nameKey = Unmanaged.passUnretained(kCGWindowName).toOpaque()
        var names: Set<String> = []
        for i in 0..<CFArrayGetCount(list) {
            let window = unsafeBitCast(CFArrayGetValueAtIndex(list, i), to: CFDictionary.self)
            guard let owner = CFDictionaryGetValue(window, ownerKey),
                  CFStringCompare(unsafeBitCast(owner, to: CFString.self), "WindowManager" as CFString, []) == .compareEqualTo,
                  let name = CFDictionaryGetValue(window, nameKey)
            else { continue }
            names.insert(unsafeBitCast(name, to: CFString.self) as String)
        }
        managerWindows = (names, Date())
        return !names.isDisjoint(with: titles)
    }
    private static var managerWindows: (names: Set<String>, at: Date) = ([], .distantPast)

    /// A cover left or came back by itself. Mission Control's windows can be
    /// listed a few frames after, so it's looked for over the next 0.4 s, and
    /// they stay listed ~0.45 s once it closed: up to 1.2 s while it's up.
    private func lookForMissionControl() {
        guard isActive else { return }
        missionLook?.cancel()
        missionLook = Task { @MainActor [weak self] in
            for look in 0..<30 {
                guard let self, !Task.isCancelled, isActive, look < 10 || missionControlUp else { return }
                watchMissionControl()
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }
    private var missionLook: Task<Void, Never>?

    private func watchMissionControl() {
        let up = Self.missionControlIsUp()
        guard up != missionControlUp, !exiting, !handingOver else { return }
        missionControlUp = up
        PelmetLog.log("livemirror: Mission Control \(up ? "is up — the mirrors step aside, the covers stay" : "is gone — the mirrors are back")")
        // A start has the mirrors' layout read the flag when it ends; a
        // retake (the Space changed under Mission Control) shows them back now,
        // not 2 s later when its pictures are done.
        guard !entering || retaking else { return }
        // Gone at once on the way in (the pills sat over Mission Control's
        // first frames, 0.12 s of fade made it worse); a short fade back,
        // Mission Control is moving everything itself.
        for side in sides {
            for mirror in side.mirrors { present(mirror, !up && !mirror.dropped && !mirror.withheld && mirror.base.contents != nil, move: up ? .pop : .fade(0.12)) }
        }
    }

    /// The backdrop under the cover can't be told from here without a
    /// capture: the Space and the appearance changing are the signals. The
    /// pictures are taken again (`retake`) with the mirrors staying: they
    /// carry on from their kept stills and last texts, and the new stills
    /// replace the old ones in place (a still carries the backdrop in its
    /// rounded corners, so a Space's stills are always taken again).
    /// Whether the wallpaper or appearance changed since the last look: a
    /// change makes every picture of the bare bar untrue, kept ones too.
    private func surfaceChanged() -> Bool {
        surfaceCheckedAt = Date()
        let now = ConcealGhostOverlay.surfaceSignature()
        defer { lastSurface = now }
        guard let last = lastSurface, last != now else { return false }
        backdropGeneration += 1
        return true
    }

    /// macOS rewrites the wallpaper store's index when a wallpaper turns (its
    /// contents, its date, or a new file in its place). Watched while the loop
    /// runs, the retake starts at once instead of at the next 2 s look, which
    /// left FontMe's lighter band up for about 3 s (#165). The look stays, for
    /// a change the watch misses.
    private func watchWallpaperIndex() {
        wallpaperWatch?.cancel()
        wallpaperWatch = nil
        let fd = open(ConcealGhostOverlay.wallpaperStoreIndex, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename], queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            // Saved by replacing the file: the watch follows the new one.
            let replaced = source.map { !$0.data.isDisjoint(with: [.delete, .rename]) } ?? false
            Task { @MainActor in
                guard let self else { return }
                if replaced { self.watchWallpaperIndex() }
                guard self.isActive, self.surfaceChanged() else { return }
                // A wallpaper still fading in needs no second look: the
                // stand-in goes up 0.1-0.4s in, and the retake's own pictures
                // replace it 1.8s in (measured 2026-11-20).
                await self.backdropMayHaveChanged("the wallpaper changed")
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        wallpaperWatch = source
    }

    /// The cover is a picture of the bar under the dim it had when taken,
    /// and only the pill's still followed a focus change between displays:
    /// the cover around it showed as a darker or lighter box (#156, 41 dims
    /// and 3 cover retakes in his 6-day log). One retake per burst, half a
    /// second after the first change, of the bar as it is by then.
    private func scheduleDimRetake() {
        guard dimRetake == nil else { return }
        dimRetake = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.dimRetake = nil
            self.backdropGeneration += 1
            await self.backdropMayHaveChanged("the bar's dim changed", sparesCard: true)
        }
    }

    /// Show Desktop opened or closed: macOS shades the bar differently while
    /// it is up, and the covers stood out as rectangles (#204).
    func showDesktopChanged() {
        guard isActive else { return }
        backdropGeneration += 1
        Task { await backdropMayHaveChanged("Show Desktop") }
    }

    // MARK: The windows' shade (#234)

    /// The windows near a bar, as far as their shadow on it goes. `frame` is
    /// the picture's where one of them ends under it: no other stretch of
    /// the bar has that shade.
    fileprivate struct ShadeKey: Hashable { let display: CGDirectDisplayID, dark: Bool, windows: [[Int]], frame: NSRect? }
    /// Each shade measured, nil where the windows cast none: going back and
    /// forth between two apps films the bar once for each.
    private var shades: [ShadeKey: WindowShade?] = [:]
    private var shadeCheckedAt = Date.distantPast
    /// A window that never stands still must not have the bar filmed for as
    /// long as it moves.
    private static let shadeFilmsMost = 3, shadeFilmsSpan: TimeInterval = 30
    /// The longest a cover's mirrors, icons and end take to arrive.
    private static let coverMoves: TimeInterval = 0.6

    /// The picture is the bar with no window under it, and stays up for
    /// minutes. A window right under the bar shades the real one beside it,
    /// so the cover stood out as a lighter block (#234). Checked where a
    /// window's move ends (`BackdropWatch`) and once a second.
    func windowsMayHaveMoved(maxAge: TimeInterval = 0) {
        guard isActive else { return }
        shadeCheckedAt = Date()
        let list = ConcealGhostOverlay.onScreenWindows(maxAge: maxAge)
        for side in sides {
            guard canShade(side), !side.shading, let key = shadeKey(side, in: list), key != side.shadeKey else { continue }
            side.shading = true
            Task { @MainActor [weak self, weak side] in
                guard let self, let side else { return }
                await self.followShade(side, key)
                side.shading = false
            }
        }
    }

    private func canShade(_ side: Side) -> Bool {
        isActive && !entering && !exiting && !handingOver && !retaking && !missionControlUp && !coverLifted
            // (-1: a stand-in, the windows' shade is in it.)
            && side.cover != nil && side.pictureGeneration != -1 && max(side.endArrives ?? .distantPast, side.moves) <= Date()
    }

    private func shadeKey(_ side: Side, in list: [[String: Any]]? = ConcealGhostOverlay.onScreenWindows()) -> ShadeKey? {
        guard let list, let picture = side.picture else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        let frames = list.compactMap { w -> CGRect? in
            guard let layer = w[kCGWindowLayer as String] as? Int, (0..<20).contains(layer),
                  w[kCGWindowOwnerPID as String] as? Int32 != me, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }
        let f = picture.windowFrame
        let band = CGRect(x: f.minX, y: side.bounds.minY, width: f.width, height: f.height)
        // An opaque bar takes no shadow.
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || ConcealGhostOverlay.barHasBackground
        let near = BarShade.windows(opaque ? [] : frames, near: band, reach: ConcealGhostOverlay.backdropReach)
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return ShadeKey(display: side.id, dark: dark, windows: near.key, frame: near.uniform ? nil : f)
    }

    /// Whether `shades` has `key` now. Two films (~0.3 s) the first time.
    /// `capped`: not when the bar was filmed for it often enough lately. A
    /// start or a retake asks once, and films the bar anyway.
    private func measureShade(_ side: Side, _ key: ShadeKey, capped: Bool) async -> Bool {
        if key.windows.isEmpty || shades[key] != nil { return true }
        let started = Date()
        side.shadeFilms.removeAll { started.timeIntervalSince($0) > Self.shadeFilmsSpan }
        guard let picture = side.picture, !capped || side.shadeFilms.count < Self.shadeFilmsMost else { return false }
        if capped { side.shadeFilms.append(started) }
        let generation = backdropGeneration
        let f = picture.windowFrame
        let rect = CGRect(x: f.minX - (side.screen.frame.maxX - primaryMaxX), y: 0, width: f.width, height: 40)
        guard case .shade(let shade) = await WindowShade.measure(over: rect, display: side.id, uniform: key.frame == nil) else {
            PelmetLog.log("livemirror: display \(side.id) the windows' shade couldn't be filmed")
            return false
        }
        // What moved while filmed is in one film and not the other.
        guard shadeKey(side) == key, generation == backdropGeneration, !missionControlUp, !coverLifted else { return false }
        if shades.count >= 24 { shades = [:] }
        shades.updateValue(shade, forKey: key)
        PelmetLog.log("livemirror: display \(side.id) shade of \(key.windows.count) window(s) measured in \(Int(-started.timeIntervalSinceNow * 1000))ms — \(shade.map { "\($0.shade.alphas.max() ?? 0) of 255 at most" } ?? "none")")
        return true
    }

    /// Before the covers go up: they start with the shade the bar has.
    private func readyShade(_ side: Side) async {
        let key = shadeKey(side)
        let measured: Bool
        if let key { measured = await measureShade(side, key, capped: false) } else { measured = false }
        guard !Task.isCancelled else { return }
        side.shadeKey = measured ? key : nil
        side.shade = measured ? key.flatMap { shades[$0] ?? nil } : nil
        side.shadeAt = Date()
    }

    private func followShade(_ side: Side, _ first: ShadeKey) async {
        // Filmed at rest: a window opens and closes over ~0.25 s, and one
        // being dragged is somewhere else by then.
        var key = first, looks = 0
        while shades[key] == nil, !key.windows.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
            looks += 1
            guard canShade(side), looks < 8, let now = shadeKey(side) else { return }
            if now == key { break }
            key = now
        }
        guard await measureShade(side, key, capped: true), canShade(side), sides.contains(where: { $0 === side }) else { return }
        side.shadeKey = key
        let shade = shades[key] ?? nil
        guard shade?.shade != side.shade?.shade || shade?.frame != side.shade?.frame && shade?.shade.width != 1 else { return }
        side.shade = shade
        side.shadeAt = Date()
        _ = buildCover(side, left: side.coverMinX, right: side.coverMaxX, why: "shade")
    }

    /// The icons out on their own are a cut of the picture in a layer of
    /// their own, standing at `x` on the bar.
    private func shadeAlone(_ side: Side, at x: CGFloat) {
        guard !side.aloneInk, let alone = side.alone, let clean = side.aloneClean else { return }
        if let was = side.aloneShaded, was.at == side.shadeAt, abs(was.x - x) < 0.25 || (side.shade?.shade.width ?? 1) == 1 { return }
        side.aloneShaded = (side.shadeAt, x)
        alone.contents = side.shade?.over(clean, at: x...(x + alone.bounds.width)) ?? clean
    }

    /// `sparesCard`: a retake closes an open card, so it waits for the card to
    /// close. For the dim: it changes as a display becomes the active one, and
    /// the next click there is often on a pill, whose card was gone in a second.
    private func backdropMayHaveChanged(_ reason: String, sparesCard: Bool = false) async {
        try? await Task.sleep(for: .milliseconds(300))
        while sparesCard, isActive, await cardProbe().open { try? await Task.sleep(for: .milliseconds(500)) }
        guard isActive, !handingOver, !entering, !exiting else { return }
        // A full-screen app took a bar: the loop's next turn leaves, there is
        // nothing to film.
        guard barGoneWhy(maxAge: 0) == nil else { return }
        PelmetLog.log("livemirror: cover retake — \(reason)")
        await retake(reason)
    }

    /// The icon-off line stands past the picture, so a Hidden icon shows
    /// beside the cover: the pictures are taken again. Not while a card is
    /// open, a retake closes it (an incoming call's is the one to answer it
    /// from, #229). Not twice for the same place, nor within 30 s: a line
    /// read off walks must not turn into a capture every few seconds.
    private func retakeForLine() async {
        guard let x = lastChevron?.minX else { return }
        if let last = lineRetake {
            if let short = last.x, abs(short - x) < 0.5 { return }
            if Date().timeIntervalSince(last.at) < 30 { return }
        }
        guard !(await cardProbe()).open else { return }
        lineShort = false
        lineRetake = (x, Date())
        Task { @MainActor [weak self] in await self?.backdropMayHaveChanged("the line moved past the picture") }
    }

    /// The line's icon is not where the last walk had it: an icon right of it
    /// changed width, and nothing walks the bar for that (an app that comes
    /// or goes has the engine do it). The chevron's window says so by itself;
    /// an icon has to be asked, two reads of the one element against a walk's
    /// hundreds. None found is a walk that caught the bar mid-slide: read
    /// again, a few times at most.
    private func lineLeft() async -> Bool {
        guard let line = appState?.hiddenLineFrame else { return false }
        let held = lineElement
        let read = await Task.detached(priority: .utility) { () -> LineItem? in
            guard let element = held?.element ?? PillProbe.barItem(minX: line.minX, width: line.width) else { return nil }
            return LineItem(element: element, frame: PillProbe.frame(of: element))
        }.value
        lineElement = nil
        guard let read else {
            lineMisses += 1
            return lineMisses <= 3
        }
        lineMisses = 0
        guard let frame = read.frame, abs(frame.minX - line.minX) < 0.5 else { return true }
        lineElement = read
        return false
    }

    /// With the icon off the line comes from the last walk: a fresh one,
    /// where the covers are about to be placed by it.
    private func readLine() async {
        guard let appState, appState.lineIsAnIcon else { return }
        appState.updateSnapshot(await appState.engine.freshSnapshot())
    }

    /// A show rule put an icon on the bar or took it back (Wi-Fi dropped,
    /// Battery low). The covers hold the bar as it was, so the icon would
    /// stay under them until the activity ends. The converge has the new
    /// bar by now: the pictures are taken again, and a kept one is stale.
    /// One of Dimble's own on its rule (a backup started) calls this too,
    /// with no converge: it is on the bar beneath the covers already.
    func showRuleChangedBar() async {
        keptPictures = [:]
        let by = Date().addingTimeInterval(5)
        while entering, Date() < by { try? await Task.sleep(for: .milliseconds(50)) }
        guard isActive || entering, !exiting else { return }
        // Nor while a card is open: a retake closes it (an incoming call's
        // is the one to answer it from, #229), and a backup starts by itself.
        guard !handingOver, !entering, !(await cardProbe()).open else { ruleRetakeOwed = true; return }
        ruleRetakeOwed = false
        PelmetLog.log("livemirror: cover retake — a show rule changed the bar")
        await retake("a show rule changed the bar")
    }

    private func retake(_ reason: String) async {
        await retakeOnce(reason)
        strayWalksAfterStart()
        await leaveForDisplayChange()
    }

    private func retakeOnce(_ reason: String) async {
        guard let appState, isActive, !entering, !exiting, !handingOver else { return }
        hiddenOut = nil
        entering = true
        retaking = true
        changes &+= 1
        defer { entering = false; retaking = false }
        let started = Date()
        func ms() -> Int { Int(-started.timeIntervalSinceNow * 1000) }
        let generation = backdropGeneration
        liftedReturn?.cancel()
        guard isActive, !exiting, !handingOver, !standDown else { return }
        if coverLifted {
            coverLifted = false
            setCoversShown(true, why: "retake")
        }
        // `goLive` tells again which have room, by the menus as they are then.
        sides += crowded
        crowded = []
        // Every mirror carries on as it is: no pill is read for it until its
        // pill is back, and its still is taken again then (the old one has
        // the old backdrop in its corners).
        kept = [:]
        for side in sides {
            side.trailing?.cancel()
            side.trailing = nil
            if let chevron = lastChevron { side.predictedRight = coverEnd(chevron, on: side) - 1 }
            for mirror in side.mirrors where !mirror.dropped {
                mirror.provisional = true
                mirror.rough = 0
                mirror.look = nil
                mirror.snapTexts = nil
                mirror.lookCandidate = nil
                mirror.placeCandidate = nil
                if mirror.clock.locked { carryOn(mirror, now: Date()) }
            }
            // The picture in hand was taken over the backdrop that just
            // left, so a cover rebuilt from it is a block of the old Space
            // over the new one — a black capsule over a wallpaper, for the
            // whole retake (#136, measured at 3.2s on 2026-11-11). The bare
            // bar costs ~90ms at any time, so the cover that stands in shows
            // the Space we are on.
            if !side.showsAll, side.cover != nil { await standInPicture(side) }
            // The « slides back and the extras leave: the cover reaches to the
            // concealed « again, where the picture ends.
            // (A display that shows every icon has its Hidden icons beyond the
            // cover's end: growing it would hide them.)
            if !side.showsAll, let picture = side.picture { buildCover(side, left: side.coverMinX, right: picture.windowFrame.maxX, why: "retake") }
        }
        // The card goes with the pill. It waits for the covers: closing it is
        // an AX press on another process, and a cover known to be stale has no
        // reason to stay up for it (#136).
        let open = await cardProbe()
        if open.open {
            PelmetLog.log("livemirror: card open (retake) — closing it")
            await pressPill("retake", name: open.owners.first { !$0.isEmpty })
        }
        // The assertion comes back; once the bar beneath is bare (the same
        // wait that lifts a cover) the pictures are taken, the old cover
        // staying up until the new one is.
        assertionDropped = false
        patchesLeave()
        await appState.engine.holdLift(false)
        PelmetLog.log("livemirror: retake — assertion back at \(ms())ms")
        await appState.waitUntilQuiesced(interval: 0.15, deadline: 2, poll: .milliseconds(30))
        let deadline = Date().addingTimeInterval(AppTiming.clockBlinkCoverDeadline)
        while true {
            let swap = await appState.engine.lastSwap
            let left = await appState.engine.concealedItemsLeft()
            if left == true { iconStays = false }
            // Judged here: the pictures don't wait again for the same change.
            if left == true || left == false && Date() >= deadline { judgedSwap = swap }
            if left != false || Date() >= deadline { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        await appState.waitUntilQuiesced(interval: 0.15, deadline: 1, poll: .milliseconds(30))
        PelmetLog.log("livemirror: retake — bar bare at \(ms())ms")
        await readLine()
        // With the icon off the line is a Visible icon off the walk, and one
        // that caught the bar mid-slide has none: walked again, a few times at
        // most. Called off here, live mode was away for 5s and a whole start.
        var walks = 0
        while appState.lineIsAnIcon, appState.hiddenLineFrame == nil, walks < 3, desired, !standDown, pendingReveal == nil {
            walks += 1
            try? await Task.sleep(for: .milliseconds(300))
            await readLine()
        }
        if walks > 0 { PelmetLog.log("livemirror: retake — the line \(appState.hiddenLineFrame == nil ? "is missing" : "came back") after \(walks) more walk(s)") }
        guard desired else { return }
        if let issue = prepIssue() { await abort("\(issue) (retake)"); return }
        guard let chevron = appState.hiddenLineFrame,
              let content = try? await ScreenCaptures.windows()
        else { await abort("retake — no chevron or no shareable content", holdOff: true); return }
        for side in sides {
            if let display = content.displays.first(where: { $0.displayID == side.id }) { side.scDisplay = display }
            await measureMenus(side)
        }
        await goLive(chevron: chevron, started: started, retake: true)
        // Another change while this one ran: the pictures are not true yet.
        if generation != backdropGeneration, isActive, !exiting {
            Task { @MainActor [weak self] in await self?.backdropMayHaveChanged("the backdrop changed again") }
        }
    }

    /// The « (or the item) asked for a reveal: the cover goes, the real bar
    /// shows; the same again, or a few seconds, and it comes back.
    private func toggleCover(_ why: String) {
        coverLifted.toggle()
        liftedReturn?.cancel()
        PelmetLog.log("livemirror: cover \(coverLifted ? "lifted — the real bar shows" : "back") (\(why))")
        setCoversShown(!coverLifted, why: "cover back (\(why))")
        guard coverLifted else { return }
        liftedReturn = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.liftedCoverReturn))
            guard let self, !Task.isCancelled, self.coverLifted else { return }
            self.toggleCover("\(Int(Self.liftedCoverReturn))s")
        }
    }

    /// A press clicks an item on the bar under the cover (a panel or row
    /// tile, the command bar): the cover took that click for a mirror click
    /// and opened the pill's card instead. For the press the covers stay
    /// drawn and let clicks through to the bar (`takeClicksAfterPress`).
    /// Lifting the cover instead showed the hidden icons, and a panel pass
    /// pictured them on the bare bar (2026-11-01). False when no cover is up.
    ///
    /// The window server has the new setting only once the run loop commits:
    /// a click posted at once still landed on the cover, 12–45 ms after it
    /// was told. The press waits two frames.
    func passClicksForPress() async -> Bool {
        guard isActive, sides.contains(where: { $0.cover != nil }) else { return false }
        pressPassesClicks = true
        ConcealGhostOverlay.liveCoversPassClicks(true)
        PelmetLog.log("livemirror: covers let the press's click through")
        try? await Task.sleep(for: .milliseconds(40))
        return true
    }

    func takeClicksAfterPress() {
        guard pressPassesClicks else { return }
        pressPassesClicks = false
        ConcealGhostOverlay.liveCoversPassClicks(false)
    }
    private var pressPassesClicks = false

    // MARK: Tick

    /// Every display at once: one after another, a slow picture on one held
    /// the others' for 7 s (2026-12-24).
    private func onEverySide(_ sides: [Side], _ work: @escaping @MainActor (Side) async -> Void) async {
        let passes = sides.map { side in Task { @MainActor in await work(side) } }
        for pass in passes { await pass.value }
    }

    /// One display's part of a tick.
    private func tickSide(_ side: Side, count: Int) async {
        // The pills are looked for every 2 s (an activity starting or ending),
        // read every 2 s too; while a text moves (a countdown) or a look
        // settles they are read every tick, so the mirror skips no second.
        let now = Date()
        // A pill whose clock has a phase is read where it ticks (`clockLoop`),
        // not here.
        let moving = side.mirrors.contains { m in
            guard !m.provisional else { return false }
            return (m.clock.next == nil && (m.textChangedAt.map { now.timeIntervalSince($0) < 5 } ?? false)) || m.lookCandidate != nil || (m.placeCandidate != nil && m.rough == 0) || m.settle.moving
        }
        // Quick reads (the frame and the texts) every 2 s as the net, the
        // pills looked for every 4 s, the whole tree read every 10 s.
        let net = count % Self.fallbackEvery == 0
        let discoverNet = count % (Self.fallbackEvery * 2) == 0
        let deep = count % (Self.fallbackEvery * 5) == 0
        // A patch follows its icon, and a bar that shows every icon is
        // looked at for one that needs a patch (one walk can miss it).
        // With nobody at the Mac the walk waits for `deep`, unless a pill
        // moved since the last one: they stand left of the icons, so any icon
        // that changed width moved them.
        let pillsAt = side.mirrors.filter { !$0.provisional }.map { ($0.tree?.frame ?? $0.copy.frame).minX }
        let patched = side.patch != nil || side.gapAttached != nil
        if patched ? deep || discoverNet && (tickStep == 1 || pillsAt != side.walkedPillsAt) : deep && side.showsAll {
            side.walkedPillsAt = pillsAt
            await measureRunEdge(side, edge: false)
            guard isActive, !entering, !exiting, !handingOver else { return }
            coverStrays(side)
        }
        var looked = false
        if !side.mirrors.contains(where: { !$0.provisional }) || side.needsDiscovery
            || PillLook.due(now: now, last: side.lookedAt, eagerUntil: lookEagerlyUntil) {
            await discoverPills(side)
            looked = true
        }
        if side.mirrors.contains(where: { !$0.provisional }), moving || net || looked { await refreshSide(side, why: looked ? "found" : "poll", full: deep) }
        // A first picture wants the pill at one place twice: the second look
        // doesn't wait for the other displays. They wait for this one, so it
        // has a second: 20 looks took 4.5 s at a pill that kept moving.
        while Date().timeIntervalSince(now) < 1.2 {
            guard isActive, !entering, !exiting, !handingOver, sides.contains(where: { $0 === side }),
                  side.mirrors.contains(where: { !$0.dropped && !$0.provisional && $0.placeCandidate != nil && $0.base.contents == nil }) else { return }
            try? await Task.sleep(for: .milliseconds(60))
            await refreshSide(side, why: "poll")
        }
    }

    private var panelCheckedAt = Date.distantPast

    private func tick() async {
        guard let appState else { return }
        // Kept even by a double step: the net looks at every eighth.
        tickCount = tickStep == 2 ? (tickCount / 2 + 1) * 2 : tickCount + 1
        if appState.lineIsAnIcon, tickCount % Self.fallbackEvery == 4 {
            if await lineLeft() {
                PelmetLog.log("livemirror: the line's icon moved or left — the bar is read again")
                await readLine()
            }
            guard isActive, !entering, !exiting, !handingOver else { return }
        }
        // The « moved (extras came or went, the capture indicator lit or
        // went out): the cover's end follows it.
        var short = false
        if let chevron = appState.hiddenLineFrame, let last = lastChevron,
           abs(chevron.minX - last.minX) > 0.5 || abs(chevron.minY - last.minY) > 0.5 {
            PelmetLog.log("livemirror: re-measure — chevron \(Int(last.minX)) → \(Int(chevron.minX))")
            lastChevron = chevron
            lineShort = false
            unreadRoom()
            for side in sides {
                if side.showsAll || isOut(side) { await measureRunEdge(side) }
                // A picture that ends short of the « (an extra right of it,
                // Dimble's ▶, went away since it was taken) can't reach it:
                // the hidden icons showed in between until the activity
                // ended. The pictures are taken again.
                if !buildCover(side, left: side.coverMinX, right: coverEnd(chevron, on: side) - 1, why: "chevron moved"), !side.showsAll {
                    short = true
                }
                if side.showsAll { noteRun(side) }
            }
            // Often on another display's bar, the active one now.
            Task { @MainActor [weak self] in await self?.menusMayHaveChanged() }
        } else if !crowded.isEmpty, tickCount % Self.fallbackEvery == 0 {
            // Nothing says so when the app a dimmed bar shows quits.
            await roomMayHaveChanged()
            guard isActive, !entering, !exiting, !handingOver else { return }
        }
        // Before a retake: one taken for a chevron behind the « ends there too.
        if roomUnread, Date() >= roomReadAt, await leaveIfNoRoom() { return }
        if short, appState.lineIsAnIcon {
            lineShort = true
        } else if short {
            Task { @MainActor [weak self] in await self?.backdropMayHaveChanged("the « moved past the picture") }
        }
        // An open card holds the retake off: asked again every 2 s, it's an
        // AX read of the agent each time.
        if lineShort, short || tickCount % Self.fallbackEvery == 0 { await retakeForLine() }
        if wallpaperWatch == nil { watchWallpaperIndex() }
        // The index is watched: with nobody at the Mac the look is a net.
        let surfaceEvery: TimeInterval = tickStep == 2 && wallpaperWatch != nil ? 10 : 2
        if Date().timeIntervalSince(surfaceCheckedAt) >= surfaceEvery, surfaceChanged() {
            Task { @MainActor [weak self] in await self?.backdropMayHaveChanged("the wallpaper or appearance changed") }
        }
        // A window opened, closed or moved by a script signals nothing.
        // The bar check just listed the windows: that list serves this look
        // and the covers' order too.
        let listed = ConcealGhostOverlay.windowsListed(within: 0.2)
        // The panel too, opened or closed with no click (a swipe, a shortcut).
        if Date().timeIntervalSince(panelCheckedAt) >= 1 {
            panelCheckedAt = Date()
            appState.transitions.livePanelStep()
        }
        if listed || Date().timeIntervalSince(shadeCheckedAt) >= 1 { windowsMayHaveMoved(maxAge: 0.2) }
        if listed, ConcealGhostOverlay.coverCount > 0, !coverLifted || ConcealGhostOverlay.coverCount > 1 { enforceOrder("keeper", maxAge: 0.2) }
        let count = tickCount
        await onEverySide(sides) { await self.tickSide($0, count: count) }
        guard isActive, !entering, !exiting, !handingOver else { return }
        if ruleRetakeOwed, !(await cardProbe()).open {
            ruleRetakeOwed = false
            PelmetLog.log("livemirror: cover retake — a show rule changed the bar (owed since the start, a hand-over or an open card)")
            await retake("a show rule changed the bar")
            return
        }
        for side in sides { for cover in side.covers { cover.keepUp(for: Self.coverSafety) } }
        for side in sides where side.aloneFresh || tickCount % 20 == 0 { await refreshAlone(side) }
        for side in sides where side.gap != nil && tickCount % 20 == 0 { await refreshGap(side) }
        // The assertion is down for the pill's sake: with no pill to mirror
        // (the log said an activity runs, the bar shows none) live mode has
        // nothing to do and leaves, and waits longer each time in a row. A
        // pill turned off counts here: when every pill is off, the loop's
        // stand-down (`PillsOffStandDown`) is what lets live mode go. So does
        // one with no room: it's back when the hidden icons are.
        let anyPill = sides.contains { $0.mirrors.contains { $0.misses < 3 && !$0.provisional } }
        if anyPill || card != nil {
            noPillSince = nil
            emptyStrikes = 0
            noPillStrikesAwake = 0
            playbackTry = false
        } else if let since = noPillSince {
            if Date().timeIntervalSince(since) > Self.noPillGrace {
                emptyStrikes += 1
                if !AppState.sessionAway, !playbackTry { noPillStrikesAwake += 1 }
                playbackTry = false
                let hold = min(600, 60 * pow(2, Double(emptyStrikes - 1)))
                retryNotBefore = Date().addingTimeInterval(hold)
                noPillHold = true
                holdOffWhy = "no pill was found last time — holding off (a new activity or playback ends the hold-off)"
                PelmetLog.log("livemirror: no pill to mirror for \(Int(Self.noPillGrace))s — leaving live mode, not trying again for \(Int(hold))s")
                // Nothing came while the camera or mic was live: on 27.3
                // Apple's pill would have been here, so this macOS is one
                // that takes it off the bar under an assertion. AppState
                // checks the hardware and learns it.
                appState.noPillFoundWhileLiveModeHeldTheBar()
                await exit("no pill to mirror")
                if noPillStrikesAwake >= Self.noPillStrikes { appState.liveActivityPillsMissing() }
                return
            }
        } else {
            noPillSince = Date()
        }
        if Date().timeIntervalSince(lastSummaryAt) > 10 {
            let span = Int(Date().timeIntervalSince(lastSummaryAt))
            lastSummaryAt = Date()
            for side in sides {
                PelmetLog.log("livemirror: display \(side.id) \(span)s — snapshots \(side.snapshots) so far, pills \(side.mirrors.map { "\($0.key) \($0.texts)" })")
            }
        }
    }

    // MARK: Exit

    func exit(_ reason: String) async {
        guard let appState, isActive, !exiting else { return }
        exiting = true
        changes &+= 1
        defer { exiting = false }
        hiddenOut = nil
        let started = Date()
        PelmetLog.log("livemirror: exit — \(reason)")
        // The card goes with live mode: a hold left behind would start it again.
        if card != nil { endCard("live mode left (\(reason))"); cardEnded = nil }
        // The mirrors leave first, the way the bar's own items do (the reveal
        // animation's exit); the cover stays up until the bar beneath is back.
        mirrorsLeaving = true
        noteSystemPill(false)
        for side in sides { for mirror in side.mirrors { present(mirror, false) } }
        // A display macOS draws no bar on has nothing under its cover to
        // keep: it goes now, not once the assertion is back (it sat over a
        // full-screen video, 2026-11-23).
        dropCoversWhereNoBar("exit")
        liftedReturn?.cancel()
        kept = [:]; remembered = [:]; keptPictures = [:]
        // The card goes with the pill.
        let open = await cardProbe()
        if open.open {
            PelmetLog.log("livemirror: card open (exit) — closing it")
            await pressPill("exit", name: open.owners.first { !$0.isEmpty })
        }
        if coverLifted {
            coverLifted = false
            setCoversShown(true, why: "exit")
        }
        for side in sides {
            side.trailing?.cancel()
            side.trailing = nil
            PelmetLog.log("livemirror: display \(side.id) \(side.snapshots) snapshot(s) this run")
        }
        // The « slides back and the extras leave: the cover reaches to the
        // concealed « again, where the picture ends. The mirrors stay where
        // they stand while they go.
        for side in sides where !barlessDisplays.contains(side.id) {
            if let chevron = lastChevron { side.predictedRight = coverEnd(chevron, on: side) - 1 }
            // (Not on a display that shows every icon: its Hidden icons stand
            // right of the cover, and the cover stays as it is until the bar
            // beneath is bare.)
            if !side.showsAll, let picture = side.picture { buildCover(side, left: side.coverMinX, right: picture.windowFrame.maxX, why: "exit", keepMirrors: true) }
        }
        patchesLeave()
        await appState.engine.holdLift(false)
        PelmetLog.log("livemirror: assertion back at \(Int(-started.timeIntervalSinceNow * 1000))ms")
        // The assertion is held again: the coordinator's lift tail (`endLive`)
        // has the bar from here, and a reveal in these moments is an
        // ordinary one.
        appState.transitions.liveModeActive = false
        ConcealGhostOverlay.liveModeBlocksCaptures = false
        resetRunState()
        mirrorsLeaving = true
        await appState.transitions.endLive(covers: sides.compactMap(\.cover))
        sides = []
        isActive = false
        lastChevron = nil
        PelmetLog.log("livemirror: exit done in \(Int(-started.timeIntervalSinceNow * 1000))ms")
    }
}

// MARK: - Card hold (#184)

extension LiveMirror {
    enum CardResult { case opened, leftToTheClick, failed(String) }

    /// Opens the card of the pill `identifier` names (Media controls' Now
    /// Playing) and keeps it open. On 27.3 the pill is off the bar under any
    /// assertion and its card closes with it, 0.7–1.5 s after the re-hide
    /// (measured 2026-12-14), so live mode holds the bar for as long as the
    /// card is open, whatever the Live Activities setting: it starts if it
    /// isn't running, the pill shows on its cover even if Settings turned it
    /// off, and it is pressed once it is on the bar. Live mode leaves once
    /// the card has closed, unless an activity wants it. A click while a
    /// card is held is outside the card, which closes it on its own.
    func openCard(identifier: String, wait: TimeInterval) async -> CardResult {
        guard card == nil, !cardOpening else {
            PelmetLog.log("livemirror: card hold — a click while it holds, the click closes the card")
            return .leftToTheClick
        }
        guard let appState else { return .failed("no app state") }
        cardOpening = true
        defer { cardOpening = false }
        // Opened from its copy on the cover: the click closes it, as there.
        if isActive, let hit = cardMirror(identifier), cardOpen(await cardProbe(), name: hit.mirror.copy.name) {
            PelmetLog.log("livemirror: card hold — \"\(hit.mirror.copy.name)\" card already open, the click closes it")
            return .leftToTheClick
        }
        card = CardHold(identifier: identifier)
        PelmetLog.log("livemirror: card hold — \(isActive ? "live mode is up" : "live mode starts") for \(identifier)")
        if isActive {
            applyHiddenActivities()
            for side in sides { layoutMirrors(side) }
        } else if appState.isRevealed {
            // Live mode only takes a hidden bar.
            appState.concealNow()
        }
        if loop == nil { startLoop() }
        kick()
        let deadline = Date().addingTimeInterval(wait)
        var found: (side: Side, mirror: PillMirror)?
        while Date() < deadline, card != nil {
            if isActive, !entering, !exiting, !handingOver, let hit = cardMirror(identifier) { found = hit; break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        guard let found else {
            let why: String
            if !isActive { why = await cannotEnter() ?? (lastBlockedWhy.isEmpty ? "live mode didn't start in \(wait)s" : lastBlockedWhy) }
            else { why = "no \(identifier) pill on the bar" }
            endCard(why)
            return .failed(why)
        }
        let name = found.mirror.copy.name
        let result = await pressPill("card hold", side: found.side, name: found.mirror.key, opens: true)
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(100))
            if cardOpen(await cardProbe(), name: name) {
                PelmetLog.log("livemirror: card hold — \"\(name)\" card open \(Int(-(card?.started.timeIntervalSinceNow ?? 0) * 1000))ms after the click")
                watchCard(name: name)
                return .opened
            }
        }
        endCard("the press (\(result)) opened no card within 1.2s")
        return .failed("no card")
    }

    private func cardMirror(_ identifier: String) -> (side: Side, mirror: PillMirror)? {
        for side in sides {
            if let mirror = side.mirrors.first(where: { $0.copy.identifier == identifier && !$0.provisional && $0.misses < 3 }) {
                return (side, mirror)
            }
        }
        return nil
    }

    /// The card is open and is this pill's, or one whose owner AX doesn't name.
    private func cardOpen(_ probe: (open: Bool, owners: [String], detail: String), name: String) -> Bool {
        probe.open && (probe.owners.contains(name) || probe.owners.allSatisfy(\.isEmpty))
    }

    /// Two reads a quarter second apart with the card gone end the hold.
    private func watchCard(name: String) {
        cardWatch?.cancel()
        cardWatch = Task { @MainActor [weak self] in
            var closedReads = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.card != nil, !Task.isCancelled else { return }
                guard self.isActive || self.entering else { self.endCard("live mode left"); return }
                closedReads = self.cardOpen(await self.cardProbe(), name: name) ? 0 : closedReads + 1
                if closedReads >= 2 { self.endCard("the card closed"); return }
            }
        }
    }

    private func endCard(_ why: String) {
        guard let held = card else { return }
        card = nil
        cardWatch?.cancel(); cardWatch = nil
        // Named on the exit it leads to; live mode kept for an activity has none.
        cardEnded = (wanted && enabled) ? nil : why
        PelmetLog.log("livemirror: card hold ends — \(why), after \(Int(-held.started.timeIntervalSinceNow * 1000))ms")
        if isActive {
            applyHiddenActivities()
            for side in sides { layoutMirrors(side) }
        }
    }
}
