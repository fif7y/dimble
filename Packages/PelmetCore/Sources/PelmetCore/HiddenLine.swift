// HiddenLine.swift
// The line between Hidden and Visible with Dimble's icon off (#229). The
// chevron is that line while it's on the bar. Without it live mode had
// nothing to end its covers at and never started, so a Live Activity's pill
// stayed parked under the assertion: an incoming call rang with no card to
// answer it from.
//
// The line is a Visible icon's left edge, and which icon it is can only be
// read while the Hidden icons are drawn. With them concealed a Visible icon
// left of them slides right, into their space, and reads as the leftmost
// one of the group beside the clock (a new app's icon is born there, and
// with the icon off nothing moves it). So the order is learned from each
// walk that has the Hidden icons on the bar, and kept across conceals.

import CoreGraphics

public struct HiddenLine: Equatable, Sendable {
    /// The Visible icons at the line and right of it, by the last walk that
    /// had the Hidden icons drawn. Empty until one did.
    public private(set) var past: Set<ItemID> = []

    public init() {}

    /// A walk with the Hidden icons on the bar: `hidden` are their frames,
    /// where they stand.
    public mutating func learn(visible: [ItemID: CGRect], hidden: [ItemID: CGRect]) {
        past = Self.past(visible: visible, hidden: hidden) { $0.minX > $1.minX }
    }

    /// Icons that left the bar: where they stood says nothing about where
    /// they come back.
    public mutating func forget(_ left: (ItemID) -> Bool) {
        past = past.filter { !left($0) }
    }

    /// The Visible icon whose left edge is the line, nil when none is drawn.
    /// - visible: the drawn Visible icons, where they stand now.
    /// - hidden: the Hidden icons' frames, drawn or the last one remembered.
    ///   Only read when no walk has shown the order yet.
    public func icon(visible: [ItemID: CGRect], hidden: [ItemID: CGRect]) -> CGRect? {
        var among = visible.filter { past.contains($0.key) }
        if among.isEmpty {
            // Remembered frames beside a concealed bar: a Hidden icon ends
            // where the line starts, so its right edge is what a Visible
            // icon that slid into its space stands left of.
            let right = Self.past(visible: visible, hidden: hidden) { $0.maxX > $1.minX + 2 }
            among = visible.filter { right.contains($0.key) }
        }
        return among.values.min { $0.minX < $1.minX }
    }

    /// Where a hover stops asking for the Hidden icons with Dimble's icon
    /// off: the leftmost Visible icon, or the line when Hidden icons stand
    /// between the two. Live mode has them on the bar under its cover, and a
    /// Visible icon left of them (Focus, just turned on) is under it too.
    /// - visible, hidden: left edges, as they stand now.
    public static func hoverEdge(line: @autoclosure () -> CGFloat?, visible: [CGFloat], hidden: [CGFloat]) -> CGFloat? {
        guard let first = visible.min() else { return nil }
        // The line is looked up only when it can matter: this runs per move.
        let past = hidden.filter { $0 > first }
        guard !past.isEmpty, let line = line(), past.contains(where: { $0 < line }) else { return first }
        return line
    }

    /// The Visible icon where a cover ending at its left edge gets the fewest
    /// icons wrong, and every Visible one right of it. Wrong is a Hidden icon
    /// right of the line, which shows, and a Visible one under the cover,
    /// where a click does nothing. Level, the line hides the Hidden icon.
    /// - A Visible icon left of every Hidden one (a new app's) is under the
    ///   cover wherever the line is: it counts for nothing.
    /// - Nor does a Hidden icon in the corner macOS keeps for itself, from
    ///   Control Center to the clock (Siri can stand there, #157): no cover
    ///   reaches it, with the chevron on the bar either.
    /// - isRight: whether a Hidden icon's frame stands right of a Visible one's.
    private static func past(visible: [ItemID: CGRect], hidden: [ItemID: CGRect],
                             isRight: (_ hidden: CGRect, _ icon: CGRect) -> Bool) -> Set<ItemID> {
        let corner = visible.merging(hidden) { $1 }.filter { MenuBarPolicy.isPinnedSystemItem($0.key) }
            .values.map(\.minX).min() ?? .infinity
        let concealed = hidden.values.filter { $0.minX < corner }
        let first = concealed.map(\.minX).min() ?? -.infinity
        var line: (x: CGFloat, wrong: Int)?
        var covered = 0
        for icon in visible.values.sorted(by: { $0.minX < $1.minX }) {
            let wrong = covered + concealed.count { isRight($0, icon) }
            if wrong <= line?.wrong ?? .max { line = (icon.minX, wrong) }
            if icon.minX > first { covered += 1 }
        }
        guard let line else { return [] }
        return Set(visible.filter { $0.value.minX >= line.x }.keys)
    }
}
