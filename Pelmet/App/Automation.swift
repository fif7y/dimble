// Automation.swift
// Dimble from outside the app (#146, #169): the dimble:// links and the
// Shortcuts actions (AutomationIntents.swift) both come through here, so a
// link and an action that do the same thing take the same path as the
// global shortcut or the editor move that does it.

import AppKit
import PelmetCore
import PelmetEngine

@MainActor
enum Automation {
    /// Set once at launch, before any link or action can arrive.
    static weak var appState: AppState?

    // MARK: - Links

    static func handle(_ url: URL, from sender: LinkSender) {
        guard let link = AutomationLink(url: url) else {
            PelmetLog.log("link: ignored \(url.scheme.map { String($0.prefix(20)) } ?? "?"):\(String((url.host ?? url.path).prefix(40)))")
            return
        }
        PelmetLog.log("link: \(link.name)\(link.anchorX.map { " x=\(Int($0))" } ?? "") from \(sender.name)\(NSApp.isActive ? ", Dimble brought forward" : "")")
        // The key first: it's the one a page, a mail or a chat can't know.
        if link.clicksIcon, let refusal = link.refusalForKey(LinkKey.current) ?? sender.refusalToClick {
            PelmetLog.log("link: \(link.name) refused — \(refusal)")
            handFocusBack()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { handFocusBack() }
            return
        }
        // A link can launch Dimble: it waits for the bar to be read, as an
        // action does, and one that changes the layout waits its turn.
        Task {
            await logFailureAsync {
                let appState = try await ready()
                // Launched by the link, Dimble came forward before it was ready.
                handFocusBack()
                switch link {
                case .search(let text):
                    try await focusBack()
                    appState.commandBar.open(source: "link", query: text)
                case .show(let x):
                    appState.anchorNextReveal(atX: x)
                    appState.reveal([.hidden], reason: .hotkey)
                case .showAll(let x):
                    appState.anchorNextReveal(atX: x)
                    appState.reveal([.hidden, .alwaysHidden], reason: .hotkey)
                case .hide: appState.hideIcons()
                case .toggle(let x):
                    appState.anchorNextReveal(atX: x)
                    appState.toggle(reason: .hotkey)
                case .move(let icon, let section, let place):
                    try await settled(appState)
                    try await move(resolve(icon, appState), to: section, place: place, appState: appState)
                case .addSeparator(let section, let place):
                    try await addSeparator(to: section, place: place, appState: appState)
                case .removeSeparator(let id, let place):
                    try await settled(appState)
                    try removeSeparator(id: id, place: place, appState: appState)
                case .open(let icon, _):
                    // No wait for the focus to come back first: the menu
                    // stayed up 4 of 4 times without it, 0.8s sooner
                    // (2026-12-05, link from the app in front).
                    appState.openItemMenu(try barItem(resolve(icon, appState).rawValue, appState))
                case .showIcon(let icon):
                    appState.showItemInBar(try barItem(resolve(icon, appState).rawValue, appState))
                }
            }
        }
        handFocusBack()
        // Search waits for the focus instead (`focusBack`).
        if case .search = link { return }
        // The activation can land after the link does.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { handFocusBack() }
    }

    /// A link has no one to answer: what it couldn't do goes in the log.
    private static func logFailureAsync(_ work: () async throws -> Void) async {
        do { try await work() } catch { PelmetLog.log("link: not done, \(error)") }
    }

    /// A link opened the plain way (`open`, Alfred, a browser) brings Dimble
    /// to the front, and the app you were typing in lost its keys
    /// (2026-11-24). Nothing a link does needs Dimble in front: Search's
    /// panel takes keys without it. A menu bar app in front keeps the bar on
    /// the app behind it, which is the one to return to.
    private static func handFocusBack() {
        guard NSApp.isActive, let owner = NSWorkspace.shared.menuBarOwningApplication,
              owner != .current else { return }
        PelmetLog.log("link: focus back to \(owner.bundleIdentifier ?? "pid \(owner.processIdentifier)")")
        owner.activate()
    }

    /// The app behind has focus again, so Search can open and keep the
    /// keyboard. Opened before, it lost the keyboard to that app 35ms later
    /// and what was typed missed it (2 of 2 plain links, 2026-11-24).
    private static func focusBack() async throws {
        var forward = NSApp.isActive
        handFocusBack()
        // The activation can land after the link does.
        try await Task.sleep(for: .milliseconds(250))
        forward = forward || NSApp.isActive
        guard forward else { return }
        handFocusBack()
        for _ in 0..<20 where NSApp.isActive { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: AppTiming.promptHandover)
    }

    // MARK: - Actions

    /// The app as a link or an action finds it: launched a moment ago, the
    /// bar may not have been read yet. Before setup is done, nothing runs.
    static func ready() async throws -> AppState {
        for _ in 0..<100 {
            if let appState, appState.snapshot != nil {
                guard appState.settings.onboardingCompleted else { throw AutomationError.notReady }
                return appState
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AutomationError.notReady
    }

    /// The Shortcuts permission prompt, in front from the click that answers
    /// it until the shortcut ends. macOS then brings the next app forward.
    private static var promptInFront: Bool {
        let prompt = UserDefaults.standard.string(forKey: "pelmet.debug.promptApp") ?? "com.apple.WorkflowKit.ShortcutsViewService"
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == prompt
    }

    /// Opens something that takes the keyboard, once no prompt is in front:
    /// Search opened behind one lost it 0.4s later and closed (2026-11-24).
    /// The action has to answer first, since the prompt waits for it.
    static func onceNoPrompt(_ open: @escaping @MainActor () -> Void) {
        guard promptInFront else { return open() }
        let start = Date()
        Task {
            // Gone, and still gone once the next app has the keyboard: the
            // shortcut's next action can bring up a prompt of its own.
            while Date().timeIntervalSince(start) < AppTiming.promptWait {
                if !promptInFront {
                    try await Task.sleep(for: AppTiming.promptHandover)
                    if !promptInFront {
                        PelmetLog.log(String(format: "action: waited %.0fms for the prompt", Date().timeIntervalSince(start) * 1000))
                        return open()
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            PelmetLog.log("action: the prompt is still in front — dropped")
        }
    }

    /// Before a change to the layout: an Apply already running is waited
    /// for (a second move right after a first), and edits of yours waiting
    /// in Settings › Menu Bar stop it, since Apply would lay down both.
    static func settled(_ appState: AppState) async throws {
        var waited = 0
        while appState.applying || changeInFlight, waited < 600 {
            try await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        guard !appState.applying, !changeInFlight else { throw AutomationError.busy }
        guard appState.settings.orderEdits.isEmpty else { throw AutomationError.editsWaiting }
    }

    /// A change from its start (a new separator being hosted) to the end of
    /// its Apply: the next one waits for it in `settled`.
    private static var changeInFlight = false

    private static func landed(_ pass: Task<ApplyReport, Never>?, key: ItemID? = nil, wholeOrder: Bool = false, _ appState: AppState) async throws {
        guard await appState.applyLands(pass, key: key, wholeOrder: wholeOrder) else { throw AutomationError.notAllMoved }
    }

    /// Settings › Menu Bar's board, section by section.
    static func layout(_ appState: AppState) -> LayoutExport {
        LayoutExport(sections: PelmetCore.Section.allCases.map { section in
            .init(section: section, items: appState.editorItems(in: section).map {
                .init(name: ItemNaming.displayName(for: $0), id: $0.id.sectionKey)
            })
        })
    }

    struct BoardItem {
        let item: ObservedItem
        let section: PelmetCore.Section
        var key: ItemID { item.id.sectionKey }
        var name: String { ItemNaming.displayName(for: item) }
    }

    /// Every tile the editor shows, left to right in each section. The
    /// chevron is never one.
    static func board(_ appState: AppState) -> [BoardItem] {
        PelmetCore.Section.allCases.flatMap { section in
            appState.editorItems(in: section).map { BoardItem(item: $0, section: section) }
        }
    }

    /// The icons a Shortcuts list offers: Search's, without the separators
    /// (they share one name; Remove Separator lists them its own way).
    static func icons(_ appState: AppState) -> [BoardItem] {
        board(appState).filter { ItemMenuActions.canAlias($0.item.id) }
    }

    /// The one icon `text` names (`IconMatch`). Two that match is a refusal:
    /// a link can't ask which one.
    static func resolve(_ text: String, _ appState: AppState) throws -> ItemID {
        let found = IconMatch.matches(text, in: board(appState).map { .init(name: $0.name, id: $0.key.rawValue) })
        switch found.count {
        case 0: throw AutomationError.noSuchIcon(text)
        case 1: return ItemID(rawValue: found[0].id)
        default: throw AutomationError.ambiguous(text)
        }
    }

    /// Where `place` puts something: the anchor's section, and the key it
    /// goes in front of (nil: the end of the section).
    private static func spot(_ place: AutomationLink.Place, moving: ItemID?, _ appState: AppState) throws -> (PelmetCore.Section, ItemID?) {
        let text = switch place { case .before(let t), .after(let t): t }
        let anchor = try resolve(text, appState)
        guard anchor != moving else { throw AutomationError.nextToItself }
        let section = appState.settings.sectionModel.section(of: anchor)
        let row = appState.editorItems(in: section).map(\.id.sectionKey).filter { $0 != moving }
        guard let index = row.firstIndex(of: anchor) else { throw AutomationError.noSuchIcon(text) }
        switch place {
        case .before: return (section, anchor)
        case .after: return (section, row.indices.contains(index + 1) ? row[index + 1] : nil)
        }
    }

    /// The same move as Search's ⌘K: to a section (Visible at its chevron
    /// end, the others at theirs), or next to an icon. A section that
    /// disagrees with the icon named is a mistake, not a choice.
    static func move(_ key: ItemID, to section: PelmetCore.Section?, place: AutomationLink.Place?, appState: AppState) async throws {
        guard board(appState).contains(where: { $0.key == key }) else { throw AutomationError.noSuchIcon(key.rawValue) }
        guard !appState.isImmovable(key) else { throw AutomationError.cantMove }
        changeInFlight = true
        defer { changeInFlight = false }
        if let place {
            let (target, before) = try spot(place, moving: key, appState)
            if let section, section != target { throw AutomationError.notInSection }
            PelmetLog.log("automation: move \(key.rawValue) → \(target.rawValue) before \(before?.rawValue ?? "the end")")
            try await landed(appState.moveItemNow(key, to: target, before: before, despiteDrift: true), key: key, appState)
        } else if let section {
            guard appState.settings.sectionModel.section(of: key) != section else { return }
            PelmetLog.log("automation: move \(key.rawValue) → \(section.rawValue)")
            try await landed(appState.moveItemNow(key, to: section, despiteDrift: true), key: key, appState)
        }
    }

    /// A new separator at the chevron end of a section, or next to an icon.
    static func addSeparator(to section: PelmetCore.Section?, place: AutomationLink.Place?, appState: AppState) async throws {
        try await settled(appState)
        changeInFlight = true
        defer { changeInFlight = false }
        let target: PelmetCore.Section
        let before: ItemID?
        if let place {
            (target, before) = try spot(place, moving: nil, appState)
            if let section, section != target { throw AutomationError.notInSection }
        } else {
            target = section ?? .hidden
            before = target == .visible ? appState.editorItems(in: .visible).first?.id.sectionKey : nil
        }
        let made = try await appState.addSeparatorNow(in: target, before: before)
        try await landed(made.pass, key: made.key, appState)
    }

    /// The separator with this id, or the one right next to an icon.
    static func removeSeparator(id: String?, place: AutomationLink.Place?, appState: AppState) throws {
        let key: ItemID
        if let id {
            key = try resolve(id, appState)
        } else if let place {
            let text = switch place { case .before(let t), .after(let t): t }
            let anchor = try resolve(text, appState)
            let row = appState.editorItems(in: appState.settings.sectionModel.section(of: anchor)).map(\.id.sectionKey)
            guard let index = row.firstIndex(of: anchor) else { throw AutomationError.noSuchIcon(text) }
            let next = if case .after = place { index + 1 } else { index - 1 }
            guard row.indices.contains(next) else { throw AutomationError.noSeparator }
            key = row[next]
        } else {
            throw AutomationError.noSeparator
        }
        guard key.isPelmetSeparator, appState.removeSeparator(key: key) else { throw AutomationError.noSeparator }
        PelmetLog.log("automation: separator \(key.rawValue) removed")
    }

    /// Set Menu Bar Layout: every icon the layout names where it says. An
    /// edit of yours waiting in the editor stops it, since the layout would
    /// mix with it and Apply would lay down both. Returns what the layout
    /// names that this bar doesn't have.
    static func setLayout(_ text: String, appState: AppState) async throws -> [String] {
        let layout: LayoutRestore.Layout
        do {
            layout = try LayoutRestore.read(text)
        } catch LayoutRestore.Failure.newerFormat {
            throw AutomationError.newerLayout
        } catch {
            throw AutomationError.notALayout
        }
        try await settled(appState)
        changeInFlight = true
        defer { changeInFlight = false }
        var board: [PelmetCore.Section: [LayoutRestore.BoardItem]] = [:]
        for item in Automation.board(appState) {
            board[item.section, default: []].append(.init(key: item.key, name: item.name))
        }
        let plan = LayoutRestore.plan(layout, board: board, movable: { !appState.isImmovable($0) })
        let missing = plan.missing.map(\.label)
        PelmetLog.log("automation: set layout, \(missing.count) not here \(missing.prefix(10).map { String($0.prefix(60)) })")
        try await landed(appState.setLayoutNow(plan), wholeOrder: true, appState)
        return missing
    }

    /// Whether a section's icons are out. Visible always is.
    static func isShown(_ section: PelmetCore.Section, _ appState: AppState) -> Bool {
        section == .visible || appState.sectionsShown.contains(section)
    }

    /// The bar item a Shortcuts list picked, as the bar has it now: Search
    /// opens the real button, not its canonical key.
    static func barItem(_ id: String, _ appState: AppState) throws -> ItemID {
        guard let item = board(appState).first(where: { $0.key.rawValue == id }) else {
            throw AutomationError.noSuchIcon(id)
        }
        return item.item.id
    }

    /// What a separator is called in a Shortcuts list: by the icon on its
    /// left, else on its right, else its section.
    static func separatorName(_ key: ItemID, _ appState: AppState) -> String {
        let section = appState.settings.sectionModel.section(of: key)
        let row = appState.editorItems(in: section)
        guard let index = row.firstIndex(where: { $0.id.sectionKey == key }) else { return String(localized: "Separator") }
        if let left = row[..<index].last(where: { !$0.id.isPelmetSeparator }) {
            return String(localized: "Separator after \(ItemNaming.displayName(for: left))")
        }
        if let right = row[(index + 1)...].first(where: { !$0.id.isPelmetSeparator }) {
            return String(localized: "Separator before \(ItemNaming.displayName(for: right))")
        }
        return String(localized: "Separator")
    }
}

// MARK: - Settings file (#169)

extension Automation {
    /// Every setting but the layout (Get Menu Bar Layout's), as JSON.
    static func exportSettings(_ appState: AppState) -> String {
        SettingsTransfer.export(appState.settings)
    }

    /// The file's settings over yours, applied like a change made in
    /// Settings. The layout stays as it is. Returns the file's keys it left
    /// alone (unknown, the layout's, or a value this Dimble can't read).
    @discardableResult
    static func importSettings(_ text: String, appState: AppState) throws -> [String] {
        let imported: SettingsTransfer.Imported
        do {
            imported = try SettingsTransfer.merge(text, into: appState.settings)
        } catch SettingsTransfer.Failure.isALayout {
            throw AutomationError.isALayout
        } catch SettingsTransfer.Failure.newerFormat {
            throw AutomationError.newerSettings
        } catch {
            throw AutomationError.notSettings
        }
        let overridesBefore = appState.settings.displayOverrides
        appState.settings = imported.store
        appState.settingsChanged()
        // As the Displays row does: the bar on this display follows at once.
        if appState.settings.displayOverrides != overridesBefore { appState.displayBehaviorEdited() }
        let left = imported.leftAlone.isEmpty ? "" : ", left alone: \(imported.leftAlone.joined(separator: ", "))"
        PelmetLog.log("settings: imported \(imported.taken.count) setting(s)\(left)")
        return imported.leftAlone
    }
}

enum AutomationError: Error, CustomLocalizedStringResourceConvertible, CustomStringConvertible {
    case notReady, cantMove, notInSection, nextToItself, noSeparator
    case notALayout, newerLayout, editsWaiting, busy, notAllMoved
    case notSettings, isALayout, newerSettings
    case noSuchIcon(String)
    case ambiguous(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Dimble can't read the menu bar yet."
        case .noSuchIcon(let name): "There's no icon called \(name) in the menu bar."
        case .ambiguous(let name): "More than one icon is called \(name). Use its id from Get Menu Bar Layout."
        case .cantMove: "macOS doesn't let Dimble move that icon."
        case .notInSection: "The icon to put it next to is in another section."
        case .nextToItself: "An icon can't go next to itself."
        case .noSeparator: "There's no separator there."
        case .notALayout: "That isn't a menu bar layout. Use what Get Menu Bar Layout gives back, as text or a file."
        case .newerLayout: "That layout is from a newer Dimble. Update Dimble to use it."
        case .notSettings: "That isn't a Dimble settings file. Use what Get Dimble Settings gives back, as text or a file."
        case .isALayout: "That's a menu bar layout. Set Menu Bar Layout takes it."
        case .newerSettings: "Those settings are from a newer Dimble. Update Dimble to use them."
        case .editsWaiting: "Settings › Menu Bar has changes waiting. Press Apply there first."
        case .busy: "Dimble is moving icons. Try again in a moment."
        case .notAllMoved: "Not every icon could be moved. Press Apply in Settings › Menu Bar to try again."
        }
    }

    /// For the log, in English.
    var description: String {
        switch self {
        case .notReady: "the bar isn't read yet"
        case .noSuchIcon(let name): "no icon called \"\(name)\""
        case .ambiguous(let name): "more than one icon called \"\(name)\""
        case .cantMove: "macOS doesn't let it move"
        case .notInSection: "the icon named is in another section"
        case .nextToItself: "next to itself"
        case .noSeparator: "no separator there"
        case .notALayout: "not a layout"
        case .newerLayout: "a newer layout format"
        case .notSettings: "not a settings file"
        case .isALayout: "a layout, not settings"
        case .newerSettings: "a newer settings format"
        case .editsWaiting: "the editor has edits waiting"
        case .busy: "an Apply is running"
        case .notAllMoved: "not every icon could be moved"
        }
    }
}

/// The app a link came from (#194), read off the Apple event it arrived in:
/// the pid of the process that asked to open it, not LaunchServices'. A tool
/// has no bundle, so its parents are read up to the first app: the one it
/// runs in (swift-frontend → Claude, 2026-12-05). `open` and `osascript`
/// have already exited when the event lands (2 of 2).
@MainActor
struct LinkSender {
    /// The sender and the apps above it, nearest first.
    let apps: [NSRunningApplication]
    /// The pid the event names (nil: none), and its binary while it runs.
    var pid: pid_t?
    var binary: String?
    /// Whether that process still runs when the link is read.
    var alive = false

    var name: String {
        let raw = pid.map { " (pid \($0)\(binary.map { " \($0)" } ?? (alive ? "" : ", gone")))" } ?? " (no pid)"
        return (apps.first.map { $0.bundleIdentifier ?? "pid \($0.processIdentifier)" } ?? "no app") + raw
    }

    /// Why a link that clicks an icon is refused from here, nil when it may
    /// click (`AutomationLink.refusalToClick`).
    var refusalToClick: String? {
        AutomationLink.refusalToClick(
            senderPID: pid, senderReadable: binary != nil,
            apps: apps.map { (name: $0.bundleIdentifier ?? "pid \($0.processIdentifier)", urlTypes: Self.urlTypes($0)) })
    }

    static func current() -> LinkSender {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let sender = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        else { return LinkSender(apps: []) }
        let alive = sender > 0 && (kill(sender, 0) == 0 || errno == EPERM)
        var apps: [NSRunningApplication] = []
        var pid: pid_t? = sender
        for _ in 0..<8 {
            guard let current = pid, current > 1 else { break }
            if let app = NSRunningApplication(processIdentifier: current), app.bundleURL != nil {
                apps.append(app)
            }
            pid = parent(of: current)
        }
        var path = [UInt8](repeating: 0, count: 4096)
        let length = Int(proc_pidpath(sender, &path, UInt32(path.count)))
        return LinkSender(apps: apps, pid: sender,
                          binary: length > 0 ? String(decoding: path[..<length], as: UTF8.self) : nil, alive: alive)
    }

    private static func urlTypes(_ app: NSRunningApplication) -> [[String: Any]] {
        app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] } ?? []
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}

/// The key `dimble://open` links carry (#194), made the first time it's
/// needed. Kept on its own, outside the settings, so Get Menu Bar Layout
/// and a copied layout never carry it.
enum LinkKey {
    private static let defaultsKey = "linkKey"

    static var current: String {
        if let key = UserDefaults.standard.string(forKey: defaultsKey), !key.isEmpty { return key }
        return renew()
    }

    /// A new key: links with the old one stop working.
    @discardableResult
    static func renew() -> String {
        let key = AutomationLink.newKey()
        UserDefaults.standard.set(key, forKey: defaultsKey)
        PelmetLog.log("link: new link key made")
        return key
    }
}
