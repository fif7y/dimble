import Foundation
import Testing
@testable import PelmetEngine

/// Control Center's list of controls (`ControlCenterPins.parse`), shaped as
/// Gab's Mac had it on 27.3 (2026-12-04): every configured control, the bar
/// copies marked `OverrideSizeForMenuBar`.
@Suite struct ControlCenterPinsTests {
    static func control(_ id: String, _ name: String, bar: Bool) -> [String: Any] {
        [
            "ControlType": 1, "ControlSize": 0, "DisplayName": name, "Identifier": [id],
            "OverrideSizeForMenuBar": bar, "PromptsForUserConfiguration": false, "ControlIdentity": "",
        ]
    }

    static func blob(_ controls: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["Controls": controls])
    }

    @Test func onlyTheBarCopiesArePinned() throws {
        let data = try Self.blob([
            Self.control("41E07F62", "Stage Manager", bar: false),
            Self.control("6255E275", "Dark Mode", bar: false),
            Self.control("C90EEA1A", "Stage Manager", bar: true),
            Self.control("269AC7B9", "Show ‘Menu Bar’ Collection", bar: true),
        ])
        #expect(ControlCenterPins.parse(data) == [
            PinnedControl(id: "C90EEA1A", name: "Stage Manager"),
            PinnedControl(id: "269AC7B9", name: "Show ‘Menu Bar’ Collection"),
        ])
    }

    @Test func nothingPinnedOrAnUnknownShapeIsEmpty() throws {
        #expect(ControlCenterPins.parse(try Self.blob([Self.control("6255E275", "Dark Mode", bar: false)])).isEmpty)
        #expect(ControlCenterPins.parse(Data("{\"Other\": []}".utf8)).isEmpty)
        #expect(ControlCenterPins.parse(Data("not json".utf8)).isEmpty)
    }

    @Test func oneTilePerID() throws {
        let data = try Self.blob([Self.control("C90EEA1A", "Stage Manager", bar: true), Self.control("C90EEA1A", "Stage Manager", bar: true)])
        #expect(ControlCenterPins.parse(data).count == 1)
    }
}
