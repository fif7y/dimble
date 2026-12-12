import CoreGraphics

/// Menu/popover window checks in global CG coordinates.
public enum BarPopover {
    private static let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    private static let maximumWidth: CGFloat = 900
    private static let maximumHeight: CGFloat = 1200
    private static let arrowOverlap: CGFloat = 12

    public static func containsPointer(
        _ pointer: CGPoint, window: CGRect, layer: Int, alpha: CGFloat, bar: CGRect
    ) -> Bool {
        // An arrow can overlap the bar's bottom. Keep a margin from screen-top
        // hosts (Control Center) and notch surfaces, even if the bar is hidden.
        let minimumTop = bar.minY + max(1, bar.height - arrowOverlap)
        return layer >= 24 && layer <= 102 && alpha > 0.05
            && window.width > 4 && window.width < maximumWidth
            && window.height > 4 && window.height < maximumHeight
            && window.minY >= minimumTop
            && window.contains(pointer)
    }

    /// An open menu holds conceal even when the pointer is elsewhere.
    public static func blocksConceal(
        window: CGRect, layer: Int, alpha: CGFloat, bars: [CGRect]
    ) -> Bool {
        guard alpha > 0.01, window.width > 20, window.height > 12 else { return false }
        if layer == menuLevel { return true }
        guard layer == statusLevel, window.width < maximumWidth, window.height < maximumHeight else { return false }
        // A closing popover still holds after the pointer leaves; resident
        // screen-top hosts and detached panels must not pin the bar open.
        return bars.contains { bar in
            let minimumTop = bar.minY + max(1, bar.height - arrowOverlap)
            return bar.width > 0 && bar.height > 0
                && window.minY >= minimumTop && window.minY <= bar.maxY + arrowOverlap
                && window.midX >= bar.minX && window.midX < bar.maxX
        }
    }
}
