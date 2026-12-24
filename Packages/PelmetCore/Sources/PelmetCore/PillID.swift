// A Live Activity pill in MenuBarAgent's tree, told by its AX identifier.

/// Reading the bar stops at a pill unless it is after the pill itself: what
/// is inside takes the agent 28 ms a question while the activity moves, up to
/// a second, against 2 ms for anything else on the bar. A bar read that
/// opened the pills of three displays took 5 s (measured 2026-12-24).
public enum PillID {
    /// An app's activity: `live-activity-pill-<bundle>`.
    public static let activity = "live-activity-pill-"
    /// macOS's own camera and mic pill, from 27.3: `av-module-pill-<uuid>`.
    public static let module = "av-module-pill-"

    public static func isPill(_ identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier.hasPrefix(activity) || identifier.hasPrefix(module)
    }
}
