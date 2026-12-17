// SettingsTransfer.swift
// Dimble's settings as a file (#169): every setting but the menu bar layout,
// which Get and Set Menu Bar Layout carry, so a clean install gets all of
// Dimble back from two files. Keys are sorted, like the layout's, so a copy
// in a dotfiles repo only changes where a setting did.

import Foundation

public enum SettingsTransfer {
    /// Marks a file as Dimble's settings. Goes up if a key changes meaning.
    public static let formatKey = "dimbleSettings"
    public static let format = 1
    /// Far past any real file: the blob is a few KB.
    static let maxLength = 1_000_000

    /// Never written to a file and never taken from one: the layout (Get
    /// Menu Bar Layout's job) and what belongs to this Mac alone. Launch at
    /// login is a login item macOS keeps, not just the flag.
    public static let leftOut: Set<String> = [
        "sectionModel", "orderEdits", "separators", "iconRightOfButton",
        "onboardingCompleted", "launchAtLogin", "seededLiveActivityDefaults",
    ]

    public enum Failure: Error, Equatable {
        case notSettings
        /// Get Menu Bar Layout's file, handed to the settings action.
        case isALayout
        case newerFormat(Int)
    }

    public struct Imported: Equatable {
        public var store: SettingsStore
        /// The file's keys that were taken, sorted.
        public var taken: [String]
        /// The file's keys left alone: unknown, the layout's, this Mac's, or
        /// a value this Dimble can't read. Sorted.
        public var leftAlone: [String]
    }

    /// Sets, written sorted: their order changes from one run to the next.
    static let setKeys = ["hiddenLiveActivities"]

    static var transferKeys: [String] {
        SettingsStore.CodingKeys.allCases.map(\.rawValue).filter { !leftOut.contains($0) }
    }

    public static func export(_ store: SettingsStore) -> String {
        var object = jsonObject(store) ?? [:]
        for key in leftOut { object.removeValue(forKey: key) }
        for key in setKeys {
            if let values = object[key] as? [String] { object[key] = values.sorted() }
        }
        // A shortcut that's unset is left out of the blob; the file says so,
        // or an import would keep whatever the other Mac has there.
        for key in transferKeys where object[key] == nil { object[key] = NSNull() }
        object[formatKey] = format
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The file's settings over `current`. A key the file leaves out keeps
    /// its value: a hand-written file with one shortcut changes that one.
    public static func merge(_ text: String, into current: SettingsStore) throws -> Imported {
        guard text.utf8.count <= maxLength,
              let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let given = parsed as? [String: Any]
        else { throw Failure.notSettings }
        if let version = given[formatKey] as? Int, version > format { throw Failure.newerFormat(version) }
        let known = Set(transferKeys)
        let named = Set(given.keys).subtracting([formatKey])
        guard given[formatKey] != nil || !named.isDisjoint(with: known) else {
            throw named.contains("sections") ? Failure.isALayout : Failure.notSettings
        }
        var taken = named.intersection(known)
        // Without the current settings to merge over, the layout would come
        // back as the default one.
        guard let base = jsonObject(current) else { throw CocoaError(.coderInvalidValue) }

        func decode(_ keys: Set<String>) throws -> (SettingsStore, Set<String>) {
            var merged = base
            for key in keys { merged[key] = given[key] }
            let data = try JSONSerialization.data(withJSONObject: merged)
            return try SettingsFieldFailures.collect { try JSONDecoder().decode(SettingsStore.self, from: data) }
        }

        let (first, failed) = try decode(taken)
        var store = first
        // A value this Dimble can't read fell back to its default: keep the
        // current one instead, and say so. A nested field records the
        // setting it sits in.
        let unreadable = failed.intersection(taken)
        if !unreadable.isEmpty {
            taken.subtract(unreadable)
            (store, _) = try decode(taken)
        }
        return Imported(store: store, taken: taken.sorted(), leftAlone: named.subtracting(taken).sorted())
    }

    private static func jsonObject(_ store: SettingsStore) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(store) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
