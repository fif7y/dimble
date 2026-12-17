// OverflowToggle.swift
// The native overflow toggle («): a MenuBarAgent-owned AXButton, described
// "Show Hidden Menu Bar Items" collapsed / "Hide Menu Bar Items" expanded.
// It sits in no AX hierarchy, only a position hit-test finds it — through
// the AGENT's own app element, which works with any app frontmost (the
// systemwide hit-test is shadowed by the frontmost app's menu bar; probed
// 2026-09-20). Expanding it gives the trapped items real frames LEFT OF
// THE NOTCH and shifts the visible run ~38pt; the state holds under a
// cover, with the pointer away and another app clicked. AXPress is refused;
// only a real HID click toggles it (ItemMover.shieldedClick). Apply expands
// it only when a drawn edit names a trapped icon, and collapses it after.

import AppKit
import ApplicationServices
import PelmetCore
import PelmetEngine

/// The «'s description is localized by the agent (the system language, not
/// Pelmet's), so both labels are matched against every translation in
/// MenuBarAgent's own strings table; English is always seeded.
nonisolated enum OverflowToggleLabels {
    static let showKey = "menuBar.showOverflowItemsAccessibilityLabel"
    static let hideKey = "menuBar.hideOverflowItemsAccessibilityLabel"
    static let englishShow = "Show Hidden Menu Bar Items"
    static let englishHide = "Hide Menu Bar Items"

    struct Table: Sendable {
        let show: Set<String>
        let hide: Set<String>
    }

    static let defaultURL = URL(fileURLWithPath:
        "/System/Library/CoreServices/MenuBarAgent.app/Contents/Resources/MenuBarCore.loctable")

    static let table: Table = load(at: defaultURL) ?? Table(show: [englishShow], hide: [englishHide])

    static func load(at url: URL) -> Table? {
        guard let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        var show: Set<String> = [englishShow]
        var hide: Set<String> = [englishHide]
        for (_, value) in root {
            guard let strings = value as? [String: Any] else { continue }
            if let s = strings[showKey] as? String { show.insert(s) }
            if let h = strings[hideKey] as? String { hide.insert(h) }
        }
        return Table(show: show, hide: hide)
    }

    /// nil = not the toggle. true = expanded (the label offers to hide).
    static func expandedState(forDescription desc: String) -> Bool? {
        let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
        if table.hide.contains(d) { return true }
        if table.show.contains(d) { return false }
        return nil
    }
}

@MainActor
enum OverflowToggle {
    // AXUIElement is a thread-safe CF ref — safe to hop actors with.
    nonisolated struct Toggle: @unchecked Sendable {
        let element: AXUIElement
        let frame: CGRect
        let expanded: Bool
    }

    /// The « by its label among the agent's own extras, else a sweep of the
    /// primary band. Nil when the bar does not overflow: the « is on the
    /// bar only while something is behind it (measured 2026-10-19, #81).
    nonisolated static func find() -> Toggle? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
        else { return nil }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        return listed(in: app).first ?? sweep(app)
    }

    /// Whether the « is open now, by its label only: the rehide reads it on
    /// the main thread, where the sweep's 200-odd hit-tests don't belong.
    /// Nil when the bar has none.
    nonisolated static func isExpanded() -> Bool? {
        listedToggle()?.expanded
    }

    /// The « by its label only, nil when the bar has none. The sweep is for
    /// a pass; a read on every walk or every missed drag stays to the label
    /// (the sweep is about 230 AX hit-tests, review 2026-10-19).
    nonisolated static func listedToggle() -> Toggle? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
        else { return nil }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return listed(in: app).first
    }

    /// Every « the agent lists, by its label: with a bar on each display,
    /// the first listed can be another display's (review, 2026-10-20).
    nonisolated static func listedToggles() -> [Toggle] {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
        else { return [] }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return listed(in: app, all: true)
    }

    /// Every « on the bar of the display at `bounds`, by its label. The
    /// AXMenuBar is the focused display's: with the LG's app in front it
    /// listed no « for the built-in's bar, while the built-in's two bar
    /// windows still did (2026-11-20). So both are read, the windows only
    /// when they sit on that display.
    nonisolated static func toggleFrames(onDisplay bounds: CGRect) -> [CGRect] {
        readToggles(onDisplay: bounds).frames
    }

    /// `answered`: false when the agent left a bar's read without an answer
    /// (it can for seconds after the hide lifts), so no « in `frames` is no
    /// word on the bar.
    nonisolated static func readToggles(onDisplay bounds: CGRect) -> (frames: [CGRect], answered: Bool) {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: PelmetBundle.agentID).first
        else { return ([], false) }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let onDisplay = { (f: CGRect) in bounds.contains(CGPoint(x: f.midX, y: f.midY)) }
        var frames = listed(in: app, all: true).map(\.frame).filter { $0.width > 0 && onDisplay($0) }
        var windowsV: CFTypeRef?
        var answered = axCopyAttribute(app, kAXChildrenAttribute as CFString, &windowsV) == .success
        for window in (windowsV as? [AXUIElement]) ?? [] {
            AXUIElementSetMessagingTimeout(window, 0.25)
            guard let wf = currentFrame(of: window) else {
                var posV: CFTypeRef?
                if axCopyAttribute(window, kAXPositionAttribute as CFString, &posV) == .cannotComplete { answered = false }
                continue
            }
            guard onDisplay(wf) else { continue }
            var kidsV: CFTypeRef?
            if axCopyAttribute(window, kAXChildrenAttribute as CFString, &kidsV) == .cannotComplete { answered = false }
            for kid in (kidsV as? [AXUIElement]) ?? [] {
                AXUIElementSetMessagingTimeout(kid, 0.25)
                guard state(of: kid) != nil, let f = currentFrame(of: kid), f.width > 0, onDisplay(f),
                      !frames.contains(f) else { continue }
                frames.append(f)
            }
        }
        return (frames, answered)
    }

    /// The agent lists the « with its extras. The sweep below stops 200pt
    /// short of the right edge, and on a bar with few icons the « sits
    /// nearer the clock than that (x=1614 on the 1800pt built-in, #81).
    nonisolated private static func listed(in app: AXUIElement, all: Bool = false) -> [Toggle] {
        var barV: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXExtrasMenuBarAttribute as CFString, &barV) == .success,
              let barV, CFGetTypeID(barV) == AXUIElementGetTypeID() else { return [] }
        // A timeout set on the app element stays on it: the elements read
        // from it take the default 6s each.
        let bar = barV as! AXUIElement
        AXUIElementSetMessagingTimeout(bar, 0.25)
        var kidsV: CFTypeRef?
        AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &kidsV)
        var toggles: [Toggle] = []
        for kid in (kidsV as? [AXUIElement]) ?? [] {
            AXUIElementSetMessagingTimeout(kid, 0.25)
            guard let expanded = state(of: kid) else { continue }
            toggles.append(Toggle(element: kid, frame: currentFrame(of: kid) ?? .zero, expanded: expanded))
            if !all { break }
        }
        return toggles
    }

    /// Sweep the primary band through the agent's app element. ~3pt steps
    /// cannot skip the ~17pt button.
    nonisolated private static func sweep(_ app: AXUIElement) -> Toggle? {
        guard let screen = NSScreen.screens.first else { return nil }
        var x = screen.frame.midX
        while x < screen.frame.maxX - 200 {
            defer { x += 3 }
            var el: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(x), 12, &el) == .success, let el else { continue }
            var roleV: CFTypeRef?
            axCopyAttribute(el, kAXRoleAttribute as CFString, &roleV)
            guard roleV as? String == "AXButton" else { continue }
            guard let expanded = state(of: el) else { continue }
            return Toggle(element: el, frame: currentFrame(of: el) ?? .zero, expanded: expanded)
        }
        return nil
    }

    nonisolated static func state(of element: AXUIElement) -> Bool? {
        var descV: CFTypeRef?
        axCopyAttribute(element, kAXDescriptionAttribute as CFString, &descV)
        return (descV as? String).flatMap(OverflowToggleLabels.expandedState(forDescription:))
    }

    nonisolated private static func currentFrame(of element: AXUIElement) -> CGRect? {
        var posV: CFTypeRef?
        var sizeV: CFTypeRef?
        guard axCopyAttribute(element, kAXPositionAttribute as CFString, &posV) == .success,
              axCopyAttribute(element, kAXSizeAttribute as CFString, &sizeV) == .success
        else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        AXValueGetValue(posV as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeV as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    /// Click until the toggle reads `expanded` (two tries: the collapse
    /// click missed once in three probe runs). Returns the toggle when the
    /// state was reached, nil when there is no « or it would not flip.
    private static func set(expanded: Bool, _ toggle: Toggle) async -> Bool {
        // Live state, never the one captured at find(): the collapse after
        // the first live pass compared against "collapsed" and returned
        // without a click, leaving the « open (2026-09-21 07:00).
        if state(of: toggle.element) == expanded { return true }
        for attempt in 1...2 {
            let frame = currentFrame(of: toggle.element) ?? toggle.frame
            guard frame != .zero else { return false }
            let at = CGPoint(x: frame.midX, y: frame.midY)
            // #150: every caller clicks the « under a bar cover — a press
            // begins its cover before it expands the « (ItemPress), and a
            // quiet Apply pass runs under one throughout. A cover takes the
            // click, so the « never flips: the same thing that made an
            // item's press show nothing in #142, where the fix was to let
            // the covers pass the click through. The « needs it too.
            ConcealGhostOverlay.everyCoverPassesClicks(true)
            // The window server commits `ignoresMouseEvents` a frame or two
            // late, so the click waits for it exactly as a press does.
            try? await Task.sleep(for: .milliseconds(40))
            PelmetLog.log("overflow«: click \(attempt) at \(Int(at.x)),\(Int(at.y)) → \(ItemPress.whatIsAt(at))")
            var owner: pid_t = 0
            AXUIElementGetPid(toggle.element, &owner)
            let click = await ItemMover.shieldedClick(at: at, owner: owner > 0 ? owner : nil)
            if let waited = click.waited {
                PelmetLog.log("overflow«: click \(attempt) waited \(waited)ms for the hidden bar to come down")
            }
            ConcealGhostOverlay.everyCoverPassesClicks(false)
            try? await Task.sleep(for: AppTiming.overflowExpandSettle)
            let now = state(of: toggle.element)
            PelmetLog.log("overflow«: click \(attempt) → \(now.map { $0 ? "expanded" : "collapsed" } ?? "gone")")
            if now == expanded { return true }
            if now == nil { return !expanded }
        }
        return false
    }

    /// A pass expanded the « and could not collapse it (the bar de-crowded
    /// and took the toggle away first, or the click missed): the next pass
    /// that finds it expanded owns it and collapses it after. Persisted —
    /// the agent keeps the state across Pelmet relaunches.
    private static let leftExpandedKey = "pelmet.overflowLeftExpanded"
    private static var leftExpanded: Bool {
        get { UserDefaults.standard.bool(forKey: leftExpandedKey) }
        set { UserDefaults.standard.set(newValue, forKey: leftExpandedKey) }
    }

    /// Expand for a pass. Returns the toggle to collapse afterwards, nil
    /// when nothing was expanded (no «, expanded by the user, or the click
    /// would not take).
    static func expandForPass() async -> Toggle? {
        guard let toggle = find() else {
            PelmetLog.log("overflow«: no toggle on the bar")
            return nil
        }
        if toggle.expanded {
            if leftExpanded {
                PelmetLog.log("overflow«: already expanded (left by an earlier pass) — collapses after")
                return toggle
            }
            PelmetLog.log("overflow«: already expanded by the user — left as is")
            return nil
        }
        guard await set(expanded: true, toggle) else { return nil }
        leftExpanded = true
        return toggle
    }

    /// Any whole-bar pass that does not need the «: put back what an
    /// earlier pass left open, while the bar is revealed and the toggle
    /// on it.
    static func collapseIfLeftExpanded() async {
        guard leftExpanded, let toggle = find() else { return }
        guard toggle.expanded else { leftExpanded = false; return }
        PelmetLog.log("overflow«: left expanded by an earlier pass — collapsing")
        if await set(expanded: false, toggle) { leftExpanded = false }
    }

    static func collapseAfterPass(_ toggle: Toggle) async {
        // The pass may have de-crowded the bar and taken the « with it; the
        // agent still remembers it expanded, so the flag stays for the next
        // pass that sees the toggle again.
        guard state(of: toggle.element) == true else {
            PelmetLog.log("overflow«: gone after the pass — collapses at the next pass that finds it")
            return
        }
        if await set(expanded: false, toggle) { leftExpanded = false }
    }
}
