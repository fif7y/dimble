import PelmetCore
import Testing
@testable import PelmetEngine

/// An icon that shows a number (BetterTouchTool's network speed) has it in
/// its name. Each new one read as an icon gone and another come, and the
/// recalculation that set off read the bar again and met the next (#236).
@Suite struct BarChangeTests {
    let clock = ItemID.status(bundle: PelmetBundle.agentID, title: "Clock")
    let up = ItemID.status(bundle: "com.hegenberg.BetterTouchTool", title: "↑ 0 KB/s")
    func down(_ speed: String) -> ItemID { .status(bundle: "com.hegenberg.BetterTouchTool", title: "↓ \(speed)") }

    @Test func aNameThatChangesIsNoNewIcon() {
        #expect(BarChange(from: [clock, up, down("8.4 KB/s")], to: [clock, up, down("358 KB/s")]) == .renamed)
    }

    @Test func theSameBarIsNoChange() {
        #expect(BarChange(from: [clock, up], to: [clock, up]) == .none)
    }

    @Test func anAppsIconThatCameOrWentIsAChange() {
        #expect(BarChange(from: [clock], to: [clock, up]) == .items)
        #expect(BarChange(from: [clock, up], to: [clock]) == .items)
    }

    @Test func anAppsSecondIconIsAChange() {
        #expect(BarChange(from: [clock, up], to: [clock, up, down("8.4 KB/s")]) == .items)
    }

    @Test func aSwapOfTwoAppsIsAChange() {
        let other = ItemID.status(bundle: "com.example.other", title: "Item-0")
        #expect(BarChange(from: [clock, up], to: [clock, other]) == .items)
    }

    /// The hiding is per process: a converge has to follow the move.
    @Test func anOwnItemThatMovedToAHelperIsAChange() throws {
        let helper = try #require(PelmetBundle.helperIDs.first)
        #expect(BarChange(
            from: [clock, .status(bundle: PelmetBundle.mainID, title: "Pelmet.Sep.1")],
            to: [clock, .status(bundle: helper, title: "Pelmet.Sep.1")]
        ) == .items)
    }

    /// macOS's extras share one app: each name is its own icon.
    @Test func oneOfMacOSsExtrasForAnotherIsAChange() {
        let battery = ItemID.status(bundle: PelmetBundle.agentID, title: "Battery")
        #expect(BarChange(from: [up, clock], to: [up, battery]) == .items)
    }
}
