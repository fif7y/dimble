// ClockClickRelay.swift
// Clicking the clock opens Notification Center — unless a hide assertion is
// held, in which case ControlCenter's clock module silently refuses (any
// visibility restriction, any origin, any allowlist; probe-proven
// 2026-09-03). Pelmet can't reach NC itself (every NC service is behind a
// private entitlement) and can't fake the two-finger swipe (recognized
// in-process from raw multitouch frames). What works: intercept the
// physical click with an event tap, drop the assertion, replay the click,
// re-acquire. Hidden icons flash in and out for ~0.5s — the agent finishes
// its reveal animation before the re-acquire applies, whatever the delay.
//
// The tap callback is pure geometry (no AX, no actor hops): it swallows a
// plain or ⌥ left-click on the clock and hands the point to the main thread,
// which runs the blink and replays the click tagged as synthetic so the
// tap lets it through. The physical mouse-up that follows is swallowed too;
// the replay carries its own up.

import AppKit
import PelmetCore
import PelmetEngine

// Runs off the main actor: the tap callback fires on the relay thread and
// the app target defaults to MainActor isolation (an inferred @MainActor
// closure trapped there on first event). State is lock-guarded.
nonisolated final class ClockClickRelay: @unchecked Sendable {
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private let lock = NSLock()
    /// Clock geometry from the AX frame (top-left origin, same space as
    /// CGEvent locations). Mirrored to every display by right-edge inset:
    /// the bar mirrors, so the clock sits the same distance from the right
    /// edge on each screen.
    private var insetFromRight: CGFloat?
    private var width: CGFloat = 0
    private var bandHeight: CGFloat = 0
    private var enabled = false
    /// A physical mouse-down was swallowed; eat the matching mouse-up —
    /// but only its own. The flag used to be a bare Bool: if the up ever
    /// slipped past the tap (the tap re-enabling after a timeout is one
    /// way), the NEXT up anywhere was eaten and that app never saw the
    /// button let go — text selecting under a pointer nobody was holding
    /// (#27). A deadline bounds it, and any later mouse-down clears it: a
    /// new press means the old release has come and gone. Worst case the
    /// app gets one extra release, which is harmless.
    private var swallowUpUntil: Date?
    private static let swallowUpWindow: TimeInterval = 1
    /// A swallowed press past the clock's right edge, not yet a click: it
    /// is relayed at its release, or handed back as the start of a drag
    /// once the pointer moves `dragSlop` away. Relayed at the press, a
    /// screenshot selection dragged from the screen's corner never began,
    /// and the release opened Notification Center (#187).
    private struct HeldPress {
        let location: CGPoint
        let target: CGPoint
        let flags: CGEventFlags
        let option: Bool
    }
    private var heldPress: HeldPress?
    private static let dragSlop: CGFloat = 4
    private var _lastMouseDownDisplay: CGDirectDisplayID?
    /// (replay target on the clock, where the physical click landed, ⌥ held)
    private let onClick: @MainActor (CGPoint, CGPoint, Bool) -> Void
    /// The hiding request is already let go (the pointer came to rest on the
    /// clock, `AppState.clockApproached`): the next click on the clock itself
    /// is not taken, macOS answers it as it would with Dimble quit. One
    /// click only: the one after it closes the panel, and that is relayed.
    private var passNative = false
    /// A click passed as it was (⌥ held).
    private let onNativeClick: @MainActor (Bool) -> Void

    /// The display the last physical click landed on. macOS draws the bar
    /// at full intensity on the display it considers active — where the
    /// user last clicked — and dims the others, so this is the transition
    /// pictures' "active display": a picture taken while another display
    /// was active paints the wrong intensity (Gab, 2026-09-16: click the
    /// chevron on a dimmed bar and every icon blinks bright as the cover
    /// lifts). This tap is the only session-wide click observer Pelmet has;
    /// a global NSEvent monitor never sees clicks on Pelmet's own items.
    var lastMouseDownDisplay: CGDirectDisplayID? { lock.withLock { _lastMouseDownDisplay } }

    /// The display of the last press macOS itself received: the user's that
    /// passed, and Pelmet's own posted ones. Unlike `lastMouseDownDisplay`
    /// it leaves out the clock clicks this tap swallows, and macOS opens
    /// Notification Center on this display whatever clock is pressed
    /// (measured 2026-11-30: external bar clicked, the built-in's clock
    /// pressed, the panel slid in on the external; a real click on the
    /// built-in first, and it slid in there). nil until the first one.
    private var _macPressDisplay: CGDirectDisplayID?

    /// Whether a press on the clock for a click at `point` would open the
    /// panel on another display than the one clicked. False while no press
    /// has been seen: nothing says the press is wrong, and it was the only
    /// path before.
    func pressOpensElsewhere(clickedAt point: CGPoint) -> Bool {
        lock.withLock { opensElsewhere(point) }
    }

    /// Under the lock.
    private func opensElsewhere(_ point: CGPoint) -> Bool {
        guard let active = _macPressDisplay, let clicked = Self.display(under: point) else { return false }
        return active != clicked
    }

    private func notePressReachedMac(at point: CGPoint) {
        guard let display = Self.display(under: point) else { return }
        lock.withLock { _macPressDisplay = display }
    }

    init(
        onClick: @escaping @MainActor (CGPoint, CGPoint, Bool) -> Void,
        onNativeClick: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.onClick = onClick
        self.onNativeClick = onNativeClick
    }

    /// The next click on the clock passes as it is.
    func passNextClickNative() {
        lock.withLock { passNative = true }
    }

    /// Clicks are taken again. False when a click has already passed: the
    /// tap takes the pass with it, and its report may still be on its way
    /// to the main thread.
    func endPassNative() -> Bool {
        lock.withLock {
            defer { passNative = false }
            return passNative
        }
    }

    /// The tap runs either way — it is also the active-display observer
    /// (`lastMouseDownDisplay`); `on` only decides whether plain clock clicks
    /// are swallowed and relayed (the `clockClickOpensNotificationCenter`
    /// setting). ⌥-clicks are relayed either way.
    func setEnabled(_ on: Bool) {
        lock.withLock { enabled = on }
        if tap == nil { startTap() }
    }

    /// Called with the latest engine snapshot's clock frame (nil when the
    /// clock isn't in the walk — locked screen, empty AX).
    @MainActor func updateClockFrame(_ frame: CGRect?) {
        guard let frame, let main = NSScreen.screens.first else { return }
        // Measure the inset against the display the frame is on, not the
        // main one: the walk can hand back another display's copy of the
        // clock (#27), and a main-width inset from a frame on the display
        // beside it put the clock off every screen — clicks passed
        // through untouched, and the agent refused them.
        let bounds = Self.display(under: CGPoint(x: frame.midX, y: frame.midY)).map(CGDisplayBounds)
            ?? CGRect(origin: .zero, size: main.frame.size)
        let inset = bounds.maxX - frame.maxX
        let moved: Bool = lock.withLock {
            defer {
                insetFromRight = inset
                width = frame.width
                bandHeight = max(frame.maxY - bounds.minY, main.frame.maxY - main.visibleFrame.maxY)
            }
            return insetFromRight.map { abs($0 - inset) >= 1 } ?? true || abs(width - frame.width) >= 1
        }
        // The zone's geometry, logged when it moves: a press read as on the
        // clock where the strip past it should have held it (2026-11-30).
        if moved {
            PelmetLog.log("clock: zone inset \(Int(inset)) width \(Int(frame.width)) from frame x \(Int(frame.minX))…\(Int(frame.maxX)) y \(Int(frame.minY)) on bounds x \(Int(bounds.minX))…\(Int(bounds.maxX))")
        }
    }

    /// The clock is hidden: its spot now belongs to whatever the bar
    /// reflowed into it. The zone kept from its last frame swallowed
    /// Control Center's clicks there, and each ran a blink with no clock to
    /// press and no cover, every hidden icon flashing by (#93). The zone
    /// goes and clicks there stay native. A nil frame alone keeps it: a
    /// locked screen's empty walk says nothing about where the clock is.
    @MainActor func clockConcealed() {
        let hadZone = lock.withLock {
            defer { insetFromRight = nil; width = 0 }
            return insetFromRight != nil
        }
        if hadZone { PelmetLog.log("clock: hidden — click zone cleared, clicks there stay native") }
    }

    func stop() {
        lock.withLock { enabled = false }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let tapRunLoop, let tapSource {
            CFRunLoopRemoveSource(tapRunLoop, tapSource, .commonModes)
            CFRunLoopStop(tapRunLoop)
        }
        self.tap = nil
        tapSource = nil
        tapRunLoop = nil
    }

    // MARK: - Tap

    private func startTap() {
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
            | (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let relay = Unmanaged<ClockClickRelay>.fromOpaque(userInfo).takeUnretainedValue()
                return relay.handle(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            PelmetLog.log("clock: relay tap unavailable — clock clicks stay native")
            return
        }
        self.tap = tap
        let thread = Thread { [weak self] in
            guard let self, let tap = self.tap else { return }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.tapSource = source
            self.tapRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.name = "pelmet.clock-relay"
        thread.start()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Auto-disable notifications must re-enable or the tap dies silently.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // Whatever passed while the tap was down included the up.
            lock.withLock { swallowUpUntil = nil; heldPress = nil }
            return Unmanaged.passUnretained(event)
        }
        // Pelmet's own posted events (this relay's replay, placement drags).
        if event.getIntegerValueField(.eventSourceUserData) == SyntheticInput.tag {
            if type == .leftMouseDown || type == .rightMouseDown { notePressReachedMac(at: event.location) }
            return Unmanaged.passUnretained(event)
        }
        let location = event.location
        // A drag is never a press of its own: it only decides a held one.
        // Before the press is handed back, nothing downstream has seen it,
        // so the drag's first steps go too.
        if type == .leftMouseDragged {
            enum Step { case pass, swallow, handOff(HeldPress) }
            let step: Step = lock.withLock {
                guard let held = heldPress else { return .pass }
                guard hypot(location.x - held.location.x, location.y - held.location.y) >= Self.dragSlop else { return .swallow }
                heldPress = nil
                swallowUpUntil = nil
                return .handOff(held)
            }
            switch step {
            case .pass: return Unmanaged.passUnretained(event)
            case .swallow: return nil
            case .handOff(let held):
                Self.handOff(held, drag: event)
                Task { @MainActor in PelmetLog.log("clock: a drag from past the clock — press handed back, not relayed (#187)") }
                return nil
            }
        }
        var option = false
        var held = false
        var passedNative: String?
        var native = false
        var released: HeldPress?
        let decision: Bool = lock.withLock {
            if type == .leftMouseUp {
                defer { swallowUpUntil = nil }
                if let press = heldPress {
                    heldPress = nil
                    released = press
                    return true
                }
                return swallowUpUntil.map { Date() < $0 } ?? false
            }
            swallowUpUntil = nil
            heldPress = nil
            if let display = Self.display(under: location) { _lastMouseDownDisplay = display }
            // Only a plain left click is the clock's; a right-click passes.
            guard type == .leftMouseDown, isOnClock(location) else { return false }
            // Modifier clicks keep their native meaning (⌘-drag reorders),
            // all but ⌥ alone: ⌥-click is the clock's Do Not Disturb toggle,
            // refused like its plain click while the assertion is held (#92).
            let modifiers = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
            guard modifiers.isEmpty || modifiers == .maskAlternate else { return false }
            option = modifiers == .maskAlternate
            // The setting is about a plain click. A ⌥-click left native is
            // refused all the same, so it is relayed with the setting off
            // too (#92, on 0.3.3-beta.2).
            guard enabled || option else { return false }
            // The request is already let go: a click on the clock itself
            // goes to macOS untouched. One past its right edge is still
            // the capture dot's, and held as below.
            if passNative, clockCenter(near: location) == nil {
                passNative = false
                native = true
                return false
            }
            // Past the clock's right edge, the press is held until it is a
            // click or a drag (#187). Where the press never keeps the panel
            // open, it is not taken at all: opening from there meant a click
            // replayed on the clock, the pointer pulled to the clock and back
            // on every click in the screen's corner (#187, macOS 27.2.1).
            // A lit capture dot answers that click with its own popover.
            // So it is on a display macOS doesn't hold active: the press
            // would open the panel on the other one, and the click itself
            // is what makes this one active for the next.
            if let target = clockCenter(near: location) {
                if Self.pressNeverOpensPanel {
                    passedNative = "the press doesn't keep the panel open on this macOS"
                    return false
                }
                if opensElsewhere(location) {
                    passedNative = "macOS holds another display active, the press would open the panel there"
                    return false
                }
                heldPress = HeldPress(location: location, target: target, flags: event.flags, option: option)
                held = true
            }
            swallowUpUntil = Date().addingTimeInterval(Self.swallowUpWindow)
            return true
        }
        if let passedNative {
            Task { @MainActor in PelmetLog.log("clock: click past the clock left native — \(passedNative) (#187)") }
        }
        guard decision else {
            if native { Task { @MainActor [onNativeClick, option] in onNativeClick(option) } }
            if type == .leftMouseDown || type == .rightMouseDown { notePressReachedMac(at: location) }
            return Unmanaged.passUnretained(event)
        }
        if let released {
            Task { @MainActor [onClick] in onClick(released.target, released.location, released.option) }
        } else if type == .leftMouseDown, !held {
            Task { @MainActor [onClick, option] in onClick(location, location, option) }
        }
        return nil
    }

    /// A held press turned into a drag: the press goes out where it
    /// landed, then this drag, both tagged so the tap lets them through.
    /// A posted event takes the cursor to its location, so the press alone
    /// would pull the pointer back to where it went down; the drag after it
    /// puts it where the hand is.
    private static func handOff(_ press: HeldPress, drag: CGEvent) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = SyntheticInput.tag
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: press.location, mouseButton: .left),
              let moved = drag.copy()
        else { return }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.flags = press.flags
        moved.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.tag)
        down.post(tap: .cghidEventTap)
        moved.post(tap: .cghidEventTap)
    }

    /// Pure geometry under the lock: the display containing the point, then
    /// the clock's right-edge inset on that display. The zone runs from the
    /// clock's left edge to the display's right edge: the strip past the
    /// clock holds only the privacy dot, whose native click is a popover
    /// naming the app capturing the screen — Pelmet itself, on any Mac it
    /// runs on — and it sits a few points from the clock, so a click there
    /// is a clock click that landed wide (Gab, 2026-09-19). The replay
    /// goes to the clock's centre (`clockCenter(near:)`).
    private func isOnClock(_ point: CGPoint) -> Bool {
        guard let insetFromRight, width > 0, bandHeight > 0 else { return false }
        guard let display = Self.display(under: point) else { return false }
        let bounds = CGDisplayBounds(display)
        guard point.y >= bounds.minY, point.y < bounds.minY + bandHeight else { return false }
        let maxX = bounds.maxX - insetFromRight
        return point.x >= maxX - width
    }

    /// Where the replay lands for a swallowed click past the clock's right
    /// edge (the dot zone): the clock's centre on that display, so it opens
    /// Notification Center the way a click on the clock does. nil for a
    /// click on the clock itself — that one replays where it landed.
    private func clockCenter(near point: CGPoint) -> CGPoint? {
        guard let insetFromRight, width > 0, bandHeight > 0,
              let display = Self.display(under: point) else { return nil }
        let bounds = CGDisplayBounds(display)
        let clockMaxX = bounds.maxX - insetFromRight
        guard point.x >= clockMaxX else { return nil }
        return CGPoint(x: clockMaxX - width / 2, y: bounds.minY + bandHeight / 2)
    }

    /// The clock under `point` by the tap's own geometry: where a replayed
    /// click can land without moving the pointer. A posted click drags the
    /// cursor to its own location, so a replay at where the click LANDED
    /// yanked a hand that had moved on back to that spot ~250ms later, and
    /// one at the clock's centre pulled it there and back (#74). The live
    /// pointer is the replay point whenever it is still on the clock.
    /// Opening needs the clock itself (a click in the dot zone past it is
    /// the dot's); closing takes the whole zone, the panel dismisses on any
    /// click outside it and the dot's popover never shows for that one
    /// (probed 2026-10-02: tagged click on the lit indicator, panel gone,
    /// no popover).
    func isOnClock(_ point: CGPoint, dotZoneIncluded: Bool) -> Bool {
        lock.withLock {
            guard isOnClock(point) else { return false }
            guard !dotZoneIncluded, let insetFromRight, let display = Self.display(under: point) else { return true }
            return point.x < CGDisplayBounds(display).maxX - insetFromRight
        }
    }

    static func display(under point: CGPoint) -> CGDirectDisplayID? {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1 else { return nil }
        return display
    }

    // MARK: - Replay

    /// The clock's AX press, for a click that landed in the dot zone: it
    /// opens Notification Center without any mouse event, so the pointer
    /// stays where the user put it (a click replayed at the clock's centre
    /// dragged the cursor there, and the move posted to bring it back rang
    /// the system alert — 2026-09-19). Works only with the assertion
    /// dropped, exactly like the click (probed both ways 2026-09-19).
    /// False when the element under the clock is not the clock.
    /// The physical left button as the HID layer sees it — swallowed events
    /// or not. Bounded: a stuck reading must not hold the blink open.
    @MainActor static func waitForButtonRelease(deadline: TimeInterval = 0.6) async {
        let end = Date().addingTimeInterval(deadline)
        while Date() < end, CGEventSource.buttonState(.hidSystemState, button: .left) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Whether a shortcut has a key besides ⌥ still to come up.
    static func keyHeldBesideOption(flags: CGEventFlags, keyDown: Bool) -> Bool {
        flags.contains(.maskAlternate)
            && (keyDown || !flags.isDisjoint(with: [.maskCommand, .maskControl, .maskShift]))
    }

    /// A shortcut's key as `CGEventSource.keyState` takes it. One turned off
    /// has none: `HotkeySpec.off` is too big for a `CGKeyCode`.
    static func virtualKey(_ spec: HotkeySpec?) -> CGKeyCode? {
        spec.flatMap { CGKeyCode(exactly: $0.keyCode) }
    }

    /// Notification Center's process. A window's `kCGWindowOwnerName` is the
    /// app's name in the user's language — "알림 센터" on a Korean Mac — so
    /// matching "Notification Center" only ever worked on English systems.
    /// Elsewhere every check read the panel as closed: the shortcut pressed
    /// again 0.6s after a panel that had fully opened, closing it, and the
    /// panel's windows were counted as backdrop. The bundle id is the same
    /// in every language.
    static let notificationCenterBundleID = "com.apple.notificationcenterui"

    static func notificationCenterPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: notificationCenterBundleID).first?.processIdentifier
    }

    /// Whether a window-list entry is Notification Center's, by its owner's
    /// pid. Without a pid (the process not found) the English name stands in,
    /// which is what was matched before.
    static func isNotificationCenterWindow(_ window: [String: Any], pid: pid_t?) -> Bool {
        if let pid {
            return (window[kCGWindowOwnerPID as String] as? Int32) == pid
        }
        return window[kCGWindowOwnerName as String] as? String == "Notification Center"
    }

    /// Window numbers that read as the open panel and were not: a click that
    /// closed it left one on screen 0.6s later (#81: 7–20 closes in a row
    /// with the panel shut, so it never opened). They are skipped until the
    /// window leaves the on-screen list.
    @MainActor static var phantomWindows: Set<CGWindowID> = []
    /// The windows the last positive read named, so the polling loops log a
    /// reading once instead of every 30ms.
    @MainActor private static var lastReadOpen: [CGWindowID] = []

    static func windowNumber(_ window: [String: Any]) -> CGWindowID? {
        (window[kCGWindowNumber as String] as? Int).flatMap { CGWindowID(exactly: $0) }
    }

    /// The windows in `windows` that make Notification Center's panel read
    /// as open: its process, a real layer, taller than 300, visible, and not
    /// one marked phantom. Desktop widgets belong to the same process at the
    /// desktop layer (Gab's "Up Next", 360pt tall), so the layer is part of
    /// the test (2026-09-22: without it this read true all day, the press
    /// retry never ran and the #51 shade stayed on from the first frame);
    /// the alpha leaves out a window kept on the list at zero.
    static func panelWindows(in windows: [[String: Any]], pid: pid_t?, ignoring phantoms: Set<CGWindowID>) -> [[String: Any]] {
        windows.filter { window in
            guard isNotificationCenterWindow(window, pid: pid),
                  let layer = window[kCGWindowLayer as String] as? Int, layer >= 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let height = bounds["Height"], height > 300,
                  ((window[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01 else { return false }
            if let number = windowNumber(window), phantoms.contains(number) { return false }
            return true
        }
    }

    /// Notification Center's panel is on screen: its process shows one
    /// display-sized window while open, and while a notification is up.
    @MainActor static func notificationCenterIsOpen() -> Bool {
        !panelWindowsOnScreen().isEmpty
    }

    /// The display Notification Center's panel is open on, nil while it is
    /// closed.
    @MainActor static func panelDisplay() -> CGDirectDisplayID? {
        guard let bounds = panelWindowsOnScreen().first?[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"] else { return nil }
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: x + width / 2, y: y + height / 2), 1, &id, &count)
        return count > 0 ? id : CGMainDisplayID()
    }

    /// A close click went out and, 0.6s on, the panel still reads open: the
    /// windows that say so are no panel. Marked phantom, the next click takes
    /// the open path. Returns their numbers, empty when it has closed.
    @MainActor static func markOpenWindowsPhantom() async -> [CGWindowID] {
        guard await contentOffMain() != .panel else { return [] }
        let numbers = panelWindowsOnScreen().compactMap(windowNumber)
        phantomWindows.formUnion(numbers)
        return numbers
    }

    /// The same answer as `notificationCenterIsOpen`, with the window's
    /// content read off the main thread. Notification Center answers in 2 to
    /// 6ms at rest and in about 200 while its panel slides in (measured
    /// 2026-12-29), which is when the waits after a press ask.
    /// - newWindowIsPanel: no window of its was listed when the press went
    ///   out, so one that shows now is the panel, and nothing is read.
    @MainActor static func panelIsOpen(newWindowIsPanel: Bool = false) async -> Bool {
        guard !listedWindows().isEmpty else { return !openWindows(among: [], content: nil).isEmpty }
        let content = newWindowIsPanel ? nil : await contentOffMain()
        return !openWindows(among: listedWindows(), content: content).isEmpty
    }

    /// One of Notification Center's windows is listed: its panel, or a
    /// notification.
    @MainActor static var panelWindowListed: Bool { !listedWindows().isEmpty }

    private static func contentOffMain() async -> PanelContent? {
        await Task.detached(priority: .userInitiated) { panelContent() }.value
    }

    @MainActor private static func panelWindowsOnScreen() -> [[String: Any]] {
        let listed = listedWindows()
        return openWindows(among: listed, content: listed.isEmpty ? nil : panelContent())
    }

    /// Notification Center's windows that can be its panel, the phantom ones
    /// too.
    @MainActor private static func listedWindows() -> [[String: Any]] {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        // A phantom is forgotten once its window has left the list, so a real
        // panel window that only shows while open is never ignored for good.
        if !phantomWindows.isEmpty {
            phantomWindows.formIntersection(windows.compactMap(windowNumber))
        }
        return panelWindows(in: windows, pid: notificationCenterPID(), ignoring: [])
    }

    /// `listed` by what the window holds: all of them for the panel, none
    /// for a notification, and the ones not marked phantom when it can't say.
    @MainActor private static func openWindows(among listed: [[String: Any]], content: PanelContent?) -> [[String: Any]] {
        var open = listed
        if !open.isEmpty {
            switch content {
            case .panel: break
            case .notifications: open = []
            case nil: open = panelWindows(in: open, pid: notificationCenterPID(), ignoring: phantomWindows)
            }
        }
        let numbers = open.compactMap(windowNumber)
        if open.isEmpty {
            lastReadOpen = []
        } else if numbers != lastReadOpen {
            lastReadOpen = numbers
            PelmetLog.log("clock: NC reads open — " + open.map(describe).joined(separator: "; "))
        }
        return open
    }

    /// What Notification Center's window holds. A notification on screen
    /// lists the same display-sized window as the panel, by the same number,
    /// so the window alone read a shut panel as open, and the open one, once
    /// marked phantom, as shut.
    enum PanelContent { case panel, notifications }

    /// Only the panel has the Edit Widgets button. Nil when neither shows:
    /// the window list decides, as before.
    static func panelContent(of elements: [(subrole: String?, identifier: String?)]) -> PanelContent? {
        if elements.contains(where: { $0.identifier == "widget-editor-button" }) { return .panel }
        return elements.contains { $0.subrole?.hasPrefix("AXNotificationCenter") == true } ? .notifications : nil
    }

    /// The build on which the panel was seen with that button. Before that a
    /// notification alone proves nothing: the panel may lack it there.
    private static let panelSeenKey = "pelmet.panelContentSeenOnBuild"

    private static func panelContent() -> PanelContent? {
        guard let pid = notificationCenterPID() else { return nil }
        let end = Date().addingTimeInterval(0.25)
        func read<T>(_ element: AXUIElement, _ attribute: String) -> T? {
            guard Date() < end else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.1)
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value as? T : nil
        }
        let app = AXUIElementCreateApplication(pid)
        var level: [AXUIElement] = read(app, kAXWindowsAttribute) ?? []
        var elements: [(subrole: String?, identifier: String?)] = []
        // Window, hosting view, group, scroll area, then what it scrolls.
        for _ in 0..<5 {
            elements += level.map { (read($0, kAXSubroleAttribute), read($0, kAXIdentifierAttribute)) }
            level = level.flatMap { read($0, kAXChildrenAttribute) ?? [] as [AXUIElement] }
        }
        guard Date() < end else { return nil }
        let content = panelContent(of: elements)
        let seen = UserDefaults.standard.string(forKey: panelSeenKey) == osBuild
        if content == .panel, !seen { UserDefaults.standard.set(osBuild, forKey: panelSeenKey) }
        return content == .notifications && !seen ? nil : content
    }

    private static func describe(_ window: [String: Any]) -> String {
        let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        let frame = ["X", "Y", "Width", "Height"].map { String(Int(bounds[$0] ?? 0)) }
        let alpha = (window[kCGWindowAlpha as String] as? Double) ?? 1
        let number = windowNumber(window).map(String.init) ?? "?"
        let layer = window[kCGWindowLayer as String] as? Int ?? -1
        let name = window[kCGWindowName as String] as? String ?? ""
        return "window \(number) layer \(layer) at \(frame[0]),\(frame[1]) \(frame[2])x\(frame[3]) alpha \(String(format: "%.2f", alpha)) \"\(name)\""
    }

    /// The clock's AX element under `point`, nil when something else is
    /// there. Resolve it BEFORE the assertion drops: mid-reflow the
    /// hit-test hands back the agent's backdrop instead (2026-09-19). The
    /// reference stays valid across the drop.
    @MainActor static func clockElement(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        var identifier: CFTypeRef?
        AXUIElementCopyAttributeValue(element, "AXIdentifier" as CFString, &identifier)
        return identifier as? String == "com.apple.menuextra.clock" ? element : nil
    }

    /// Another menu bar item under `point`, by its identifier (its role when
    /// it has none): a click the zone took for the clock's that was meant
    /// for a neighbour, Control Center in a hidden clock's spot (#93). nil
    /// for the clock, or for anything that isn't a bar item (the agent's
    /// backdrop mid-reflow).
    @MainActor static func otherBarItem(at point: CGPoint) -> String? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard role as? String == kAXMenuBarItemRole else { return nil }
        var identifier: CFTypeRef?
        AXUIElementCopyAttributeValue(element, "AXIdentifier" as CFString, &identifier)
        let id = identifier as? String ?? ""
        guard id != "com.apple.menuextra.clock" else { return nil }
        return id.isEmpty ? kAXMenuBarItemRole : id
    }

    @MainActor static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// The macOS build on which the clock's press never brought the panel
    /// up: a click whose press went out and waited with the assertion down,
    /// and no panel by the end of it. Only later builds wire the press to
    /// Notification Center — on the 2026-09-03 beta it was dead even with no
    /// assertion held, and on 27.0.1 every click turned press lost the
    /// panel (#74). Such a Mac replays the click instead, the path every
    /// direct click took before 0.3.1-beta.4. Kept per build, so an update
    /// tries the press again. 27.2 beta 3 opens the panel on the press and
    /// closes it 78ms later, Pelmet quit or not, while a real click keeps it
    /// (2026-10-07): a panel that shows and leaves on its own counts too.
    private static let pressDeadKey = "pelmet.clockPressDeadOnBuild"
    /// The build on which a press was seen to keep the panel up for
    /// `clockPressHold`: later presses skip that wait, which is picture time
    /// on the bar.
    private static let pressHoldsKey = "pelmet.clockPressHoldsOnBuild"
    private static var osBuild: String { ProcessInfo.processInfo.operatingSystemVersionString }

    /// Read on the tap's thread too (#187): UserDefaults is thread-safe.
    static var pressNeverOpensPanel: Bool {
        UserDefaults.standard.string(forKey: pressDeadKey) == osBuild
    }

    @MainActor static var pressHoldsPanel: Bool {
        UserDefaults.standard.string(forKey: pressHoldsKey) == osBuild
    }

    @MainActor static func notePressNeverOpensPanel() {
        guard !pressNeverOpensPanel else { return }
        UserDefaults.standard.set(osBuild, forKey: pressDeadKey)
        PelmetLog.log("clock: the press does not keep the panel open on \(osBuild) — clicks are replayed from now on")
    }

    /// Presses this run saw the panel leave on its own, user input aside.
    /// One can be a close the input check missed: the build is marked on the
    /// second (review APP-5).
    @MainActor private static var panelLeftSamples = 0

    @MainActor static func notePanelLeftAfterPress() {
        panelLeftSamples += 1
        guard panelLeftSamples >= 2 else {
            PelmetLog.log("clock: panel left on its own once on \(osBuild) — marked after a second time")
            return
        }
        notePressNeverOpensPanel()
    }

    /// A click or a key since `date`, from the hardware: a panel gone after
    /// one was closed by the user, not by macOS.
    static func userInput(since date: Date) -> Bool {
        let elapsed = -date.timeIntervalSinceNow
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed }
    }

    @MainActor static func notePressHoldsPanel() {
        guard !pressHoldsPanel else { return }
        UserDefaults.standard.set(osBuild, forKey: pressHoldsKey)
        PelmetLog.log("clock: the press keeps the panel open on \(osBuild)")
    }

    /// A real HID-source click with click state set — the agent ignores
    /// anything less (verified: a bare CGEvent click never opens NC).
    /// `pointer` is where the physical click landed: a posted mouse event
    /// drags the cursor to its own location, so a dot-zone click replayed
    /// at the clock's centre left the pointer on the clock (Gab,
    /// 2026-09-19) — a move back restores it once the click is in.
    /// `holdFlags` is for the shortcut's click on the clock, never for a
    /// click passed on to another app's icon: a drag could move something.
    @MainActor static func postClick(at point: CGPoint, pointer: CGPoint, flags: CGEventFlags = [], holdFlags: Bool = false) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = SyntheticInput.tag
        guard
            let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                               mouseCursorPosition: point, mouseButton: .left),
            let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                             mouseCursorPosition: point, mouseButton: .left)
        else { return }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        // The shortcut fires with ⌥⌘ still down (held through a run of ⌥⌘N,
        // Gab 2026-10-07): a ⌘ mouse down on the bar drags the item. Cleared,
        // the clock opens the panel with the keys physically held. Only a
        // relayed ⌥-click passes its ⌥ on (#92).
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        // The clock reads the keys ~12ms into the click, not the click's
        // flags: a key event with ⌥ down in between makes it an ⌥-click,
        // and that toggles Do Not Disturb. Each drag puts its flags back.
        if holdFlags, let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged,
                                         mouseCursorPosition: point, mouseButton: .left) {
            drag.flags = flags
            let end = Date().addingTimeInterval(AppTiming.clockReplayHold)
            while Date() < end {
                drag.post(tap: .cghidEventTap)
                usleep(1000)
            }
        } else {
            usleep(useconds_t(AppTiming.clockReplayHold * 1_000_000))
        }
        up.post(tap: .cghidEventTap)
        if point != pointer {
            // A warp, not a posted move: a synthetic mouseMoved on the heels
            // of the click rang the system alert on every click (2026-09-19).
            CGWarpMouseCursorPosition(pointer)
            // The warp suspends real mouse input for ~0.25s unless re-associated.
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }
}
