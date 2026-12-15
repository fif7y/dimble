// AccessPane.swift
// Which list in Privacy & Security holds Dimble's Accessibility grant.
//
// The grant is the same on every macOS 27 (the same AX trust, the same
// `Privacy_Accessibility` link). 27.3 moved where it is given: the list is
// called System & App Protection Override, the one still called
// Accessibility only takes screen readers and voice control tools, and an
// app that asks gets no dialog and no row. It waits in the list's + menu,
// under Recently Requested (26C60, measured 2026-12-15, issue #208).
//
// A version number, where `OSTraits` refuses one: no observation tells the
// two apart before the user has to read the name.

import Foundation

public enum AccessPane: String, Sendable {
    /// Up to 27.2: asking adds Dimble's row, off.
    case accessibility
    /// From 27.3: Dimble is added by hand, with the + button.
    case protectionOverride

    public static func on(_ macOS: OperatingSystemVersion) -> AccessPane {
        (macOS.majorVersion, macOS.minorVersion) >= (27, 3) ? .protectionOverride : .accessibility
    }
}
