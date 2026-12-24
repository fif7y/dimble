import CoreGraphics
import Testing
@testable import PelmetCore

@Suite struct HiddenLineTests {
    private func frame(_ x: CGFloat, _ width: CGFloat = 30) -> CGRect { CGRect(x: x, y: 0, width: width, height: 39) }
    private func id(_ name: String) -> ItemID { ItemID(rawValue: "bundle:\(name)") }
    private func icons(_ frames: [String: CGRect]) -> [ItemID: CGRect] {
        Dictionary(uniqueKeysWithValues: frames.map { (id($0.key), $0.value) })
    }

    // An 1800pt bar, everything drawn: Hidden at 1400 and 1430, Visible from 1460.
    private var drawnHidden: [ItemID: CGRect] { icons(["h1": frame(1400), "h2": frame(1430)]) }

    private let controlCenter = ItemID(rawValue: "status:com.apple.MenuBarAgent::com.apple.menuextra.controlcenter")
    private let clock = ItemID(rawValue: "status:com.apple.MenuBarAgent::com.apple.menuextra.clock")
    /// The end of a real bar: Control Center and the clock, both Visible.
    private func withEnd(_ frames: [String: CGRect], controlCenter x: CGFloat, clock end: CGFloat) -> [ItemID: CGRect] {
        icons(frames).merging([controlCenter: frame(x), clock: frame(end, 90)]) { $1 }
    }

    @Test func anOrderedBarEndsAtItsLeftmostVisibleIcon() {
        let visible = icons(["cc": frame(1490), "a": frame(1460), "clock": frame(1520)])
        var line = HiddenLine()
        #expect(line.icon(visible: visible, hidden: drawnHidden) == frame(1460))
        line.learn(visible: visible, hidden: drawnHidden)
        #expect(line.icon(visible: visible, hidden: drawnHidden) == frame(1460))
    }

    @Test func aBarWithNothingHiddenEndsAtItsLeftmostVisibleIcon() {
        #expect(HiddenLine().icon(visible: icons(["a": frame(1500), "b": frame(1530)]), hidden: [:]) == frame(1500))
    }

    // A new app's icon is born at the far left as Visible, and slides right
    // beside the others once the Hidden icons are concealed: a cover that
    // ended there left the rightmost Hidden icon showing.
    @Test func aVisibleIconLeftOfTheHiddenOnesIsNotTheLineOnceTheyAreConcealed() {
        var line = HiddenLine()
        line.learn(visible: icons(["new": frame(1376, 24), "a": frame(1460), "clock": frame(1490)]), hidden: drawnHidden)
        let concealed = icons(["new": frame(1436, 24), "a": frame(1460), "clock": frame(1490)])
        #expect(line.icon(visible: concealed, hidden: drawnHidden) == frame(1460))
        // Never seen drawn: the remembered frames tell it too.
        #expect(HiddenLine().icon(visible: concealed, hidden: drawnHidden) == frame(1460))
    }

    @Test func anIconBornSinceTheLastWalkIsNotTheLine() {
        var line = HiddenLine()
        line.learn(visible: icons(["a": frame(1460), "clock": frame(1490)]), hidden: drawnHidden)
        #expect(line.icon(visible: icons(["born": frame(1430), "a": frame(1460), "clock": frame(1490)]), hidden: [:]) == frame(1460))
    }

    @Test func theLineMovesToTheNextIconWhenItsOwnLeaves() {
        var line = HiddenLine()
        line.learn(visible: icons(["a": frame(1460), "b": frame(1490), "clock": frame(1520)]), hidden: drawnHidden)
        #expect(line.icon(visible: icons(["b": frame(1490), "clock": frame(1520)]), hidden: drawnHidden) == frame(1490))
    }

    // A Visible app quits and is opened again while the Hidden icons are
    // concealed, and its icon comes back at the far left.
    @Test func aVisibleIconThatLeftAndCameBackElsewhereIsNotTheLine() {
        var line = HiddenLine()
        line.learn(visible: icons(["a": frame(1460), "b": frame(1490), "clock": frame(1520)]), hidden: drawnHidden)
        line.forget { $0 == id("b") }
        #expect(line.icon(visible: icons(["b": frame(1460), "a": frame(1490), "clock": frame(1520)]), hidden: drawnHidden) == frame(1490))
    }

    // The group beside the clock got wider since the Hidden icons were last
    // drawn: their remembered frames reach into it.
    @Test func staleHiddenFramesDoNotMoveALearnedLine() {
        var line = HiddenLine()
        line.learn(visible: icons(["a": frame(1460), "clock": frame(1490)]), hidden: drawnHidden)
        #expect(line.icon(visible: icons(["a": frame(1440), "clock": frame(1470, 50)]), hidden: drawnHidden) == frame(1440))
    }

    // macOS keeps some icons at the right end, Siri for one: hidden, it must
    // not leave the bar with no line at all.
    @Test func aHiddenIconPinnedAtTheRightEndStillLeavesALine() {
        let visible = icons(["a": frame(1460), "b": frame(1490)])
        let hidden = drawnHidden.merging(icons(["siri": frame(1520)])) { $1 }
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
        #expect(HiddenLine().icon(visible: visible, hidden: hidden) == frame(1460))
    }

    // The same on a whole bar (#157's: Siri between Control Center and the
    // clock). The clock has no Hidden icon right of it, and a line there put
    // every Visible icon under the cover, where a click does nothing.
    @Test func aHiddenIconInTheCornerDoesNotMakeTheClockTheLine() {
        let visible = withEnd(["a": frame(1460), "b": frame(1490)], controlCenter: 1520, clock: 1580)
        let hidden = drawnHidden.merging(icons(["siri": frame(1550)])) { $1 }
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
        #expect(HiddenLine().icon(visible: visible, hidden: hidden) == frame(1460))
        // Alone among the Hidden ones, too.
        var alone = HiddenLine()
        alone.learn(visible: visible, hidden: icons(["siri": frame(1550)]))
        #expect(alone.icon(visible: visible, hidden: icons(["siri": frame(1550)])) == frame(1460))
    }

    @Test func aHiddenControlCenterDoesNotMakeTheClockTheLine() {
        let visible = icons(["a": frame(1460)]).merging([clock: frame(1520, 90)]) { $1 }
        let hidden = drawnHidden.merging([controlCenter: frame(1490)]) { $1 }
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
    }

    // One Hidden icon standing past two Visible ones: with the « on the bar
    // it shows as well. Covering both Visible ones would cost more.
    @Test func aHiddenIconAmongTheVisibleOnesDoesNotTakeThemUnderTheCover() {
        let visible = withEnd(["a": frame(1460), "b": frame(1490)], controlCenter: 1550, clock: 1580)
        let hidden = drawnHidden.merging(icons(["stray": frame(1520)])) { $1 }
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
    }

    // With the icon off nothing moves new icons, so they pile up on the left.
    // They stand left of every Hidden one: covered whatever the line is.
    @Test func manyNewIconsLeftOfOneHiddenIconDoNotMoveTheLine() {
        let visible = withEnd(["n1": frame(1340), "n2": frame(1370), "n3": frame(1400), "a": frame(1460)], controlCenter: 1490, clock: 1520)
        let hidden = icons(["h": frame(1430)])
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
    }

    // A Hidden app opened again comes back at the far left, past the new icon.
    @Test func aRelaunchedHiddenIconAtTheFarLeftDoesNotMoveTheLine() {
        let visible = withEnd(["new": frame(1370), "a": frame(1460)], controlCenter: 1490, clock: 1520)
        let hidden = drawnHidden.merging(icons(["again": frame(1340)])) { $1 }
        var line = HiddenLine()
        line.learn(visible: visible, hidden: hidden)
        #expect(line.icon(visible: visible, hidden: hidden) == frame(1460))
    }

    // MARK: hoverEdge

    // Focus came on left of the Hidden icons live mode has drawn under its
    // cover, and every hover from there to the line opened nothing (measured
    // 2026-12-24: Focus 1268, the line ▶ at 1599, a hover at 1300).
    @Test func aVisibleIconLeftOfDrawnHiddenOnesDoesNotEndTheHover() {
        #expect(HiddenLine.hoverEdge(line: 1599, visible: [1268, 1599, 1645, 1683], hidden: [1230, 1306, 1340, 1454, 1569]) == 1599)
    }

    // Hidden concealed, Focus stands beside the others: resting on it asks
    // for nothing (#37).
    @Test func aConcealedBarEndsTheHoverAtItsLeftmostVisibleIcon() {
        #expect(HiddenLine.hoverEdge(line: 1599, visible: [1561, 1599, 1645], hidden: []) == 1561)
    }

    @Test func theHoverEdgeWithoutALineOrWithNothingVisible() {
        #expect(HiddenLine.hoverEdge(line: nil, visible: [1268, 1599], hidden: [1340]) == 1268)
        #expect(HiddenLine.hoverEdge(line: 1599, visible: [], hidden: [1340]) == nil)
        // A Hidden icon right of the line (Siri's corner) moves nothing.
        #expect(HiddenLine.hoverEdge(line: 1561, visible: [1561, 1645], hidden: [1620]) == 1561)
    }

    @Test func noVisibleIconLeavesNoLine() {
        #expect(HiddenLine().icon(visible: [:], hidden: drawnHidden) == nil)
    }
}
