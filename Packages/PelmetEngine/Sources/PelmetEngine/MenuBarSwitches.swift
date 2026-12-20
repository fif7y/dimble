// MenuBarSwitches.swift
// macOS 27.4's fallback (#212): macOS refuses the hide assertion outright, so
// Dimble hides through the per-app switches in System Settings › Menu Bar ›
// Menu Bar Controls. A switched-off app's icons leave the bar live and come
// back live when it is switched on (measured 27.3, 2026-12-18: off in about
// 1s, on in under 1s, back in the app's own place).
//
// The switches are `trackedApplications` in the Control Center app group's
// preferences: a binary plist held as Data, a flat array of key, value pairs.
// A key is `{bundle: {_0: <bundle id>}}` (ad-hoc binaries use another shape,
// left alone), a value `{location, menuItemLocations, isAllowed}`.
//
// Writes go through cfprefsd so MenuBarAgent hears them. cfprefsd turns them
// down until the user picks the preferences folder in an open panel once
// (macOS's App Data access); without that the write only reaches the file
// and MenuBarAgent never applies it.
//
// Dimble only ever switches off an app that is on, remembers each one it
// switched off (in its own defaults, so a crash can't strand them), and only
// switches those back on. Apps the user switched off stay off.

import Foundation

/// The switch list as one entry per app, in the file's order.
struct MenuBarSwitchList: Equatable {
    struct Entry: Equatable {
        /// Nil for an entry keyed by something other than a bundle id.
        let bundleID: String?
        var isAllowed: Bool?
    }

    /// The decoded pairs, kept whole so a write changes nothing but
    /// `isAllowed`.
    private(set) var pairs: [(key: Any, value: Any)]

    static func == (lhs: MenuBarSwitchList, rhs: MenuBarSwitchList) -> Bool {
        lhs.entries == rhs.entries
    }

    init?(data: Data) {
        guard let flat = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              flat.count % 2 == 0 else { return nil }
        pairs = stride(from: 0, to: flat.count, by: 2).map { (key: flat[$0], value: flat[$0 + 1]) }
    }

    var entries: [Entry] {
        pairs.map { Entry(bundleID: Self.bundleID(of: $0.key), isAllowed: ($0.value as? [String: Any])?["isAllowed"] as? Bool) }
    }

    /// Bundle id → isAllowed, for the entries keyed by a bundle id.
    var allowed: [String: Bool] {
        var out: [String: Bool] = [:]
        for entry in entries {
            if let id = entry.bundleID, let on = entry.isAllowed { out[id] = on }
        }
        return out
    }

    /// Item bundle → the entry that switches it. An entry lists the bundles
    /// its icons come from in `menuItemLocations`: Passwords' menu bar extra
    /// (`com.apple.Passwords.MenuBarExtra`) is switched by Passwords, a
    /// helper's icon by its app. An entry's own bundle always maps to itself.
    var owners: [String: String] {
        var out: [String: String] = [:]
        for pair in pairs {
            if let key = Self.bundleID(of: pair.key) { out[key] = key }
        }
        for pair in pairs {
            guard let key = Self.bundleID(of: pair.key) else { continue }
            for location in ((pair.value as? [String: Any])?["menuItemLocations"] as? [Any]) ?? [] {
                if let id = Self.bundleID(of: location), out[id] == nil { out[id] = key }
            }
        }
        return out
    }

    /// Sets `isAllowed` on the existing entries of these bundles. A bundle
    /// with no entry is left out (MenuBarAgent adds one when the app first
    /// shows an icon). Returns the bundles it changed.
    @discardableResult
    mutating func set(_ changes: [String: Bool]) -> Set<String> {
        var changed: Set<String> = []
        for index in pairs.indices {
            guard let id = Self.bundleID(of: pairs[index].key), let want = changes[id],
                  var value = pairs[index].value as? [String: Any],
                  (value["isAllowed"] as? Bool) != want else { continue }
            value["isAllowed"] = want
            pairs[index].value = value
            changed.insert(id)
        }
        return changed
    }

    func encoded() -> Data? {
        let flat: [Any] = pairs.flatMap { [$0.key, $0.value] }
        return try? PropertyListSerialization.data(fromPropertyList: flat, format: .binary, options: 0)
    }

    static func bundleID(of key: Any) -> String? {
        ((key as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String
    }
}

/// What to switch for one converge: pure, unit-tested.
struct MenuBarSwitchPlan: Equatable {
    /// On now, to be switched off: concealable, never one the user switched off.
    var turnOff: Set<String>
    /// Switched off by Dimble earlier, to be switched back on.
    var turnOn: Set<String>
    /// The bundles Dimble holds off once this plan is written.
    var switchedOff: Set<String>
    /// Concealable bundles with no switch yet (no icon shown since it was
    /// installed): they stay on the bar.
    var noSwitch: Set<String>
    /// Held off by Dimble and still wanted off, yet an icon of theirs is on
    /// the bar: MenuBarAgent showed a new one without applying the switch.
    var resend: Set<String> = []

    /// - Parameters:
    ///   - concealable: the bundles the converge wants off the bar now.
    ///   - switches: bundle → isAllowed, as the list reads now.
    ///   - switchedOff: the bundles Dimble switched off and hasn't put back.
    ///   - exempt: never switched (Dimble itself).
    ///   - onBar: the bundles with an icon on the bar in a walk taken after
    ///     the last write had time to apply.
    static func compute(
        concealable: Set<String>, switches: [String: Bool], switchedOff: Set<String>, exempt: Set<String>,
        onBar: Set<String> = []
    ) -> MenuBarSwitchPlan {
        let wanted = concealable.subtracting(exempt)
        // Still off under Dimble. One switched back on meanwhile (System
        // Settings) leaves the record: off again below if still wanted.
        let held = switchedOff.filter { switches[$0] == false }
        let turnOn = held.subtracting(wanted)
        let turnOff = Set(wanted.filter { switches[$0] == true })
        let kept = held.intersection(wanted)
        return MenuBarSwitchPlan(
            turnOff: turnOff,
            turnOn: turnOn,
            switchedOff: kept.union(turnOff),
            noSwitch: wanted.filter { switches[$0] == nil },
            resend: kept.intersection(onBar)
        )
    }
}

/// How often a stray's switch is sent again (#212): `limit` tries per icon,
/// `gap` apart. The count clears only once the icon has left the bar, not
/// while its switch reads on: the re-send itself turns it on for a moment,
/// and an icon keyed elsewhere (an ad-hoc build) never leaves at all.
struct MenuBarStrayBudget {
    let limit: Int
    let gap: TimeInterval
    private(set) var tries: [String: (count: Int, at: Date)] = [:]

    init(limit: Int, gap: TimeInterval) {
        self.limit = limit
        self.gap = gap
    }

    /// - Parameters:
    ///   - strays: the plan's `resend`, from a settled walk.
    ///   - gone: held off by Dimble and off the bar in that walk.
    /// - Returns: the ones to send again now, and the ones that just ran out.
    mutating func take(strays: Set<String>, gone: Set<String>, now: Date) -> (due: Set<String>, gaveUp: Set<String>) {
        for id in gone { tries[id] = nil }
        var due: Set<String> = []
        var gaveUp: Set<String> = []
        for id in strays {
            guard let last = tries[id] else { due.insert(id); continue }
            if last.count >= limit {
                if last.count == limit { gaveUp.insert(id); tries[id] = (limit + 1, now) }
            } else if now.timeIntervalSince(last.at) >= gap {
                due.insert(id)
            }
        }
        for id in due { tries[id] = ((tries[id]?.count ?? 0) + 1, now) }
        return (due, gaveUp)
    }

    /// A try that was counted but never written (its converge was
    /// superseded): given back, and due again at once.
    mutating func refund(_ ids: Set<String>) {
        for id in ids {
            // One that already gave up stays given up.
            guard let last = tries[id], last.count <= limit else { continue }
            tries[id] = last.count <= 1 ? nil : (last.count - 1, .distantPast)
        }
    }

    /// The screen unlocked: each unlock raises the pill again (#212), so
    /// each gets its own tries. An icon that left and came back between
    /// two settled walks never reads as gone, and its count would carry
    /// over until it gave up for good.
    mutating func reset() { tries = [:] }
}

/// The switches on disk, through cfprefsd.
public enum MenuBarSwitches {
    static let domain = "group.com.apple.controlcenter"
    static let key = "trackedApplications"
    static var container: String { NSHomeDirectory() + "/Library/Group Containers/\(domain)" }
    /// The folder the user picks in the open panel to give Dimble access.
    public static var preferencesFolder: URL {
        URL(fileURLWithPath: container + "/Library/Preferences", isDirectory: true)
    }
    static var file: String { preferencesFolder.path + "/\(domain).plist" }

    /// Dimble's own record of the bundles it switched off (its defaults, not
    /// the settings blob).
    static let switchedOffKey = "MenuBarSwitchesTurnedOff"

    /// Whether this process may read the switch file: true once the user has
    /// picked its folder in the open panel (App Data access).
    public static var hasAccess: Bool {
        let fd = open(file, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private typealias CopyFn = @convention(c) (CFString, CFString, CFString, CFString, CFString) -> Unmanaged<CFPropertyList>?
    private typealias SetFn = @convention(c) (CFString, CFPropertyList?, CFString, CFString, CFString, CFString) -> Void
    private typealias SyncFn = @convention(c) (CFString, CFString, CFString, CFString) -> DarwinBoolean

    private struct Calls {
        let copy: CopyFn
        let set: SetFn
        let sync: SyncFn
    }

    /// CoreFoundation's container-preferences calls (the ones the app
    /// group's own processes reach through their suite).
    private static let calls: Calls? = {
        let handle = dlopen(nil, RTLD_NOW)
        guard let copy = dlsym(handle, "_CFPreferencesCopyValueWithContainer"),
              let set = dlsym(handle, "_CFPreferencesSetValueWithContainer"),
              let sync = dlsym(handle, "_CFPreferencesSynchronizeWithContainer") else { return nil }
        return Calls(
            copy: unsafeBitCast(copy, to: CopyFn.self),
            set: unsafeBitCast(set, to: SetFn.self),
            sync: unsafeBitCast(sync, to: SyncFn.self)
        )
    }()

    static func read() -> MenuBarSwitchList? {
        guard let calls else { return nil }
        // Fresh from cfprefsd: a switch flipped in System Settings must not
        // be written back over from a stale copy.
        _ = calls.sync(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container as CFString)
        guard let raw = calls.copy(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container as CFString)?
                .takeRetainedValue() as? Data else { return nil }
        return MenuBarSwitchList(data: raw)
    }

    /// Reads the list, sets these switches, writes it back. Returns the
    /// bundles changed, or nil when the list could not be read or written.
    static func write(_ changes: [String: Bool]) -> Set<String>? {
        guard !changes.isEmpty else { return [] }
        guard let calls, var list = read() else { return nil }
        let changed = list.set(changes)
        guard !changed.isEmpty else { return [] }
        guard let data = list.encoded() else { return nil }
        calls.set(key as CFString, data as CFData, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container as CFString)
        guard calls.sync(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container as CFString).boolValue else { return nil }
        return changed
    }

    static var switchedOff: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: switchedOffKey) ?? []) }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: switchedOffKey)
            } else {
                UserDefaults.standard.set(newValue.sorted(), forKey: switchedOffKey)
            }
        }
    }

    /// Puts back every app Dimble switched off (quit, or no longer on 27.4).
    /// Returns how many it switched on.
    @discardableResult
    public static func restoreAll(_ why: String) -> Int {
        let held = switchedOff
        guard !held.isEmpty else { return 0 }
        guard let changed = write(Dictionary(uniqueKeysWithValues: held.map { ($0, true) })) else {
            PelmetLog.log("switches: couldn't put back \(held.sorted()) (\(why)) — kept for the next launch")
            return 0
        }
        switchedOff = []
        PelmetLog.log("switches: put back \(changed.sorted()) (\(why))")
        return changed.count
    }

    /// macOS 27.4 or later: the only versions where the fallback runs.
    public static var osHasFallback: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 0))
    }

    /// `-pelmet.debug.switchFallback YES` on the command line lets a
    /// pretend-refusal build on 27.3 take the fallback, for testing. Never
    /// read from the saved defaults, so it can't stick.
    static let debugKey = "pelmet.debug.switchFallback"

    public static var fallbackAllowed: Bool {
        osHasFallback || (CommandLine.arguments.contains("-\(debugKey)") && UserDefaults.standard.bool(forKey: debugKey))
    }
}
