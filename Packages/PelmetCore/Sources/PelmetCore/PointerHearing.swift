// PointerHearing.swift
// Whether the pointer tap hears the pointer at all.

import CoreGraphics

/// macOS 27.3 can trust Dimble with Accessibility and still give its pointer
/// tap nothing but the moves made while Dimble is the front app: the tap
/// comes up, no call fails, and hover works in Settings and nowhere else
/// (#213). What gives it away is a click: the pointer got there by moving,
/// and the tap heard none of it. Two in a row, since a warped pointer or the
/// end of a drag leaves one such click behind on a tap that hears fine.
public struct PointerHearing {
    /// A tap runs on its own thread: the last few points of a fast move can
    /// still be on their way.
    static let slack: CGFloat = 30
    static let missesToGiveUp = 2
    private var misses = 0

    public init() {}

    /// Asked at each click. `heard` is where the tap last heard the pointer,
    /// `pointer` where it is. True once the tap has shown it is deaf.
    public mutating func isDeaf(heard: CGPoint, pointer: CGPoint) -> Bool {
        let near = hypot(heard.x - pointer.x, heard.y - pointer.y) <= Self.slack
        misses = near ? 0 : misses + 1
        return misses >= Self.missesToGiveUp
    }
}
