// CollateralTrackerTests.swift
// Locks the observed "the bar killed it" rule (#30): an item Pelmet never
// asked to conceal, whose app is still running, gone from the bar for two
// sightings ≥4s apart within one conceal episode. A quit app, a revealed
// bar, and an empty bar are all excluded.

import Foundation
import Testing
import PelmetCore
import PelmetEngine
@testable import Pelmet

struct CollateralTrackerTests {
    let istat = ItemID(rawValue: "status:com.bjango.istatmenus.status::CPU").sectionKey
    let maccy = ItemID(rawValue: "status:org.p0deje.Maccy::Item-0").sectionKey
    let drive = "com.google.drivefs"
    let t0 = Date(timeIntervalSince1970: 1_000)

    /// Everything runs unless a test says otherwise.
    let allRunning: (String) -> Bool = { _ in true }

    @Test func confirmsAnAllowedItemThatLeftTheBarAndClearsWhenItReturns() {
        var tracker = CollateralTracker()
        // Both live: iStat is known to the tracker from here on.
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0)
        #expect(tracker.confirmed.isEmpty)
        // iStat gone, never concealed by Pelmet, app still up.
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(1))
        #expect(tracker.confirmed.isEmpty)
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(6))
        #expect(tracker.confirmed == [istat])
        // Back in the bar: nothing killed it after all.
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(9))
        #expect(tracker.confirmed.isEmpty)
    }

    @Test func pelmetsOwnConcealIsNotACasualty() {
        var tracker = CollateralTracker()
        let bundle = istat.bundleID ?? ""
        tracker.observe(live: [istat, maccy], concealing: [], running: allRunning, at: t0)
        // Now Pelmet conceals iStat itself — missing on purpose.
        tracker.observe(live: [maccy], concealing: [bundle], running: allRunning, at: t0.addingTimeInterval(1))
        tracker.observe(live: [maccy], concealing: [bundle], running: allRunning, at: t0.addingTimeInterval(20))
        #expect(tracker.confirmed.isEmpty)
    }

    @Test func aQuitAppIsNotACasualty() {
        var tracker = CollateralTracker()
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0)
        let istatBundle = istat.bundleID ?? ""
        let running: (String) -> Bool = { $0 != istatBundle }
        tracker.observe(live: [maccy], concealing: [drive], running: running, at: t0.addingTimeInterval(1))
        tracker.observe(live: [maccy], concealing: [drive], running: running, at: t0.addingTimeInterval(20))
        #expect(tracker.confirmed.isEmpty)
    }

    @Test func anEmptyBarIsTheAssertionNotAMassKilling() {
        var tracker = CollateralTracker()
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0)
        // Every protected item gone at once: a swap's AX latency, not a verdict.
        tracker.observe(live: [], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(1))
        tracker.observe(live: [], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(20))
        #expect(tracker.confirmed.isEmpty)
    }

    @Test func aRevealedBarTeachesNothingAndResetsTiming() {
        var tracker = CollateralTracker()
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0)
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(1))
        // Nothing concealed: no assertion is hiding anything, so nothing can
        // have been killed for being hidden — and the clock restarts.
        tracker.observe(live: [maccy], concealing: [], running: allRunning, at: t0.addingTimeInterval(2))
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(3))
        #expect(tracker.confirmed.isEmpty)
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(8))
        #expect(tracker.confirmed == [istat])
    }

    @Test func anItemNeverSeenLiveIsNeverACasualty() {
        var tracker = CollateralTracker()
        // iStat is never in `live`, so the tracker has no reason to expect it.
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0)
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(20))
        #expect(tracker.confirmed.isEmpty)
    }

    @Test func aTornDownAssertionForgetsFirstSightingsButKeepsVerdicts() {
        var tracker = CollateralTracker()
        tracker.observe(live: [istat, maccy], concealing: [drive], running: allRunning, at: t0)
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(1))
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(6))
        #expect(tracker.confirmed == [istat])
        tracker.assertionLost()
        #expect(tracker.confirmed == [istat])
        // A fresh episode needs its own two spaced sightings to re-confirm
        // anything new, but the standing verdict is untouched.
        tracker.observe(live: [maccy], concealing: [drive], running: allRunning, at: t0.addingTimeInterval(30))
        #expect(tracker.confirmed == [istat])
    }
}

struct CollateralRowsTests {
    /// The Settings line names whichever item keeps Apple's hidden, so every
    /// one of them needs a name there.
    @Test func everyReplicaIsNamed() {
        #expect(Set(ExtraKind.collateralRows.map(\.kind)) == ExtraKind.collateralReplicas)
    }
}

/// An icon the bar takes off whenever Dimble hides (`AppState.isDroppedWhenHiding`).
@MainActor
struct DroppedIconPlanTests {
    /// Live mode shows OpenClip Dev, run from ~/Applications, left of the
    /// Always Hidden icons; the editor has it between two Hidden ones. Apply
    /// reveals a bar without it: counted, Apply (1) never went (2026-12-24).
    @Test(arguments: [true, false]) func anIconMacOSDropsIsNoMove(remembered: Bool) {
        let appState = AppState()
        let clip = ItemID(rawValue: "bundle:com.example.clip"), away = ItemID(rawValue: "bundle:com.example.away")
        let one = ItemID(rawValue: "bundle:com.example.one"), two = ItemID(rawValue: "bundle:com.example.two")
        appState.settings.hideSystemExtras = true
        appState.settings.orderEdits = OrderEdits()
        appState.settings.sectionModel = SectionModel(
            assignments: [clip: .hidden, one: .hidden, two: .hidden, away: .alwaysHidden],
            order: [.hidden: [one, clip, two], .alwaysHidden: [away]]
        )
        let bar = EngineSnapshot(
            items: [(clip, 300), (away, 340), (one, 400), (two, 440)].map { id, x in
                ObservedItem(id: id, frame: CGRect(x: x, y: 0, width: 30, height: 24), appName: nil)
            },
            concealed: [], takenAt: .now
        )
        func moves() -> [ItemID] { ApplyPass.plan(for: appState, snapshot: bar, remembered: remembered).moves.map(\.item) }
        appState.droppedWhenHiding[clip.bundleID!] = false
        #expect(moves() == [clip])
        appState.droppedWhenHiding[clip.bundleID!] = true
        #expect(moves() == [])
        // Extras left alone: Apply's reveal holds nothing back, so it can move it.
        appState.settings.hideSystemExtras = false
        appState.settings.extraItems = []
        #expect(moves() == [clip])
    }

    /// X dropped after the icon macOS drops, and landed where the bar has it:
    /// no walk places that icon, and waiting for it kept a plain Apply lit.
    @Test(arguments: [true, false]) func anEditBesideAnIconMacOSDropsSettles(liveMode: Bool) {
        let appState = AppState()
        let clip = ItemID(rawValue: "bundle:com.example.clip"), x = ItemID(rawValue: "bundle:com.example.x")
        let one = ItemID(rawValue: "bundle:com.example.one"), two = ItemID(rawValue: "bundle:com.example.two")
        appState.settings.hideSystemExtras = true
        appState.settings.sectionModel = SectionModel(
            assignments: [clip: .hidden, one: .hidden, two: .hidden, x: .hidden], order: [.hidden: [one, clip, x, two]]
        )
        appState.settings.orderEdits = OrderEdits(
            order: [.hidden: [one, clip, x, two]], previousOrder: [.hidden: [one, x, clip, two]], dropped: [x]
        )
        appState.droppedWhenHiding[clip.bundleID!] = true
        let placed: [(ItemID, CGFloat)] = (liveMode ? [(clip, 300)] : []) + [(one, 400), (x, 440), (two, 480)]
        let bar = EngineSnapshot(
            items: placed.map { ObservedItem(id: $0.0, frame: CGRect(x: $0.1, y: 0, width: 30, height: 24), appName: nil) },
            concealed: liveMode ? [] : [clip], takenAt: .now
        )
        #expect(appState.settledSections(in: bar) == [.hidden])
    }

    /// Behind macOS's « in live mode, it is no icon Apply can bring out.
    @Test func anIconMacOSDropsIsNotLeftToApplyBehindTheOverflow() {
        let appState = AppState()
        let clip = ItemID(rawValue: "bundle:com.example.clip"), away = ItemID(rawValue: "bundle:com.example.away")
        let one = ItemID(rawValue: "bundle:com.example.one"), two = ItemID(rawValue: "bundle:com.example.two")
        appState.settings.hideSystemExtras = true
        appState.settings.sectionModel = SectionModel(
            assignments: [clip: .hidden, one: .hidden, two: .hidden, away: .alwaysHidden], order: [.hidden: [one, clip, two]]
        )
        let bar = EngineSnapshot(
            items: [(clip, 300), (one, 304), (away, 380), (two, 440)].map { id, x in
                ObservedItem(id: id, frame: CGRect(x: x, y: 0, width: 30, height: 24), appName: nil)
            },
            concealed: [], takenAt: .now
        )
        appState.droppedWhenHiding[clip.bundleID!] = false
        #expect(ApplyPass.hiddenBehindOverflow(bar, appState: appState) == [clip, one])
        appState.droppedWhenHiding[clip.bundleID!] = true
        #expect(ApplyPass.hiddenBehindOverflow(bar, appState: appState) == [one])
    }
}
