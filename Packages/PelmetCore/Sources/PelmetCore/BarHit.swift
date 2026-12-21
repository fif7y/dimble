// BarHit.swift
// What a click on the menu bar landed on, read from the window server's AX
// hit test (MenuBarBandMonitor.isEmptyMenuBarArea): the bar's empty space,
// which hides or reveals, or something drawn there, which owns the click.

import CoreGraphics

public enum BarHit {
    /// Roles that are something to click, never empty bar.
    public static let itemRoles: Set<String> = ["AXMenuBarItem", "AXButton", "AXMenuButton", "AXImage"]

    /// Whether the hit element is the bar's empty space.
    /// - role: the hit element's AX role.
    /// - ownerIsAgent: MenuBarAgent owns it.
    /// - onPill: a Live Activity pill's column holds the point (`pillHolds`).
    public static func isEmpty(role: String, ownerIsAgent: Bool, onPill: Bool) -> Bool {
        // A Live Activity pill (27.3) is drawn by MenuBarAgent, and the hit
        // test over it answers the agent's bar-wide AXWindow: read as empty
        // bar, a click on the pill hid the section under the card it opened,
        // and the card went with its pill (#226).
        if onPill { return false }
        // The frontmost app's bare AXMenuBar element is the backdrop that
        // spans the whole bar — hitting it (not an AXMenuBarItem title) means
        // empty space. The agent's own window/group backdrop counts too.
        return !itemRoles.contains(role)
            && (role == "AXMenuBar" || ownerIsAgent || role == "AXWindow" || role == "AXGroup")
    }

    /// How far above and below a pill's frame its column still holds a
    /// click. The agent's window answers over the pill from the bar's top:
    /// y=3 for a pill whose frame starts at 7 (measured 2026-12-21).
    public static let pillColumnSlack: CGFloat = 8

    /// Whether one of `pills` (CG global frames, top-left origin, as the AX
    /// hit test's point) holds `point`: its own x range, from a little above
    /// its top to a little below its bottom, so a pill on a display stacked
    /// above or below never holds the click.
    public static func pillHolds(_ point: CGPoint, pills: [CGRect]) -> Bool {
        pills.contains { $0.width > 0 && $0.insetBy(dx: 0, dy: -pillColumnSlack).contains(point) }
    }
}
