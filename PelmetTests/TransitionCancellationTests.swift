import AppKit
import PelmetCore
import PelmetEngine
import Testing
@testable import Pelmet

@MainActor
struct TransitionCancellationTests {
    @Test func aMovingBarNeedsOneNativeButtonUnderThePointOnTheChosenDisplay() {
        let display = CGRect(x: -800, y: -150, width: 800, height: 600)
        let button = CGRect(x: -240, y: -148, width: 24, height: 24)
        let otherDisplay = CGRect(x: 100, y: 2, width: 24, height: 24)
        let point = CGPoint(x: button.midX, y: button.midY)
        func match(_ frames: [CGRect], duringReveal: Bool = true) -> CGRect? {
            ItemPress.matchingNativeButton(in: frames, at: point, on: display, duringReveal: duringReveal) { $0 }
        }
        #expect(match([otherDisplay, button]) == button)
        #expect(match([button, button.offsetBy(dx: 2, dy: 0)]) == nil)
        #expect(match([otherDisplay], duringReveal: false) == nil)
        // 单按钮的系统占位图标可能与真实按钮错开，这个后备规则只用于已经稳定的菜单栏。
        let offsetButton = button.offsetBy(dx: 50, dy: 0)
        #expect(match([offsetButton]) == nil)
        #expect(match([offsetButton], duringReveal: false) == offsetButton)
        #expect(match([offsetButton, otherDisplay], duringReveal: false) == nil)
    }

    @Test func aConcealingItemCannotBeClickedAtItsOldFrame() {
        let item = ObservedItem(id: .status(bundle: "example.app", title: "Item-0"),
                                frame: CGRect(x: 200, y: 0, width: 30, height: 24), appName: nil)
        let key = item.id.sectionKey
        let hiding = EngineSnapshot(items: [item], concealed: [key], takenAt: Date(), itemsAtRest: false)
        let revealed = EngineSnapshot(items: [item], concealed: [], takenAt: Date(), shownAlone: [key])
        #expect(ItemPress.onBar(key, in: hiding) == nil)
        #expect(ItemPress.onBar(key, in: revealed) == item)
    }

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
