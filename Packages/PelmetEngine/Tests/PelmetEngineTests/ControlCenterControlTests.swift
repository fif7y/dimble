import Testing
@testable import PelmetEngine

/// Which leaves the walk reads as Control Center controls
/// (`ItemEnumerator.isControl`): the agent's own button or checkbox with a
/// `:`-led id, as Stage Manager and the Shortcuts collection read on 27.3
/// (live walk, 2026-12-04).
@Suite struct ControlCenterControlTests {
    @Test func stageManagerAndShortcutsReadAsControls() {
        #expect(ItemEnumerator.isControl(
            role: "AXCheckBox",
            identifier: ":com.apple.WindowManager:com.apple.WindowManager.controls:com.apple.windowmanager.stagemanager",
            ownedByAgent: true))
        #expect(ItemEnumerator.isControl(
            role: "AXButton",
            identifier: ":com.apple.shortcuts:com.apple.shortcuts.ShortcutsWidget:ShortcutsCollectionControl:269AC7B9",
            ownedByAgent: true))
    }

    /// An app's own status button is an `AXButton` too, but not the agent's;
    /// the system items are `AXMenuBarItem`s with a plain id.
    @Test func appButtonsAndSystemItemsAreNotControls() {
        #expect(!ItemEnumerator.isControl(role: "AXButton", identifier: ":looks:like:one", ownedByAgent: false))
        #expect(!ItemEnumerator.isControl(role: "AXMenuBarItem", identifier: "com.apple.menuextra.clock", ownedByAgent: true))
        #expect(!ItemEnumerator.isControl(role: "AXButton", identifier: "com.apple.menuextra.clock", ownedByAgent: true))
        #expect(!ItemEnumerator.isControl(role: "AXButton", identifier: nil, ownedByAgent: true))
    }
}
