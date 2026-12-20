import Foundation
import Testing
@testable import PelmetEngine

/// macOS 27.4's fallback (#212): what Dimble switches in Menu Bar Controls,
/// and how it rewrites the list without touching anything else.
@Suite struct MenuBarSwitchPlanTests {
    let exempt: Set<String> = ["app.fif7y.Dimble"]

    @Test func switchesOffWhatIsOnAndWanted() {
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["a", "b"], switches: ["a": true, "b": true, "c": true], switchedOff: [], exempt: exempt
        )
        #expect(plan.turnOff == ["a", "b"])
        #expect(plan.turnOn.isEmpty)
        #expect(plan.switchedOff == ["a", "b"])
    }

    @Test func neverTouchesAnAppTheUserSwitchedOff() {
        // VLC off in System Settings, in Hidden: not Dimble's to hold or put back.
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["vlc"], switches: ["vlc": false], switchedOff: [], exempt: exempt
        )
        #expect(plan.turnOff.isEmpty)
        #expect(plan.switchedOff.isEmpty)
        let shown = MenuBarSwitchPlan.compute(concealable: [], switches: ["vlc": false], switchedOff: [], exempt: exempt)
        #expect(shown.turnOn.isEmpty)
    }

    @Test func aRevealPutsBackOnlyWhatDimbleSwitchedOff() {
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["b"], switches: ["a": false, "b": false, "vlc": false], switchedOff: ["a", "b"], exempt: exempt
        )
        #expect(plan.turnOn == ["a"])
        #expect(plan.turnOff.isEmpty)
        #expect(plan.switchedOff == ["b"])
    }

    @Test func oneSwitchedBackOnInSettingsGoesOffAgainWhileHidden() {
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["a"], switches: ["a": true], switchedOff: ["a"], exempt: exempt
        )
        #expect(plan.turnOff == ["a"])
        #expect(plan.switchedOff == ["a"])
    }

    @Test func oneSwitchedBackOnInSettingsAndNoLongerHiddenIsLetGo() {
        let plan = MenuBarSwitchPlan.compute(
            concealable: [], switches: ["a": true], switchedOff: ["a"], exempt: exempt
        )
        #expect(plan.turnOn.isEmpty)
        #expect(plan.switchedOff.isEmpty)
    }

    @Test func dimbleItselfIsNeverSwitchedOff() {
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["app.fif7y.Dimble", "a"], switches: ["app.fif7y.Dimble": true, "a": true], switchedOff: [], exempt: exempt
        )
        #expect(plan.turnOff == ["a"])
    }

    @Test func anAppWithNoSwitchYetIsReported() {
        let plan = MenuBarSwitchPlan.compute(concealable: ["new"], switches: [:], switchedOff: [], exempt: exempt)
        #expect(plan.turnOff.isEmpty)
        #expect(plan.noSwitch == ["new"])
    }

    @Test func aRecordForAnAppNoLongerListedIsDropped() {
        let plan = MenuBarSwitchPlan.compute(concealable: [], switches: [:], switchedOff: ["gone"], exempt: exempt)
        #expect(plan.turnOn.isEmpty)
        #expect(plan.switchedOff.isEmpty)
    }

    // #212, @keenerz 2026-12-19: after a screen lock macOS raises a new
    // "System & App Protection Override" pill for AXVisualSupportAgent. It
    // shows although the app's switch still reads off, so a plan that only
    // compares switches writes nothing and the pill stays until something
    // else cycles the switch.
    @Test func anIconOnTheBarWhileItsSwitchReadsOffIsSentAgain() {
        let ax = "com.apple.accessibility.AXVisualSupportAgent"
        let plan = MenuBarSwitchPlan.compute(
            concealable: [ax, "a"], switches: [ax: false, "a": false], switchedOff: [ax, "a"], exempt: exempt,
            onBar: [ax, "visible"]
        )
        #expect(plan.resend == [ax])
        #expect(plan.turnOff.isEmpty)
        #expect(plan.turnOn.isEmpty)
        #expect(plan.switchedOff == [ax, "a"])
    }

    // Live run 2026-12-20 00:36 (27.3, forced fallback): Gab's ad-hoc
    // Sconce is keyed by its binary path, so its bundle switch off never
    // hides it. Each re-send turned it on for a moment, which cleared the
    // count, so the cap never held: three re-sends in 80 s and counting.
    @Test func anIconThatNeverLeavesRunsOutOfTries() {
        var budget = MenuBarStrayBudget(limit: 3, gap: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        var sent = 0
        var gaveUp: Set<String> = []
        for step in 0..<20 {
            let now = t0.addingTimeInterval(Double(step) * 4)
            // Every other converge reads its switch on (the re-send's "on"):
            // not a stray then, and not gone either.
            let strays: Set<String> = step.isMultiple(of: 2) ? ["sconce"] : []
            let out = budget.take(strays: strays, gone: [], now: now)
            sent += out.due.count
            gaveUp.formUnion(out.gaveUp)
        }
        #expect(sent == 3)
        #expect(gaveUp == ["sconce"])
    }

    @Test func anIconThatLeftGetsFreshTriesAfterTheNextLock() {
        var budget = MenuBarStrayBudget(limit: 3, gap: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(budget.take(strays: ["ax"], gone: [], now: t0).due == ["ax"])
        #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(3)).due.isEmpty)
        // Hidden for real, then back after the next lock.
        _ = budget.take(strays: [], gone: ["ax"], now: t0.addingTimeInterval(5))
        #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(6)).due == ["ax"])
    }

    @Test func anUnlockGivesFreshTriesToAnIconThatRanOut() {
        // The pill left and came back between two settled walks, so it
        // never read as gone: without the unlock's reset it stays given up.
        var budget = MenuBarStrayBudget(limit: 3, gap: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        for i in 0..<3 { #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(Double(i) * 11)).due == ["ax"]) }
        #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(40)).gaveUp == ["ax"])
        budget.reset()
        #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(600)).due == ["ax"])
    }

    @Test func aSupersededTryIsGivenBack() {
        var budget = MenuBarStrayBudget(limit: 3, gap: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(budget.take(strays: ["ax"], gone: [], now: t0).due == ["ax"])
        budget.refund(["ax"])
        // The newer converge's walk, a moment later: due, and still try 1.
        #expect(budget.take(strays: ["ax"], gone: [], now: t0.addingTimeInterval(0.5)).due == ["ax"])
        #expect(budget.tries["ax"]?.count == 1)
    }

    @Test func onlyDimblesOwnHiddenAppsAreSentAgain() {
        // The user's own off switch (VLC), one being revealed (b) and a
        // visible app aren't Dimble's to re-send.
        let plan = MenuBarSwitchPlan.compute(
            concealable: ["vlc"], switches: ["vlc": false, "b": false, "c": true], switchedOff: ["b"], exempt: exempt,
            onBar: ["vlc", "b", "c"]
        )
        #expect(plan.resend.isEmpty)
        #expect(plan.turnOn == ["b"])
    }
}

@Suite struct MenuBarSwitchListTests {
    /// The shape MenuBarAgent writes: flat key, value pairs, one ad-hoc
    /// binary entry among them.
    static func blob() throws -> Data {
        func key(_ id: String) -> [String: Any] { ["bundle": ["_0": id]] }
        let adhoc: [String: Any] = ["adhocBinary": ["_0": ["relative": "file:///tmp/tool"]]]
        let flat: [Any] = [
            key("com.example.a"), ["location": key("com.example.a"), "menuItemLocations": [key("com.example.a")], "isAllowed": true],
            adhoc, ["location": adhoc, "menuItemLocations": [adhoc], "isAllowed": true],
            key("org.videolan.vlc"), ["location": key("org.videolan.vlc"), "menuItemLocations": [key("org.videolan.vlc")], "isAllowed": false],
        ]
        return try PropertyListSerialization.data(fromPropertyList: flat, format: .binary, options: 0)
    }

    @Test func readsBundleEntriesAndSkipsOtherKeys() throws {
        let list = try #require(MenuBarSwitchList(data: try Self.blob()))
        #expect(list.entries.count == 3)
        #expect(list.allowed == ["com.example.a": true, "org.videolan.vlc": false])
    }

    @Test func setChangesOnlyIsAllowedAndRoundTrips() throws {
        var list = try #require(MenuBarSwitchList(data: try Self.blob()))
        let changed = list.set(["com.example.a": false, "org.videolan.vlc": false, "missing": false])
        #expect(changed == ["com.example.a"])
        let encoded = try #require(list.encoded())
        let again = try #require(MenuBarSwitchList(data: encoded))
        #expect(again.allowed == ["com.example.a": false, "org.videolan.vlc": false])
        #expect(again.entries.count == 3)
        // Everything but isAllowed is as it was.
        let decoded = try PropertyListSerialization.propertyList(from: encoded, format: nil)
        let flat = try #require(decoded as? [Any])
        let value = try #require(flat[1] as? [String: Any])
        #expect((value["menuItemLocations"] as? [Any])?.count == 1)
        #expect(value["location"] != nil)
    }

    @Test func aHelpersIconIsSwitchedByTheAppThatListsIt() throws {
        func key(_ id: String) -> [String: Any] { ["bundle": ["_0": id]] }
        let flat: [Any] = [
            key("com.apple.Passwords"), ["location": key("com.apple.Passwords"), "menuItemLocations": [key("com.apple.Passwords"), key("com.apple.Passwords.MenuBarExtra")], "isAllowed": true],
            key("com.example.helper"), ["location": key("com.example.helper"), "menuItemLocations": [key("com.example.helper")], "isAllowed": true],
            key("com.example.app"), ["location": key("com.example.app"), "menuItemLocations": [key("com.example.helper")], "isAllowed": true],
        ]
        let list = try #require(MenuBarSwitchList(data: try PropertyListSerialization.data(fromPropertyList: flat, format: .binary, options: 0)))
        #expect(list.owners["com.apple.Passwords.MenuBarExtra"] == "com.apple.Passwords")
        #expect(list.owners["com.apple.Passwords"] == "com.apple.Passwords")
        // A bundle with an entry of its own keeps it.
        #expect(list.owners["com.example.helper"] == "com.example.helper")
        #expect(list.owners["com.example.unknown"] == nil)
    }

    @Test func rejectsAnOddArray() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["only a key"], format: .binary, options: 0)
        #expect(MenuBarSwitchList(data: data) == nil)
    }
}
