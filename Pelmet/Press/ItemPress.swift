// ItemPress.swift
// Opens a menu bar item's menu in place, hidden or not. An item on the bar is
// clicked where it sits. A concealed one is brought back on its own beneath
// a cover (its section stays concealed, nothing else reflows), clicked with
// a shielded HID click at its centre, kept revealed until what the click
// showed is gone, and put back under a cover of its own through the
// engine's conceal. An item behind the native « is reached by expanding it
// for the press.
//
// The cover hides the reveal and the click, then lifts: the real icon shows
// highlighted with its menu dropping from it (`pressCoverLiftsAfterClick`).
//
// 第三方按钮明确挂有原生菜单时可直接打开。自绘弹窗、系统模块和右键菜单仍按实际坐标点击：
// SwiftUI 按钮收到辅助功能操作后可能一直高亮，系统模块也可能接受操作却不弹窗。
//
// Pelmet's own extras are not clicked at all: their action runs directly
// (`pressOwn`), the one their button runs on a click. A click on our own
// status item put the main thread in our own menu tracking, so the relay's
// log and oracles stalled until the menu closed, and a cover, a shield and
// a pointer warp had nothing to hide.
//
// One relay at a time: a press that arrives while an earlier one still waits
// on its menu makes that one yield, then runs. A yield is a flag, never a
// task cancellation: a cancelled task's sleeps return at once, which cut a
// click short between its down and up, and a relay that has started always
// puts back what it brought.

import AppKit
import PelmetCore
import PelmetEngine

@MainActor
final class ItemPress {
    enum Button {
        case primary
        /// The right click: the menu an item keeps for it.
        case secondary
    }

    /// How a press showed something, for the log and for the wait for it to
    /// be gone: the way it showed is the way it is checked undone.
    private enum Sign: String {
        case window = "a window"
        case ownWindow = "its own window"
        case appInFront = "its app in front"
    }

    /// One relay. `yielded` is set by the press that supersedes it.
    private final class Run {
        private(set) var yieldedAt: Date?
        var task: Task<Void, Never>?
        var yielded: Bool { yieldedAt != nil }

        func yield() {
            if yieldedAt == nil { yieldedAt = Date() }
        }

        /// A wait's deadline, cut short once the relay has yielded: the
        /// next press is waiting on it.
        func capped(_ deadline: Date) -> Date {
            yieldedAt.map { min(deadline, $0.addingTimeInterval(AppTiming.pressYieldWait)) } ?? deadline
        }
    }

    /// What the window oracles need from the screens, read on the main
    /// actor so the window list can be walked off it.
    private nonisolated struct Geometry: Sendable {
        /// The clicked bar's display top, CG global (0 on the main one).
        let barTop: CGFloat
        /// The bar's height below that top.
        let barBottom: CGFloat
        /// Where the click lands. A menu or popover the press opens is
        /// anchored to the item, so its span sits near this x — recorded,
        /// not yet gated on, so #151's log says whether it discriminates.
        let clickX: CGFloat
    }

    /// The on-screen windows the oracles watch, by window number. Numbers,
    /// not totals: another app's window leaving as the press's own arrives
    /// keeps a total still, and the press read that as nothing shown and
    /// put the item back under an open panel. Measured 2026-11-11, #142:
    /// Control Center's panel was on screen from 10:21:46.150 to
    /// 10:21:50.498 and the press logged "showed nothing" at 10:21:49.
    private nonisolated struct WindowCounts: Sendable {
        /// Elevated windows that are not Pelmet's (a menu, a popover).
        var elevated: Set<Int> = []
        /// Windows of the item's own app.
        var own: Set<Int> = []
        /// #151: windows that could have been the menu and were not
        /// counted, by window number. Kept as numbers and formatted only
        /// when a press ends in "showed nothing" — the poll runs every
        /// 30ms for up to `pressMenuWait`, so nothing is built per walk.
        var turnedDown: [Int: TurnedDown] = [:]
    }

    /// A window the elevated gate turned down, as the window list gave it.
    private nonisolated struct TurnedDown: Sendable {
        let layer: Int
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
        let owner: String

        /// Which gate turned it down, against the geometry that judged it.
        func why(_ g: Geometry) -> String {
            let lowest = g.barTop + g.barBottom + 60
            var gates: [String] = []
            if layer != 0 { gates.append("layer \(layer)") }
            if height <= AppTiming.pressPanelFloor {
                gates.append("height \(Int(height))≤\(Int(AppTiming.pressPanelFloor))")
            }
            if y < g.barTop { gates.append("y \(Int(y))<\(Int(g.barTop))") }
            if y > lowest { gates.append("y \(Int(y))>\(Int(lowest))") }
            let gap = max(0, max(x - g.clickX, g.clickX - (x + width)))
            return "\(owner) \(Int(width))×\(Int(height)) at \(Int(x)),\(Int(y)) click-gap \(Int(gap))pt — \(gates.joined(separator: " + "))"
        }
    }

    private weak var appState: AppState?
    private var current: Run?
    /// A relay is on the bar (locating, revealing, clicking, putting back).
    var isRunning: Bool { current != nil }
    /// A relay holds the « open for an icon behind it: the icons it exposed
    /// hit-test as empty bar, and a click on one is never an empty-bar click.
    private(set) static var holdsOverflowOpen = false
    /// The last walk `settledItem` took listed nothing: a locked screen,
    /// not a bar without the item.
    private var lastWalkEmpty = false

    init(appState: AppState) {
        self.appState = appState
    }

    // MARK: - Entry

    /// `display`: the one the press was made from (the panel's). Its bar's
    /// copy of the item is clicked, so the menu opens there; nil, or the
    /// main display, clicks the main display's copy.
    func open(_ id: ItemID, button: Button, display: CGDirectDisplayID? = nil) {
        let requested = Date()
        let previous = current
        if let previous {
            PelmetLog.log("press: \(id.sectionKey.rawValue) — the running relay yields")
            previous.yield()
        }
        let run = Run()
        current = run
        // 点击先占队列，等待采图安全收尾的时间也计入日志；连续点选仍由最新一次接手。
        appState?.transitions.passWaiterArrived()
        let after = previous?.task
        run.task = Task { @MainActor [weak self] in
            await after?.value
            if !run.yielded { await self?.appState?.transitions.awaitPicturePass(pressing: id.sectionKey) }
            await self?.relay(id.sectionKey, button: button, display: display, requested: requested, run: run)
            if self?.current === run {
                self?.current = nil
                // 排队期间推迟的溢出检查只使用已稳定的布局，动画中的布局留给下一次读取。
                if self?.appState?.snapshot?.itemsAtRest == true { self?.appState?.overflowHoldEnded() }
            }
        }
    }

    // MARK: - Relay

    /// Locate the item, reveal it alone if it is concealed, click it, wait
    /// its menu out, put it back.
    private func relay(_ key: ItemID, button: Button, display: CGDirectDisplayID?, requested: Date, run: Run) async {
        guard let appState else { return }
        func ms() -> Int { Int(-requested.timeIntervalSinceNow * 1000) }
        // A relay superseded before it started leaves the bar alone: a
        // cover, a reveal and a conceal for nothing would only flash.
        guard !run.yielded else {
            PelmetLog.log("press: \(key.rawValue) — superseded before it started")
            return
        }
        if key.bundleID == PelmetBundle.mainID,
           let need = appState.ownPressNeed(key, secondary: button == .secondary) {
            await pressOwn(key, need: need, button: button, requested: requested, run: run)
            return
        }
        guard !appState.applying else {
            PelmetLog.log("press: \(key.rawValue) refused — an Apply pass has the bar")
            return
        }
        // A reveal or conceal in flight gives false frames and a bar that is
        // about to change under the click.
        let settleBy = Date().addingTimeInterval(AppTiming.pressTransitionWait)
        while appState.isTransitioning, Date() < settleBy, !run.yielded {
            try? await Task.sleep(for: .milliseconds(30))
        }
        let barSettled = !appState.isTransitioning
        // A click opens the item's menu on the display whose bar it lands
        // on, real button or stand-in, as the user's own click there would:
        // a press made from a panel on another display clicks that bar's
        // copy (#26: Vorssaint's menu opened on the built-in, the panel on
        // the LG). The walk keeps the main display's copy.
        let aimDisplay = display == CGMainDisplayID() ? nil : display

        // A walk of its own, never the mirror: it can be 30s old, and a
        // width change since (a growing meter, the camera pill) puts the
        // frames where the click would land on a neighbour.
        var snap = await appState.engine.freshSnapshot()
        var onBar = Self.onBar(key, in: snap)
        // Where the click lands: `onBar`'s frame, or its copy on the
        // display the press was made from.
        var aim = await aimed(onBar, display: aimDisplay)?.aim
        if onBar == nil, key.bundleID == PelmetBundle.mainID {
            // Pelmet's own items hide by their own visibility, not the
            // assertion: out of the AX tree and out of the concealed set
            // while their section is concealed, and an item-only reveal
            // brings nothing back. Their section opens as the hotkey would
            // open it, and the item is clicked where it lands.
            appState.showItemInBar(key)
            let by = Date().addingTimeInterval(AppTiming.pressTransitionWait)
            while appState.isTransitioning, Date() < by, !run.yielded {
                try? await Task.sleep(for: .milliseconds(30))
            }
            await appState.waitUntilQuiesced(interval: 0.15, deadline: 2, poll: .milliseconds(30))
            if let found = await settledItem(key, display: aimDisplay, run: run) {
                snap = found.snap
                onBar = found.item
                aim = found.aim
            }
        }
        let concealed = snap.concealed.contains { $0.sectionKey == key }
        guard onBar != nil || concealed else {
            PelmetLog.log("press: \(key.rawValue) — not on the bar, \(ms())ms")
            return
        }
        guard !run.yielded else {
            PelmetLog.log("press: \(key.rawValue) — superseded before it started")
            return
        }
        let revealsItem = onBar == nil
        // Behind the main bar's « the press display's copy is clicked when
        // that bar draws it, the « left shut; without one, that bar's «
        // expanded and its copy there clicked, as always.
        let behindMain = onBar != nil && ApplyPass.trapped(snap, appState: appState).contains(key)
        var trapped = behindMain && aim?.onPressDisplay != true
        // With no copy on the press display, another display's bar that
        // draws it is clicked, the « left shut. Docked, the built-in's «
        // came and went with its pills while the LG's bar drew Folder Peek
        // and Stats, and expanded it left the walk on the «'s phantom: 0 of
        // 6 presses opened anything (2026-11-20).
        var clickDisplay = aimDisplay
        if trapped, let elsewhere = await drawnElsewhere(onBar, besides: aimDisplay) {
            aim = elsewhere.aim
            clickDisplay = elsewhere.display
            trapped = false
        }
        PelmetLog.log("press: \(key.rawValue) (\(button == .secondary ? "secondary" : "primary")) — \(revealsItem ? "concealed, revealed alone" : trapped ? "behind the «" : behindMain && clickDisplay != aimDisplay ? "behind the main bar's «, display \(clickDisplay.map(String.init) ?? "?")'s copy clicked" : behindMain ? "behind the main bar's «, not the press display's" : "on the bar")")

        // Only a bar that is about to change needs hiding: an item at rest
        // on the bar is clicked as it is. The transitions are told the bar
        // is held, so no idle picture is taken of it meanwhile.
        let transitions = appState.transitions
        let changesBar = revealsItem || trapped
        var cover: TransitionCoordinator.BlinkCover?
        if changesBar {
            cover = await transitions.beginItemPressCover()
        }
        var target = onBar
        var revealed = false
        var toggle: OverflowToggle.Toggle?
        var nativeMenu: (before: WindowCounts, wasFront: Bool)?
        // Unhighlighted, with nothing of its own open: the item can be
        // pictured as the bar draws it.
        var atRest = false
        // The click landed on another display's bar than the main one.
        var clickedElsewhere = false
        if changesBar, !run.yielded {
            if revealsItem {
                revealed = true
                await appState.engine.reveal(items: [key])
                appState.updateSnapshot(await appState.engine.snapshot())
                let found = await settledItem(key, display: aimDisplay, run: run) { item, snap, aim in
                    guard button == .primary, aimDisplay == nil || aim.onPressDisplay else { return false }
                    let overlaps = !aim.onPressDisplay && ApplyPass.trapped(snap, appState: appState).contains(key)
                    nativeMenu = await Self.pressNativeMenu(
                        of: item, in: aim.frame, on: CGDisplayBounds(aimDisplay ?? CGMainDisplayID()),
                        duringReveal: true, overlapping: overlaps
                    )
                    return nativeMenu != nil
                }
                target = found?.item
                aim = found?.aim
                if let found, nativeMenu == nil {
                    snap = found.snap
                    trapped = !found.aim.onPressDisplay && ApplyPass.trapped(snap, appState: appState).contains(key)
                    if trapped, let elsewhere = await drawnElsewhere(found.item, besides: aimDisplay) {
                        aim = elsewhere.aim
                        clickDisplay = elsewhere.display
                        trapped = false
                    }
                }
                let unsettled = found?.settled != false ? ""
                    : aimDisplay != nil && found?.aim.onPressDisplay == false ? ", no copy on the press display's bar by the cap"
                    : ", frame still moving"
                PelmetLog.log("press: \(key.rawValue) revealed at \(ms())ms (\(found?.walks ?? 0) walk(s)\(unsettled))")
            }
            if trapped, !run.yielded, button == .primary, let target, let aim {
                // 采图后残留的坐标也会重叠。只有主屏确实没有系统折叠按钮，才直接打开应用自己的菜单。
                nativeMenu = await Self.pressNativeMenu(of: target, in: aim.frame, on: CGDisplayBounds(CGMainDisplayID()), overlapping: true)
                trapped = nativeMenu == nil
            }
            if trapped {
                toggle = await OverflowToggle.expandForPass()
                Self.holdsOverflowOpen = toggle != nil
                if toggle != nil {
                    if let found = await settledItem(key, run: run) {
                        target = found.item
                        aim = found.aim
                    } else if !run.yielded, !lastWalkEmpty, barSettled,
                              appState.picturePassSections == nil, !appState.applying {
                        // Expanded, the « hides nothing: an icon its own
                        // walk still misses is gone, its app removed it. Its
                        // phantom frame is a neighbour's, not clicked
                        // (review B5). A superseded press, a locked screen's
                        // empty walk, a bar still moving or held by a pass
                        // or an Apply says nothing.
                        target = nil
                        aim = nil
                        await appState.engine.forget(key)
                    }
                }
            }
        }

        if run.yielded, nativeMenu == nil {
            PelmetLog.log("press: \(key.rawValue) — superseded before the click, \(ms())ms")
        } else if trapped, toggle == nil {
            // The frame is the « 's phantom: a click there lands on a neighbour.
            PelmetLog.log("press: \(key.rawValue) — behind the « and it would not expand, not clicked, \(ms())ms")
        } else if let target, let aim {
            let frame = aim.frame
            clickedElsewhere = aim.onPressDisplay
            // Anchored, the item is out under that bar's held picture (#88).
            let targetDisplay = (clickedElsewhere ? clickDisplay : nil) ?? CGMainDisplayID()
            let unheld = transitions.unholdForPress(display: targetDisplay, at: frame.midX)
            defer { if unheld { transitions.reholdAfterPress() } }
            let geometry = Self.geometry(at: frame)
            if Self.aimProbeOn {
                let mid = CGPoint(x: frame.midX, y: frame.midY)
                PelmetLog.log("press: \(key.rawValue) aim x\(Int(frame.minX))..\(Int(frame.maxX)) y\(Int(frame.minY))..\(Int(frame.maxY)) click \(Int(mid.x)),\(Int(mid.y)) → \(Self.whatIsAt(mid)), want pid \(target.pid)")
            }
            // MenuBarAgent keeps two bar windows per display and one can lag.
            // With the « just expanded, the walk's copy of Snib sat 32pt right
            // of where the bar drew it, on Dimble's own icon, and the press
            // opened Dimble's menu instead, 4 of 4 (MenuHog, 2026-11-21). The
            // click takes whichever copy has the item under it.
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let alreadyOpened = nativeMenu != nil
            if nativeMenu == nil, button == .primary {
                nativeMenu = await Self.pressNativeMenu(of: target, in: frame, on: CGDisplayBounds(targetDisplay))
            }
            let before: WindowCounts
            let wasFront: Bool
            var barCameDown: Int?
            if let nativeMenu {
                (before, wasFront) = nativeMenu
            } else {
                // 只有坐标点击才需要遮罩放行。窗口服务器约需两帧才会让鼠标事件穿过。
                ConcealGhostOverlay.everyCoverPassesClicks(true)
                let passed = await appState.liveMirror.passClicksForPress()
                defer {
                    if passed { appState.liveMirror.takeClicksAfterPress() }
                    ConcealGhostOverlay.everyCoverPassesClicks(false)
                }
                if !passed { try? await Task.sleep(for: .milliseconds(40)) }
                let others = Self.otherCopies(of: target.id, besides: frame, in: await appState.engine.barCopies())
                let hit = await Self.statusButtonCenter(of: target, near: point, on: CGDisplayBounds(targetDisplay)) ?? point
                before = await Self.counts(pid: target.pid, geometry: geometry)
                wasFront = Self.isFrontmost(target.pid)
                appState.pressHoldsPointer = true
                let clicked = await ItemMover.shieldedClick(
                    at: hit, or: others.map { CGPoint(x: $0.midX, y: $0.midY) },
                    button: button == .secondary ? .right : .left, owner: target.pid
                )
                barCameDown = clicked.waited
                appState.pressHoldsPointer = false
                if hit != point {
                    PelmetLog.log("press: \(key.rawValue) confirmed its own status button at x\(Int(hit.x)), walk x\(Int(point.x))")
                }
                if let moved = others.first(where: { $0.midX == clicked.point.x && $0.midY == clicked.point.y }) {
                    PelmetLog.log("press: \(key.rawValue) — the walk's copy at x\(Int(frame.minX))..\(Int(frame.maxX)) had something else under it, the copy at x\(Int(moved.minX))..\(Int(moved.maxX)) clicked")
                }
            }
            let bar = clickDisplay.map {
                clickedElsewhere ? ", on display \($0)'s bar" : ", on the main bar (display \($0)'s had no copy to click)"
            } ?? ""
            let fullScreen = barCameDown.map { ", after the hidden bar came down (\($0)ms)" } ?? ""
            let route = alreadyOpened ? " (native menu during reveal)" : nativeMenu != nil ? " (native menu)" : ""
            PelmetLog.log("press: \(key.rawValue) clicked at \(ms())ms\(route)\(toggle == nil ? "" : " (« expanded)")\(bar)\(fullScreen)")
            // The reveal and the click are behind the cover; from here the
            // real icon shows, highlighted, with its menu dropping from it.
            if AppTiming.pressCoverLiftsAfterClick, toggle == nil, let lifting = cover {
                lifting.dismiss()
                cover = nil
                PelmetLog.log("press: \(key.rawValue) cover lifted at \(ms())ms")
            }
            let sign = await waitForSign(over: before, pid: target.pid, geometry: geometry, frontCounts: !wasFront, run: run)
            PelmetLog.log("press: \(key.rawValue) \(sign.map { "showed \($0.rawValue)" } ?? "showed nothing") at \(ms())ms")
            // An item that was never put away has nothing to wait for.
            if let sign, revealed || toggle != nil || unheld {
                atRest = await waitUntilGone(key, sign: sign, pid: target.pid, before: before, geometry: geometry, run: run, elapsed: ms)
            } else {
                atRest = sign == nil
            }
        } else {
            PelmetLog.log("press: \(key.rawValue) — not on screen, \(ms())ms")
        }

        if revealed || toggle != nil {
            // Put back under a cover of its own: the one from the reveal was
            // lifted for the menu, or has run out its safety by now.
            cover?.dismiss()
            cover = await transitions.beginBarCover(label: "press")
            // The panel's picture of it, as it looks now its menu is gone,
            // filmed under the cover. Not at the cap: still open, the item
            // is drawn highlighted.
            // Not after a click on another display's bar: that bar is the
            // bright one now, and a picture of the dimmed main bar is dim.
            if revealed, toggle == nil, atRest, !run.yielded, !clickedElsewhere,
               let frame = target?.frame, appState.settings.usesPanel {
                await appState.panelPresenter.repicture(key, frame: frame)
            }
            if let toggle { await OverflowToggle.collapseAfterPass(toggle) }
            Self.holdsOverflowOpen = false
            if revealed {
                await appState.engine.conceal(items: [key])
                appState.updateSnapshot(await appState.engine.snapshot())
            }
            if let cover {
                transitions.endBarCover(cover, label: "press") { transitions.pressEnded() }
            } else {
                transitions.pressEnded()
            }
        } else {
            cover?.dismiss()
            if changesBar { transitions.pressEnded() }
        }
        PelmetLog.log("press: \(key.rawValue) done at \(ms())ms")
    }

    // MARK: - Own items

    /// One of Pelmet's own extras: its action runs here, as its button would
    /// run it. No cover, no shield, no window oracles. A menu needs the item
    /// on the bar to anchor, so its section opens first (the item then stays
    /// out for the rehide machine, as after a hotkey); the camera's pill
    /// needs the camera live, which no reveal changes. The log line comes
    /// before the call: a menu holds the main thread in its tracking until
    /// it closes.
    private func pressOwn(
        _ key: ItemID, need: ExtrasManager.PressNeed, button: Button, requested: Date, run: Run
    ) async {
        guard let appState else { return }
        func ms() -> Int { Int(-requested.timeIntervalSinceNow * 1000) }
        let secondary = button == .secondary
        switch need {
        case .nothing:
            break
        case .live:
            guard appState.isOwnExtraShowing(key) else {
                PelmetLog.log("press: \(key.rawValue) — not live, nothing to open, \(ms())ms")
                return
            }
        case .onBar:
            if !appState.isOwnExtraShowing(key) {
                guard !appState.applying else {
                    PelmetLog.log("press: \(key.rawValue) refused — an Apply pass has the bar")
                    return
                }
                appState.showItemInBar(key)
                let by = Date().addingTimeInterval(AppTiming.pressTransitionWait)
                while appState.isTransitioning, Date() < by, !run.yielded {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                await appState.waitUntilQuiesced(interval: 0.15, deadline: 2, poll: .milliseconds(30))
                // The picture over the item's entrance lifts on the main
                // thread, which a menu holds until it closes: opened first,
                // the menu hung under a picture of the bar without its icon
                // (#167, 25 of 25 presses in the reporter's log).
                await appState.transitions.awaitPreviousLift()
                guard !run.yielded else {
                    PelmetLog.log("press: \(key.rawValue) — superseded before it started, \(ms())ms")
                    return
                }
            }
        }
        // An item that stayed out of the bar (its rule keeps it hidden) pops
        // its menu at the pointer.
        let anchored = need != .onBar || appState.isOwnExtraShowing(key)
        PelmetLog.log("press: \(key.rawValue) (\(secondary ? "secondary" : "primary")) own action at \(ms())ms\(anchored ? "" : ", not on the bar: menu at the pointer")")
        let ran = appState.activateExtra(key, secondary: secondary)
        PelmetLog.log("press: \(key.rawValue) own action \(ran ? "returned" : "not found") at \(ms())ms")
    }

    /// Hold the item revealed until what the click showed is undone: the
    /// windows are back to the count before, or the app is no longer in
    /// front. Concealing under an open popover orphans it (the item's button
    /// stays highlighted in the bar until the app is clicked again). "In
    /// front" alone is a weak sign — an app can stay in front after its
    /// popover closed — so it is capped short. A yielded relay waits
    /// `pressYieldWait` at most, the press behind it is waiting.
    /// True when it went: false at the cap or when a later press took over.
    @discardableResult
    private func waitUntilGone(
        _ key: ItemID, sign: Sign, pid: pid_t, before: WindowCounts, geometry: Geometry,
        run: Run, elapsed ms: () -> Int
    ) async -> Bool {
        let cap = Date().addingTimeInterval(sign == .appInFront ? AppTiming.pressFrontCap : AppTiming.pressMenuCap)
        while Date() < run.capped(cap) {
            let still: Bool
            switch sign {
            case .window:
                still = !(await Self.counts(pid: pid, geometry: geometry))
                    .elevated.subtracting(before.elevated).isEmpty
            case .ownWindow:
                still = !(await Self.counts(pid: pid, geometry: geometry))
                    .own.subtracting(before.own).isEmpty
            case .appInFront: still = Self.isFrontmost(pid)
            }
            if !still {
                PelmetLog.log("press: \(key.rawValue) gone at \(ms())ms")
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        PelmetLog.log("press: \(key.rawValue) given up at \(ms())ms\(run.yielded ? " (yielded)" : " (cap)")")
        return false
    }

    // MARK: - Locating

    /// 只操作目标应用在该显示器上的原生菜单按钮，避免过渡中的菜单栏或其他窗口截走点击。
    @concurrent
    private static func pressNativeMenu(
        of item: ObservedItem, in frame: CGRect, on display: CGRect, duringReveal: Bool = false, overlapping: Bool = false
    ) async -> (before: WindowCounts, wasFront: Bool)? {
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard let button = statusButton(of: item, near: point, on: display, duringReveal: duringReveal, overlapping: overlapping),
              let children = attribute(button, kAXChildrenAttribute) as? [AXUIElement],
              children.contains(where: { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole }),
              !overlapping || OverflowToggle.toggleFrames(onDisplay: display).isEmpty
        else { return nil }
        // 菜单窗口可以在操作返回前出现；关闭判定必须使用打开前的窗口记录。
        let before = await counts(pid: item.pid, geometry: Self.geometry(at: frame))
        let wasFront = await isFrontmost(item.pid)
        let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
        // 原生菜单可能在关闭后才回复。超时也可能已经弹出，再补点会立即把菜单关闭。
        return result == .success || result == .cannotComplete ? (before, wasFront) : nil
    }

    /// 重排时同一进程的空白菜单栏也会命中。自绘弹窗使用系统实际命中的状态按钮中心。
    @concurrent
    private static func statusButtonCenter(of item: ObservedItem, near point: CGPoint, on display: CGRect) async -> CGPoint? {
        guard let button = statusButton(of: item, near: point, on: display),
              let frame = buttonFrame(button), MenuBarGeometry.isInBand(frame, ofDisplay: display) else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.12)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(center.x), Float(center.y), &hit) == .success,
              let hit, CFEqual(hit, button) else { return nil }
        return center
    }

    nonisolated private static func statusButton(
        of item: ObservedItem, near point: CGPoint, on display: CGRect, duringReveal: Bool = false, overlapping: Bool = false
    ) -> AXUIElement? {
        guard item.pid > 0, item.pid != getpid(), let bundle = item.id.bundleID,
              !bundle.hasPrefix("com.apple."), !PelmetBundle.ownIDs.contains(bundle),
              !ItemMover.hiddenBarCovers(point) else { return nil }
        let app = AXUIElementCreateApplication(item.pid)
        guard let bar = attribute(app, kAXExtrasMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let buttons = attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
              let button = matchingNativeButton(in: buttons, at: point, on: display,
                                               duringReveal: duringReveal || (overlapping && buttons.count > 1), frameOf: buttonFrame),
              attribute(button, kAXRoleAttribute) as? String == kAXMenuBarItemRole else { return nil }
        return button
    }

    nonisolated private static func buttonFrame(_ element: AXUIElement) -> CGRect? {
        var frame = CGRect.zero
        guard let bounds = attribute(element, "AXFrame"), CFGetTypeID(bounds) == AXValueGetTypeID(),
              AXValueGetValue(bounds as! AXValue, .cgRect, &frame) else { return nil }
        return frame
    }

    nonisolated private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.12)
        var value: CFTypeRef?
        return axCopyAttribute(element, name as CFString, &value) == .success ? value : nil
    }

    /// 动画中只认所选屏幕上唯一命中的真实按钮。布局稳定后，单按钮应用允许系统占位图标与按钮错开。
    nonisolated static func matchingNativeButton<Element>(
        in buttons: [Element], at point: CGPoint, on display: CGRect, duringReveal: Bool,
        frameOf: (Element) -> CGRect?
    ) -> Element? {
        var hit: Element?
        for button in buttons {
            guard let frame = frameOf(button), !frame.isEmpty, MenuBarGeometry.isInBand(frame, ofDisplay: display),
                  frame.contains(point) || (!duringReveal && buttons.count == 1) else { continue }
            if !duringReveal { return button }
            guard hit == nil else { return nil }
            hit = button
        }
        return hit
    }

    /// The item's copy on the primary bar when the walk carries several
    /// (another display's bar has its own), with a frame.
    static func onBar(_ key: ItemID, in snap: EngineSnapshot) -> ObservedItem? {
        // 图标收回时，辅助功能树仍可能保留旧坐标；先按引擎的隐藏状态决定是否需要重新显示。
        guard !snap.concealed.contains(where: { $0.sectionKey == key }) else { return nil }
        let maxX = NSScreen.screens.first?.frame.maxX ?? .greatestFiniteMagnitude
        let copies = snap.items.filter { $0.id.sectionKey == key && $0.frame != nil }
        return copies.first { $0.frame.map { PlacementGeometry.isPrimary($0, screenMaxX: maxX) } ?? false }
            ?? copies.first
    }

    /// The item's other copies on the bar `frame` sits on, read apart from
    /// it: MenuBarAgent draws each display's bar in two windows.
    private static func otherCopies(of id: ItemID, besides frame: CGRect, in copies: [ItemID: [CGRect]]) -> [CGRect] {
        let mid = CGPoint(x: frame.midX, y: frame.midY)
        guard let display = NSScreen.screens.compactMap(\.directDisplayID).map(CGDisplayBounds)
            .first(where: { $0.contains(mid) }) else { return [] }
        return (copies[id] ?? []).filter {
            MenuBarGeometry.isInBand($0, ofDisplay: display)
                && abs($0.midX - frame.midX) > AppTiming.pressFrameTolerance
        }
    }

    /// Where a press made from `display` clicks the walk's `item`: its own
    /// copy on that display's bar in the last walk, paired by full id
    /// (`PressAim`), else its main copy. `awaitingDisplay`: that bar lists
    /// icons, so a missing copy may still come (a stand-in mid-swap).
    /// The first other display whose bar draws the item, the main display
    /// and `skip` aside: a copy the « holds there is no copy (`PressAim.aim`).
    /// Debug: launched with `-pelmet.debug.pressNoElsewhere YES`, no other
    /// display's copy is clicked, so a trapped press has to open the main
    /// bar's « (the only way to test that path docked, #166).
    private func drawnElsewhere(_ item: ObservedItem?, besides skip: CGDirectDisplayID?) async -> (aim: PressAim, display: CGDirectDisplayID)? {
        guard !UserDefaults.standard.bool(forKey: "pelmet.debug.pressNoElsewhere") else { return nil }
        guard let item, let frame = item.frame, let appState else { return nil }
        let copies = await appState.engine.barCopies()
        for id in NSScreen.screens.compactMap(\.directDisplayID) where id != CGMainDisplayID() && id != skip {
            let aim = PressAim.aim(id: item.id, main: frame, display: CGDisplayBounds(id), copies: copies)
            if aim.onPressDisplay { return (aim, id) }
        }
        return nil
    }

    private func aimed(_ item: ObservedItem?, display: CGDirectDisplayID?) async -> (aim: PressAim, awaitingDisplay: Bool)? {
        guard let item, let frame = item.frame else { return nil }
        guard let display, let appState else { return (PressAim(frame: frame, onPressDisplay: false), false) }
        let copies = await appState.engine.barCopies()
        let bounds = CGDisplayBounds(display)
        return (PressAim.aim(id: item.id, main: frame, display: bounds, copies: copies),
                PressAim.barListed(on: bounds, copies: copies))
    }

    /// The item once the frame the click aims at has stopped moving: the
    /// agent slides a revealed icon in, and a click aimed at a frame read
    /// mid-slide lands beside it. Walks until two in a row agree on the
    /// same bar (`PressAim.settles`), bounded by `pressFrameCap`; the last
    /// frame read stands if it never settles. A press made from another
    /// display waits there for that display's copy while its bar lists
    /// icons, and falls back to the main copy only at the cap.
    private func settledItem(
        _ key: ItemID, display: CGDirectDisplayID? = nil, run: Run,
        openWhileSettling: ((ObservedItem, EngineSnapshot, PressAim) async -> Bool)? = nil
    ) async -> (item: ObservedItem, snap: EngineSnapshot, aim: PressAim, walks: Int, settled: Bool)? {
        guard let appState else { return nil }
        let by = Date().addingTimeInterval(AppTiming.pressFrameCap)
        let tolerance = AppTiming.pressFrameTolerance
        var last: (item: ObservedItem, snap: EngineSnapshot, aim: PressAim)?
        var walks = 0
        var openEarly = openWhileSettling
        while !run.yielded {
            let snap = await appState.engine.freshSnapshot()
            lastWalkEmpty = snap.items.isEmpty
            walks += 1
            let item = Self.onBar(key, in: snap)
            if let item, let read = await aimed(item, display: display) {
                // A bar read at rest that still names no copy there never
                // will (an unnamed stand-in, a phantom): the main copy is
                // clicked from then on, ~0.5s in, not at the 1s cap (review,
                // 2026-10-13).
                // 新图标的坐标可能连续两次相同，但系统仍在重排按钮；用引擎已有的布局稳定标记判断可点击时机。
                let stillRevealing = snap.shownAlone.contains(key) && !snap.itemsAtRest
                let awaiting = read.awaitingDisplay && !snap.itemsAtRest
                if PressAim.settles(last?.aim, read.aim, tolerance: tolerance, awaitingDisplay: awaiting) {
                    if !stillRevealing { return (item, snap, read.aim, walks, true) }
                    // 同一应用可有多个图标；只在两次读到同一图标时提前打开，失败后等菜单栏稳定。
                    if !run.yielded, last?.item.id == item.id, let attempt = openEarly {
                        openEarly = nil
                        if await attempt(item, snap, read.aim) { return (item, snap, read.aim, walks, true) }
                    }
                }
                last = (item, snap, read.aim)
            } else {
                last = nil
            }
            guard Date() < by else { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return last.map { ($0.item, $0.snap, $0.aim, walks, false) }
    }

    // MARK: - Oracles

    /// Polls for an elevated window that was not on screen in `before`, a
    /// new window of the item's own app, or that app coming to the front (a
    /// popover activates it), within the menu wait. A yielded relay stops
    /// waiting after `pressYieldWait`: the click is already out and the
    /// item must not be put back under a menu that is still opening.
    private func waitForSign(over before: WindowCounts, pid: pid_t, geometry: Geometry, frontCounts: Bool, run: Run) async -> Sign? {
        let showBy = Date().addingTimeInterval(AppTiming.pressMenuWait)
        // #151: every window that came up during the wait and was turned
        // down, gathered across walks — one that opens and closes inside
        // the wait is the interesting case, so the last walk is not enough.
        var appeared: [Int: TurnedDown] = [:]
        while Date() < run.capped(showBy) {
            try? await Task.sleep(for: .milliseconds(30))
            let now = await Self.counts(pid: pid, geometry: geometry)
            if !now.elevated.subtracting(before.elevated).isEmpty { return .window }
            if !now.own.subtracting(before.own).isEmpty { return .ownWindow }
            if frontCounts, Self.isFrontmost(pid) { return .appInFront }
            for (number, window) in now.turnedDown
            where before.turnedDown[number] == nil && !before.elevated.contains(number) {
                appeared[number] = window
            }
        }
        // Nothing counted. Name what was there, so the next failing press
        // in anyone's log says why — no debug flag for a reporter to set.
        if !appeared.isEmpty {
            let listed = appeared.values.map { $0.why(geometry) }.sorted()
            PelmetLog.log("press: nothing counted, \(listed.count) window(s) turned down — \(listed.joined(separator: "; "))")
        }
        return nil
    }

    /// #142: a press that logs "showed nothing" either never reached the item
    /// or reached something else, and nothing in the log tells the two apart.
    /// Off unless `defaults write app.fif7y.Pelmet pelmet.debug.aimProbe
    /// -bool YES`, so the shipped press runs exactly as before: this is one
    /// synchronous AX read in the middle of a press, the kind of thing that
    /// moves the timing it is there to measure.
    private static var aimProbeOn: Bool {
        UserDefaults.standard.bool(forKey: "pelmet.debug.aimProbe")
    }

    nonisolated private static let cursorLayer = Int(CGWindowLevelForKey(.cursorWindow))

    /// What the system says sits at the point the click is about to land on.
    /// Our own element — the cover that hides the reveal — is named, never
    /// read: an attribute read of our own AX element from the main thread
    /// deadlocks (that is what `axCopyAttribute` exists for).
    ///
    /// `OverflowToggle` logs this on every « click (#150): those are rare
    /// enough that the read needs no flag, unlike a press.
    static func whatIsAt(_ point: CGPoint) -> String {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
            let element
        else { return "nothing" }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else { return "our own window" }
        var roleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
        let role = roleValue as? String ?? "?"
        let owner = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
        return "\(role)/\(owner)"
    }

    private static func isFrontmost(_ pid: pid_t) -> Bool {
        pid > 0 && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// The oracles' geometry on the display whose bar the click lands on:
    /// what it shows drops from that bar. Read against the main bar, a
    /// layer-0 popover on the BenQ (its top near y −83) never counted, and
    /// the item went back under it, orphaned (#26). Off the main display
    /// the visibleFrame keeps no bar band: the clicked frame gives it.
    private static func geometry(at frame: CGRect) -> Geometry {
        let mid = CGPoint(x: frame.midX, y: frame.midY)
        if let id = NSScreen.screens.compactMap(\.directDisplayID).first(where: { CGDisplayBounds($0).contains(mid) }),
           id != CGMainDisplayID() {
            let bounds = CGDisplayBounds(id)
            return Geometry(barTop: bounds.minY, barBottom: max(frame.maxY - bounds.minY, 24),
                            clickX: mid.x)
        }
        return Geometry(
            barTop: 0,
            barBottom: NSScreen.screens.first.map { $0.frame.maxY - $0.visibleFrame.maxY } ?? 24,
            clickX: mid.x
        )
    }

    /// One walk of the window list, off the main actor, for both oracles.
    ///
    /// Elevated: windows on screen that are not Pelmet's — a menu, a
    /// popover, a panel the press opened — counted so the relay knows when
    /// the press has shown something and when that something is gone. Not
    /// keyed on the owner: a system extra's panel belongs to another
    /// process. Ordinary document windows (layer 0) and the bar's own
    /// layer are not it.
    ///
    /// Own: every on-screen window of `pid` but a bar row, whatever its
    /// level or shape. A status item has no window of its own on macOS 27:
    /// anything taller than a bar row is a popover or panel, whatever level
    /// it sits at, and a press that opens one adds its number.
    @concurrent
    private static func counts(pid: pid_t, geometry: Geometry) async -> WindowCounts {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return WindowCounts() }
        let me = ProcessInfo.processInfo.processIdentifier
        var counts = WindowCounts()
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int32,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let number = info[kCGWindowNumber as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"]
            else { continue }
            let x = bounds["X"] ?? 0
            if pid > 0, owner == pid, height > AppTiming.pressPanelFloor { counts.own.insert(number) }
            guard owner != me else { continue }
            // A system popover can sit at the bar's own level (layer 25,
            // 1131pt tall): the bar's level is excluded only at the bar's
            // height. The cursor's own window is not something a press
            // opened: it shows when the press warps the pointer home over a
            // full-screen app, and read as "showed a window" 2 of 2 with no
            // window opened (2026-11-21).
            if layer >= Self.cursorLayer { continue }
            if layer > 0, layer != 25 || height > 60 {
                counts.elevated.insert(number)
            } else if layer == 0, height > AppTiming.pressPanelFloor,
                      y >= geometry.barTop, y <= geometry.barTop + geometry.barBottom + 60 {
                // A popover at the normal level: its top sits between the
                // clicked bar's display top and 60pt below the bar (its
                // bounds carry a margin).
                //
                // No width test. One stood here — narrower than 60% of
                // the display — and turned down a real panel: measured
                // 2026-11-14 against a layer-0 panel of a known shape
                // (dimble-tools/layer0harness), 1200pt of 1800 read as
                // nothing opened and the item was concealed under it.
                //
                // What this band does NOT do is keep document windows out.
                // Measured the same day: the only layer-0 window on screen
                // over 40pt tall was a 950×840 editor at y=75, inside the
                // band, and under the width test as well. It never counted
                // because only a window that APPEARS during the wait is
                // counted and that one was already in `before`. So the path
                // this leaves open is a document window that opens inside
                // the wait with its top in the band, and the cost is the bar
                // held revealed for `pressMenuCap`. Narrow, against a
                // miss on every wide panel on every press.
                //
                // The click gap is what actually separates the two: that
                // editor sat 619pt from the click, a Safari window 944pt,
                // panels 0pt. Three samples is not a gate, so it stays
                // recorded — but it, not a wider band, is the next move.
                counts.elevated.insert(number)
            } else if height > AppTiming.pressRecordFloor, layer <= 0 || layer == 25 {
                // #151: could have been the menu and was not counted. Which
                // gate turned it down is the open question, and both ways
                // of being wrong are bad — a miss conceals the item under
                // its own menu (#26), a false count holds the bar revealed
                // for `pressMenuCap` — so this records rather than guesses.
                //
                // Recorded from a lower floor than it is counted from: at
                // the counting floor a 30pt panel was turned down AND
                // recorded by nothing, so the log named no cause at all.
                counts.turnedDown[number] = TurnedDown(
                    layer: layer, x: x, y: y, width: width, height: height,
                    owner: info[kCGWindowOwnerName as String] as? String ?? "pid \(owner)"
                )
            }
        }
        return counts
    }
}
