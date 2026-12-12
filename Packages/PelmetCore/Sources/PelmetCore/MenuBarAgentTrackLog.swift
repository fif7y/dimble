// MenuBarAgentTrackLog.swift
// Whether macOS's menu bar process took on a new app's icons. On macOS 27.3
// an app Dimble has never seen that starts while icons are hidden gets its
// icons created and parked: they reach neither the bar nor the AX tree, so
// no walk finds them until nothing is hidden for a moment (#204, measured
// 2026-12-11 with two test apps; on 2026-10-31 such an app still showed by
// itself). MenuBarAgent says it in the clear, once per app that makes an
// icon and never for one that makes none:
// `[com.apple.menubar:statusItemApplications] Started to track application .bundle(<id>)`.
// Pure string work so real lines can be pinned in a test.

import Foundation

public enum MenuBarAgentTrackLog {
    public enum Reading: Equatable, Sendable {
        /// MenuBarAgent started tracking the app: it made an icon.
        case tracked
        /// The log read fine and says nothing about the app.
        case untracked
        /// No output at all: the log tool refused (an account that isn't an
        /// admin) or didn't run.
        case unreadable
    }

    /// An app new to Dimble, the one case no adoption window covers: a known
    /// app's launch has its own, Dimble's own apps place themselves, and
    /// macOS's unmanaged agents are never placed.
    public static func isNewBundle(_ bundle: String, model: SectionModel) -> Bool {
        !model.knownBundles.contains(bundle)
            && !PelmetBundle.ownIDs.contains(bundle)
            && !MenuBarPolicy.isUnmanagedAppleBundle(bundle)
            && bundle != PelmetBundle.agentID
    }

    /// The `log show` predicate, or nil for an id that isn't plain enough to
    /// go inside its quotes.
    public static func predicate(for bundle: String) -> String? {
        guard !bundle.isEmpty, bundle.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) })
        else { return nil }
        return #"subsystem == "com.apple.menubar" AND category == "statusItemApplications" AND eventMessage CONTAINS "\#(bundle)""#
    }

    /// Reads `log show --style compact` output. `CONTAINS` also matches a
    /// longer id that starts the same, so the line has to close on this one.
    public static func read(_ lines: [String], bundle: String) -> Reading {
        guard lines.contains(where: { $0.hasPrefix("Timestamp") }) else { return .unreadable }
        let line = "Started to track application .bundle(\(bundle))"
        return lines.contains { $0.contains(line) } ? .tracked : .untracked
    }
}
