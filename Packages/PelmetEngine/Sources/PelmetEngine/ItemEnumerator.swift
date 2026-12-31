// ItemEnumerator.swift
// AX snapshot of MenuBarAgent's item tree. Verified structure (M1 findings):
// AXApplication → AXWindow (one per display) → `?`-role groups, one per item.
// On the active display's bar an app's item is its real AXButton; on every
// other bar it is a stand-in nesting the owning app's AXApplication node
// (probed 2026-10-13). System items are AXMenuBarItem leaves with a
// com.apple.menuextra.* identifier.

import AppKit
import ApplicationServices
import Foundation
import PelmetCore

public struct RawItem: Equatable, Sendable {
    public let id: ItemID
    public let frame: CGRect
    public let appName: String?
    /// See `ObservedItem.hostIsBundleless`.
    public let hostIsBundleless: Bool
    /// See `ObservedItem.pid`.
    public let pid: pid_t
    /// See `ObservedItem.isStandIn`.
    public var isStandIn = false
}

/// Bundle attribution of an item's owning process.
private struct HostBundle {
    let id: String
    /// The process itself has no LS bundle id; `id` came from walking the
    /// executable path up to the enclosing .app.
    let bundleless: Bool
}

/// A Control Center control pinned to the bar, as one walk found it.
/// `identifier`: the agent's `:<app>:<extension>:<kind>…` id; `name`: its
/// accessibility description ("Stage Manager").
public struct BarControl: Equatable, Sendable {
    public let identifier: String
    public let name: String?
    public let frame: CGRect

    public init(identifier: String, name: String?, frame: CGRect) {
        self.identifier = identifier
        self.name = name
        self.frame = frame
    }
}

/// Runs off the main actor: AX calls into busy apps can block, so snapshots are
/// taken on a background executor with short messaging timeouts.
public actor ItemEnumerator {
    public init() {}
    static let agentBundleID = PelmetBundle.agentID

    private var agentElement: AXUIElement?
    private var agentPID: pid_t = 0

    /// Correlates each observed item group to a stable agent tag. Tags come
    /// from the positions plist domain (`status:<bundle>::<title>`); we build
    /// the same shape from the AX tree so both sources agree.
    public func snapshotItems() -> [RawItem] {
        lastCopies = [:]
        lastControls = []
        guard let agent = resolveAgent() else {
            noteEmpty("MenuBarAgent not running")
            return []
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(agent, kAXChildrenAttribute as CFString, &value)
        guard let windows = value as? [AXUIElement] else {
            noteEmpty("agent tree unreadable (AXError \(error.rawValue))")
            return []
        }
        // Every bar's groups first: a stand-in is weighed against the real
        // buttons of the whole walk (`echoedStandIns`).
        // `buttons`: how many of the apps' real buttons the entry's bar window
        // hosts (`prefers`).
        var listed: [(item: RawItem, standIn: Bool, buttons: Int)] = []
        // An app's extras bar is the same under every group of it, on every
        // display: read once per walk.
        var extrasByPID: [pid_t: StatusExtras] = [:]
        for window in windows {
            let bar = axCopyAttributes(window, [kAXRoleAttribute, kAXChildrenAttribute])
            guard bar[0] as? String == "AXWindow", let groups = bar[1] as? [AXUIElement] else { continue }
            var described: [(item: RawItem, standIn: Bool, untitled: Bool)?] = []
            var standIns: [pid_t: [(slot: Int, group: StandIn)]] = [:]
            for group in groups {
                switch describeGroup(group, extras: &extrasByPID) {
                case .item(let item, let untitled):
                    described.append((item, false, untitled))
                case .namedStandIn(let item):
                    described.append((item, true, false))
                case .standIn(let standIn):
                    standIns[standIn.pid, default: []].append((described.count, standIn))
                    described.append(nil)
                case nil:
                    continue
                }
            }
            // Every untitled button of an app took the same `Item-0`
            // placeholder, so Stats' five modules deduped onto one id — one
            // row in the editor, one picture, one glyph for all of them
            // (#152, #153). Tell them apart by place on this bar, the
            // leftmost keeping `Item-0` so an assignment it already has
            // survives. Per bar window, so the same item's copy on another
            // display takes the same id and still folds into one.
            var untitledSlots: [pid_t: [Int]] = [:]
            for (slot, entry) in described.enumerated() where entry?.untitled == true {
                untitledSlots[entry!.item.pid, default: []].append(slot)
            }
            for (_, slots) in untitledSlots where slots.count > 1 {
                let ranks = Self.ranksByX(slots.map { described[$0]!.item.frame })
                var bundle: String?
                for (slot, rank) in zip(slots, ranks) {
                    guard let entry = described[slot], let host = entry.item.id.bundleID else { continue }
                    bundle = host
                    guard rank > 0 else { continue }
                    described[slot] = (RawItem(
                        id: .status(bundle: host, title: "Item-\(rank)"),
                        frame: entry.item.frame,
                        appName: entry.item.appName,
                        hostIsBundleless: entry.item.hostIsBundleless,
                        pid: entry.item.pid
                    ), entry.standIn, entry.untitled)
                }
                if let bundle {
                    logOnce("enumerate: \(slots.count) untitled button(s) of \(bundle) named by place", pid: nil)
                }
            }
            // A stand-in neither its place nor its being the app's lone
            // group can name stays out of the walk: the active display's
            // real button still reports the item.
            for (pid, groupsOfApp) in standIns {
                guard let extras = extrasByPID[pid] else { continue }
                let bundle = groupsOfApp[0].group.host.id
                // A section helper hosts only `Pelmet.`-titled own items. Its
                // lone unread group as `Item-0` keyed the helper itself as an
                // app (`bundle:…items.alwaysHidden`): no section, so Visible,
                // a "Dimble Items" tile out of place and an Apply (1) that
                // came back after every Apply (Gab, 2026-10-29).
                let helperGuess = extras.naming == .unread && PelmetBundle.helperIDs.contains(bundle)
                let titles = helperGuess ? groupsOfApp.map { _ in nil } : Self.standInTitles(
                    forGroups: groupsOfApp.map(\.group.frame), naming: extras.naming, items: extras.items
                )
                for (entry, title) in zip(groupsOfApp, titles) {
                    guard let title else { continue }
                    described[entry.slot] = (entry.group.item(titled: title), true, false)
                }
                let unnamed = titles.filter { $0 == nil }.count
                let unread = extras.naming == .unread
                let several = groupsOfApp.count > 1
                let named = unread
                    ? (several ? "by place, no extras bar to read" : "as its one icon, no extras bar to read")
                    : "by position"
                logOnce(unnamed == 0
                    ? "enumerate: \(groupsOfApp.count) stand-in(s) of \(bundle) named " + named
                    : "enumerate: \(unnamed) of \(groupsOfApp.count) stand-in(s) of \(bundle) left unnamed — "
                        + (unread
                            ? "no extras bar to read" + (several ? ", and two of them sit at one place" : "")
                            : "\(extras.items.count) item(s) on its extras bar")
                        + (!unread && unnamed == groupsOfApp.count && groupsOfApp.count == extras.items.count ? ", places or width gaps disagree" : ""),
                    pid: nil)
            }
            let entries = described.compactMap { $0 }
            let buttons = Self.realButtons(entries.map { (pid: $0.item.pid, standIn: $0.standIn) }, agentPID: agentPID)
            listed.append(contentsOf: entries.map { ($0.item, $0.standIn, buttons) })
        }
        let echoes = Self.echoedStandIns(listed.map { (pid: $0.item.pid, frame: $0.item.frame, standIn: $0.standIn) })
        for index in echoes.sorted() {
            logOnce("enumerate: stand-in \(listed[index].item.id.rawValue) sits on its app's real button — one icon, the button's name stands", pid: nil)
        }
        var byID: [ItemID: RawItem] = [:]
        var keptButtons: [ItemID: Int] = [:]
        var order: [ItemID] = []
        var copies: [ItemID: [(frame: CGRect, buttons: Int)]] = [:]
        for (index, entry) in listed.enumerated() where !echoes.contains(index) {
            let item = entry.item
            copies[item.id, default: []].append((item.frame, entry.buttons))
            if let existing = byID[item.id] {
                // The same item appears once per display, and twice on the
                // active one (`prefers`).
                let existingMain = isMainDisplayFrame(existing.frame)
                if Self.prefers((main: isMainDisplayFrame(item.frame), buttons: entry.buttons),
                                over: (main: existingMain, buttons: keptButtons[item.id] ?? 0)) {
                    if existingMain, abs(existing.frame.midX - item.frame.midX) > 2 {
                        logOnce("enumerate: the active display's stand-in bar lags its buttons' bar — the buttons' copies kept", pid: nil)
                    }
                    byID[item.id] = item
                    keptButtons[item.id] = entry.buttons
                }
            } else {
                byID[item.id] = item
                keptButtons[item.id] = entry.buttons
                order.append(item.id)
            }
        }
        let items = order.compactMap { byID[$0] }
        lastCopies = copies.mapValues(Self.liveFirst)
        noteEmpty(items.isEmpty ? "agent tree has \(windows.count) window(s), no items" : nil)
        return items
    }

    /// Every frame the last walk named each item at, one per display's bar
    /// (the walk itself keeps the main display's): what a press made from
    /// another display clicks (#26).
    private var lastCopies: [ItemID: [CGRect]] = [:]
    public func barCopies() -> [ItemID: [CGRect]] { lastCopies }

    /// The Control Center controls the last walk found, one per copy on each
    /// display's bar. Never items: macOS takes them off the bar under every
    /// hide, so only a walk with the hide down (live mode) finds any.
    private var lastControls: [BarControl] = []
    public func barControls() -> [BarControl] { lastControls }

    private var lastEmptyReason: String?
    /// Why a walk came back empty, once per reason, and once when the tree
    /// reads again: an empty walk holds converge off, so hidden icons stay
    /// on the bar for as long as these last.
    private func noteEmpty(_ reason: String?) {
        guard reason != lastEmptyReason else { return }
        lastEmptyReason = reason
        PelmetLog.log(reason.map { "enumerate: empty — \($0)" } ?? "enumerate: agent tree reads again")
    }

    /// In the band AND inside the main display's bounds (CG global space,
    /// main display at the origin) — the band alone admits a side-by-side
    /// display's bar.
    private func isMainDisplayFrame(_ frame: CGRect) -> Bool {
        MenuBarGeometry.isInBand(frame)
            && CGDisplayBounds(CGMainDisplayID()).contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    // MARK: - Internals

    private func resolveAgent() -> AXUIElement? {
        if let cached = agentElement,
           NSRunningApplication(processIdentifier: agentPID)?.bundleIdentifier == Self.agentBundleID {
            return cached
        }
        guard let agent = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == Self.agentBundleID
        }) else { return nil }
        let element = AXUIElementCreateApplication(agent.processIdentifier)
        // A stuck app must never wedge a snapshot.
        AXUIElementSetMessagingTimeout(element, EngineTiming.axAgentTimeout)
        agentElement = element
        agentPID = agent.processIdentifier
        return element
    }

    /// A group read on its own, or a stand-in that only its place among its
    /// app's other groups on the same bar can name (`StandInMatch`).
    private enum Described {
        /// `untitled`: the leaf carried no title, identifier or description of
        /// its own, so the id falls back to the `Item-0` placeholder and the
        /// walk has to tell this one apart from its app's other untitled
        /// buttons by place (#152).
        case item(RawItem, untitled: Bool)
        /// A stand-in its app's extras bar names on its own.
        case namedStandIn(RawItem)
        case standIn(StandIn)
    }

    /// The stand-ins of a walk that are a second listing of an icon the walk
    /// also read as its app's real button: same app, same place on the bar.
    /// The agent lists both on one display (two bars over each other), and
    /// the two take different names whenever the app's extras bar gives the
    /// stand-in another title than the button carries (Status Trio's button
    /// against `Item-0`, the input menu's `Canadian` against `Item-0`). Two
    /// ids at one x is how the icons behind the « read
    /// (`PlacementGeometry.overflowTrapped`): an icon in plain sight sat in
    /// "Didn't fit" for hours, grouping waited on a bar that "overflows" and
    /// the chevron's drawing on a « it was never behind (live log,
    /// 2026-11-10). The button names the icon; the stand-in is dropped.
    /// Two icons of one app behind the « are two buttons, or two stand-ins
    /// on another display's bar: neither is touched.
    static func echoedStandIns(_ entries: [(pid: pid_t, frame: CGRect, standIn: Bool)]) -> Set<Int> {
        let tolerance: CGFloat = 2
        let buttons = entries.filter { !$0.standIn }
        return Set(entries.indices.filter { index in
            let entry = entries[index]
            return entry.standIn && buttons.contains { button in
                button.pid == entry.pid
                    && abs(button.frame.minX - entry.frame.minX) <= tolerance
                    && abs(button.frame.maxX - entry.frame.maxX) <= tolerance
                    && abs(button.frame.midY - entry.frame.midY) <= tolerance
            }
        })
    }

    /// A Control Center control's leaf: the agent's own button or checkbox,
    /// its id `:`-led (`:com.apple.WindowManager:…stagemanager…`). The
    /// system items' leaves are `AXMenuBarItem`s named `com.apple.menuextra.*`.
    static func isControl(role: String?, identifier: String?, ownedByAgent: Bool) -> Bool {
        guard ownedByAgent, role == "AXButton" || role == "AXCheckBox" else { return false }
        return identifier?.hasPrefix(":") == true
    }

    /// Whether the walk keeps `candidate`, a copy of an item it already
    /// holds, in place of the one it kept. The main display's copy first, so
    /// every frame lives in one coordinate space: the band test alone is not
    /// enough, since a display parked beside the main one, tops aligned,
    /// puts its bar at y ≈ 0 too, and its copies can come first in the walk
    /// (#27: every system item read past the main display's right edge, so
    /// the clock relay and the adopt pass measured nothing).
    /// On the main display, the copy from the bar window hosting more of the
    /// apps' real buttons. The agent draws the active display's bar twice,
    /// once with the buttons and once with stand-ins, and the stand-in bar
    /// can lag: with the « just expanded it kept Snib 32pt right of where
    /// the buttons' bar drew it, on Dimble's own icon, and a press clicked
    /// Dimble (MenuHog, 2026-11-21). A click lands on the buttons' bar.
    static func prefers(_ candidate: (main: Bool, buttons: Int), over kept: (main: Bool, buttons: Int)) -> Bool {
        if candidate.main != kept.main { return candidate.main }
        return candidate.main && candidate.buttons > kept.buttons
    }

    /// An item's frames, the copy from the bar window hosting more of the
    /// apps' real buttons first (`prefers`): a display's first copy is the one
    /// its readers take.
    static func liveFirst(_ copies: [(frame: CGRect, buttons: Int)]) -> [CGRect] {
        copies.enumerated()
            .sorted { ($1.element.buttons, $0.offset) < ($0.element.buttons, $1.offset) }
            .map(\.element.frame)
    }

    /// The apps' real buttons among one bar window's entries: neither a
    /// stand-in nor one of the agent's own items.
    static func realButtons(_ entries: [(pid: pid_t, standIn: Bool)], agentPID: pid_t) -> Int {
        entries.filter { !$0.standIn && $0.pid != agentPID }.count
    }

    /// A stand-in group its app's extras bar does not name on its own.
    private struct StandIn {
        let frame: CGRect
        let appName: String?
        let host: HostBundle
        let pid: pid_t

        func item(titled title: String?) -> RawItem {
            RawItem(
                id: .status(bundle: host.id, title: title ?? "Item-0"),
                frame: frame,
                appName: appName,
                hostIsBundleless: host.bundleless,
                pid: pid,
                isStandIn: true
            )
        }
    }

    private func describeGroup(_ group: AXUIElement, extras cache: inout [pid_t: StatusExtras]) -> Described? {
        let own = axCopyAttributes(group, ["AXFrame", kAXChildrenAttribute, kAXIdentifierAttribute])
        // Not an item, and slow to look into.
        if PillID.isPill(own[2] as? String) { return nil }
        guard let frame = own[0].flatMap(rect(from:)) else {
            logDrop("no AXFrame", pid: nil, role: role(of: group))
            return nil
        }
        let kids = own[1] as? [AXUIElement] ?? []
        for child in kids {
            // The agent's own children in one request with theirs. An app's
            // is asked for its role alone: the rest of it is only read when
            // that calls for it.
            let agents = pid(of: child) == agentPID
            let read = agents ? axCopyAttributes(child, [kAXRoleAttribute, kAXChildrenAttribute]) : []
            switch agents ? read[0] as? String ?? "" : role(of: child) {
            case "AXApplication":
                // A stand-in: the owning app nested in the tree, with its
                // whole extras bar (every bar but the active display's).
                let appName = copyAttribute(child, kAXTitleAttribute) as? String
                var appPID: pid_t = 0
                AXUIElementGetPid(child, &appPID)
                guard let host = hostBundle(ofPID: appPID) else {
                    logDrop("no bundle id for AXApplication", pid: appPID, role: "AXApplication")
                    return nil
                }
                let extras = cache[appPID] ?? statusExtras(in: child)
                cache[appPID] = extras
                let standIn = StandIn(frame: frame, appName: appName, host: host, pid: appPID)
                guard let name = extras.name else { return .standIn(standIn) }
                return .namedStandIn(standIn.item(titled: name))
            case "AXGroup":
                // System item: AXGroup wrapping an AXMenuBarItem.
                let leaves = (agents ? read[1] as? [AXUIElement] ?? [] : children(of: child)).map { leaf in
                    let values = axCopyAttributes(leaf, [kAXRoleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute])
                    return (element: leaf, role: values[0] as? String ?? "", identifier: values[1] as? String, name: values[2] as? String)
                }
                for leaf in leaves where leaf.role == "AXMenuBarItem" {
                    guard let identifier = leaf.identifier else { continue }
                    return .item(RawItem(
                        id: .status(bundle: Self.agentBundleID, title: identifier),
                        frame: frame,
                        appName: nil,
                        hostIsBundleless: false,
                        pid: agentPID
                    ), untitled: false)
                }
                // A Control Center control pinned to the bar: the agent's own
                // button or checkbox, wrapped in a hosting view.
                for leaf in leaves {
                    guard Self.isControl(role: leaf.role, identifier: leaf.identifier, ownedByAgent: pid(of: leaf.element) == agentPID),
                          let identifier = leaf.identifier else { continue }
                    let name = leaf.name
                    lastControls.append(BarControl(identifier: identifier, name: name, frame: frame))
                    logOnce("enumerate: Control Center control \(name ?? identifier) — not an item, macOS hides it under every hide", pid: nil)
                    return nil
                }
            case "AXButton":
                // Real NSStatusItem buttons on the active display's bar (and
                // other apps' dividers) sit in the tree as bare AXButtons — no
                // nested AXApplication. Attribute by the button's owning pid.
                if let leaf = describeLeaf(child, frame: frame) { return .item(leaf.item, untitled: leaf.untitled) }
            default:
                continue
            }
        }
        // Nothing matched the known shapes (a custom status view exposed as
        // AXStaticText/AXUnknown, issue #1: Little Snitch's two-line traffic
        // monitor). Any child with an owning pid outside the agent still
        // names its app; attribute by that rather than dropping the item.
        for child in kids {
            var pid: pid_t = 0
            AXUIElementGetPid(child, &pid)
            guard pid > 0, pid != agentPID else { continue }
            if let leaf = describeLeaf(child, frame: frame) {
                logOnce("enumerate: fallback — role=\(roleLabel(child)) → \(leaf.item.id.rawValue)", pid: pid)
                return .item(leaf.item, untitled: leaf.untitled)
            }
        }
        logDrop("unrecognized children \(kids.map { roleLabel($0) })", pid: nil, role: nil)
        return nil
    }

    /// Item attributed by a leaf element's owning pid, titled by whichever of
    /// title / identifier / description the element exposes.
    private func describeLeaf(_ element: AXUIElement, frame: CGRect) -> (item: RawItem, untitled: Bool)? {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid > 0, let host = hostBundle(ofPID: pid) else {
            logDrop("no bundle id for leaf", pid: pid, role: role(of: element))
            return nil
        }
        // Each attribute is a round trip to the app: stop at the first name
        // it gives, a title, else an identifier, else a description.
        var title: String?
        for attribute in [kAXTitleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute] {
            if let name = copyAttribute(element, attribute) as? String, !name.isEmpty {
                title = name
                break
            }
        }
        // Time Machine's extra is a bare AXUnknown leaf with no title of its
        // own, so it collapsed onto "Item-0" and the editor called the tile
        // "System" (#19). SystemUIServer's extras bar still lists it: name
        // the leaf from there, the same way its AXApplication-shaped items
        // are named.
        if title == nil, host.id == PelmetBundle.systemUIServerID {
            title = statusExtras(in: AXUIElementCreateApplication(pid)).name
        }
        return (RawItem(
            id: .status(bundle: host.id, title: title ?? "Item-0"),
            frame: frame,
            appName: NSRunningApplication(processIdentifier: pid)?.localizedName,
            hostIsBundleless: host.bundleless,
            pid: pid
        ), title == nil)
    }

    /// `NSRunningApplication.bundleIdentifier` first; when the process is not
    /// registered as an application (helper agents nested in another app's
    /// Components/ folder), read the Info.plist of the nearest enclosing .app
    /// on its executable path — and say so, because such an item is filed
    /// under a bundle the assertion can never hide.
    private func hostBundle(ofPID pid: pid_t) -> HostBundle? {
        guard pid > 0 else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        if let id = app?.bundleIdentifier { return HostBundle(id: id, bundleless: false) }
        guard let start = app?.executableURL ?? executableURL(ofPID: pid),
              let id = Self.enclosingBundleID(for: start) else { return nil }
        logOnce("enumerate: bundle-less host → \(id) (\(app?.executableURL?.lastPathComponent ?? "?"))", pid: pid)
        return HostBundle(id: id, bundleless: true)
    }

    /// The bundle id of the nearest .app enclosing `url`, nearest first — a
    /// login item under Contents/Library/LoginItems/ is filed under itself,
    /// not under the app shipping it.
    static func enclosingBundleID(for url: URL) -> String? {
        for current in ancestors(of: url) where current.pathExtension == "app" {
            if let id = Bundle(url: current)?.bundleIdentifier { return id }
        }
        return nil
    }

    /// `url` and every folder above it, nearest first, stopping below "/".
    ///
    /// `NSRunningApplication.executableURL` is a bridged NSURL, and on a path
    /// holding a doubled slash its `deletingLastPathComponent()` appends
    /// "../" instead of climbing: "…/T//winetemp-…/steam.exe" walks to
    /// "…/T//..", then "…/T//../..", and never reaches "/". Wine writes
    /// exactly that path, so the enumerate walk spun on a live bar, growing
    /// the string three bytes a turn and taking the hide down with it
    /// (fif7y/dimble#133: 10.5 GB to 13.1 GB in 11 s, one core pinned).
    /// Standardizing collapses the slash; the component count caps the climb
    /// whatever else a URL does.
    static func ancestors(of url: URL) -> [URL] {
        var out: [URL] = []
        var current = url.standardizedFileURL
        var left = current.pathComponents.count
        while current.path != "/", left > 0 {
            out.append(current)
            left -= 1
            let next = current.deletingLastPathComponent()
            if next == current { break }
            current = next
        }
        return out
    }

    private func executableURL(ofPID pid: pid_t) -> URL? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        // proc_pidpath returns the byte count it wrote, excluding the
        // terminator — decode exactly that rather than the whole buffer.
        let written = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard written > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer[..<Int(written)], as: UTF8.self))
    }

    /// Each distinct drop is logged once per process lifetime: the walk runs
    /// on every converge and the same unrecognized group would flood the log.
    private var loggedDrops: Set<String> = []

    private func logDrop(_ reason: String, pid: pid_t?, role: String?) {
        var line = "enumerate: skipped — \(reason)"
        if let role { line += " role=\(role)" }
        logOnce(line, pid: pid)
    }

    private func logOnce(_ message: String, pid: pid_t?) {
        var line = message
        if let pid, pid > 0 {
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName
                ?? executableURL(ofPID: pid)?.lastPathComponent ?? "?"
            line += " pid=\(pid) (\(name))"
        }
        guard loggedDrops.insert(line).inserted else { return }
        PelmetLog.log(line)
    }

    /// An app's status items as its extras bar lists them.
    private struct StatusExtras {
        let naming: StandInNaming
        /// Read only for `.byPosition`: each item's title (the agent tag)
        /// and its frame on the active display's bar.
        let items: [(title: String?, frame: CGRect?)]

        /// The one title every group of this app takes.
        var name: String? {
            guard case .named(let name) = naming else { return nil }
            return name
        }
    }

    /// How the walk names an app's stand-ins, from what its extras bar lists.
    enum StandInNaming: Equatable {
        /// No extras bar to read, or one with no entries: how many icons
        /// the app has is unknown.
        case unread
        /// Every group of the app takes this one title.
        case named(String)
        /// Entries with ids of their own: each group is named by its place
        /// among the app's groups on its bar (`StandInMatch`).
        case byPosition
    }

    /// The app's status items (used in the agent tag). An app node exposes
    /// both its MAIN menu bar (Apple, File, Edit…) and its status-extras
    /// bar; the agent names the extras bar explicitly
    /// (`kAXExtrasMenuBarAttribute`). Not always: Velja and Pure Paste list
    /// the attribute with no value, and their main menu as their only bar
    /// (probed 2026-10-13), so the fallback only takes a bar of status items
    /// (`extrasBarFallback`). The items' frames are where the real buttons
    /// sit on the active display's bar (for Pelmet's own, its NSStatusItem
    /// button windows): never the stand-in group's, so they only order an
    /// app's items.
    private func statusExtras(in appNode: AXUIElement) -> StatusExtras {
        let explicit = copyAttribute(appNode, kAXExtrasMenuBarAttribute)
            .flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let extrasBar = Self.extrasBar(explicit: explicit, among: children(of: appNode).filter { role(of: $0) == "AXMenuBar" }) { bar in
            (frame(of: bar)?.width, children(of: bar).map { copyAttribute($0, kAXSubroleAttribute) as? String })
        }
        let entries = extrasBar.map { children(of: $0) } ?? []
        let allTitles = entries.map { item -> String? in
            let title = copyAttribute(item, kAXTitleAttribute) as? String
            return title?.isEmpty == false ? title : nil
        }
        let titles = allTitles.compactMap { $0 }
        // SystemUIServer's extras (Siri, Time Machine) hide as one bundle and
        // every group of its carries the same extras bar: name the lot, so
        // the one editor tile can list them ("Siri, TimeMachine", #19). An
        // extra loaded from a .menu bundle (Time Machine) exposes no AX
        // title, description or identifier at all; the bundle list
        // SystemUIServer keeps names those.
        if extrasBar != nil, pid(of: appNode).flatMap(hostBundle(ofPID:))?.id == PelmetBundle.systemUIServerID {
            let untitled = entries.count - titles.count
            let named = titles + (untitled > 0 ? Array(Self.loadedMenuExtraNames().prefix(untitled)) : [])
            return StatusExtras(naming: .named(named.isEmpty ? "Item-0" : named.joined(separator: ", ")), items: [])
        }
        let naming = Self.standInNaming(titles: extrasBar.map { _ in allTitles })
        // Frames are read only to place an app's groups, so a one-icon app
        // walks as cheaply as before.
        guard naming == .byPosition else { return StatusExtras(naming: naming, items: []) }
        return StatusExtras(naming: naming, items: zip(allTitles, entries).map { ($0, frame(of: $1)) })
    }

    /// The bar to read an app's status items from: the one the app names,
    /// else `extrasBarFallback`'s pick among its AXMenuBar children (`shape`
    /// reads a bar's width and its entries' subroles), else none.
    /// `candidates` is only read for the fallback: an app that names its
    /// extras bar isn't asked for the roles of all its children (a walk of
    /// 24 icons went from 62 to 38 ms, #201).
    static func extrasBar<Bar>(
        explicit: Bar?, among candidates: @autoclosure () -> [Bar], shape: (Bar) -> (width: CGFloat?, subroles: [String?])
    ) -> Bar? {
        if let explicit { return explicit }
        let bars = candidates()
        return extrasBarFallback(among: bars.map(shape)).map { bars[$0] }
    }

    /// Whether the app at `pid` lists a status item in its own extras bar,
    /// nil when its accessibility doesn't answer. A concealed icon leaves
    /// the bar's tree but stays listed here, and an app that switched its
    /// icon off lists none (Snib, probed 2026-10-13).
    public static func listsStatusItem(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            // Per element: a child read through a hung app waits the 6s default.
            AXUIElementSetMessagingTimeout(element, EngineTiming.axAgentTimeout)
            var out: CFTypeRef?
            return axCopyAttribute(element, name as CFString, &out) == .success ? out : nil
        }
        func children(of element: AXUIElement) -> [AXUIElement] {
            value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        guard let nodes = value(app, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        let explicit = value(app, kAXExtrasMenuBarAttribute)
            .flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let bar = extrasBar(explicit: explicit, among: nodes.filter { value($0, kAXRoleAttribute) as? String == "AXMenuBar" }) { bar in
            var size = CGSize.zero
            let width = value(bar, kAXSizeAttribute).flatMap { AXValueGetValue($0 as! AXValue, .cgSize, &size) ? size.width : nil }
            return (width, children(of: bar).map { value($0, kAXSubroleAttribute) as? String })
        }
        return bar.map { !children(of: $0).isEmpty } ?? false
    }

    /// How an app's stand-ins are named, from its extras bar's entry titles
    /// (nil for an untitled entry), nil when there is no bar to read.
    static func standInNaming(titles: [String?]?) -> StandInNaming {
        // No bar, or an empty one: one name for every group would turn an
        // app with several icons into one phantom `…::Item-0` (Unclutter's
        // bar came and went mid-drag, live test 2026-10-13). The walk names
        // only a lone group.
        guard let titles, let first = titles.first else { return .unread }
        // One id names every group: a one-icon app can list several
        // untitled or same-titled entries, and position would leave its
        // only icon unnamed whenever an external display is active. An
        // untitled entry is an id of its own (Item-0), so [T, untitled]
        // goes by position as T and Item-0, never T twice.
        guard titles.count > 1, Set(titles).count > 1 else { return .named(first ?? "Item-0") }
        // Several ids: never all named after the first (every Pelmet
        // stand-in read as the chevron).
        return .byPosition
    }

    /// The title each of an app's stand-in groups on one bar takes, nil for
    /// a group that stays unnamed. `items` are the extras bar's, read for
    /// `.byPosition`.
    static func standInTitles(
        forGroups groups: [CGRect], naming: StandInNaming, items: [(title: String?, frame: CGRect?)]
    ) -> [String?] {
        switch naming {
        case .named(let name):
            // One name for every group collapsed an app's icons onto one id:
            // Stats' modules, a helper's untitled pair, read as a single item
            // with one row in the editor, one picture and one glyph for all
            // of them (#152, #153). The leftmost keeps the id it already had,
            // so its assignment survives; the ones right of it take theirs by
            // rank.
            // Two at one x are one icon twice (see `.unread`): they keep the
            // one name, as they always did.
            guard groups.count > 1, !sharePlace(groups) else { return groups.map { _ in name } }
            return ranksByX(groups).map { $0 == 0 ? name : "Item-\($0)" }
        case .unread:
            // With no extras bar to count by, a lone group is the app's one
            // icon, under the tag the agent keeps for it
            // (`status:com.sindresorhus.Velja::Item-0`, 2026-10-13). Several
            // went unnamed, which left the app addressable only as a whole —
            // Stats publishes no bar at all, so CPU, RAM and Battery were one
            // row (#152). Icons at places of their own are icons of their
            // own, by place. Two at one x are a stand-in over its own button
            // or another bar's copy, and naming those would invent items, so
            // they stay unnamed.
            guard groups.count > 1 else { return groups.count == 1 ? ["Item-0"] : [] }
            guard !sharePlace(groups) else { return groups.map { _ in nil } }
            return ranksByX(groups).map { "Item-\($0)" }
        case .byPosition:
            // Every untitled entry was "Item-0", the same collapse one layer
            // down. Rank them among the untitled ones so the first keeps its
            // id (#152).
            let untitled = untitledRanks(items)
            return StandInMatch.items(forGroups: groups, items: items.map(\.frame))
                .map { $0.map { items[$0].title ?? "Item-\(untitled[$0] ?? 0)" } }
        }
    }

    /// Whether two groups stand at one place: the same 0.5pt the stand-in
    /// match calls one place, a live echo read 1362 and 1362.5 (2026-11-10).
    private static func sharePlace(_ groups: [CGRect]) -> Bool {
        let xs = groups.map(\.minX)
        return xs.indices.contains { i in xs.indices.contains { $0 != i && abs(xs[$0] - xs[i]) <= 0.5 } }
    }

    /// Each group's place on the bar, left to right.
    private static func ranksByX(_ groups: [CGRect]) -> [Int] {
        var ranks = [Int](repeating: 0, count: groups.count)
        for (rank, index) in groups.indices.sorted(by: { groups[$0].minX < groups[$1].minX }).enumerated() {
            ranks[index] = rank
        }
        return ranks
    }

    /// Each untitled entry's place among the untitled ones, left to right. A
    /// frameless entry sorts last, by its place in the walk.
    private static func untitledRanks(_ items: [(title: String?, frame: CGRect?)]) -> [Int: Int] {
        let order = items.indices
            .filter { items[$0].title == nil }
            .sorted {
                (items[$0].frame?.minX ?? .greatestFiniteMagnitude, $0)
                    < (items[$1].frame?.minX ?? .greatestFiniteMagnitude, $1)
            }
        return Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
    }

    /// Which of an app's AXMenuBar children (width, each entry's subrole)
    /// is its extras bar when the app names none: the narrowest whose
    /// entries are status items (`AXMenuExtra`, on every hosted app probed
    /// on macOS 27). No width cap: a text item can make the extras bar
    /// wider than a main menu (#17). Never a main menu, whose entries carry
    /// no subrole, even as the only bar: read for Velja's missing extras
    /// bar, its six distinct titles (Apple, Velja, Edit…) passed for six
    /// icons and its stand-ins went unnamed (live test, 2026-10-13).
    static func extrasBarFallback(among bars: [(width: CGFloat?, subroles: [String?])]) -> Int? {
        bars.indices
            .filter { bars[$0].subroles.contains("AXMenuExtra") }
            .min { (bars[$0].width ?? .greatestFiniteMagnitude) < (bars[$1].width ?? .greatestFiniteMagnitude) }
    }

    /// "/System/Library/CoreServices/Menu Extras/TimeMachine.menu" → "TimeMachine".
    private static func loadedMenuExtraNames() -> [String] {
        let paths = UserDefaults(suiteName: PelmetBundle.systemUIServerID)?.array(forKey: "menuExtras") as? [String] ?? []
        return paths.map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".menu", with: "") }
    }

    private func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid > 0 ? pid : nil
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        copyAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func role(of element: AXUIElement) -> String {
        copyAttribute(element, kAXRoleAttribute) as? String ?? ""
    }

    /// `role(of:)` reports a missing role as "", so the `?? "?"` the log
    /// sites used was dead and they printed `role=` with nothing after it.
    private func roleLabel(_ element: AXUIElement) -> String {
        let role = role(of: element)
        return role.isEmpty ? "?" : role
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        copyAttribute(element, "AXFrame").flatMap(rect(from:))
    }

    private func rect(from value: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect) else { return nil }
        return rect
    }

    private func copyAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        axCopyAttribute(element, name as CFString, &value)
        return value
    }
}
