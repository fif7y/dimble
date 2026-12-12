// MenuBarAgentTrackLogTests.swift
// Real `log show --style compact` output from macOS 27.3 (2026-12-11, #204):
// two test apps that each made two icons while Dimble hid icons, read back
// with the predicate this file pins.

import Testing
@testable import PelmetCore

struct MenuBarAgentTrackLogTests {
    static let header = "Timestamp               Ty Process[PID:TID]"
    static let tickbar = "2026-12-11 18:26:52.694 Df MenuBarAgent[1132:2515] [com.apple.menubar:statusItemApplications] Started to track application .bundle(app.fif7y.test.tickbar)"
    static let tickstatic = "2026-12-11 18:30:49.558 Df MenuBarAgent[1132:2515] [com.apple.menubar:statusItemApplications] Started to track application .bundle(app.fif7y.test.tickstatic)"

    @Test func anAppThatMadeAnIconIsTracked() {
        let lines = [Self.header, Self.tickbar, Self.tickstatic, ""]
        #expect(MenuBarAgentTrackLog.read(lines, bundle: "app.fif7y.test.tickbar") == .tracked)
        #expect(MenuBarAgentTrackLog.read(lines, bundle: "app.fif7y.test.tickstatic") == .tracked)
    }

    @Test func anAppThatMadeNoIconIsNot() {
        #expect(MenuBarAgentTrackLog.read([Self.header, ""], bundle: "com.apple.Chess") == .untracked)
    }

    /// `CONTAINS` in the predicate matches a longer id that starts the same:
    /// the line has to name this bundle and no other.
    @Test func aLongerIDThatStartsTheSameIsNotThisApp() {
        let lines = [Self.header, Self.tickstatic]
        #expect(MenuBarAgentTrackLog.read(lines, bundle: "app.fif7y.test.tick") == .untracked)
    }

    /// No header means the log tool printed nothing: it refused (an account
    /// that isn't an admin) or didn't run. That is not "no icon".
    @Test func noHeaderIsUnreadableNotUntracked() {
        #expect(MenuBarAgentTrackLog.read([], bundle: "app.fif7y.test.tickbar") == .unreadable)
        #expect(MenuBarAgentTrackLog.read([""], bundle: "app.fif7y.test.tickbar") == .unreadable)
    }

    @Test func thePredicateNamesTheCategoryAndTheBundle() {
        #expect(MenuBarAgentTrackLog.predicate(for: "app.fif7y.test.tickbar")
            == #"subsystem == "com.apple.menubar" AND category == "statusItemApplications" AND eventMessage CONTAINS "app.fif7y.test.tickbar""#)
        #expect(MenuBarAgentTrackLog.predicate(for: "com.danilo.tickbarmenu") != nil)
        #expect(MenuBarAgentTrackLog.predicate(for: "com.example.my_app-2") != nil)
    }

    /// The id goes inside the predicate's quotes, so anything that could
    /// close them or isn't a plain id gets no query at all.
    @Test func anIDThatCouldBreakTheQuotesGetsNoPredicate() {
        #expect(MenuBarAgentTrackLog.predicate(for: #"x" OR 1 == "1"#) == nil)
        #expect(MenuBarAgentTrackLog.predicate(for: "a b") == nil)
        #expect(MenuBarAgentTrackLog.predicate(for: "") == nil)
        #expect(MenuBarAgentTrackLog.predicate(for: "café.app") == nil)
    }

    /// Only an app new to Dimble is looked for: a known one has its own
    /// adoption window, and Dimble's own apps and macOS's unmanaged agents
    /// are never placed.
    @Test func onlyANewManageableBundleIsLookedFor() {
        var model = SectionModel()
        #expect(MenuBarAgentTrackLog.isNewBundle("com.danilo.tickbarmenu", model: model))
        model.knownBundles.insert("com.danilo.tickbarmenu")
        #expect(!MenuBarAgentTrackLog.isNewBundle("com.danilo.tickbarmenu", model: model))
        #expect(!MenuBarAgentTrackLog.isNewBundle(PelmetBundle.fallbackID, model: SectionModel()))
        #expect(!MenuBarAgentTrackLog.isNewBundle(PelmetBundle.hiddenHostID, model: SectionModel()))
        #expect(!MenuBarAgentTrackLog.isNewBundle(PelmetBundle.agentID, model: SectionModel()))
    }
}
