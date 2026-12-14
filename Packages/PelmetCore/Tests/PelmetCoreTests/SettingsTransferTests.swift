import Foundation
import Testing
@testable import PelmetCore

struct SettingsTransferTests {
    private func object(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    /// A store with something changed in each kind of field, the layout too.
    private var changed: SettingsStore {
        var store = SettingsStore()
        store.revealAnimation = .instant
        store.rehideDelay = 12
        store.searchHotkey = HotkeySpec(keyCode: 0x01, modifiers: 0x900, display: "⌥⌘S")
        store.alwaysHiddenOnlyHotkey = HotkeySpec(keyCode: 0x02, modifiers: 0x900, display: "⌥⌘D")
        store.controlCenterHotkey = HotkeySpec(keyCode: 0x08, modifiers: 0x1800, display: "⌃⌥C")
        store.itemAliases = ["status:com.example::Item": "work"]
        store.extraItems = [ExtraItemSpec(id: UUID(uuidString: "9C1A4B2E-0000-4000-8000-000000000001")!, kind: .mediaControls)]
        store.sectionModel.newItemsDestination = .visible
        store.launchAtLogin = true
        return store
    }

    @Test func exportLeavesOutTheLayoutAndThisMac() {
        let file = object(SettingsTransfer.export(changed))
        #expect(file[SettingsTransfer.formatKey] as? Int == 1)
        for key in SettingsTransfer.leftOut { #expect(file[key] == nil, "\(key)") }
        #expect(file["revealAnimation"] as? String == "instant")
        #expect(file["extraItems"] != nil)
    }

    // An unset shortcut is in the file as null, so importing it unsets it.
    @Test func exportNamesEveryKeyItCarries() {
        let file = object(SettingsTransfer.export(SettingsStore()))
        for key in SettingsTransfer.transferKeys { #expect(file.keys.contains(key), "\(key)") }
        #expect(file["alwaysHiddenOnlyHotkey"] is NSNull)
    }

    @Test func importRoundTripsAndKeepsTheLayout() throws {
        var current = SettingsStore()
        current.sectionModel.newItemsDestination = .alwaysHidden
        current.alwaysHiddenOnlyHotkey = HotkeySpec(keyCode: 0x03, modifiers: 0x900, display: "⌥⌘F")
        let imported = try SettingsTransfer.merge(SettingsTransfer.export(changed), into: current)
        var expected = changed
        expected.sectionModel = current.sectionModel
        expected.launchAtLogin = current.launchAtLogin
        #expect(imported.store == expected)
        #expect(imported.leftAlone.isEmpty)
    }

    @Test func importOfAnUnsetShortcutUnsetsIt() throws {
        var current = SettingsStore()
        current.alwaysHiddenOnlyHotkey = HotkeySpec(keyCode: 0x03, modifiers: 0x900, display: "⌥⌘F")
        let imported = try SettingsTransfer.merge(SettingsTransfer.export(SettingsStore()), into: current)
        #expect(imported.store.alwaysHiddenOnlyHotkey == nil)
    }

    @Test func aPartialFileChangesOnlyWhatItNames() throws {
        let imported = try SettingsTransfer.merge(#"{"rehideDelay": 9}"#, into: changed)
        var expected = changed
        expected.rehideDelay = 9
        #expect(imported.store == expected)
        #expect(imported.taken == ["rehideDelay"])
    }

    // One unreadable value keeps the current one and is named; the rest goes
    // in. Without the failure record it silently came back as the default.
    @Test func anUnreadableValueKeepsTheCurrentOne() throws {
        var file = object(SettingsTransfer.export(changed))
        var extras = file["extraItems"] as! [[String: Any]]
        extras[0]["kind"] = "noSuchKind"
        file["extraItems"] = extras
        file["revealAnimation"] = "sideways"
        let text = String(decoding: try JSONSerialization.data(withJSONObject: file), as: UTF8.self)
        var current = SettingsStore()
        current.extraItems = [ExtraItemSpec(kind: .timer)]
        let imported = try SettingsTransfer.merge(text, into: current)
        #expect(imported.store.extraItems == current.extraItems)
        #expect(imported.store.revealAnimation == current.revealAnimation)
        #expect(imported.store.rehideDelay == 12)
        #expect(imported.leftAlone == ["extraItems", "revealAnimation"])
    }

    // A nested value or a map entry this Dimble can't read keeps the whole
    // setting it sits in, rather than resetting part of it.
    @Test func anUnreadableNestedValueKeepsTheWholeSetting() throws {
        var file = object(SettingsTransfer.export(changed))
        var triggers = file["revealTriggers"] as! [String: Any]
        triggers["middleClick"] = "noSuchReveal"
        triggers["hoverDelay"] = 0.9
        file["revealTriggers"] = triggers
        file["displayRevealTargets"] = ["A": "panel", "B": "noSuchTarget"]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: file), as: UTF8.self)
        var current = SettingsStore()
        current.revealTriggers.middleClick = .alwaysHiddenOnly
        current.displayRevealTargets = ["C": .row]
        let imported = try SettingsTransfer.merge(text, into: current)
        #expect(imported.store.revealTriggers == current.revealTriggers)
        #expect(imported.store.displayRevealTargets == current.displayRevealTargets)
        #expect(imported.leftAlone == ["displayRevealTargets", "revealTriggers"])
    }

    @Test func setsAreWrittenSorted() {
        var store = SettingsStore()
        store.hiddenLiveActivities = ["zeta", "alpha", "mid", "beta"]
        let written = object(SettingsTransfer.export(store))["hiddenLiveActivities"] as? [String]
        #expect(written == ["alpha", "beta", "mid", "zeta"])
    }

    @Test func leftOutAndUnknownKeysAreNamed() throws {
        let text = #"{"dimbleSettings": 1, "rehideDelay": 7, "sectionModel": {}, "launchAtLogin": true, "noSuchSetting": 1}"#
        let imported = try SettingsTransfer.merge(text, into: SettingsStore())
        #expect(imported.store.rehideDelay == 7)
        #expect(imported.store.launchAtLogin == false)
        #expect(imported.leftAlone == ["launchAtLogin", "noSuchSetting", "sectionModel"])
    }

    @Test func refusesWhatIsntSettings() {
        let layout = LayoutExport(sections: [.init(section: .visible, items: [])]).json()
        #expect(throws: SettingsTransfer.Failure.isALayout) { try SettingsTransfer.merge(layout, into: SettingsStore()) }
        #expect(throws: SettingsTransfer.Failure.notSettings) { try SettingsTransfer.merge("[1, 2]", into: SettingsStore()) }
        #expect(throws: SettingsTransfer.Failure.notSettings) { try SettingsTransfer.merge(#"{"colour": "red"}"#, into: SettingsStore()) }
        #expect(throws: SettingsTransfer.Failure.notSettings) { try SettingsTransfer.merge("not json", into: SettingsStore()) }
        #expect(throws: SettingsTransfer.Failure.newerFormat(2)) {
            try SettingsTransfer.merge(#"{"dimbleSettings": 2, "rehideDelay": 7}"#, into: SettingsStore())
        }
    }

    // Recorded before #181: a blob without the field reads fn C.
    @Test func controlCenterShortcutDefaultsToFnC() throws {
        let store = try JSONDecoder().decode(SettingsStore.self, from: Data("{}".utf8))
        #expect(store.controlCenterHotkey == .controlCenter)
    }
}
