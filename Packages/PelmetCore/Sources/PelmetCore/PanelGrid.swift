// PanelGrid.swift
// Where the tiles of one panel section go: rows, frames, the size it needs and
// which tile an arrow key lands on (docs/PANEL-PLAN.md §2). Pure geometry, so
// the view draws what this says and the keyboard follows the same rows. Frames
// are relative to the content's top-left, y down, padding not included.

import CoreGraphics
import Foundation

/// Sizes and gaps in points, from the design mock (panel.src.html `cfg()`):
/// the numbers the panel was designed with, in one place.
public struct PanelMetrics: Equatable, Sendable {
    /// One grid cell. With names it is taller than the well to fit the label.
    public var tileSize: CGSize
    /// The filled rounded square the icon sits on, centered at the top of
    /// the cell. In the row layout it fills the cell.
    public var wellSize: CGSize
    public var columnGap: CGFloat
    public var rowGap: CGFloat
    /// Between the content and the panel's edge.
    public var padding: CGFloat
    public var labelGap: CGFloat
    public var labelHeight: CGFloat
    /// What a separator that starts a new row adds between two groups, on top
    /// of the row gap either side (a 4pt row in the mock's grid).
    public var groupGap: CGFloat
    /// A separator in the row layout: a thin divider between icons.
    public var dividerWidth: CGFloat

    public static let compact = PanelMetrics(
        tileSize: CGSize(width: 44, height: 44), wellSize: CGSize(width: 44, height: 44),
        columnGap: 6, rowGap: 6, padding: 10, labelGap: 0, labelHeight: 0,
        groupGap: 4, dividerWidth: 0)

    public static let named = PanelMetrics(
        tileSize: CGSize(width: 68, height: 63), wellSize: CGSize(width: 44, height: 44),
        columnGap: 2, rowGap: 8, padding: 10, labelGap: 5, labelHeight: 13,
        groupGap: 4, dividerWidth: 0)

    public static let row = PanelMetrics(
        tileSize: CGSize(width: 34, height: 28), wellSize: CGSize(width: 34, height: 28),
        columnGap: 0, rowGap: 2, padding: 5, labelGap: 0, labelHeight: 0,
        groupGap: 0, dividerWidth: 13)

    /// What a picture's room is smaller than its well by, across: 3pt a side.
    public static let pictureMargin: CGFloat = 6

    /// The tallest a picture draws, in points, the pixel its cut keeps round
    /// it included: most apps draw bar icons up to 17pt tall, and Defender's
    /// 20 stood out next to them (#231). At 17 the usual ones lost pixels too.
    public static let tallestPicture: CGFloat = 18

    /// What a picture may fill of a `well`. Only the drawn picture is held to
    /// `tallestPicture`: a tile keeps the width of its picture at bar size
    /// (`rowTileWidth`). Not on a 1x display, where a 20px icon drawn at 18
    /// smears its strokes (#81).
    public static func pictureRoom(in well: CGSize, displayScale: CGFloat) -> CGSize {
        let height = well.height - pictureMargin
        return CGSize(width: well.width - pictureMargin, height: displayScale >= 2 ? min(height, tallestPicture) : height)
    }

    /// The row layout's tile for a picture `width` points wide at bar size
    /// (nil: no picture, an app icon's stand-in): wide enough to draw it as
    /// it is, in whole points, never narrower than the standard tile and never
    /// wider than twice it, so one runaway text item can't eat the row (#102).
    public func rowTileWidth(forPicture width: CGFloat?) -> CGFloat {
        guard let width, width.isFinite else { return tileSize.width }
        return min(max((width + Self.pictureMargin).rounded(.up), tileSize.width), 2 * tileSize.width)
    }

    public static func standard(layout: PanelGrid.Layout, showsNames: Bool) -> PanelMetrics {
        switch layout {
        case .row: .row
        case .panel: showsNames ? .named : .compact
        }
    }
}

public struct PanelGrid: Equatable, Sendable {
    public enum Layout: Sendable {
        /// Rows of tiles under the chevron.
        case panel
        /// The same tiles in one row, no names; more rows only when one
        /// would be wider than the display.
        case row
    }

    public enum Direction: Sendable {
        case left, right, up, down
    }

    public struct Placement: Equatable, Sendable {
        public let tile: PanelTile
        public let row: Int
        public let column: Int
        public let frame: CGRect
    }

    public let layout: Layout
    /// Names are a panel option; the row never has them.
    public let showsNames: Bool
    public let metrics: PanelMetrics
    /// Columns the grid is wide, at most the setting and no wider than the
    /// widest group needs.
    public let columnCount: Int
    /// Never empty rows: a break only separates groups.
    public let rows: [[Placement]]
    /// The row layout's separators, between two icons. Empty in the panel
    /// layout, where a separator is the gap between two rows.
    public let dividers: [CGRect]
    /// Zero when there are no tiles.
    public let contentSize: CGSize

    private let positions: [PanelTile: Placement]

    /// - Parameters:
    ///   - columns: the most columns a row may have; nil is Auto, 5. The row
    ///     layout ignores it.
    ///   - minimumColumns: for sections stacked in one panel, which share a
    ///     width: the widest of their `neededColumns`.
    ///   - maxWidth: the row layout wraps past it, into rows of about the
    ///     same length; the panel layout ignores it.
    ///   - pictureWidths: the row layout's tiles are as wide as their
    ///     picture at bar size, in points (`PanelMetrics.rowTileWidth`); a tile
    ///     with no entry is the standard width. The panel layout ignores it.
    public init(
        tiles: [PanelTile],
        columns: Int?,
        layout: Layout,
        showsNames: Bool,
        minimumColumns: Int = 1,
        maxWidth: CGFloat? = nil,
        pictureWidths: [PanelTile: CGFloat] = [:],
        metrics: PanelMetrics? = nil
    ) {
        let names = layout == .panel && showsNames
        let metrics = metrics ?? .standard(layout: layout, showsNames: names)
        self.layout = layout
        self.showsNames = names
        self.metrics = metrics

        var rows: [[Placement]] = []
        var dividers: [CGRect] = []
        let size: CGSize
        switch layout {
        case .panel:
            let groups = Self.groups(of: tiles)
            let count = Self.columnCount(maximum: columns, tiles: tiles, minimum: minimumColumns)
            var y: CGFloat = 0
            for group in groups {
                for start in stride(from: 0, to: group.count, by: count) {
                    if !rows.isEmpty {
                        y += metrics.tileSize.height + metrics.rowGap
                        if start == 0 { y += metrics.groupGap + metrics.rowGap }
                    }
                    let r = rows.count
                    rows.append(group[start..<min(start + count, group.count)].enumerated().map { c, tile in
                        Placement(
                            tile: tile, row: r, column: c,
                            frame: CGRect(
                                x: CGFloat(c) * (metrics.tileSize.width + metrics.columnGap), y: y,
                                width: metrics.tileSize.width, height: metrics.tileSize.height))
                    })
                }
            }
            self.columnCount = groups.isEmpty ? 0 : count
            let width = CGFloat(count) * metrics.tileSize.width + CGFloat(count - 1) * metrics.columnGap
            size = rows.isEmpty ? .zero : CGSize(
                width: width, height: y + metrics.tileSize.height)
        case .row:
            // Each tile is as wide as its picture (#102), so a row is a sum
            // of widths, not a count of tiles.
            func tileWidth(of tile: PanelTile) -> CGFloat { metrics.rowTileWidth(forPicture: pictureWidths[tile]) }
            // Too wide for `maxWidth`: as many rows as it takes, the tiles
            // shared out evenly (the first rows one longer), never a full
            // row over a stub.
            let icons = tiles.filter { $0 != .rowBreak }
            var lines = 1
            if let maxWidth {
                // As many as a plain fill needs, dividers aside: the guard
                // below breaks a row they push past the edge.
                var used: CGFloat = 0
                var count = 0
                for tile in icons {
                    let wide = tileWidth(of: tile)
                    if count > 0, used + wide > maxWidth {
                        lines += 1
                        used = 0
                        count = 0
                    }
                    used += wide + metrics.columnGap
                    count += 1
                }
            }
            // What is left shared by the rows left, so a row that broke early
            // for want of width (a wide tile, a divider) doesn't leave a stub
            // at the end; with every row on its share this is the even split.
            var placed = 0
            func length() -> Int {
                let rowsLeft = max(1, lines - rows.count)
                return (icons.count - placed + rowsLeft - 1) / rowsLeft
            }
            var x: CGFloat = 0
            var y: CGFloat = 0
            var width: CGFloat = 0
            var line: [Placement] = []
            var pendingBreak = false
            for tile in tiles {
                if tile == .rowBreak {
                    // Leading and doubled dividers go; a trailing one is
                    // never reached because it waits for a tile after it.
                    pendingBreak = !line.isEmpty
                    continue
                }
                let wide = tileWidth(of: tile)
                let divider = pendingBreak ? metrics.dividerWidth : 0
                if !line.isEmpty, line.count >= length()
                    || maxWidth.map({ x + divider + wide > $0 }) == true {
                    // A new row starts the group: its divider goes.
                    rows.append(line)
                    placed += line.count
                    line = []
                    x = 0
                    y += metrics.tileSize.height + metrics.rowGap
                    pendingBreak = false
                }
                if pendingBreak {
                    dividers.append(CGRect(x: x, y: y, width: metrics.dividerWidth, height: metrics.tileSize.height))
                    x += metrics.dividerWidth
                    pendingBreak = false
                }
                line.append(Placement(
                    tile: tile, row: rows.count, column: line.count,
                    frame: CGRect(x: x, y: y, width: wide, height: metrics.tileSize.height)))
                x += wide + metrics.columnGap
                width = max(width, x - metrics.columnGap)
            }
            if !line.isEmpty { rows.append(line) }
            self.columnCount = rows.map(\.count).max() ?? 0
            size = rows.isEmpty ? .zero : CGSize(width: width, height: y + metrics.tileSize.height)
        }
        self.rows = rows
        self.dividers = dividers
        self.contentSize = size
        self.positions = Dictionary(
            rows.joined().map { ($0.tile, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The content plus the panel's padding on every side.
    public var panelSize: CGSize {
        guard contentSize != .zero else { return .zero }
        return CGSize(
            width: contentSize.width + 2 * metrics.padding,
            height: contentSize.height + 2 * metrics.padding)
    }

    public func placement(of tile: PanelTile) -> Placement? { positions[tile] }
    public func frame(of tile: PanelTile) -> CGRect? { positions[tile]?.frame }

    /// The width of `tile`'s cell: the metrics' everywhere but the row, where
    /// it follows the picture (#102).
    public func tileWidth(of tile: PanelTile) -> CGFloat {
        frame(of: tile)?.width ?? metrics.tileSize.width
    }

    /// The well a cell `tileWidth` wide has: in the row it fills the cell, so
    /// it grows with it; elsewhere it is the metrics' (#102).
    public func wellSize(tileWidth: CGFloat?) -> CGSize {
        guard layout == .row, let tileWidth else { return metrics.wellSize }
        return CGSize(width: tileWidth, height: metrics.wellSize.height)
    }

    /// Where the keyboard starts.
    public var firstTile: PanelTile? { rows.first?.first?.tile }

    /// The tile an arrow key moves to; nil at an edge, where the caller may
    /// carry on into another section or the search field. Left and right
    /// run along the rows and wrap from one row's end to the next row's
    /// start. Up and down keep the column, landing on the last tile of a
    /// shorter row; in the row layout, where the tiles differ in width, the
    /// tile nearest across (#102).
    public func neighbour(of tile: PanelTile, toward direction: Direction) -> PanelTile? {
        guard let here = positions[tile] else { return nil }
        let r = here.row, c = here.column
        switch direction {
        case .right:
            if c + 1 < rows[r].count { return rows[r][c + 1].tile }
            return r + 1 < rows.count ? rows[r + 1][0].tile : nil
        case .left:
            if c > 0 { return rows[r][c - 1].tile }
            return r > 0 ? rows[r - 1][rows[r - 1].count - 1].tile : nil
        case .down:
            guard r + 1 < rows.count else { return nil }
            return landing(in: rows[r + 1], from: here)
        case .up:
            guard r > 0 else { return nil }
            return landing(in: rows[r - 1], from: here)
        }
    }

    /// The tile an up or down arrow lands on in `line`, from `here`: the same
    /// column, or the last tile of a shorter line. The row layout's columns
    /// don't line up, so it takes the tile whose middle is nearest (the first
    /// of two equally near).
    private func landing(in line: [Placement], from here: Placement) -> PanelTile {
        guard layout == .row else { return line[min(here.column, line.count - 1)].tile }
        let x = here.frame.midX
        return line.min { abs($0.frame.midX - x) < abs($1.frame.midX - x) }?.tile ?? line[0].tile
    }

    // MARK: - Columns

    /// Columns the panel layout gives these tiles: no wider than the widest
    /// group, at most `maximum` (nil is Auto, 5), at least `minimum`.
    public static func neededColumns(of tiles: [PanelTile], maximum: Int?) -> Int {
        columnCount(maximum: maximum, tiles: tiles, minimum: 1)
    }

    private static func columnCount(maximum: Int?, tiles: [PanelTile], minimum: Int) -> Int {
        let most = max(1, maximum ?? PanelOptions.autoColumns)
        let widest = groups(of: tiles).map(\.count).max() ?? 0
        return min(most, max(widest, minimum, 1))
    }

    /// The tiles between breaks; a break never makes an empty group.
    private static func groups(of tiles: [PanelTile]) -> [[PanelTile]] {
        tiles.split(separator: .rowBreak, omittingEmptySubsequences: true).map(Array.init)
    }
}
