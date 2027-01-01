import CoreGraphics
import PelmetCore
import Testing
@testable import Pelmet

/// The Notification Center shortcut clicks the clock, and a key that came up
/// during that click with ⌥ down turned Do Not Disturb on. The shortcut
/// waits for its keys, but not for ⌥.
struct ShortcutKeyReleaseTests {
    @Test func aModifierBesideOptionIsWaitedFor() {
        for other: CGEventFlags in [.maskCommand, .maskShift, .maskControl] {
            #expect(ClockClickRelay.keyHeldBesideOption(flags: [.maskAlternate, other], keyDown: false))
        }
    }

    @Test func theShortcutsKeyIsWaitedFor() {
        #expect(ClockClickRelay.keyHeldBesideOption(flags: .maskAlternate, keyDown: true))
    }

    @Test func optionAloneIsNot() {
        #expect(!ClockClickRelay.keyHeldBesideOption(flags: .maskAlternate, keyDown: false))
    }

    @Test func withoutOptionNothingIs() {
        #expect(!ClockClickRelay.keyHeldBesideOption(flags: [.maskCommand, .maskShift], keyDown: true))
    }

    /// `CGKeyCode(UInt32.max)` would crash.
    @Test func aShortcutTurnedOffHasNoKey() {
        #expect(ClockClickRelay.virtualKey(.off) == nil)
        #expect(ClockClickRelay.virtualKey(nil) == nil)
        #expect(ClockClickRelay.virtualKey(.notificationCenterDefault) == 0x2D)
    }
}
