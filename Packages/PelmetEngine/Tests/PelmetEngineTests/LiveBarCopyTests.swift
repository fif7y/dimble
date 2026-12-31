import Foundation
import Testing
@testable import PelmetEngine

/// Which copy of an item the walk keeps (`ItemEnumerator.prefers`): the
/// main display's, and on it the copy from the bar window with the apps'
/// real buttons, since the agent's stand-in bar on that display can lag.
@Suite struct LiveBarCopyTests {
    static let agent: pid_t = 633

    /// MenuHog run, 2026-11-21: right after the « expanded the stand-in bar,
    /// listed first, kept Snib at x1566 and the buttons' bar drew it at
    /// x1534. The buttons' copy is kept.
    @Test func theButtonsBarWinsOverTheStandInBarOnOneDisplay() {
        let standInBar = ItemEnumerator.realButtons(
            [(pid: 904, standIn: true), (pid: 926, standIn: true), (pid: Self.agent, standIn: false)], agentPID: Self.agent)
        let buttonsBar = ItemEnumerator.realButtons(
            [(pid: 904, standIn: false), (pid: 926, standIn: false), (pid: Self.agent, standIn: false)], agentPID: Self.agent)
        #expect(standInBar == 0)
        #expect(buttonsBar == 2)
        #expect(ItemEnumerator.prefers((main: true, buttons: buttonsBar), over: (main: true, buttons: standInBar)))
        #expect(!ItemEnumerator.prefers((main: true, buttons: standInBar), over: (main: true, buttons: buttonsBar)))
    }

    /// Two bars that read alike, or a bar of the agent's own items alone:
    /// the first copy stays, as before.
    @Test func aTieKeepsTheFirstCopy() {
        #expect(!ItemEnumerator.prefers((main: true, buttons: 3), over: (main: true, buttons: 3)))
        #expect(!ItemEnumerator.prefers((main: true, buttons: 0), over: (main: true, buttons: 0)))
    }

    /// #27: another display's copy never replaces the main display's, however
    /// many buttons its bar hosts, and the main display's always replaces it.
    @Test func theMainDisplaysCopyComesFirst() {
        #expect(ItemEnumerator.prefers((main: true, buttons: 0), over: (main: false, buttons: 5)))
        #expect(!ItemEnumerator.prefers((main: false, buttons: 5), over: (main: true, buttons: 0)))
    }

    /// Off the main display nothing is swapped: the walk keeps the main
    /// display's frames only, and other displays' copies go to `barCopies`.
    @Test func copiesOffTheMainDisplayAreNotWeighed() {
        #expect(!ItemEnumerator.prefers((main: false, buttons: 5), over: (main: false, buttons: 0)))
    }

    /// #222, measured 2026-12-31: an app with long menus came to the front and
    /// the stand-in bar, listed first, kept Vorssaint at x1416 while the
    /// buttons' bar had it behind the « at x1440. A reveal's cover ended at
    /// 1415, inside macOS's own pill (1391..1450): half of it showed beside
    /// Dimble's copy.
    @Test func theButtonsBarsCopyIsADisplaysFirst() {
        let standIn = CGRect(x: 1416, y: 0, width: 42, height: 39)
        let button = CGRect(x: 1440, y: 0, width: 42, height: 39)
        let side = CGRect(x: -382, y: -113, width: 42, height: 30)
        #expect(ItemEnumerator.liveFirst([(standIn, 0), (button, 9), (side, 0)]) == [button, standIn, side])
    }

    /// Bars that read alike keep the order the agent lists them in.
    @Test func copiesThatTieKeepTheirOrder() {
        let frames = (0..<6).map { CGRect(x: $0 * 40, y: 0, width: 30, height: 30) }
        #expect(ItemEnumerator.liveFirst(frames.map { ($0, 3) }) == frames)
    }
}
