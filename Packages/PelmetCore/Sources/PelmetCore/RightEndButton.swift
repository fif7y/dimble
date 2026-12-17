// RightEndButton.swift
// Where Dimble's icon at the right end (#168) sits among the Visible icons.
// It is in no section's order, so a plan puts it last, before Control
// Center and the clock. An icon the user ⌘-drags to its right (Spotlight,
// #210) changes no stored order either: Spotlight is last in Visible on
// both sides of it, and every pass dragged it back left. The icon Dimble's
// own sits left of is remembered instead, nil for the end.
//
// Keys are canonical (`sectionKey`), orders left to right.

import Foundation

public enum RightEndButton {
    /// After a ⌘-drag on the bar. `bar`: every icon with a frame, the
    /// button included; `visible`: Visible's stored order after the drop.
    /// Only the dragged icon's side is read: another that drifted to the
    /// button's right by itself is not the user's word.
    public static func next(dropped: ItemID, bar: [ItemID], visible: [ItemID], was: ItemID?) -> ItemID? {
        guard let button = button(in: bar, chevronNamed: bar.contains(where: \.isPelmetChevron)), let at = bar.firstIndex(of: button) else { return was }
        let stored = visible.filter { !MenuBarPolicy.isPinnedSystemItem($0) }
        let right = bar[(at + 1)...].filter(Set(stored).contains)
        if dropped == button { return right.first }
        let line = was.flatMap { drawn(for: $0, stored: stored, on: Set(bar)) }
        if let drop = right.firstIndex(of: dropped) {
            // The leftmost of the two is the one the button sits before.
            guard let line, let held = right.firstIndex(of: line), held <= drop else { return dropped }
            return was
        }
        // Back on the left: the next one over, if any, is the line now.
        return dropped == was || dropped == line ? right.first : was
    }

    /// After the editor drew `key` from `old` to `new`: the icon the button
    /// sat before was drawn elsewhere, so the one after it takes its place.
    public static func next(drawn key: ItemID, from old: [ItemID], to new: [ItemID], was: ItemID?) -> ItemID? {
        guard key == was, old != new, let at = old.firstIndex(of: key) else { return was }
        return old[(at + 1)...].first { !MenuBarPolicy.isPinnedSystemItem($0) && new.contains($0) }
    }

    /// After a whole Visible order was laid over `old` (Set Menu Bar Layout):
    /// the button stays after the icons that were on its left.
    public static func next(laid new: [ItemID], over old: [ItemID], was: ItemID?) -> ItemID? {
        guard let was, old != new, let at = old.firstIndex(of: was) else { return was }
        let left = Set(old[..<at]), movable = new.filter { !MenuBarPolicy.isPinnedSystemItem($0) }
        guard let last = movable.lastIndex(where: left.contains) else { return left.isEmpty ? movable.first : nil }
        return movable[(last + 1)...].first
    }

    /// `visible` with the button drawn left of `icon`, or of the first one
    /// after it that is on the bar. `stored`: the order `icon` is looked up
    /// in, which lists icons that are off the bar too. Without any, the
    /// button keeps its place in `visible` (the end).
    static func placed(in visible: [ItemID], before icon: ItemID?, stored: [ItemID], chevronNamed: Bool) -> [ItemID] {
        guard let icon, let button = button(in: visible, chevronNamed: chevronNamed) else { return visible }
        var rest = visible.filter { $0 != button }
        guard let next = drawn(for: icon, stored: stored, on: Set(rest)), let at = rest.firstIndex(of: next) else { return visible }
        rest.insert(button, at: at)
        return rest
    }

    /// The button among `ids`. A walk that can't read its title lists it as
    /// `Item-0`: 40 times in the log on #210, one of them the plan that took
    /// Spotlight back left of it. The chevron can go unnamed the same way
    /// (#211's log), so the nameless one is the button only beside a chevron
    /// that has its name.
    private static func button(in ids: [ItemID], chevronNamed: Bool) -> ItemID? {
        ids.first(where: \.isPelmetButton) ?? (chevronNamed ? ids.first(where: \.isUnnamedPelmetItem) : nil)
    }

    /// `icon`, or while it is off the bar the first one stored after it that
    /// is on it.
    private static func drawn(for icon: ItemID, stored: [ItemID], on bar: Set<ItemID>) -> ItemID? {
        stored.firstIndex(of: icon).flatMap { stored[$0...].first(where: bar.contains) }
    }
}
