import Foundation

/// Live mode staying away because macOS ran out of room for it (#211): it
/// lets the hidden icons and the pills back onto the bar, and on a notched
/// Mac with two pills up that put Dimble's own icon behind macOS's «. Under
/// the assertion no pill can be read, so the hold ends on what can: an
/// activity that ended, or the chevron standing further right, where an icon
/// left. Another activity starting only asks for more room.
public struct NoRoomHold: Equatable, Sendable {
    /// How many activities ran when there was no room (the watcher's count).
    public let count: Int
    /// The hold's end whatever the bar reads: a paused Now Playing drops its
    /// pill with no change in the count.
    public let until: Date
    /// The concealed bar's chevron where there was no room.
    public private(set) var chevronX: CGFloat?
    private let start: Date
    /// Since when it has stood further right.
    private var roomSince: Date?

    /// The bar slides for a moment after live mode leaves, then the capture
    /// indicator its pictures lit goes and gives its room back: the place to
    /// beat is the furthest right the chevron reads between the two.
    static let slide: TimeInterval = 3, settle: TimeInterval = 15
    /// Less than the narrowest icon (16pt): a drift, not an icon gone.
    static let moreRoom: CGFloat = 12
    /// How long it must stand there: an icon updating itself comes and goes.
    static let roomHeld: TimeInterval = 2

    /// `strike`: how many times in a row there was no room, from 1. Each
    /// waits twice as long, up to an hour.
    public init(count: Int, strike: Int, now: Date) {
        self.count = count
        until = now.addingTimeInterval(min(3600, 600 * pow(2, Double(max(1, strike) - 1))))
        start = now
    }

    /// Why live mode may try again, nil while it stays away. `chevronX`: nil
    /// while the bar is out or the chevron is on another display.
    public mutating func ends(count now: Int, chevronX x: CGFloat?, at date: Date) -> String? {
        if now < count { return "an activity ended" }
        if date >= until { return "it has been a while" }
        let since = date.timeIntervalSince(start)
        guard since >= Self.slide, let x else {
            roomSince = nil
            return nil
        }
        guard since >= Self.settle, let base = chevronX else {
            chevronX = max(chevronX ?? x, x)
            return nil
        }
        guard x >= base + Self.moreRoom else {
            roomSince = nil
            return nil
        }
        let held = roomSince ?? date
        roomSince = held
        return date.timeIntervalSince(held) >= Self.roomHeld ? "the bar has more room" : nil
    }
}
