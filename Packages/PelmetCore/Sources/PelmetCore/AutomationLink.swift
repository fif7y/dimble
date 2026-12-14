// AutomationLink.swift
// The dimble:// links (#146, #169). Any web page can open a link (the
// browser asks first), so a link never reads anything: it shows or hides
// the icons, opens Search, or changes the layout the way the editor would,
// which you can always change back. Reading the layout is the Shortcuts
// action's, since a link can't hand anything back without telling the page.
// The one link that clicks an icon (`open`, #194) needs this Mac's link key
// and is refused when a browser sent it: a click can do more than open a
// menu, and a page, a mail or a chat message can't know the key.

import Foundation

public enum AutomationLink: Equatable, Sendable {
    /// Where an icon or a separator goes: next to an icon, named as the
    /// layout names it (its name, or the id Get Menu Bar Layout prints).
    public enum Place: Equatable, Sendable {
        case before(String)
        case after(String)
    }

    /// Search, with this text typed in (nil or empty: an empty field).
    case search(String?)
    /// The Hidden icons out. `x`: where a panel or row opens (#202), see
    /// `anchorX`.
    case show(x: Double? = nil)
    /// Hidden and Always Hidden out.
    case showAll(x: Double? = nil)
    /// Everything back.
    case hide
    /// What the Hidden shortcut does: out, or back if they're out.
    case toggle(x: Double? = nil)
    /// An icon to a section, or next to another icon (then `to` is that
    /// icon's section unless given).
    case move(icon: String, to: Section?, place: Place?)
    /// A new separator in a section, or next to an icon.
    case addSeparator(to: Section?, place: Place?)
    /// The separator with this id, or the one right next to an icon.
    case removeSeparator(id: String?, place: Place?)
    /// An icon's menu, the way a click on it opens it (#194). `key` is the
    /// link key from Settings, nil when the link has none.
    case open(icon: String, key: String?)
    /// One icon out on its own, as Show in Menu Bar does in Search (#194).
    case showIcon(icon: String)

    /// A click on an icon, which can switch something on or off: refused
    /// from a browser (`opensWebPages`).
    public var clicksIcon: Bool {
        if case .open = self { true } else { false }
    }

    /// Where the panel or row opens, centred on this x in global screen
    /// points (the main display's left edge is 0), which also picks the
    /// display (#202): another bar's button (a replacement menu bar) can
    /// open it under itself, as a click on the empty bar does (#135). A bar
    /// reveal has nowhere else to go and ignores it.
    public var anchorX: Double? {
        switch self {
        case .show(let x), .showAll(let x), .toggle(let x): x
        default: nil
        }
    }

    public static let scheme = "dimble"
    /// A launcher's query, not a document: longer text is cut.
    public static let maxQueryLength = 200
    /// A link longer than this is not one a person or a launcher made.
    public static let maxLinkLength = 4096

    /// The first `maxQueryLength` scalars: a character can be made of
    /// thousands of combining marks, so characters don't bound the size.
    static func cut(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(maxQueryLength)))
    }

    /// `dimble://search?q=Tailscale`, `dimble://show`, `dimble:hide`,
    /// `dimble://toggle?x=3740`,
    /// `dimble://move?icon=Tailscale&to=hidden`,
    /// `dimble://add-separator?after=HomeBar`. Nil for another scheme, an
    /// action Dimble doesn't know, or one missing what it needs.
    public init?(url: URL) {
        guard url.absoluteString.utf8.count <= Self.maxLinkLength,
              url.scheme?.lowercased() == Self.scheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        // dimble://show has it as the host, dimble:show as the path.
        let action = (parts.host ?? parts.path)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        func value(_ name: String) -> String? {
            guard let raw = parts.queryItems?.first(where: { $0.name.lowercased() == name })?.value else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Self.cut(text)
        }
        let place: Place? = value("after").map(Place.after) ?? value("before").map(Place.before)
        let to = value("to").flatMap(Self.section(named:))
        // An x Dimble can't read is a typo, not "where it always opens".
        let x = value("x").flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
        guard value("x") == nil || x != nil else { return nil }
        switch action {
        case "search":
            let text = parts.queryItems?.first { $0.name == "q" }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self = .search(text.map(Self.cut))
        case "show": self = .show(x: x)
        case "show-all": self = .showAll(x: x)
        case "hide": self = .hide
        case "toggle": self = .toggle(x: x)
        case "move":
            // A `to` Dimble can't read is a typo, not "stay where it is".
            guard let icon = value("icon"), to != nil || place != nil,
                  value("to") == nil || to != nil else { return nil }
            self = .move(icon: icon, to: to, place: place)
        case "add-separator":
            guard to != nil || place != nil, value("to") == nil || to != nil else { return nil }
            self = .addSeparator(to: to, place: place)
        case "remove-separator":
            let id = value("id")
            guard id != nil || place != nil else { return nil }
            self = .removeSeparator(id: id, place: place)
        case "open":
            guard let icon = value("icon") else { return nil }
            self = .open(icon: icon, key: value("key"))
        case "show-icon":
            guard let icon = value("icon") else { return nil }
            self = .showIcon(icon: icon)
        default: return nil
        }
    }

    /// Why a link that clicks an icon is refused for its key, nil when it
    /// carries `stored`, this Mac's, or clicks nothing.
    public func refusalForKey(_ stored: String) -> String? {
        guard case .open(_, let key) = self else { return nil }
        guard let key else { return "no key" }
        return Self.sameKey(key, stored) ? nil : "wrong key"
    }

    /// Every byte compared, wherever the first difference is, so the time
    /// it takes says nothing about how much of a key was right.
    static func sameKey(_ given: String, _ stored: String) -> Bool {
        let a = Array(given.utf8), b = Array(stored.utf8)
        guard !b.isEmpty else { return false }
        var diff = a.count ^ b.count
        for i in 0..<max(a.count, b.count) {
            diff |= Int(i < a.count ? a[i] : 0) ^ Int(i < b.count ? b[i] : 0)
        }
        return diff == 0
    }

    /// No 0/o, 1/l/i: a key someone reads off the screen and types.
    static let keyAlphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    static let keyLength = 12

    /// A new link key: 12 of 31 characters, about 59 bits, drawn from the
    /// system's secure generator.
    public static func newKey() -> String {
        String((0..<keyLength).map { _ in keyAlphabet.randomElement()! })
    }

    /// Why a link that clicks an icon is refused, nil when it may click.
    /// `senderPID` is the pid the link's Apple event names, `senderReadable`
    /// whether that process could still be read, and `apps` the app it runs
    /// in and the ones above it, nearest first. A browser stays up while its
    /// link is read, so a sender that already exited, or is exiting and
    /// can't be read any more, is a tool (`open -g` in Terminal: gone once,
    /// exiting once, 2026-12-05). One that runs under no app is refused: a
    /// page's helper process does.
    public static func refusalToClick(senderPID: Int32?, senderReadable: Bool,
                                      apps: [(name: String, urlTypes: [[String: Any]])]) -> String? {
        guard let senderPID, senderPID > 0 else { return "no sender named" }
        guard senderReadable else { return nil }
        guard !apps.isEmpty else { return "no app sent it" }
        if let browser = apps.first(where: { opensWebPages(urlTypes: $0.urlTypes) }) {
            return "sent from \(browser.name), which opens web pages"
        }
        return nil
    }

    /// Whether an app opens web pages, from its Info.plist's
    /// `CFBundleURLTypes`: it claims http or https as more than a fallback.
    /// iTerm claims both at `LSHandlerRank` Alternate, Safari, Chrome and
    /// Velja at Default or none (read 2026-12-05).
    public static func opensWebPages(urlTypes: [[String: Any]]) -> Bool {
        urlTypes.contains { type in
            let schemes = (type["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() }
            guard schemes.contains("http") || schemes.contains("https") else { return false }
            let rank = type["LSHandlerRank"] as? String
            return rank != "Alternate" && rank != "None"
        }
    }

    /// `visible`, `hidden`, `always-hidden` (or `alwaysHidden`, as the
    /// layout prints it).
    public static func section(named name: String) -> Section? {
        switch name.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "") {
        case "visible": .visible
        case "hidden": .hidden
        case "alwayshidden": .alwaysHidden
        default: nil
        }
    }

    /// For the log: the action, never the text typed.
    public var name: String {
        switch self {
        case .search: "search"
        case .show: "show"
        case .showAll: "show-all"
        case .hide: "hide"
        case .toggle: "toggle"
        case .move: "move"
        case .addSeparator: "add-separator"
        case .removeSeparator: "remove-separator"
        case .open: "open"
        case .showIcon: "show-icon"
        }
    }
}
