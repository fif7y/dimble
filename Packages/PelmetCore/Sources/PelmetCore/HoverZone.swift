// HoverZone.swift
// The stretch of the bar where a resting pointer asks for the Hidden icons:
// from the screen's middle to Dimble's icon (#21: the left half is where an
// app's menus are; #37: right of the icon is a place of its own). A full bar
// pushes the icon to the middle and past it, which left 7pt to hover and then
// none (#239): there the zone reaches further left, up to the menus.

import CoreGraphics

public enum HoverZone {
    /// The least of the bar the zone keeps left of its end.
    static let room: CGFloat = 300

    /// Where the zone starts, in the same x as `middle`.
    /// - end: where it stops, the right edge of Dimble's icon.
    /// - menusEnd: the right edge of the front app's menus, nil until read.
    public static func start(middle: CGFloat, end: CGFloat, menusEnd: CGFloat?) -> CGFloat {
        let start = min(middle, end - room)
        return min(middle, max(start, menusEnd ?? start))
    }
}
