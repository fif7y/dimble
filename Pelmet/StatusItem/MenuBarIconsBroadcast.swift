// MenuBarIconsBroadcast.swift
// Tells other apps when the hidden icons come out on the bar or go back
// (#202). A replacement menu bar (StableBar) draws its own copies of the
// bar's icons, and can redraw them right away instead of at its next look.
//
// Protocol, the same shape as `com.fif7y.MenuBarInk` (any app may listen;
// sandboxed apps receive named distributed notifications and their object,
// never their `userInfo`): `com.fif7y.MenuBarIcons` carries "shown" or
// "hidden", a space, and the poster's bundle id as its object. "shown" is
// what the user sees: a bar reveal has put the hidden icons out (posted once
// the agent's reflow has moved them), or live mode has brought Hidden out
// from under its covers. The panel's and the row's picture pass puts icons
// out under a cover for a moment, and live mode keeps them on the bar under
// its covers: both stay "hidden". Posted only on a change;
// `com.fif7y.MenuBarIcons.request` asks for a post now.

import AppKit
import PelmetCore
import PelmetEngine

@MainActor
final class MenuBarIconsBroadcast {
    static let shared = MenuBarIconsBroadcast()

    static let icons = Notification.Name("com.fif7y.MenuBarIcons")
    static let request = Notification.Name("com.fif7y.MenuBarIcons.request")

    /// nil until the first reflow: nothing to tell yet.
    private var shown: Bool?
    private var barRevealed = false
    private var liveOut = false

    private init() {
        _ = DistributedNotificationCenter.default().addObserver(
            forName: Self.request, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { MenuBarIconsBroadcast.shared.post() }
        }
    }

    /// The reflow is done: a bar reveal has the hidden icons out, or not.
    func barReveals(_ out: Bool) {
        barRevealed = out
        update()
    }

    /// Live mode put Hidden out from under its covers, or back.
    func liveModeShows(_ out: Bool) {
        liveOut = out
        guard shown != nil else { return }
        update()
    }

    private func update() {
        let now = barRevealed || liveOut
        guard now != shown else { return }
        shown = now
        post()
    }

    private func post() {
        guard let shown else { return }
        let bundle = Bundle.main.bundleIdentifier ?? "app.fif7y.Pelmet"
        DistributedNotificationCenter.default().postNotificationName(
            Self.icons, object: (shown ? "shown" : "hidden") + " " + bundle,
            userInfo: nil, deliverImmediately: true
        )
        PelmetLog.log("icons broadcast: \(shown ? "shown" : "hidden")")
    }
}
