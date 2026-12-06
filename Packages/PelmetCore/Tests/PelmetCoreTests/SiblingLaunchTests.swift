// SiblingLaunchTests.swift
// A launch is a sibling only when another, older copy of the app runs.

import Foundation
import Testing
import PelmetCore

struct SiblingLaunchTests {
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// #190: after a restart Outlook's process started 2.6 s before its
    /// launch reached Dimble, and it was the only Outlook running.
    @Test func aSlowLaunchIsNotItsOwnSibling() {
        let outlook: SiblingLaunch.Instance = (pid: 1262, launchDate: start)
        #expect(!SiblingLaunch.olderInstanceRunning(launched: outlook, queuedAt: start.addingTimeInterval(2.6), instances: [outlook]))
    }

    /// #12: launchd starts a second Proton Drive next to the first.
    @Test func anOlderCopyMakesItASibling() {
        let first: SiblingLaunch.Instance = (pid: 900, launchDate: start)
        let second: SiblingLaunch.Instance = (pid: 1400, launchDate: start.addingTimeInterval(600))
        #expect(SiblingLaunch.olderInstanceRunning(launched: second, queuedAt: second.launchDate!.addingTimeInterval(0.2), instances: [first, second]))
    }

    /// A launch with no start date is measured from when it reached Dimble.
    @Test func noStartDateFallsBackToTheQueueTime() {
        let first: SiblingLaunch.Instance = (pid: 900, launchDate: start)
        let second: SiblingLaunch.Instance = (pid: 1400, launchDate: nil)
        let queuedAt = start.addingTimeInterval(600)
        #expect(SiblingLaunch.olderInstanceRunning(launched: second, queuedAt: queuedAt, instances: [first, second]))
        #expect(!SiblingLaunch.olderInstanceRunning(launched: second, queuedAt: queuedAt, instances: [second]))
    }

    /// A copy that says nothing of when it started is never the older one.
    @Test func anUndatedCopyIsNotOlder() {
        let launched: SiblingLaunch.Instance = (pid: 1400, launchDate: start)
        let other: SiblingLaunch.Instance = (pid: 900, launchDate: nil)
        #expect(!SiblingLaunch.olderInstanceRunning(launched: launched, queuedAt: start.addingTimeInterval(3), instances: [other, launched]))
    }
}
