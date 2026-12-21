// BarHitTests.swift
// Empty bar or something drawn there, from the AX hit test's answer.

import CoreGraphics
import Testing
import PelmetCore

struct BarHitTests {
    // #226: on 27.3 a Live Activity pill is drawn by MenuBarAgent, and the hit
    // test over it answers AXWindow/AXDialog com.apple.MenuBarAgent with a
    // frame the whole bar wide (measured 2026-12-21 on Gab's 1800pt built-in:
    // pill 1137,7 49x24, window 0,0 1800x39). Read as empty bar, a click on
    // the pill hid the section 0.5 s later and its card went with it.
    @Test func aClickOnALiveActivityPillIsNotEmptyBar() {
        #expect(!BarHit.isEmpty(role: "AXWindow", ownerIsAgent: true, onPill: true))
    }

    // The same answer away from any pill keeps its meaning: 18 such hits
    // revealed a hidden bar in reporters' logs, some on a second display.
    @Test func aMenuBarAgentWindowWithNoPillStaysEmpty() {
        #expect(BarHit.isEmpty(role: "AXWindow", ownerIsAgent: true, onPill: false))
        #expect(BarHit.isEmpty(role: "AXGroup", ownerIsAgent: true, onPill: false))
    }

    @Test func theAppsBackdropIsEmptyAndItemsAreNot() {
        #expect(BarHit.isEmpty(role: "AXMenuBar", ownerIsAgent: false, onPill: false))
        #expect(!BarHit.isEmpty(role: "AXMenuBarItem", ownerIsAgent: false, onPill: false))
        #expect(!BarHit.isEmpty(role: "AXMenuBarItem", ownerIsAgent: true, onPill: false))
        #expect(!BarHit.isEmpty(role: "AXButton", ownerIsAgent: false, onPill: false))
        #expect(!BarHit.isEmpty(role: "AXStaticText", ownerIsAgent: false, onPill: false))
    }

    // Measured: the window answers across the pill's whole column, at y=3
    // (above the pill's own top at 7) as at its middle; the bare bar answers
    // from x=1188 on.
    @Test func aPillHoldsItsColumnFromTheBarsTop() {
        let pill = CGRect(x: 1137, y: 7, width: 49, height: 24)
        #expect(BarHit.pillHolds(CGPoint(x: 1161, y: 19), pills: [pill]))
        #expect(BarHit.pillHolds(CGPoint(x: 1161, y: 3), pills: [pill]))
        #expect(BarHit.pillHolds(CGPoint(x: 1137, y: 19), pills: [pill]))
        #expect(!BarHit.pillHolds(CGPoint(x: 1188, y: 19), pills: [pill]))
        #expect(!BarHit.pillHolds(CGPoint(x: 1100, y: 19), pills: [pill]))
        #expect(!BarHit.pillHolds(CGPoint(x: 1161, y: 19), pills: []))
    }

    // Displays stacked one above the other share x: a pill on the upper
    // display's bar doesn't hold a click on the lower one's.
    @Test func aPillOnAnotherDisplaysBarDoesNotHoldTheClick() {
        let upper = CGRect(x: 1137, y: -1050, width: 49, height: 24)
        #expect(!BarHit.pillHolds(CGPoint(x: 1161, y: 19), pills: [upper]))
    }
}
