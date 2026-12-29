import PelmetCore

/// What happened to the bar's icons between two walks.
enum BarChange: Equatable {
    case none
    /// The same icons, one with another name: an icon that shows a number
    /// has it in its name (BetterTouchTool's network speed, a new one every
    /// second or two).
    case renamed
    case items

    /// Judged the way the model keys icons (`ItemID.sectionKey`), by how
    /// many each app has, and by the process that draws them: one of
    /// Dimble's own that moved to a helper is under one key in both.
    init(from before: Set<ItemID>, to after: Set<ItemID>) {
        guard before != after else { self = .none; return }
        self = Self.perApp(before) == Self.perApp(after) ? .renamed : .items
    }

    private struct Host: Hashable {
        let key: ItemID
        let bundle: String?
    }

    private static func perApp(_ ids: Set<ItemID>) -> [Host: Int] {
        ids.reduce(into: [:]) { $0[Host(key: $1.sectionKey, bundle: $1.bundleID), default: 0] += 1 }
    }
}
