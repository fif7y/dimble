// PanelModel.swift
// What the panel shows, as data (docs/PANEL-PLAN.md §2). Membership comes from
// the Roster; the bar's order is read, never stored (docs/CORE-SETS.md), so the
// order here is whatever the last walk that drew a section saw. The view lays
// the tiles out with `PanelGrid` and draws them; nothing in here knows a pixel.

import Foundation

/// One cell of the panel. A new kind of tile is a new case.
public enum PanelTile: Hashable, Sendable {
    /// A menu bar item, by `sectionKey`.
    case item(ItemID)
    /// An app that is in a section but not running, so it has no icon in the
    /// bar: the bundle ID. A click opens the app.
    case launcher(String)
    /// A separator that starts a new row. Not drawn, only a break.
    case rowBreak
    /// The tile that opens and closes Always Hidden (`AlwaysHiddenFold.tile`).
    /// The panel places it after the icons above the fold; the model never
    /// does.
    case fold

    /// The id the search ranker knows this tile by: the command bar's
    /// candidates use the same strings. Nil for a break. An app's tiles
    /// (`PanelTileKeys`) share its id, as the command bar lists the app.
    public var searchID: String? {
        switch self {
        case .item(let key): key.sectionKey.rawValue
        case .launcher(let bundle): "launcher:\(bundle)"
        case .rowBreak, .fold: nil
        }
    }
}

/// The key a panel tile goes by (#216). Hiding is per app, so a tile stands
/// for its app (`sectionKey`). An app that draws more than one icon
/// (BetterTouchTool's own and its window layouts menu) gets a tile per icon,
/// keyed by the icon's own id, so the tile's picture and its click are the
/// same icon's. Its tiles still move together, as the app does.
public struct PanelTileKeys: Sendable {
    /// The apps that draw more than one icon, by section key.
    public let split: Set<ItemID>

    public init(_ ids: some Sequence<ItemID>) {
        var icons: [ItemID: Set<ItemID>] = [:]
        for id in ids where id.sectionKey != id { icons[id.sectionKey, default: []].insert(id) }
        split = Set(icons.filter { $0.value.count > 1 }.keys)
    }

    public init(split: Set<ItemID>) {
        self.split = split
    }

    public func key(for id: ItemID) -> ItemID {
        split.contains(id.sectionKey) ? id : id.sectionKey
    }
}

extension ItemID {
    /// Whether a tile or a picture keyed `key` stands for this icon: by its
    /// own id, or by its app's (`PanelTileKeys`).
    public func goes(by key: ItemID) -> Bool {
        self == key || sectionKey == key
    }
}

/// The apps seen drawing more than one icon at once, with their icons left
/// to right (#216). A hidden app's icons are concealed and leave the walk,
/// and two concealed ids of one app read as one icon under a drifted title
/// (`ItemIdentityResolver.concealedTwinLosers`), so the panel learns an
/// app's icons from a bar that draws them and keeps them while it's hidden.
public struct AppIcons: Equatable, Sendable {
    /// App (section key) → its icons, left to right.
    public private(set) var icons: [ItemID: [ItemID]] = [:]

    public init(icons: [ItemID: [ItemID]] = [:]) {
        self.icons = icons
    }

    /// A walk's drawn icons on one bar. An app drawing two or more icons is
    /// recorded, left to right; one drawing a single icon has one, as an
    /// app's icons hide and show together; one drawing none keeps what was
    /// seen. MenuBarAgent's stand-ins count only for an app the walk saw no
    /// button of: one can sit beside the buttons under an id of its own.
    /// Icons the « stacks keep the order they had, or the walk's. An app
    /// that quit is dropped. True when the record changed.
    @discardableResult
    public mutating func observe(drawn: [(id: ItemID, frame: CGRect, standIn: Bool)], running: (String) -> Bool) -> Bool {
        let before = icons
        let withButtons = Set(drawn.filter { !$0.standIn }.map(\.id.sectionKey))
        var byApp: [ItemID: [(id: ItemID, frame: CGRect, walk: Int)]] = [:]
        for (walk, icon) in drawn.enumerated() where icon.id.sectionKey != icon.id && !(icon.standIn && withButtons.contains(icon.id.sectionKey)) {
            if byApp[icon.id.sectionKey]?.contains(where: { $0.id == icon.id }) == true { continue }
            byApp[icon.id.sectionKey, default: []].append((icon.id, icon.frame, walk))
        }
        for (app, list) in byApp {
            let sorted = list.sorted { ($0.frame.minX, $0.walk) < ($1.frame.minX, $1.walk) }
            let stacked = zip(sorted, sorted.dropFirst()).contains { a, b in
                min(a.frame.maxX, b.frame.maxX) - max(a.frame.minX, b.frame.minX) > 1
            }
            let ids = sorted.map(\.id)
            if stacked, let old = icons[app], Set(old) == Set(ids) { continue }
            icons[app] = ids.count > 1 ? ids : nil
        }
        icons = icons.filter { app, _ in app.bundleID.map(running) ?? false }
        return icons != before
    }

    /// `ids` with each recorded app's icons in place of whatever ids it
    /// has there, at the first one's place.
    public func expand(_ ids: [ItemID]) -> [ItemID] {
        var done = Set<ItemID>()
        return ids.flatMap { id -> [ItemID] in
            let app = id.sectionKey
            guard let recorded = icons[app] else { return [id] }
            return done.insert(app).inserted ? recorded : []
        }
    }

    /// The icon a tile stands for now: `key` while it's recorded, else the
    /// one at the tile's place among its app's tiles (`index`). An icon's
    /// id carries its title, and a retitle since the panel drew (SwiftBar's
    /// plugins) would otherwise press the app's first icon.
    public func current(_ key: ItemID, index: Int) -> ItemID {
        guard let recorded = icons[key.sectionKey], !recorded.contains(key), recorded.indices.contains(index) else { return key }
        return recorded[index]
    }
}

public struct PanelSection: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// Visible icons macOS had no room for.
        case didntFit
        case hidden
        case alwaysHidden
    }

    public let kind: Kind
    public var tiles: [PanelTile]
    /// Always Hidden only: closed behind its fold row. The tiles stay here so
    /// the row can say how many are behind it.
    public var isFolded: Bool

    public init(kind: Kind, tiles: [PanelTile], isFolded: Bool) {
        self.kind = kind
        self.tiles = tiles
        self.isFolded = isFolded
    }

    /// Icons you can click; breaks and the fold tile are not counted.
    public var count: Int { tiles.filter { $0 != .rowBreak && $0 != .fold }.count }
}

public struct PanelModel: Equatable, Sendable {
    /// In the order the panel stacks them, top down. A section with nothing
    /// to show is left out, except Hidden at rest: the panel says so when
    /// nothing is hidden.
    public var sections: [PanelSection]
    /// While filtering, the tile Return would open: the best match across
    /// every section.
    public var bestMatch: PanelTile?

    public func section(_ kind: PanelSection.Kind) -> PanelSection? {
        sections.first { $0.kind == kind }
    }

    public var isEmpty: Bool { sections.allSatisfy { $0.count == 0 } }

    /// - Parameters:
    ///   - roster: where every item lives.
    ///   - items: every item the last walk saw, in the order it saw them.
    ///     Concealed items are in it (they have IDs, no frames); an app that
    ///     quit since is not, so a stale roster entry draws no tile.
    ///   - drawnOrder: per section, the left-to-right order read the last time
    ///     that section was on the bar. Items it doesn't name follow in the
    ///     order of `items`.
    ///   - didntFit: the icons the « notice lists. Not `ApplyPass.trapped`,
    ///     which can disagree by one (S4). Each shows once, here, not also in
    ///     its own section.
    ///   - launchers: bundle IDs of apps in a section that aren't running.
    ///   - alwaysHiddenRequested: the opener asked for Always Hidden (⌥-click,
    ///     double-click, its shortcut): open even when the setting hides it.
    ///   - query: the filter. Rows are the command bar's candidates, matched
    ///     by `PanelTile.searchID`, so aliases and synonyms work here too.
    public static func build(
        roster: Roster,
        items: [ItemID],
        drawnOrder: [Section: [ItemID]] = [:],
        didntFit: [ItemID] = [],
        launchers: [String] = [],
        options: PanelOptions = PanelOptions(),
        alwaysHiddenRequested: Bool = false,
        query: String = "",
        candidates: [SearchCandidate] = [],
        history: SearchHistory = SearchHistory(),
        now: Date = Date()
    ) -> PanelModel {
        let filtering = !FoldedText(query).isEmpty

        let keys = PanelTileKeys(items)
        let overflowing = unique(didntFit.map(keys.key).filter { isTile($0) && !$0.isPelmetSeparator })
        let overflowSet = Set(overflowing)
        let seen = unique(items.map(keys.key).filter(isTile)).filter { !overflowSet.contains($0) }

        func tiles(in section: Section) -> [PanelTile] {
            let members = seen.filter { roster.section(of: $0) == section }
            // Drawn order first: it is where the icons really sit. Whatever
            // it doesn't name (never drawn since boot) follows in walk order.
            // The order names apps: an app with a tile per icon puts them
            // all in its place, in walk order.
            let drawnKeys = (drawnOrder[section] ?? []).flatMap { id -> [ItemID] in
                let app = id.sectionKey
                return keys.split.contains(app) && id == app ? members.filter { $0.sectionKey == app } : [keys.key(for: id)]
            }
            let drawn = unique(drawnKeys).filter(Set(members).contains)
            let named = Set(drawn)
            var out = (drawn + members.filter { !named.contains($0) }).map(PanelTile.item)
            let bundles = Set(members.compactMap(\.bundleID))
            for bundle in unique(launchers)
            where roster.section(of: .bundleKey(bundle)) == section && !bundles.contains(bundle) {
                out.append(.launcher(bundle))
            }
            return out
        }

        // Separators are kept as breaks only for a panel that wants them and
        // an unfiltered grid. Leading, trailing and doubled ones go, as the
        // bar wouldn't draw them either.
        func shaped(_ tiles: [PanelTile]) -> [PanelTile] {
            var out: [PanelTile] = []
            for tile in tiles {
                if case .item(let key) = tile, key.isPelmetSeparator {
                    if options.separatorsBreakRows, !filtering, let last = out.last, last != .rowBreak {
                        out.append(.rowBreak)
                    }
                } else {
                    out.append(tile)
                }
            }
            while out.last == .rowBreak { out.removeLast() }
            return out
        }

        let hidden = shaped(tiles(in: .hidden))
        let always = shaped(tiles(in: .alwaysHidden))
        let over = overflowing.map(PanelTile.item)

        var ranked: [PanelTile: Int] = [:]
        if filtering {
            let wanted = Set((hidden + always + over).compactMap(\.searchID))
            let matches = SearchRanker.rank(
                query: query,
                candidates: candidates.filter { wanted.contains($0.id) },
                history: history, now: now, limit: wanted.count
            )
            var byID: [String: [PanelTile]] = [:]
            for tile in hidden + always + over {
                if let id = tile.searchID, byID[id]?.contains(tile) != true { byID[id, default: []].append(tile) }
            }
            // An app's tiles share its match: the one drawn first ranks
            // first, so Return opens the same icon every time.
            let perApp = 1 + (byID.values.map(\.count).max() ?? 0)
            for (rank, match) in matches.enumerated() {
                for (n, tile) in (byID[match.candidate.id] ?? []).enumerated() where ranked[tile] == nil { ranked[tile] = rank * perApp + n }
            }
        }
        // Rank order, best first, so the first tile of a section is the one
        // Return opens when that section holds the best match.
        func filtered(_ tiles: [PanelTile]) -> [PanelTile] {
            filtering ? tiles.filter { ranked[$0] != nil }.sorted { ranked[$0, default: .max] < ranked[$1, default: .max] } : tiles
        }

        var sections: [PanelSection] = []
        let overTiles = filtered(over)
        if !overTiles.isEmpty {
            sections.append(PanelSection(kind: .didntFit, tiles: overTiles, isFolded: false))
        }
        let hiddenTiles = filtered(hidden)
        if !hiddenTiles.isEmpty || !filtering {
            sections.append(PanelSection(kind: .hidden, tiles: hiddenTiles, isFolded: false))
        }
        let alwaysTiles = filtered(always)
        if !alwaysTiles.isEmpty {
            // A search covers both sections whatever the setting says, and
            // the opener's ask beats it too; only the fold row stays shut.
            let folded: Bool?
            if filtering || alwaysHiddenRequested {
                folded = false
            } else {
                switch options.alwaysHidden {
                case .folded: folded = true
                case .asLeft: folded = !options.alwaysHiddenOpen
                case .hidden: folded = nil
                }
            }
            if let folded {
                sections.append(PanelSection(kind: .alwaysHidden, tiles: alwaysTiles, isFolded: folded))
            }
        }

        let best = ranked.min { $0.value < $1.value }?.key
        return PanelModel(sections: sections, bestMatch: best)
    }

    // MARK: - Helpers

    /// Items that get a tile: not the chevron, which is Pelmet's own anchor,
    /// nor Dimble's icon at the right end (#168).
    private static func isTile(_ key: ItemID) -> Bool {
        !key.isPelmetChevron && !key.isPelmetButton
    }

    private static func unique<T: Hashable>(_ list: [T]) -> [T] {
        var seen = Set<T>()
        return list.filter { seen.insert($0).inserted }
    }

    /// A section's drawn order after a read of the bar. `drawn` is what the
    /// bar just drew of it, left to right, and can be only a part: an icon
    /// or two out on their own (Media while playing, Battery on battery)
    /// while the rest stay concealed. The drawn icons take the slots they
    /// held in `previous`, in the order the bar drew them, and the others
    /// keep theirs, so one icon out alone carries no order and moves nothing
    /// (it went first in the panel, 2026-10-12). One `previous` never had
    /// goes right after the drawn icon before it.
    public static func mergedDrawnOrder(_ previous: [ItemID], drawn: [ItemID]) -> [ItemID] {
        let previous = unique(previous)
        let drawn = unique(drawn)
        let known = Set(previous)
        let drawnSet = Set(drawn)
        var queue = drawn.filter(known.contains)[...]
        var out = previous.map { drawnSet.contains($0) ? queue.removeFirst() : $0 }
        for (index, key) in drawn.enumerated() where !known.contains(key) {
            if index > 0, let before = out.firstIndex(of: drawn[index - 1]) {
                out.insert(key, at: before + 1)
            } else if let next = drawn.dropFirst(index + 1).first(where: out.contains),
                      let at = out.firstIndex(of: next) {
                out.insert(key, at: at)
            } else {
                out.append(key)
            }
        }
        return out
    }
}
