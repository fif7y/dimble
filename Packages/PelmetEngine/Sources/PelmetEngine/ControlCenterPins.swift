// ControlCenterPins.swift
// The Control Center controls the user pinned to the menu bar (Control
// Center › Edit Controls › Add to Menu Bar). macOS takes every control off
// the bar under any hide assertion, so the AX walk never sees them while
// Dimble hides icons. Control Center's own prefs list them whatever the bar
// shows: `ControlCenterDisplayableChronoControlsProviderConfiguration`, a
// JSON blob whose `Controls` hold every configured control, the bar copies
// marked `OverrideSizeForMenuBar: true` (macOS 27.3, read 2026-12-04).

import Foundation

public struct PinnedControl: Equatable, Sendable, Identifiable {
    /// The control's own UUID in Control Center's list.
    public let id: String
    /// Control Center's display name, in the user's language ("Stage Manager").
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum ControlCenterPins {
    static let domain = "com.apple.controlcenter"
    static let key = "ControlCenterDisplayableChronoControlsProviderConfiguration"

    /// The controls pinned to the bar now, read fresh from Control Center's
    /// prefs. Empty when the key is missing or its shape changed.
    public static func read() -> [PinnedControl] {
        CFPreferencesAppSynchronize(domain as CFString)
        let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString)
        if let data = value as? Data { return parse(data) }
        if let text = value as? String { return parse(Data(text.utf8)) }
        return []
    }

    /// The bar copies in Control Center's list, in its order, one per id.
    static func parse(_ data: Data) -> [PinnedControl] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controls = root["Controls"] as? [[String: Any]] else { return [] }
        var seen: Set<String> = []
        return controls.compactMap { control in
            guard control["OverrideSizeForMenuBar"] as? Bool == true,
                  let id = (control["Identifier"] as? [String])?.first,
                  let name = control["DisplayName"] as? String, !name.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return PinnedControl(id: id, name: name)
        }
    }
}
