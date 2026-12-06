// SiblingLaunch.swift
// Whether a launch Dimble was told about is a second copy of an app that
// is already up (Proton Drive's agent respawns one every 10 s, #12), so
// its icon is only concealed and there is nothing to adopt.

import Foundation

public enum SiblingLaunch {
    public typealias Instance = (pid: Int32, launchDate: Date?)

    /// An instance of the app older than `launched` is still running.
    /// `instances` are the app's main processes running now, `queuedAt`
    /// when the launch reached Dimble. The launch itself never counts, and
    /// "older" is measured from its own start: after a restart Outlook's
    /// process started 2.6 s before its launch reached Dimble, and was
    /// taken for an older copy of itself (#190, 2026-12-06).
    public static func olderInstanceRunning(launched: Instance, queuedAt: Date, instances: [Instance]) -> Bool {
        let since = launched.launchDate ?? queuedAt.addingTimeInterval(-1)
        return instances.contains { $0.pid != launched.pid && ($0.launchDate ?? .distantFuture) < since }
    }
}
