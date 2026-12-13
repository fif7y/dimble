import CoreGraphics

/// Whether a window on screen is a menu or a status item's popover the user
/// has open, read from the window list (global CG coordinates, top-left
/// origin). Concealing under one orphans it: macOS takes its icon off the
/// bar, the app never hears it close, and the button stays highlighted.
public enum BarPopover {
    private static let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    /// Menu-sized, not a screen-covering overlay.
    private static let maximumWidth: CGFloat = 900
    /// The height cap where the display's isn't known, or is shorter. A
    /// popover can be as tall as its display less the bar: Weather's is a
    /// layer-25 window 1131pt tall on a 1169pt display (2026-09-21), over a
    /// fixed 1200 on anything taller than ~1240pt.
    private static let maximumHeight: CGFloat = 1200
    /// How far a popover's arrow can reach up into the bar: CustomVPN's top
    /// sits at y=28 under a 33pt bar (#206).
    private static let arrowOverlap: CGFloat = 12

    /// The pointer is over a menu or popover hanging from `bar`, the bar of
    /// the pointer's display. Any level from the bar's own (24) to the pop-up
    /// menus' (101): status-item popovers and menus live there, floating
    /// panels (3) and the Dock (20) don't. A window whose top sits higher
    /// than the bar's bottom `arrowOverlap` is a host, not something the user
    /// opened (Control Center's at y=0, Sconce's at y=-40), even with the bar
    /// hidden.
    public static func containsPointer(
        _ pointer: CGPoint, window: CGRect, layer: Int, alpha: CGFloat, bar: CGRect, displayHeight: CGFloat = 0
    ) -> Bool {
        let minimumTop = bar.minY + max(1, bar.height - arrowOverlap)
        return layer >= 24 && layer <= 102 && alpha > 0.05
            && window.width > 4 && window.width < maximumWidth
            && window.height > 4 && window.height < max(maximumHeight, displayHeight)
            && window.minY >= minimumTop
            && window.contains(pointer)
    }

    /// An open menu or popover holds a conceal wherever the pointer is: a
    /// pop-up-menu-level window anywhere, or a status-level one hanging from
    /// one of `bars`, its top in the bar's bottom `arrowOverlap` or up to as
    /// far under it, its middle across that bar. A closing popover holds
    /// until it's invisible; resident screen-top hosts and detached panels
    /// don't pin the bar open. `displayHeight`: the tallest display's.
    public static func blocksConceal(
        window: CGRect, layer: Int, alpha: CGFloat, bars: [CGRect], displayHeight: CGFloat = 0
    ) -> Bool {
        guard alpha > 0.01, window.width > 20, window.height > 12 else { return false }
        if layer == menuLevel { return true }
        guard layer == statusLevel, window.width < maximumWidth,
              window.height < max(maximumHeight, displayHeight) else { return false }
        return bars.contains { bar in
            let minimumTop = bar.minY + max(1, bar.height - arrowOverlap)
            return bar.width > 0 && bar.height > 0
                && window.minY >= minimumTop && window.minY <= bar.maxY + arrowOverlap
                && window.midX >= bar.minX && window.midX < bar.maxX
        }
    }
}
