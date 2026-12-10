import AppKit
import PelmetCore
import PelmetEngine
import Testing
@testable import Pelmet

@MainActor
struct TransitionCancellationTests {
    @Test func cancelledPrecaptureDoesNotSpinUntilTheQuietDeadline() async {
        let appState = AppState()
        let clock = ContinuousClock()
        let task = Task { @MainActor in
            let start = clock.now
            await appState.waitUntilQuiesced(interval: .infinity, deadline: 2, poll: .milliseconds(30))
            return start.duration(to: clock.now)
        }
        task.cancel()
        #expect(await task.value < .seconds(1))
    }

    @Test func cancellationInterruptsAQuietPollAlreadyAsleep() async {
        let appState = AppState()
        let clock = ContinuousClock()
        let task = Task { @MainActor in
            await appState.waitUntilQuiesced(interval: .infinity, deadline: 2, poll: .seconds(1))
        }
        try? await Task.sleep(for: .milliseconds(50))
        let start = clock.now
        task.cancel()
        await task.value
        #expect(start.duration(to: clock.now) < .seconds(1))
    }

    @Test func anUncancelledQuietWaitStillHonorsItsDeadline() async {
        let appState = AppState()
        let clock = ContinuousClock()
        let start = clock.now
        await appState.waitUntilQuiesced(interval: .infinity, deadline: 0.05, poll: .milliseconds(10))
        #expect(start.duration(to: clock.now) >= .milliseconds(50))
    }

    @Test func aConcealedItemIsNotClickedAtTheFrameItHadBeforeItWent() {
        let item = ObservedItem(id: .status(bundle: "example.app", title: "Item-0"),
                                frame: CGRect(x: 200, y: 0, width: 30, height: 24), appName: nil)
        let key = item.id.sectionKey
        let hiding = EngineSnapshot(items: [item], concealed: [key], takenAt: Date(), itemsAtRest: false)
        let shownAlone = EngineSnapshot(items: [item], concealed: [], takenAt: Date(), shownAlone: [key])
        #expect(ItemPress.onBar(key, in: hiding) == nil)
        // macOS won't hide it: still drawn, so still clicked where it sits.
        #expect(ItemPress.onBar(key, in: hiding, drawn: { $0 == key }) == item)
        #expect(ItemPress.onBar(key, in: shownAlone) == item)
    }

    @Test func aWaitingPressEndsThePictureWaitOnItsNextPoll() async {
        let appState = AppState()
        var polls = 0
        let start = ContinuousClock.now
        await appState.waitUntilQuiesced(interval: .infinity, deadline: 2, poll: .milliseconds(10)) {
            polls += 1
            return polls == 2
        }
        #expect(polls == 2)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func aQuietEngineDoesNotWaitForTheDeadline() async {
        let appState = AppState()
        let clock = ContinuousClock()
        let start = clock.now
        await appState.waitUntilQuiesced(interval: 0, deadline: 2, poll: .seconds(1))
        #expect(start.duration(to: clock.now) < .seconds(1))
    }

    @Test func cancelledCaptureDoesNotWaitForAMenuOrRequestScreenAccess() async {
        let previous = ConcealGhostOverlay.menuClosedAt
        defer { ConcealGhostOverlay.menuClosedAt = previous }
        ConcealGhostOverlay.menuClosedAt = Date()
        let task = Task { @MainActor in
            await ConcealGhostOverlay.snapshotSet(of: CGRect(x: 0, y: 0, width: 100, height: 24))
        }
        task.cancel()
        #expect(await task.value.isEmpty)
    }
}
