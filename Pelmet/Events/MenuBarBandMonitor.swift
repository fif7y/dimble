// MenuBarBandMonitor.swift
// Watches the menubar band on every display: hover dwell + empty-area clicks
// reveal; leaving the band / clicking elsewhere feeds the rehide machine.
// Also implements per-display behavior: the display the pointer is on wins.

import AppKit
import PelmetCore
import PelmetEngine

final class MenuBarBandMonitor {
    private weak var appState: AppState?
    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    /// The pointer feed: a CG tap that wakes the main thread only for moves
    /// the band cares about; the NSEvent monitors are its fallback.
    private var pointerTap: PointerMoveTap?
    private var hearing = PointerHearing()
    /// Swallows the right-click Pelmet's bar menu answers, so macOS's own
    /// never draws (#140). Nil where Accessibility would not give a tap.
    private var rightClickTap: BarRightClickTap?
    /// The point the last claim verdict was taken at, and when: the AX
    /// hit-test behind it is not worth running on every move along the bar.
    private var claimTakenAt: TimeInterval = 0
    private var claimPoint: NSPoint?
    private var claimTrailing: Task<Void, Never>?
    private var claimPillRead: Task<Void, Never>?
    /// A point asked for the pills while they were being read for another.
    private var claimPillAgain = false
    private var clickMonitor: Any?
    private var dragMonitor: Any?
    private var hoverTimer: Timer?
    private var pointerInBand = false
    /// The hover reveal listens on the RIGHT half of the bar only: the left
    /// half is app menus, and a bar that opened while the pointer went for
    /// File or Edit pulled the eye to the far right for nothing (#21). The
    /// band as a whole still holds rehide off (`pointerInBand`).
    private var pointerInHoverZone = false
    /// Where the front app's menus end, from the bar's left edge, and whose
    /// they are: read when a dwell ends left of the screen's middle (#239).
    /// No inset is a read that found none.
    private var menusEnd: (pid: pid_t, inset: CGFloat?)?
    /// Counts the dwells: one that waited on that read can have been replaced.
    private var hoverDwell = 0
    private var cmdDragActive = false
    /// A ⌘-drag happened since the last adoption pass. Band-exit adoption is
    /// a catch-all for missed mouse-ups — but unconditionally snapshotting the
    /// AX tree on EVERY top-edge graze was the tax; only drags change layout.
    private var dragSinceAdoption = false
    /// A drop waiting for its adoption pass. The bar must stay revealed
    /// until then: a dropped item keeps its old section, and a conceal took
    /// it off the bar before adoption could read where it landed.
    private var dropAdoptionPending = false
    /// The app owning the status item under the last mouse-down, and the one
    /// the running ⌘-drag grabbed: the drop's adoption looks for its icon.
    private var lastHitOwner: String?
    private var dragOwner: String?
    /// A ⌘-drag that began while the panel was open can end on it
    /// (`BarDragRedirect`): where it began, and the panel's zone it was
    /// armed with (screen points).
    private let dragRedirect = BarDragRedirect()
    private var dragStart: NSPoint?
    private var dragItem: ItemID?
    private var panelDropZone: CGRect?
    /// The last left mouse-down (screen point, event time): only a drag
    /// pressed on the bar carries an icon, and a press after a drag began
    /// means that drag's mouse-up was missed.
    private var lastLeftDown: (point: NSPoint, at: TimeInterval)?
    private var dragPressedOnBar = false
    private var dragStartedAt: TimeInterval = 0
    private var localDownMonitor: Any?
    /// Set by a deliberate conceal (chevron / empty-area click) so the hover
    /// path can't undo it while the pointer is still where it clicked.
    private var hoverSuppressedUntilExit = false
    private var lastDisplayUUID: String?

    /// Per-screen geometry the mouse-move path reads on EVERY event, cached.
    /// `NSScreen.screens`, `visibleFrame`, the notch areas and the display
    /// UUID (a `deviceDescription` dictionary per call) each allocate or
    /// round-trip, and together they were about half of what a pointer
    /// move off the bar cost (perf audit 2026-10-02: 0.44ms and ~6 context
    /// switches a move, ~4% CPU under a moving mouse). Screens change
    /// rarely; the cache rebuilds on the notification.
    private struct ScreenGeometry {
        let screen: NSScreen
        let frame: NSRect
        /// The menu bar band, `.zero` on a screen with no bar.
        let band: NSRect
        /// The hardware cutout's open x span: nothing draws there, so it is
        /// never the bar (2026-09-12: a pointer crossing it on the way to
        /// Sconce's notch surface read as a bar hover).
        let notch: (minX: CGFloat, maxX: CGFloat)?
        let uuid: String?
        /// No bar was drawn here at the read, and the visible frame keeps
        /// none: asked again at the pointer (`askAgainForMissedBar`).
        let missed: Bool
    }
    private var screenGeometry: [ScreenGeometry] = []
    /// When a missed bar was last asked for again, by uptime.
    private var missedBarAskedAt: TimeInterval = 0
    /// The bands as last logged: a read is logged when it changes.
    private var bandsLogged: String?
    private var screenObserver: NSObjectProtocol?

    /// `atPointer`: the read `askAgainForMissedBar` makes once it has found
    /// the bar. Debug: `-pelmet.debug.missBars YES` makes every other read
    /// find no bar on a display without a notch, neither a visible band nor
    /// a bar window, as on an external display under a full-screen app at
    /// an unlock. `-pelmet.debug.noBarAskAgain YES` leaves a missed bar
    /// missed, as before #242. Together they stage the dead bar, the first
    /// alone its fix.
    private func rebuildScreenGeometry(retryingMisses: Bool = true, atPointer: Bool = false) {
        var missed = false
        let staged = !atPointer && UserDefaults.standard.bool(forKey: "pelmet.debug.missBars")
        let asksAgain = !UserDefaults.standard.bool(forKey: "pelmet.debug.noBarAskAgain")
        screenGeometry = NSScreen.screens.map { screen in
            // Off the main display the visibleFrame keeps no band: the bar's
            // own window has its height (30pt on an external), and a display
            // with none drawn (Displays have separate Spaces off) has no band.
            let stagedHere = staged && screen.safeAreaInsets.top <= 0
            let visibleBand = stagedHere ? 0 : screen.frame.maxY - screen.visibleFrame.maxY
            let drawn = visibleBand > 0 || stagedHere ? nil : GlassPanel.drawnBarHeight(of: screen)
            let missedHere = visibleBand <= 0 && drawn == nil
            if missedHere { missed = true }
            let bandHeight = visibleBand > 0 ? visibleBand : drawn ?? 0
            let band = bandHeight > 0
                ? NSRect(x: screen.frame.minX, y: screen.frame.maxY - bandHeight, width: screen.frame.width, height: bandHeight)
                : .zero
            var notch: (minX: CGFloat, maxX: CGFloat)?
            if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                notch = (left.maxX, right.minX)
            }
            return ScreenGeometry(screen: screen, frame: screen.frame, band: band, notch: notch,
                                  uuid: screen.displayUUIDString, missed: missedHere)
        }
        let read = screenGeometry.map { $0.missed ? "missed" : "\(Int($0.band.height))" }.joined(separator: ",")
        if read != bandsLogged {
            bandsLogged = read
            PelmetLog.log("band: bars read — \(read)")
        }
        pointerTap?.update(displays: screenGeometry.compactMap { geometry in
            guard let id = geometry.screen.directDisplayID else { return nil }
            let bounds = CGDisplayBounds(id)
            // A missed bar's top rows are heard too, or the tap never
            // wakes this thread there and the bar is never asked for again.
            let heard = BarBand.heardRows(band: geometry.band.height, missed: geometry.missed && asksAgain)
            return PointerMoveTap.Display(bounds: bounds, bandMaxY: bounds.minY + heard)
        })
        // A display's bar window can come a beat after the display: one more
        // look, or hover stayed off there until the screens next changed.
        if missed, retryingMisses {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.rebuildScreenGeometry(retryingMisses: false)
                let bands = self.screenGeometry.map { "\(Int($0.band.height))" }.joined(separator: ",")
                PelmetLog.log("band: a display had no bar drawn, read again — bands \(bands)pt")
            }
        }
    }

    /// A display whose bar was not drawn at the last read is asked again
    /// when the pointer or a click reaches its top rows (`BarBand.asksAgain`,
    /// #242). A full-screen app in front at an unlock, or a bar that came
    /// later than the one retry, has none then, and the band stayed empty
    /// until the screens next changed: no hover, no empty-bar click, and a
    /// click on a revealed icon read as a click elsewhere and hid it.
    private func askAgainForMissedBar(at location: NSPoint, click: Bool) {
        guard let geometry = screenGeometry(containing: location), geometry.missed,
              !UserDefaults.standard.bool(forKey: "pelmet.debug.noBarAskAgain") else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard BarBand.asksAgain(missed: true, depth: geometry.frame.maxY - location.y, click: click,
                                sinceLastAsk: now - missedBarAskedAt) else { return }
        missedBarAskedAt = now
        guard let height = GlassPanel.drawnBarHeight(of: geometry.screen, fresh: true) else { return }
        rebuildScreenGeometry(retryingMisses: false, atPointer: true)
        let display = geometry.screen.directDisplayID.map(String.init) ?? "?"
        PelmetLog.log("band: display \(display)'s bar is drawn now, \(Int(height))pt — read again at the pointer")
    }

    private func screenGeometry(containing point: NSPoint) -> ScreenGeometry? {
        if screenGeometry.isEmpty { rebuildScreenGeometry() }
        return screenGeometry.first { NSMouseInRect(point, $0.frame, false) }
    }

    /// `NSScreen` instances are stable between parameter changes, and the
    /// cache rebuilds on each, so identity finds the entry.
    private func geometry(of screen: NSScreen) -> ScreenGeometry? {
        if let found = screenGeometry.first(where: { $0.screen === screen }) { return found }
        rebuildScreenGeometry()
        return screenGeometry.first { $0.screen === screen }
    }

    init(appState: AppState) {
        self.appState = appState
    }

    func start() {
        rebuildScreenGeometry()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildScreenGeometry() }
        }
        // The one event Pelmet does swallow: a right-click the bar menu
        // answers. Everything else below is passive — hover and click
        // detection only, with empty-area clicks falling through.
        let rightClick = BarRightClickTap { [weak self] in
            PelmetLog.log("band: right-click on the empty bar, claimed — the OS menu never drew")
            self?.openBarContextMenu()
        }
        if rightClick.start() {
            rightClickTap = rightClick
        } else {
            PelmetLog.log("band: right-click tap unavailable — macOS draws its own bar menu first (#140)")
        }
        // Passive global monitors: enough for hover + click detection, no
        // event swallowing (empty-area clicks fall through harmlessly).
        let tap = PointerMoveTap { [weak self] in self?.pointerMoved() }
        if tap.start() {
            pointerTap = tap
            rebuildScreenGeometry()
        } else {
            PelmetLog.log("band: pointer tap unavailable — NSEvent monitors instead")
            listenWithMonitors()
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            if event.type == .leftMouseDown { self?.lastLeftDown = (event.locationInWindow, event.timestamp) }
            self?.checkPointerTap(at: event)
            self?.clicked(event)
        }
        // Presses on Pelmet's own items come to Pelmet, not the global monitor.
        localDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.lastLeftDown = (NSEvent.mouseLocation, event.timestamp)
            return event
        }
        // ⌘-drag tracking: rehide must never fire mid-drag, and adoption runs
        // the moment the drag ends — before the next conceal can act on a
        // stale model (which hid everything except the freshly dragged item).
        dragMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            self?.dragEvent(event)
        }
    }

    /// The slower way to hear the pointer: every move on the main thread.
    private func listenWithMonitors() {
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.pointerMoved()
        }
        // Global monitors never see the app's OWN events. While Pelmet is
        // the active app — after Settings or onboarding closes it stays
        // active with no window until the user clicks elsewhere — every
        // menubar mouseMoved is Pelmet's own, and hovers went blind
        // (2026-09-08: "the first few hovers after closing Settings do
        // nothing"). The tap sees its own process's events.
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.pointerMoved()
            return event
        }
    }

    /// A click in another app, with the pointer somewhere the tap never heard
    /// it go: macOS gives this tap Dimble's own moves only. The monitors hear
    /// them all, with no access needed. Dimble's own presses put the pointer
    /// there without a move, so they say nothing about the tap.
    private func checkPointerTap(at click: NSEvent) {
        guard let pointerTap, let pointer = CGEvent(source: nil)?.location,
              click.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()),
              hearing.isDeaf(heard: pointerTap.lastHeard, pointer: pointer) else { return }
        PelmetLog.log("band: the pointer tap hears nothing outside Dimble — NSEvent monitors instead (listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess()))")
        pointerTap.stop()
        self.pointerTap = nil
        listenWithMonitors()
    }

    /// Accessibility arrived after `start`. A tap made before it comes up
    /// but sees only the pointer over Pelmet's own windows, so hover worked
    /// in Settings and nowhere else until the next launch (#116: an update
    /// relaunch started untrusted, the grant landed 45 s later). A fresh tap
    /// sees every move, and the NSEvent fallback gives way to it.
    func accessibilityGranted() {
        let tap = PointerMoveTap { [weak self] in self?.pointerMoved() }
        guard tap.start() else { return }
        pointerTap?.stop()
        pointerTap = tap
        hearing = PointerHearing()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        mouseMonitor = nil
        localMouseMonitor = nil
        rebuildScreenGeometry()
        PelmetLog.log("band: pointer tap restarted — Accessibility arrived")
    }

    private func dragEvent(_ event: NSEvent) {
        guard let appState else { return }
        switch event.type {
        case .leftMouseDragged:
            // A press since this drag began: its mouse-up never reached us.
            if cmdDragActive, let down = lastLeftDown, down.at > dragStartedAt {
                PelmetLog.log("band: ⌘-drag's mouse-up was missed, a new press ends it")
                cmdDragActive = false
                endPanelDrop(appState)
            }
            if cmdDragActive {
                // The panel a ⌘-drag opened arrives a beat after the drag.
                if panelDropZone == nil { armPanelDrop(appState) }
                if panelDropZone != nil {
                    // One read of the panel's drop zones per drag event.
                    let zone = appState.panelPresenter.barDrag(at: dragRedirect.realPointer() ?? event.locationInWindow).zone
                    if let zone, zone != panelDropZone {
                        panelDropZone = zone
                        dragRedirect.update(zone: zone)
                    }
                }
            }
            guard event.modifierFlags.contains(.command) else { return }
            // Pelmet's own synthetic drags reach this global monitor too —
            // adopting them is circular (model → drag → adopt → model), and
            // adopting a BOUNCED one would cement the failure into the model.
            guard !appState.syntheticDragInFlight else { return }
            // Where the event happened, not where the pointer is by the time
            // it is handled: a quick flick is past the band by then.
            let location = event.locationInWindow
            let screen = NSScreen.containing(location)
            guard let screen, isInMenuBarBand(location, of: screen) else { return }
            if !cmdDragActive {
                cmdDragActive = true
                dragSinceAdoption = true
                dragOwner = lastHitOwner
                appState.pointerReturnedToBand()  // cancels any rehide countdown
                PelmetLog.log("band: ⌘-drag started")
                dragStartedAt = event.timestamp
                dragStart = location
                // A window or a file dragged up into the bar carries no icon.
                dragPressedOnBar = lastLeftDown.map { down in
                    NSScreen.containing(down.point).map { isInMenuBarBand(down.point, of: $0) } == true
                } ?? false
                dragItem = appState.snapshot.flatMap { AppState.barItem(at: location, bundle: dragOwner, in: $0.items) }
                armPanelDrop(appState)
                // Nothing walks icons into the hidden run any more, so the
                // run must be on screen to be a drop target (or the panel, in
                // Panel mode). A deliberate reveal: the countdown re-arms at
                // the drop (below) and the band gate holds it while the
                // pointer is still up here.
                if !appState.sectionsRevealed {
                    appState.reveal([.hidden], reason: .barDrag)
                }
            }
        case .leftMouseUp:
            guard cmdDragActive else { return }
            cmdDragActive = false
            if panelDropZone != nil {
                let drop = dragRedirect.takeDrop()
                let section = drop.flatMap { $0.rewrote ? appState.panelPresenter.barDrag(at: $0.point).section : nil }
                endPanelDrop(appState)
                // The tap's word decides: it told macOS the icon went home,
                // or it didn't and macOS has the drop.
                if let drop, drop.rewrote {
                    PelmetLog.log("band: ⌘-drag let go on the panel at \(Int(drop.point.x)),\(Int(drop.point.y))")
                    dragSinceAdoption = false
                    if let section, let start = dragStart {
                        PelmetLog.log("band: ⌘-drag ended on the panel → \(section.rawValue) (from x=\(Int(start.x)), grabbed \(dragOwner ?? "unknown"))")
                        appState.barDropOnPanel(dragItem, at: start, bundle: dragOwner, section: section)
                    } else {
                        PelmetLog.log("band: ⌘-drag ended on the panel, nothing under it — back in its place")
                    }
                    if appState.isRevealed { appState.pointerLeftBand() }
                    return
                }
            } else {
                endPanelDrop(appState)
            }
            // The mouse-up was seen: the band-exit catch-all must not adopt
            // early without the drop x. MenuBarAgent's drag image under the
            // pointer reads as leaving the band right after the drop, and
            // that pass blamed the drag on Pelmet's own icon (2026-09-25).
            dragSinceAdoption = false
            dropAdoptionPending = true
            // The drop x identifies WHICH item was dragged (it lands under
            // the cursor) — chevron-less zone adoption needs that identity.
            // x is global (Cocoa and CG share it). The display under the drop
            // goes with it when it is not the main one: the walk keeps the
            // main display's copies, and Vorssaint dropped on the LG's bar
            // (x=4920) was matched against the built-in's (live test,
            // 2026-10-13 19:29:50). Where the event happened, as at the drag's
            // start: a flick across a display edge after the drop read the
            // other display's bar (review, 2026-10-13).
            let dropPoint = event.locationInWindow
            let dropX = dropPoint.x
            let dropDisplay = NSScreen.containing(dropPoint)?.directDisplayID
                .flatMap { $0 == CGMainDisplayID() ? nil : CGDisplayBounds($0) }
            let owner = dragOwner
            PelmetLog.log("band: ⌘-drag ended → adopting (dropX=\(Int(dropX)), grabbed \(owner ?? "unknown"))"
                + (dropDisplay.map { ", on the display at x=\(Int($0.minX))…\(Int($0.maxX))" } ?? ""))
            // Give MenuBarAgent a beat to finalize the new position, then
            // adopt before rehide can run a stale conceal.
            DispatchQueue.main.asyncAfter(deadline: .now() + AppTiming.dragAdoptDelay) { [weak self] in
                guard let self, let appState = self.appState else { return }
                self.dropAdoptionPending = false
                appState.adoptSectionsFromBar(dragEndX: dropX, dropDisplay: dropDisplay, draggedBundle: owner)
                if appState.isRevealed {
                    appState.pointerLeftBand()  // re-arm the countdown
                }
            }
        default:
            break
        }
    }

    /// Arms `BarDragRedirect` once the panel is open under a running ⌘-drag
    /// that was pressed on the bar.
    private func armPanelDrop(_ appState: AppState) {
        guard dragPressedOnBar, let start = dragStart, let zone = appState.panelPresenter.barDragZone(),
              dragRedirect.arm(zone: zone, anchor: start)
        else { return }
        panelDropZone = zone
        appState.panelPresenter.beginBarDrag(dragItem)
        PelmetLog.log("band: ⌘-drag can end on the panel (\(dragItem?.rawValue ?? "icon unknown"))")
    }

    private func endPanelDrop(_ appState: AppState) {
        // A drag that opened the panel marked it there, armed or not.
        appState.panelPresenter.endBarDrag()
        guard panelDropZone != nil else { return }
        dragRedirect.disarm()
        panelDropZone = nil
    }

    func stop() {
        pointerTap?.stop()
        pointerTap = nil
        claimTrailing?.cancel()
        claimTrailing = nil
        rightClickTap?.stop()
        rightClickTap = nil
        claimPoint = nil
        dragRedirect.disarm()
        panelDropZone = nil
        if let localDownMonitor { NSEvent.removeMonitor(localDownMonitor) }
        localDownMonitor = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        localMouseMonitor = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        mouseMonitor = nil
        clickMonitor = nil
        dragMonitor = nil
        hoverTimer?.invalidate()
    }

    // MARK: - Pointer

    /// The launch applied the policy for the display under the pointer: it
    /// is the baseline, unless a move set one first. Unseeded, a conceal
    /// (⌥⌘,) before the first move was undone by its first twitch on an
    /// "always show all" display (review, 2026-10-13).
    func seedPointerDisplay() {
        guard lastDisplayUUID == nil else { return }
        lastDisplayUUID = screenGeometry(containing: NSEvent.mouseLocation)?.uuid
    }

    private func pointerMoved() {
        guard let appState else { return }
        let location = NSEvent.mouseLocation
        askAgainForMissedBar(at: location, click: false)
        let geometry = screenGeometry(containing: location)
        let screen = geometry?.screen
        let inBand = geometry.map { isBarHover(location, of: $0) } ?? false
        let displayUUID = geometry?.uuid
        appState.pointerMovedByClock()

        // Per-display behavior: crossing onto an "always show all" display
        // reveals; crossing back to a "collapse" display arms the countdown.
        // (An instant conceal here flashed the bar open-shut when the pointer
        // crossed displays right after a hover reveal — rehide, don't snap.)
        if displayUUID != lastDisplayUUID {
            // The first sighting (nil at launch) reveals on an "always show
            // all" display once the launch is done, and is a baseline
            // otherwise (`DisplayCrossing`, live test 2026-10-13).
            let action = DisplayCrossing.action(
                from: lastDisplayUUID, to: displayUUID,
                behavior: appState.settings.behavior(forDisplayUUID: displayUUID),
                launched: appState.launchBaselineApplied, revealed: appState.isRevealed,
                anchored: appState.transitions.anchored
            )
            lastDisplayUUID = displayUUID
            switch action {
            case .reveal:
                // Not .hover: a display-policy reveal must not inherit the
                // hover fast-rehide path, and the rehide timer defers
                // while the pointer stays on this display.
                appState.reveal([.hidden], reason: .displayPolicy)
            case .leaveBand:
                appState.pointerLeftBand()
            case .none:
                break
            }
        }

        // Before the collapse gate: the bar menu answers a right-click on
        // an "always show all" display too, so its claim is taken there.
        refreshRightClickClaim(at: location, inBand: inBand, of: screen)

        // The flag describes a collapsing display's band, and the reveal work
        // below is for those displays only. A pointer that crossed onto a
        // show-all display is in no band this flag names, so it is cleared
        // here instead of keeping the last display's value: `rehideDeferReason`
        // and `suppressHoverUntilPointerLeaves` both read it, and a stale true
        // ate the next hover visit whole (#84). The crossing above has already
        // armed the countdown through `DisplayCrossing.action`.
        guard appState.settings.behavior(forDisplayUUID: displayUUID) == .collapse else {
            if pointerInBand {
                pointerInBand = false
                hoverSuppressedUntilExit = false
            }
            return
        }

        if inBand, !pointerInBand {
            pointerInBand = true
            menusEnd = nil
            appState.pointerReturnedToBand()
            // The right half of the band is where reveals and clock clicks
            // come from: a dropped picture is retaken on the way in (#49,
            // #51: a straight approach to the clock never crosses the
            // hover zone, and every clock click captured live).
            if let screen, location.x >= screen.frame.midX {
                appState.pointerEnteredHoverZone()
                // A dwell here reveals nothing: name the edge, so a hover that
                // "did nothing" reads as a zone question in the log (#84).
                if !isHoverZone(location, of: screen) {
                    let edge = revealTriggerMaxX() ?? pinnedZoneMinX()
                    PelmetLog.log("band: entered past the hover zone at x=\(Int(location.x)) (edge \(edge.map { String(Int($0)) } ?? "none"))")
                }
            }
        } else if !inBand, pointerInBand {
            pointerInBand = false
            hoverSuppressedUntilExit = false
            // Leaving the band arms the countdown (never an instant conceal),
            // and catches a ⌘-drag whose mouse-up the monitor missed.
            appState.pointerLeftBand()
            // A drag on its way to the panel is still in the air, unless no
            // button is down: then its mouse-up may have been missed, and the
            // drag held the bar and the panel's drop open until the next
            // click. A beat first: this move came by the pointer tap and the
            // mouse-up comes by the monitor, in either order, and ending the
            // drag here lost a drop the mouse-up was about to file.
            if dragSinceAdoption, panelDropZone != nil, NSEvent.pressedMouseButtons & 1 == 0 {
                let started = dragStartedAt
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self, let appState = self.appState, self.cmdDragActive, self.dragStartedAt == started,
                          self.panelDropZone != nil, NSEvent.pressedMouseButtons & 1 == 0 else { return }
                    PelmetLog.log("band: ⌘-drag's mouse-up was missed on the way to the panel, leaving the bar ends it")
                    self.cmdDragActive = false
                    self.endPanelDrop(appState)
                    self.dragSinceAdoption = false
                    appState.adoptSectionsFromBar()
                }
            }
            if dragSinceAdoption, panelDropZone == nil {
                dragSinceAdoption = false
                appState.adoptSectionsFromBar()
            }
        }
        // The hover zone has its own edge: entering the band on the left and
        // sliding right still counts, leaving the zone drops the dwell. A
        // pill whose hover opens nothing is out of it: as part of the zone it
        // spent the one dwell an entry gets, and sliding off it along the bar
        // did nothing until the pointer left the bar and came back (#213).
        let inZone = inBand && screen.map { isHoverZone(location, of: $0) } == true && !appState.liveMirror.refusesHover(at: location)
        if inZone, !pointerInHoverZone {
            pointerInHoverZone = true
            PelmetLog.log("band: hover zone entered at x=\(Int(location.x)) (mid \(Int(screen?.frame.midX ?? -1)))")
            appState.pointerEnteredHoverZone()
            // A synthetic placement warps the pointer through the band — a
            // hover reveal mid-drag injects a reveal/conceal cycle under the
            // running drag (frames shift mid-measurement; seen live during
            // the first overflow rescue). Not a hover.
            scheduleHoverReveal()
        } else if !inZone, pointerInHoverZone {
            pointerInHoverZone = false
            hoverTimer?.invalidate()
        }
    }

    /// Where a dwell opens the bar: the band, right of the screen's middle,
    /// up to the chevron (#37, 2026-09-19: a pointer parked on the clock to
    /// read it, on its way to Notification Center, or resting on a visible
    /// icon is not asking for the hidden icons — only the chevron and the
    /// strip left of it are). It starts left of the middle when the chevron
    /// is near it or past it (`HoverZone`, #239).
    private func isHoverZone(_ point: NSPoint, of screen: NSScreen) -> Bool {
        (point.x >= screen.frame.midX || isHoverZoneLeftOfMiddle(point, of: screen)) && !isPastRevealTriggerZone(point, on: screen)
    }

    /// `pelmet.debug.hoverEnd`: a main-display x that stands in for the
    /// icon's right edge, notch or not, to test a full bar's zone on a bar
    /// that isn't full.
    private static let debugHoverEnd: Double? = UserDefaults.standard.object(forKey: "pelmet.debug.hoverEnd") == nil
        ? nil : UserDefaults.standard.double(forKey: "pelmet.debug.hoverEnd")

    private func isHoverZoneLeftOfMiddle(_ point: NSPoint, of screen: NSScreen) -> Bool {
        let debugEnd = Self.debugHoverEnd.map { CGFloat($0) }
        // No icon is ever left of a notch.
        guard debugEnd != nil || geometry(of: screen)?.notch == nil,
              let bound = debugEnd ?? revealTriggerMaxX() ?? pinnedZoneMinX(),
              let end = mirrored(bound, on: screen) else { return false }
        return point.x >= HoverZone.start(middle: screen.frame.midX, end: end, menusEnd: menusEnd?.inset.map { screen.frame.minX + $0 })
    }

    /// Reads where `pid`'s menus end, as a distance from the bar's left
    /// edge: every bar draws them at the same one, and AX may only give one
    /// bar's copy.
    private func readMenusEnd(of pid: pid_t) async {
        guard let top = screenGeometry.first?.frame.maxY else { return }
        let bars = screenGeometry.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        let inset: CGFloat? = await Task.detached(priority: .userInitiated) {
            for bar in bars {
                if let right = PillProbe.menusRight(pid: pid, in: bar) { return right - bar.minX }
            }
            return nil
        }.value
        menusEnd = (pid, inset)
    }

    /// Why rehide holds off: pointer in the band, Pelmet's own editor or
    /// onboarding in front, a menubar-anchored menu/popover under the
    /// pointer, or a menu or tooltip an item still has up. Nil when nothing
    /// holds. One window list per verdict: the
    /// old Bool + diagnostic-twin pair walked the list twice per deferred
    /// reveal (perf audit 2026-09-15, fix 4b).
    enum DeferReason: String { case band, active, elevated, drag, overflow, menu, tooltip }

    /// When the open-menu hold started, so a pop-up-menu-level window that
    /// never goes away cannot hold the reveal open for good.
    private var menuHoldSince: Date?
    /// One log line per hold, not one per re-arm.
    private var menuHoldLogged = false
    /// The same pair for the tooltip hold, which is a separate window level
    /// and a separate stamp: reading `band=tooltip` instead of `band=menu`
    /// is the difference between #148 and the orphaned popover.
    private var tooltipHoldSince: Date?
    private var tooltipHoldLogged = false

    func rehideDeferReason() -> DeferReason? {
        if pointerStillInBand(askedBy: "a hold check") { return .band }
        if cmdDragActive || dropAdoptionPending || appState?.dropAdoptionInFlight == true { return .drag }
        // Pelmet frontmost only holds the bar for the layout editor and the
        // onboarding demo — the General tab is not a reason to stay revealed.
        if NSApp.isActive, appState?.editorHoldsBar == true || OnboardingController.shared.isPresented { return .active }
        if pointerIsOverElevatedWindow() { return .elevated }
        // Something an item opened is still up. Concealing under it orphans
        // it: the agent takes the icon off the bar, the app never hears its
        // menu close, and its button stays highlighted and dead until the app
        // is clicked again — the other app's state, which no later reveal
        // clears (ItemPress waits the same thing out for its own presses,
        // OpenClip's palette every reveal, measured 2026-11-14 17:36).
        // `pointerIsOverElevatedWindow` cannot stand in for this: it is a
        // pointer hit test, and that palette's window bounds start 35pt ABOVE
        // the screen top, which its band test turns down. Any app's open menu
        // holds, not just a clicked item's own: an item opened by the app's
        // hotkey highlights its button just the same.
        if let owner = SectionGrouper.popUpMenuOwner() {
            let since = menuHoldSince ?? Date()
            menuHoldSince = since
            if Date().timeIntervalSince(since) < AppTiming.rehideMenuHoldCap {
                if !menuHoldLogged {
                    menuHoldLogged = true
                    PelmetLog.log("rehide: an open menu holds the reveal (\(owner))")
                }
                return .menu
            }
        } else {
            menuHoldSince = nil
            menuHoldLogged = false
        }
        // A tooltip the bar put up is the same orphan one level higher: the
        // icon goes, the app never hears the pointer leave, and the tooltip
        // stays where the icon was (#148, reproduced 2026-11-14 with a
        // status item of our own — it outlived the pointer leaving the bar,
        // where the same tooltip clears inside 2s if the item stays). The
        // window is at a level neither test above reaches, so this is the
        // only gate that can see it; `barTooltipOwner` keeps it band-local
        // so a tooltip inside some app's window cannot pin the bar open.
        if let owner = SectionGrouper.barTooltipOwner() {
            let since = tooltipHoldSince ?? Date()
            tooltipHoldSince = since
            if Date().timeIntervalSince(since) < AppTiming.rehideMenuHoldCap {
                if !tooltipHoldLogged {
                    tooltipHoldLogged = true
                    PelmetLog.log("rehide: a tooltip holds the reveal (\(owner))")
                }
                return .tooltip
            }
        } else {
            tooltipHoldSince = nil
            tooltipHoldLogged = false
        }
        // Apple's « open on hidden icons that didn't fit: it draws them left
        // of the notch, and the notch is off the band, so the way there read
        // as leaving the bar and they concealed under the pointer (#81, live
        // test 2026-10-19). Held while the pointer crosses the notch only: a
        // « left open must not hold the reveal once the pointer is off the
        // bar, and its icons, drawn, no longer read as behind it.
        if let appState, appState.isRevealed, pointerOnNotch(),
           OverflowToggle.isExpanded() == true { return .overflow }
        // A chevron click on a display that shows all icons opens Always
        // Hidden there (#96): held while the pointer stays on that bar, as
        // on a hiding one. `pointerInBand` never tracks such a display, it
        // reveals nothing on hover (live, 2026-10-20: concealed 0.8s in).
        if let appState, appState.isRevealed, pointerOnShowAllBar(appState) { return .band }
        return nil
    }

    private func pointerOnShowAllBar(_ appState: AppState) -> Bool {
        let location = NSEvent.mouseLocation
        guard let geometry = screenGeometry(containing: location) else { return false }
        return appState.settings.behavior(forDisplayUUID: geometry.uuid) == .alwaysShowAll
            && NSMouseInRect(location, geometry.band, false)
    }

    private func pointerOnNotch() -> Bool {
        let location = NSEvent.mouseLocation
        guard let geometry = screenGeometry(containing: location), let notch = geometry.notch else { return false }
        return NSMouseInRect(location, geometry.band, false) && location.x > notch.minX && location.x < notch.maxX
    }

    /// Deliberately narrow: only visible, menu/popover-sized windows at
    /// elevated levels count. `layer > 0` alone matches the invisible
    /// always-on-top helper windows half the utilities on a Mac keep around
    /// (PopClip, Unclutter, Raycast…) — that overreach made rehide never fire.
    private func pointerIsOverElevatedWindow() -> Bool {
        let location = NSEvent.mouseLocation
        let screens = NSScreen.screens
        guard
            let primary = screens.first,
            let screen = screens.first(where: { NSMouseInRect(location, $0.frame, false) }),
            let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]]
        else { return false }
        // CG window bounds are top-left-origin global coordinates.
        let cgPoint = CGPoint(x: location.x, y: primary.frame.maxY - location.y)
        // Menus and popovers hang from the bar of the pointer's display, a
        // popover's arrow up to 12pt into it. A window whose top sits higher
        // is a host or overlay, not something the user opened: Control
        // Center keeps a 656×973 layer-101 window at y=0 and Sconce a
        // layer-25 overlay at y=-40, which pinned every hover-out reveal
        // open (2026-09-02).
        let bar = GlassPanel.windowListBarBand(of: screen)
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int,
                  let alpha = window[kCGWindowAlpha as String] as? CGFloat,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"]
            else { continue }
            if BarPopover.containsPointer(cgPoint, window: CGRect(x: x, y: y, width: width, height: height),
                                          layer: layer, alpha: alpha, bar: bar, displayHeight: screen.frame.height) {
                return true
            }
        }
        return false
    }

    /// The flag, after asking the pointer itself when it says yes. The tap
    /// wakes `pointerMoved` for exactly one move after the pointer leaves the
    /// bar (`PointerMoveTap`), and a pointer that is warped away sends no move
    /// at all, so an exit can go unheard. The flag then stays up until the
    /// next visit, and the reveal with it: 70 s through 15 clicks elsewhere,
    /// the countdown re-arming on `band=band` (#162). A pointer found off the
    /// band gets its exit now, late. Geometry only: a window over the bar is
    /// `pointerMoved`'s to judge.
    @discardableResult
    private func pointerStillInBand(askedBy asker: String) -> Bool {
        guard pointerInBand else { return false }
        let location = NSEvent.mouseLocation
        if let geometry = screenGeometry(containing: location), isInMenuBarBand(location, of: geometry) { return true }
        pointerMoved()
        guard !pointerInBand else { return true }
        PelmetLog.log("band: the pointer left the bar unheard, now at (\(Int(location.x)),\(Int(location.y))) — its exit runs late (\(asker))")
        return false
    }

    /// Pointer state for the settle catch-up: a reveal that outlives its hover
    /// re-arms on the short clock.
    var pointerCurrentlyInBand: Bool { pointerInBand }

    private func scheduleHoverReveal() {
        guard let appState,
              appState.settings.revealTriggers.hoverEnabled, !appState.isRevealed, appState.itemsInBar.isEmpty else { return }
        guard !appState.syntheticDragInFlight, !appState.pressHoldsPointer, !hoverSuppressedUntilExit else {
            PelmetLog.log("band: hover refused — \(hoverSuppressedUntilExit ? "concealed under the pointer, waits for it to leave the bar" : appState.pressHoldsPointer ? "a press has the pointer on the bar" : "synthetic drag in flight")")
            return
        }
        // Floor: otherwise the bar flaps open on the way to a hot corner.
        let delay = max(appState.settings.revealTriggers.hoverDelay, AppTiming.hoverDelayFloor)
        hoverTimer?.invalidate()
        hoverDwell += 1
        let dwell = hoverDwell
        hoverTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState, self.pointerInHoverZone, appState.itemsInBar.isEmpty else { return }
                PerfTrace.markTrigger("hover")
                // Re-verify against the LIVE pointer, not just the
                // tracked flag — the flag lags by one event-delivery
                // latency, which is exactly a fast swipe-through. A
                // graze must not open the bar.
                var location = NSEvent.mouseLocation
                // Left of the middle an app's menus can be under the pointer,
                // and reaching for one asks for nothing (#21). Read once a
                // visit and front app.
                if let screen = self.screenGeometry(containing: location)?.screen, location.x < screen.frame.midX,
                   let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier, self.menusEnd?.pid != pid {
                    await self.readMenusEnd(of: pid)
                    // The pointer left meanwhile, or came back for a new dwell.
                    guard dwell == self.hoverDwell, self.pointerInHoverZone else { return }
                    location = NSEvent.mouseLocation
                }
                if let screen = self.screenGeometry(containing: location)?.screen, location.x < screen.frame.midX,
                   !self.isHoverZone(location, of: screen) {
                    // On a menu: sliding on to the empty bar is a new entry.
                    self.pointerInHoverZone = false
                }
                guard let geometry = self.screenGeometry(containing: location),
                      self.isBarHover(location, of: geometry),
                      self.isHoverZone(location, of: geometry.screen),
                      !appState.syntheticDragInFlight, !appState.pressHoldsPointer else {
                    PelmetLog.log("band: hover dropped at the dwell's end, pointer at x=\(Int(location.x)) y=\(Int(location.y))")
                    return
                }
                appState.reveal([.hidden], reason: .hover)
            }
        }
    }

    /// Conceal-settle self-heal (mirror of the reveal-side one): a rapid
    /// hover out-in can put the pointer back in the band while a conceal is
    /// mid-flight — the entry edge is already spent, so without this the bar
    /// stays shut under a hovering pointer until it leaves and re-enters.
    func suppressHoverUntilPointerLeaves() {
        // Only a pointer on the bar can reopen what was just concealed, and
        // only leaving the bar clears the flag: set from the shortcut with
        // the pointer elsewhere, it ate the next hover visit whole (#84).
        guard pointerInBand else { return }
        hoverSuppressedUntilExit = true
        hoverTimer?.invalidate()
    }

    // MARK: - Right-click claim (#140)

    /// Leaves the tap a verdict for the point under the pointer, so a
    /// right-click there can be swallowed before MenuBarAgent draws its own
    /// menu over the bar. The same three gates the click path runs, in the
    /// same order — this is that decision, taken early rather than late.
    /// `again`: the verdict for a point already asked about is taken anew.
    private func refreshRightClickClaim(at location: NSPoint, inBand: Bool, of screen: NSScreen?, again: Bool = false) {
        guard let rightClickTap, let appState else { return }
        guard inBand, let screen, appState.settings.barRightClickMenuActive else {
            if claimPoint != nil { releaseRightClickClaim() }
            return
        }
        // Already held for this very point: a pointer at rest sends no more
        // moves, and its claim is the one the click will land on.
        if !again, let last = claimPoint, abs(last.x - location.x) < 2, abs(last.y - location.y) < 2 { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Throttled mid-sweep. The move that matters is the LAST one, where
        // the pointer comes to rest — and no event announces that — so a
        // short trailing pass takes the verdict there. Without it a claim
        // stays where the sweep last paused, tens of points from the click.
        if now - claimTakenAt < AppTiming.barRightClickClaimRefresh {
            // One pending pass, not one per move: a sweep along the bar
            // arrives at ~120Hz and each would otherwise cost a Task.
            if claimTrailing == nil { scheduleTrailingClaim() }
            return
        }
        claimTrailing?.cancel()
        claimTrailing = nil
        claimTakenAt = now
        claimPoint = location
        guard foreignOverlay(under: location, of: screen) == nil,
              !isInPinnedRightZone(location, on: screen) else {
            rightClickTap.release()
            return
        }
        let claimed = CGPoint(x: location.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - location.y)
        // Quietly: the click path's own hit-test owns the log line and
        // `lastHitOwner`, and this runs while the pointer merely travels.
        switch barAnswer(at: location, on: screen, recordsHit: false) {
        case .empty: rightClickTap.claim(at: claimed)
        case .taken: rightClickTap.release()
        case .unlessPill(let point, _, _):
            rightClickTap.release()
            // Off the main thread: with a Live Activity moving on three
            // displays the pills took 2 s to read here, and the hover that
            // came with the same move waited (2026-12-24). One read at a
            // time; a point asked about meanwhile gets its own after it.
            guard claimPillRead == nil else {
                claimPillAgain = true
                return
            }
            claimPillAgain = false
            claimPillRead = Task { @MainActor [weak self] in
                let onPill = await Task.detached(priority: .userInitiated) { PillProbe.pill(at: point) != nil }.value
                guard let self else { return }
                self.claimPillRead = nil
                if self.claimPoint == location {
                    if !onPill { self.rightClickTap?.claim(at: claimed) }
                } else if self.claimPillAgain {
                    self.retakeClaim(again: true)
                }
            }
        }
    }

    /// Where the pointer settles after a throttled sweep along the bar.
    private func scheduleTrailingClaim() {
        claimTrailing?.cancel()
        claimTrailing = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(AppTiming.barRightClickClaimRefresh))
            guard !Task.isCancelled, let self else { return }
            self.claimTrailing = nil
            self.retakeClaim()
        }
    }

    /// The verdict for where the pointer is now.
    private func retakeClaim(again: Bool = false) {
        // Long enough ago now that the throttle lets it through.
        claimTakenAt = 0
        let location = NSEvent.mouseLocation
        let geometry = screenGeometry(containing: location)
        refreshRightClickClaim(
            at: location,
            inBand: geometry.map { isBarHover(location, of: $0) } ?? false,
            of: geometry?.screen,
            again: again
        )
    }

    /// The bar is about to move under the pointer: whatever was bare bar a
    /// moment ago may be an icon by the time the button goes down.
    func releaseRightClickClaim() {
        claimTrailing?.cancel()
        claimTrailing = nil
        claimPoint = nil
        rightClickTap?.release()
    }

    /// Pelmet's menu for a right-click on the empty bar. Reached from the
    /// tap once it has swallowed the click, and from the passive monitor
    /// when there was no claim to swallow on.
    private func openBarContextMenu() {
        guard let appState, appState.settings.barRightClickMenuActive else { return }
        PelmetStatusItem.contextMenu(appState: appState)
            .popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func rearmHoverAfterConceal() {
        guard pointerInHoverZone,
              let appState,
              appState.settings.behavior(
                forDisplayUUID: NSScreen.containing(NSEvent.mouseLocation)?.displayUUIDString
              ) == .collapse
        else { return }
        scheduleHoverReveal()
    }

    /// A single click on a revealed bar, held for the double-click interval
    /// so a double's first click can't collapse what its second reopens.
    private var pendingConceal: Task<Void, Never>?
    private var acceptedClickSequence = AcceptedClickSequence()

    private func clicked(_ event: NSEvent) {
        guard let appState else { return }
        let location = NSEvent.mouseLocation
        askAgainForMissedBar(at: location, click: true)
        let screen = NSScreen.containing(location)
        let inBand = screen.map { isInMenuBarBand(location, of: $0) } ?? false

        // Every path out of here that is not an accepted empty-bar click
        // breaks the sequence — the refusals below, a right-click, a click
        // outside the band. Done once, on the way out, so a refusal added
        // later cannot forget to do it.
        var accepted = false
        defer { if !accepted { acceptedClickSequence.reset() } }

        // A click off the bar while the flag says the pointer is on it. No
        // countdown runs once the pointer has come back to a revealed bar, so
        // the hold check alone would never be asked (#162).
        if !inBand { pointerStillInBand(askedBy: "a click off the bar") }
        if inBand {
            // Synthetic placement drags post real ⌘-mouse-downs in the band —
            // the hit-test can read one as an empty-area click (a trapped
            // item's phantom position has no element under it) and toggle a
            // reveal under the running drag (seen live during rescue).
            // The item menu relay's click on an icon behind an open « reads
            // the same way: it opened the panel over the menu it was
            // opening, "showed nothing" (#81, CleanMyMac, twice). Only the
            // relay's own click: refusing every click while a relay ran left
            // the empty bar dead for as long as what it opened stayed up
            // (up to a minute for an app's window).
            guard !appState.syntheticDragInFlight else { return }
            if let own = ownPostedClick(event) {
                PelmetLog.log("band: click refused — Pelmet's own posted click (\(own))")
                return
            }
            // The icons a relay's open « exposed hit-test as empty bar too:
            // a click on one is that icon's, never a reveal over its menu.
            if ItemPress.holdsOverflowOpen {
                PelmetLog.log("band: click refused — a press relay holds the « open")
                return
            }
            // Stamped before the gates so the perf line counts the
            // hit-test IPCs a click pays on its way to `dispatch`.
            PerfTrace.markTrigger("click")
            // The window-server hit-test is the arbiter for clicks too. On
            // its own `isEmptyMenuBarArea` reads any foreign AXWindow/AXGroup
            // — and a nil hit — as empty bar, so a right-click on an app that
            // draws its own surface across the band opened Pelmet's settings
            // menu over that app's own menu (issue #8). This is the gate the
            // hover path got on 2026-09-07; the click path never received it.
            // Refusing here is a no-op, not a rehide: these monitors are
            // passive, so the click reaches the app that owns the window.
            if let screen, let overlay = foreignOverlay(under: location, of: screen) {
                PelmetLog.log("band: click refused — on \(overlay)")
                return
            }
            if let screen, isInPinnedRightZone(location, on: screen) {
                PelmetLog.log("band: click refused — on Control Center, the clock or right of them")
                return
            }
            guard isEmptyMenuBarArea(location, on: screen) else { return }
            if event.type == .rightMouseDown {
                // Right-click on empty bar: the settings entry that survives a
                // hidden icon. Opt-out for bars shared with an app that wants
                // the same click (#8) — a separator's right-click is
                // unaffected, so turning this off keeps a way in.
                //
                // Reached only when the tap had no claim to swallow on (no
                // Accessibility, a pointer that stood still too long, a bar
                // that moved under it). macOS has drawn its own menu by now
                // and this one replaces it — the flash in #140.
                guard appState.settings.barRightClickMenuActive else { return }
                PelmetLog.log("band: right-click on the empty bar, unclaimed — the OS menu drew first")
                openBarContextMenu()
                return
            }
            guard appState.settings.revealTriggers.clickEnabled else { return }
            // Empty bar between visible icons is not a summons either:
            // the trigger zone ends at the chevron (see isHoverZone).
            if let screen, isPastRevealTriggerZone(location, on: screen) {
                PelmetLog.log("band: click refused — right of the chevron")
                return
            }
            accepted = true
            let acceptedCount = acceptedClickSequence.accept(
                rawCount: event.clickCount,
                timestamp: event.timestamp,
                doubleClickInterval: NSEvent.doubleClickInterval
            )
            PelmetLog.log("band: empty-area click raw=\(event.clickCount) accepted=\(acceptedCount)")
            if acceptedCount >= 2 {
                // Second click of a double: the deferred conceal (below) is
                // moot. With the feature off, ignore the click — acting
                // again reads as an open-shut flash.
                pendingConceal?.cancel()
                pendingConceal = nil
                if appState.settings.revealTriggers.doubleClickForAlwaysHidden {
                    appState.reveal([.hidden, .alwaysHidden], reason: .doubleClick)
                }
            } else if appState.sectionsRevealed, appState.settings.revealTriggers.doubleClickForAlwaysHidden {
                // Revealed bar (hover got there first, the usual case): a
                // plain click conceals, but a double's FIRST click landed
                // here too and collapsed the bar 170ms before the second
                // click reopened it wider — a choppy shut-then-open flash
                // (2026-09-05). Hold the conceal for the system's
                // double-click interval; a second click cancels it. Only the
                // dismiss waits — summoning below stays instant.
                pendingConceal?.cancel()
                let interval = NSEvent.doubleClickInterval
                pendingConceal = Task { @MainActor [weak appState] in
                    try? await Task.sleep(for: .seconds(interval))
                    guard !Task.isCancelled, let appState, appState.sectionsRevealed else { return }
                    PelmetLog.log("band: deferred single-click conceal fired")
                    appState.toggle(reason: .click)
                }
            } else {
                // Concealed bar: a single click acts IMMEDIATELY — the old
                // 300ms double-click defer made every plain click feel dead.
                // A double's second click widens the reveal on top
                // (revealRequested unions), so no defer is needed here.
                appState.toggle(reason: .click)
            }
        } else if appState.isRevealed {
            // Clicks inside Pelmet's own UI or a status-item menu/popover are
            // part of using the revealed items — and while the settings window
            // is open nothing collapses, period. Clicks on an "always show"
            // display never collapse either: the display's policy wins.
            if !appState.editorHoldsBar, !NSApp.isActive, !pointerIsOverElevatedWindow(),
               appState.settings.behavior(forDisplayUUID: screen?.displayUUIDString) == .collapse {
                concealOnceMenusClose()
            }
        }
    }

    /// A click elsewhere also closes the popover an item had open, but its
    /// window fades for a beat (Passwords' for ~160ms), and concealing under
    /// it takes the icon off the bar still highlighted: the grey capsule
    /// stays until the next reveal (#172, from @mr-steveryan's #173). So the
    /// conceal waits for the last pop-up-menu-level window to go, the same
    /// oracle the rehide hold reads, at most `concealMenuWait`: Control
    /// Center keeps one up on a full-screen Space. No menu up, no wait.
    private func concealOnceMenusClose() {
        pendingConceal?.cancel()
        pendingConceal = nil
        guard let owner = SectionGrouper.popUpMenuOwner() else {
            appState?.rehideTriggered(.clickedElsewhere)
            return
        }
        PelmetLog.log("band: click elsewhere waits for \(owner)'s menu to go")
        let started = Date()
        pendingConceal = Task { @MainActor [weak self] in
            while !Task.isCancelled, Date().timeIntervalSince(started) < AppTiming.concealMenuWait,
                  SectionGrouper.popUpMenuOwner() != nil {
                try? await Task.sleep(for: .milliseconds(30))
            }
            // Settings or the editor may have come up during the wait.
            guard !Task.isCancelled, let appState = self?.appState, appState.isRevealed,
                  !appState.editorHoldsBar, !NSApp.isActive else { return }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let left = SectionGrouper.popUpMenuOwner()
            PelmetLog.log(left.map { "band: \($0)'s menu still up after \(ms)ms, concealing anyway" }
                          ?? "band: menu gone after \(ms)ms, concealing")
            appState.rehideTriggered(.clickedElsewhere)
        }
    }

    /// How long after Pelmet posts a shielded click a click is taken for it,
    /// should a monitor's copy of the event come without the tag.
    private static let ownClickWindow: TimeInterval = 0.25

    /// Why `event` is a click Pelmet posted itself (the press relay's, the
    /// « toggle's, the clock's replay), nil for the user's. Pelmet's sources
    /// tag their events (`SyntheticInput.tag`); a shielded click (the relay's
    /// and the « toggle's) is also known by its time.
    private func ownPostedClick(_ event: NSEvent) -> String? {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.tag { return "tagged" }
        guard let posted = SyntheticInput.clickPostedAt else { return nil }
        let after = event.timestamp - posted
        guard after > -0.05, after < Self.ownClickWindow else { return nil }
        return "untagged, \(Int(after * 1000))ms after a shielded click"
    }

    // MARK: - Geometry

    /// In the band AND on the bar itself. A pointer resting on another app's
    /// window that straddles the band — Sconce's notch surface (640×542 at
    /// y=-44, 2026-09-07) — is that app's hover, not ours: hovering the notch
    /// to open Sconce revealed the hidden section a beat later, which read as
    /// the bar "going blank and re-rendering". The window-server hit-test is
    /// the arbiter (it honours ignoresMouseEvents, so Sconce's transparent
    /// canvas margins still count as bar; a geometric containment check
    /// would not, and would also catch Control Center's host window across
    /// the top-right quadrant). Thin strips (Unclutter's 2pt trigger) and the
    /// menubar host window itself never exceed the band's height.
    private func isBarHover(_ point: NSPoint, of geometry: ScreenGeometry) -> Bool {
        guard isInMenuBarBand(point, of: geometry) else { return false }
        let screen = geometry.screen
        let overlay = foreignOverlay(under: point, of: screen)
        if overlay != lastForeignOverlay {
            lastForeignOverlay = overlay
            PelmetLog.log("band: pointer \(overlay.map { "on \($0)" } ?? "off any") overlay at (\(Int(point.x)),\(Int(screen.frame.maxY - point.y)))")
        }
        return overlay == nil
    }

    private var lastForeignOverlay: String?
    /// The last window-info verdict, keyed by window number. The hit-test
    /// IPC still runs on every move so a new window under the pointer is
    /// seen at once; only the window-info fetch for the SAME window is
    /// skipped for 250ms (perf audit 2026-09-15, fix 4a: the two IPCs were
    /// half the in-band per-move cost). A live resize across the
    /// band-height threshold is the one thing the TTL bounds.
    private var overlayVerdict: (number: Int, verdict: String?, takenAt: TimeInterval)?

    /// Owner + size of another process's tall window under the point, or nil
    /// when the hit is the bar (or one of our own covers / ghosts).
    private func foreignOverlay(under point: NSPoint, of screen: NSScreen) -> String? {
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        guard number > 0 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = overlayVerdict, cached.number == number, now - cached.takenAt < 0.25 {
            return cached.verdict
        }
        let verdict = foreignOverlayVerdict(windowNumber: number, of: screen)
        overlayVerdict = (number, verdict, now)
        return verdict
    }

    private func foreignOverlayVerdict(windowNumber number: Int, of screen: NSScreen) -> String? {
        guard let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(number)) as? [[String: Any]],
              let window = windows.first,
              let pid = window[kCGWindowOwnerPID as String] as? Int32,
              pid != ProcessInfo.processInfo.processIdentifier,
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              let height = bounds["Height"], let width = bounds["Width"], let y = bounds["Y"]
        else { return nil }
        // The band as cached: an external's visibleFrame keeps none, and any
        // window under the pointer there, the bar's own, would be taller.
        let bandHeight = geometry(of: screen)?.band.height ?? (screen.frame.maxY - screen.visibleFrame.maxY)
        guard height > bandHeight + 1 else { return nil }
        // Below desktop level nothing can be occluding the bar. The hit-test
        // intermittently resolves to Finder's wallpaper window on an external
        // display (`Finder 3440×1440@y-164 L-2147483603`, 13 times in one
        // session) — harmless on the hover path, which re-reads on the next
        // mouseMoved, but a click has no next event and would be swallowed.
        let layer = window[kCGWindowLayer as String] as? Int ?? 0
        guard layer >= 0 else { return nil }
        let owner = window[kCGWindowOwnerName as String] as? String ?? "pid \(pid)"
        return "\(owner) \(Int(width))×\(Int(height))@y\(Int(y)) L\(layer)"
    }

    private func isInMenuBarBand(_ point: NSPoint, of screen: NSScreen) -> Bool {
        guard let geometry = geometry(of: screen) else { return false }
        return isInMenuBarBand(point, of: geometry)
    }

    private func isInMenuBarBand(_ point: NSPoint, of geometry: ScreenGeometry) -> Bool {
        guard geometry.band.height > 0, NSMouseInRect(point, geometry.band, false) else { return false }
        if let notch = geometry.notch, point.x > notch.minX, point.x < notch.maxX { return false }
        return true
    }

    /// Empty = the AX element under the pointer belongs to the menubar host
    /// but is not an item/menu. A systemwide hit-test works on every display
    /// (the snapshot's frames are main-display-only, which silently broke
    /// empty-click detection on external screens).
    /// macOS 27 parks the privacy indicator — the purple dot — at the far
    /// right of the bar, past the clock. It draws no AX element of its own,
    /// so `isEmptyMenuBarArea` reads it as bare bar and a click aimed at the
    /// clock that lands a few points wide summoned the hidden icons instead
    /// (reported 2026-09-17). Nothing of Pelmet's is reachable right of the
    /// clock, so the whole zone is out of bounds for the click trigger.
    /// The clock and Control Center themselves are out of bounds too (#37,
    /// 2026-09-19): macOS pins both, nothing of Pelmet's can sit on them,
    /// and a click there mid-reflow (the clock relay drops the assertion
    /// right before it replays the click) can hit-test as the agent's bare
    /// backdrop and summon the hidden icons — so the zone starts at the
    /// leftmost of the two, not at the clock's right edge.
    /// Mirrored per display by right-edge inset, the way ClockClickRelay
    /// does it: the bar repeats on every screen at the same inset, while the
    /// walk only ever hands back the main display's copy of the pair.
    /// Neither in the walk (locked screen, empty AX) is no rule.
    private func isInPinnedRightZone(_ point: NSPoint, on screen: NSScreen) -> Bool {
        guard let zoneMinX = pinnedZoneMinX() else { return false }
        return isAtOrRight(of: zoneMinX, point, on: screen)
    }

    /// The reveal triggers (hover dwell, empty-area click) work on the
    /// strip up to and including the chevron — the middle of the screen to
    /// Pelmet's icon, where the hidden icons land. Everything right of the
    /// icon — the visible section, the system items, Control Center, the
    /// clock — is a place the user goes for its own sake (Gab, 2026-09-19);
    /// the icon's click toggles through its own button. The icon was left
    /// out of the hover zone at first; with the chevron on, a hover that
    /// stops on the icon itself and reveals nothing read as broken (Gab,
    /// 2026-09-20). With the chevron switched off the bound is the visible
    /// section's leftmost live icon (`HiddenLine.hoverEdge`), and with
    /// nothing in Visible either it falls back to the pinned pair.
    private func isPastRevealTriggerZone(_ point: NSPoint, on screen: NSScreen) -> Bool {
        // The chevron behind Apple's « on a display that reveals in the bar:
        // the bar has no room for the hidden icons either, and a hover by the
        // notch only flickered them behind the « (#81, live test). A panel
        // or a row still opens from the zone.
        if let appState, appState.chevronTrapToggle != nil,
           appState.settings.revealTarget(forDisplayUUID: screen.displayUUIDString) == .menuBar { return true }
        guard let bound = revealTriggerMaxX() ?? pinnedZoneMinX() else { return false }
        return isAtOrRight(of: bound, point, on: screen)
    }

    /// Main-display x past which the reveal triggers stop: the chevron's
    /// right edge, else the leftmost live icon assigned to Visible, short of
    /// any that stands among the Hidden ones.
    private func revealTriggerMaxX() -> CGFloat? {
        // Behind Apple's « the chevron's window stays parked on the «, which
        // put the « inside the zone: a hover there revealed every hidden icon
        // straight behind it (#81). The triggers stop short of it, a pointer
        // resting 1pt left of its frame on the way in still revealed.
        if let toggle = appState?.chevronTrapToggle {
            // A global x: as a main-display x, the way `liveChevronMaxX`
            // reads the chevron (review, 2026-10-19).
            let x = toggle.minX - 8
            guard let geometry = screenGeometry.first(where: { x >= $0.frame.minX && x < $0.frame.maxX }),
                  let primary = screenGeometry.first else { return x }
            return primary.frame.maxX - (geometry.frame.maxX - x)
        }
        guard let appState, let items = appState.snapshot?.items,
              let primaryMaxX = NSScreen.screens.first?.frame.maxX else { return nil }
        let live = items.compactMap { item -> (id: ItemID, frame: CGRect)? in
            guard let frame = item.frame, MenuBarGeometry.isInPrimaryBand(frame, primaryMaxX: primaryMaxX) else { return nil }
            return (item.id, frame)
        }
        let walked = live.first(where: { MenuBarPolicy.isChevronID($0.id, pelmetBundleID: PelmetBundle.mainID) })?.frame.maxX
        // The chevron's own window first: right after a swap the snapshot
        // still holds the other layout's frames, and a hover resting by the
        // chevron read as past the zone (#84).
        if let drawn = liveChevronMaxX() {
            noteEdgeMismatch(drawn: drawn, walked: walked)
            return drawn
        }
        if let walked { return walked }
        let model = appState.settings.sectionModel
        let visible = live.filter { model.section(of: $0.id) == .visible }
        // Only live mode has the Hidden icons standing under a cover. Any
        // other time one listed here is the walk's leftover of a conceal,
        // and one a show rule has out alone stands beside the Visible ones.
        let alone = Set(appState.snapshot?.shownAlone.map(\.sectionKey) ?? [])
        let hidden = appState.transitions.liveModeActive
            ? live.filter { model.section(of: $0.id) != .visible && !alone.contains($0.id.sectionKey) } : []
        return HiddenLine.hoverEdge(line: appState.hiddenLineFrame?.minX, visible: visible.map(\.frame.minX), hidden: hidden.map(\.frame.minX))
    }

    /// The drawn chevron's right edge as a main-display x (the bar repeats
    /// on every screen at the same right inset), nil when it isn't in a
    /// screen's band (icon off, not placed yet). Behind Apple's « it stays
    /// in the band, parked on the « (#81).
    /// On the per-move path: the screens come from the cache, the main
    /// display first as in `NSScreen.screens`.
    private func liveChevronMaxX() -> CGFloat? {
        guard let frame = appState?.chevronWindowFrame,
              let geometry = screenGeometry(containing: NSPoint(x: frame.midX, y: frame.midY)),
              let primary = screenGeometry.first,
              geometry.band.intersects(frame) else { return nil }
        return primary.frame.maxX - (geometry.frame.maxX - frame.maxX)
    }

    private var lastEdgeMismatch: String?
    /// One line each time the drawn and walked edges start or stop
    /// disagreeing: how stale the snapshot's chevron gets, live.
    private func noteEdgeMismatch(drawn: CGFloat, walked: CGFloat?) {
        let note = walked.flatMap { abs($0 - drawn) > 4 ? "drawn \(Int(drawn)) vs walked \(Int($0))" : nil }
        guard note != lastEdgeMismatch else { return }
        lastEdgeMismatch = note
        if let note { PelmetLog.log("band: chevron edge \(note)") }
    }

    /// Main-display x where Control Center / the clock begin (the leftmost
    /// of the two that is in the walk), nil when neither is.
    private func pinnedZoneMinX() -> CGFloat? {
        guard let primary = NSScreen.screens.first, let items = appState?.snapshot?.items else { return nil }
        let primaryMaxX = primary.frame.maxX
        return items.compactMap { item -> CGFloat? in
            guard item.id.rawValue.hasSuffix("::com.apple.menuextra.clock")
                    || item.id.rawValue.hasSuffix("::com.apple.menuextra.controlcenter"),
                  let frame = item.frame, MenuBarGeometry.isInPrimaryBand(frame, primaryMaxX: primaryMaxX)
            else { return nil }
            return frame.minX
        }.min()
    }

    /// A main-display bound mirrored onto `screen` by right-edge inset, the
    /// way ClockClickRelay does it: the bar repeats on every screen at the
    /// same inset, while the walk only ever hands back the main copy.
    private func isAtOrRight(of mainX: CGFloat, _ point: NSPoint, on screen: NSScreen) -> Bool {
        mirrored(mainX, on: screen).map { point.x >= $0 } ?? false
    }

    private func mirrored(_ mainX: CGFloat, on screen: NSScreen) -> CGFloat? {
        NSScreen.screens.first.map { screen.frame.maxX - ($0.frame.maxX - mainX) }
    }

    /// What a point of the bar holds. `unlessPill`: empty unless a Live
    /// Activity pill stands there, which takes a read of the pills.
    private enum BarAnswer { case empty, taken, unlessPill(CGPoint, role: String, owner: String) }

    /// `recordsHit: false` for the right-click claim, which asks the same
    /// question on the move path: it must not log a line per move, and
    /// `lastHitOwner` belongs to the click that reads it next (⌘-drag).
    private func barAnswer(at point: NSPoint, on screen: NSScreen?, recordsHit: Bool) -> BarAnswer {
        guard let primary = NSScreen.screens.first else { return .taken }
        // Convert bottom-left mouse coords → top-left AX coords.
        let axPoint = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
        // The bar's topmost row is MenuBarAgent's own window, and it shadows
        // everything drawn under it: at the row's y the hit test answers
        // AXWindow/com.apple.MenuBarAgent for the WHOLE width — over "File",
        // over the Apple glyph, everywhere — which read as empty bar, so
        // every click along the very top edge toggled a reveal (#147, grid
        // probe 2026-11-13). The click belongs to whatever is drawn there, so
        // ask a few points into the bar instead. Per display: a side bar's
        // top row is at its own screen's y, not at 0.
        let screenTopAX = primary.frame.maxY - (screen?.frame.maxY ?? primary.frame.maxY)
        let probeY = max(axPoint.y, screenTopAX + Self.barTopProbeInset)
        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(axPoint.x), Float(probeY), &element) == .success,
              let element else {
            // Nothing under the pointer at all — treat as empty bar.
            return .empty
        }
        var roleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
        let role = roleValue as? String ?? ""
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let owner = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        // Pelmet's OWN extras bar under the pointer is one of its items,
        // not empty space: right after the chevron moved (a capture shifts
        // the bar 3pt, a conceal reflows it) the item's AX frame lags and
        // the hit lands on the bar element that holds it. Reading that as
        // an empty-area click toggled a reveal, the button's own action
        // then queued the opposite, and the pointer's hover reopened the
        // bar — a click that flashed open-shut-open (16 times across two
        // logs, 2026-09-18).
        if role == "AXMenuBar", pid == ProcessInfo.processInfo.processIdentifier, Self.isOwnExtrasBar(element) {
            if recordsHit { PelmetLog.log("band: hit-test role=AXMenuBar owner=\(owner) → own extras bar, not empty") }
            return .taken
        }
        // Other apps' icons lag the same way: for ~0.6s after a reveal moves
        // the icons, the point over an icon answers with a menu-bar-only
        // app's MAIN menu bar (frame the whole bar, not its extras bar), and
        // that read as empty bar, so a click on the icon also toggled the bar
        // and hid the section under the menu it opened (Velja, Snib,
        // Bitwarden, probe 2026-11-23). An accessory app never draws a menu
        // bar, so its bar under the pointer is its icon mid-move. Frontmost
        // or regular (Finder is the backdrop even when another app is in
        // front), it stays backdrop as before.
        if role == "AXMenuBar", pid > 0, owner != PelmetBundle.agentID,
           pid != NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .regular {
            if recordsHit { PelmetLog.log("band: hit-test role=AXMenuBar owner=\(owner) → a menu-bar app's icon mid-move, not empty") }
            return .taken
        }
        // The corner left of the Apple menu is the Apple menu's, not empty
        // space: macOS opens it from the screen's very edge while the item's
        // AX frame starts 10pt in, so the strip between hit-tests as the bare
        // backdrop and a corner click toggled a reveal under the menu that
        // was opening — a click on the glyph itself was already refused
        // (#147, probe 2026-11-13). Whichever bar is under the pointer
        // answers for its own display. The screen's edge gates the frame
        // reads, so a click anywhere else on the bar pays nothing for this.
        if role == "AXMenuBar", let screen,
           point.x - screen.frame.minX <= AppleMenuCorner.maxInset,
           let bar = Self.axFrame(element),
           AppleMenuCorner.holdsClick(
               pointX: point.x,
               barMinX: bar.minX,
               appleMinX: Self.firstItemMinX(of: element)
           ) {
            if recordsHit {
                PelmetLog.log("band: hit-test x=\(Int(point.x)) owner=\(owner) → the Apple menu's corner, not empty")
            }
            return .taken
        }
        // A Live Activity pill under the point owns the click (#226): the hit
        // test over one answers MenuBarAgent's bar-wide AXWindow. Asked only
        // on a window or group answer, since reading the pills costs a few
        // IPCs and the bare bar answers AXMenuBar.
        if role == "AXWindow" || role == "AXGroup" {
            if recordsHit { lastHitOwner = nil }
            return .unlessPill(CGPoint(x: axPoint.x, y: probeY), role: role, owner: owner)
        }
        // Items, buttons and app menus are not empty; the app's bare
        // AXMenuBar backdrop and the agent's window/group are (`BarHit`).
        let empty = BarHit.isEmpty(role: role, ownerIsAgent: owner == PelmetBundle.agentID, onPill: false)
        if recordsHit {
            lastHitOwner = role == "AXMenuBarItem" && owner != "?" ? owner : nil
            PelmetLog.log("band: hit-test role=\(role) owner=\(owner) → empty=\(empty)")
        }
        return empty ? .empty : .taken
    }

    /// The click's answer, the pills read right here: a click waits for it.
    private func isEmptyMenuBarArea(_ point: NSPoint, on screen: NSScreen?) -> Bool {
        switch barAnswer(at: point, on: screen, recordsHit: true) {
        case .empty: return true
        case .taken: return false
        case .unlessPill(let at, let role, let owner):
            let pill = PillProbe.pill(at: at)
            let empty = BarHit.isEmpty(role: role, ownerIsAgent: owner == PelmetBundle.agentID, onPill: pill != nil)
            if let pill {
                PelmetLog.log("band: hit-test role=\(role) owner=\(owner) → on a Live Activity pill (\(pill.identifier)), not empty")
            } else {
                PelmetLog.log("band: hit-test role=\(role) owner=\(owner) → empty=\(empty)")
            }
            return empty
        }
    }

    /// How far into the bar the hit test is asked, past MenuBarAgent's own
    /// window on the top row. The row measured 1pt (AX y=0 was the agent's
    /// window, y=1 the app's bar); 3 clears it with room to spare and is
    /// still well inside a 24pt bar.
    private static let barTopProbeInset: CGFloat = 3

    /// An element's AX frame (top-left origin), nil when AX won't give both
    /// halves of it.
    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// The left edge of a menu bar's first item, the Apple menu — every app's
    /// bar has it at child 0. Nil when the bar gives no children to read.
    private static func firstItemMinX(of bar: AXUIElement) -> CGFloat? {
        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement], let first = children.first else { return nil }
        return axFrame(first)?.minX
    }

    /// The element is Pelmet's `AXExtrasMenuBar` (its status items' bar),
    /// as opposed to its app menu bar, which only spans the bar while a
    /// Pelmet window is frontmost.
    private static func isOwnExtrasBar(_ element: AXUIElement) -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        // Not frontmost: Pelmet has no app menu bar on screen, so its only
        // AXMenuBar under the pointer is the extras bar.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != me { return true }
        var extras: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(me), "AXExtrasMenuBar" as CFString, &extras) == .success,
              let extras else { return false }
        return CFEqual(extras, element)
    }

}
