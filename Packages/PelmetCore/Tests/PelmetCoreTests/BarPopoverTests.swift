import CoreGraphics
import Testing
@testable import PelmetCore

@Suite struct BarPopoverTests {
    private let popover = CGRect(x: 1018, y: 28, width: 401, height: 626)
    private let pointer = CGPoint(x: 1264, y: 100)
    private let bar = CGRect(x: 0, y: 0, width: 1512, height: 33)

    @Test func anOpenPopoverCanOverlapTheBottomOfTheBar() {
        // Captured on a display with a 33pt bar: the arrow starts at y=28.
        #expect(BarPopover.containsPointer(pointer, window: popover, layer: 25, alpha: 1, bar: bar))
    }

    @Test func aPopoverBelowTheBarStillHolds() {
        #expect(BarPopover.containsPointer(pointer, window: popover.offsetBy(dx: 0, dy: 10), layer: 25, alpha: 1, bar: bar))
    }

    @Test func screenTopHostsAndNotchOverlaysDoNotHold() {
        // Control Center's host, a fractional inset, and a notch surface.
        for top in [CGFloat(0), 0.5, 10, -40] {
            #expect(!BarPopover.containsPointer(pointer, window: CGRect(x: 1000, y: top, width: 656, height: 973),
                                               layer: 25, alpha: 1, bar: bar))
        }
        #expect(!BarPopover.containsPointer(pointer, window: CGRect(x: 1000, y: 0, width: 656, height: 973),
                                           layer: 101, alpha: 1, bar: CGRect(x: 0, y: 0, width: 1512, height: 0)))
    }

    @Test func aPopoverOnAnotherDisplayUsesItsOwnBar() {
        for top in [CGFloat(-1080), 1080] {
            let otherBar = bar.offsetBy(dx: 0, dy: top)
            #expect(BarPopover.containsPointer(CGPoint(x: 1264, y: top + 100), window: popover.offsetBy(dx: 0, dy: top),
                                              layer: 25, alpha: 1, bar: otherBar))
            #expect(!BarPopover.containsPointer(CGPoint(x: 1264, y: top + 100),
                                               window: CGRect(x: 1000, y: top + 0.5, width: 656, height: 973),
                                               layer: 101, alpha: 1, bar: otherBar))
        }
    }

    @Test func aWindowElsewhereDoesNotHold() {
        #expect(!BarPopover.containsPointer(CGPoint(x: 500, y: 500), window: popover, layer: 25, alpha: 1, bar: bar))
    }

    @Test func invisibleFloatingAndScreenSizedWindowsDoNotHold() {
        #expect(!BarPopover.containsPointer(pointer, window: popover, layer: 25, alpha: 0.05, bar: bar))
        for layer in [3, 23, 103] {
            #expect(!BarPopover.containsPointer(pointer, window: popover, layer: layer, alpha: 1, bar: bar))
        }
        #expect(!BarPopover.containsPointer(pointer, window: CGRect(x: 1018, y: 28, width: 900, height: 626),
                                           layer: 25, alpha: 1, bar: bar))
        #expect(!BarPopover.containsPointer(pointer, window: CGRect(x: 1018, y: 28, width: 401, height: 1200),
                                           layer: 25, alpha: 1, bar: bar))
    }

    @Test func aPopoverAsTallAsATallDisplayHolds() {
        // Weather's popover is the display less the bar: 1131pt on a 1169pt
        // display, so 1402pt on a 1440pt one, over the fixed 1200.
        let weather = CGRect(x: 1018, y: 38, width: 380, height: 1402)
        let tallBar = CGRect(x: 0, y: 0, width: 2560, height: 38)
        #expect(BarPopover.containsPointer(pointer, window: weather, layer: 25, alpha: 1, bar: tallBar, displayHeight: 1440))
        #expect(!BarPopover.containsPointer(pointer, window: weather, layer: 25, alpha: 1, bar: tallBar))
        #expect(!BarPopover.containsPointer(pointer, window: CGRect(x: 1018, y: 38, width: 380, height: 1440),
                                           layer: 25, alpha: 1, bar: tallBar, displayHeight: 1440))
        let status = Int(CGWindowLevelForKey(.statusWindow))
        #expect(BarPopover.blocksConceal(window: weather, layer: status, alpha: 1, bars: [tallBar], displayHeight: 1440))
        #expect(!BarPopover.blocksConceal(window: weather, layer: status, alpha: 1, bars: [tallBar]))
    }
}


@Suite struct BarPopoverMenuHoldTests {
    private let popover = CGRect(x: 1018, y: 28, width: 401, height: 626)
    private let bar = CGRect(x: 0, y: 0, width: 1512, height: 33)
    private let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
    private let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))

    @Test func anUnhoveredPopoverStillHoldsConceal() {
        #expect(!BarPopover.containsPointer(CGPoint(x: 500, y: 500), window: popover,
                                           layer: statusLevel, alpha: 1, bar: bar))
        #expect(BarPopover.blocksConceal(window: popover, layer: statusLevel, alpha: 1, bars: [bar]))
    }

    @Test func aFadingPopoverHoldsUntilItIsInvisible() {
        #expect(BarPopover.blocksConceal(window: popover, layer: statusLevel, alpha: 0.02, bars: [bar]))
        #expect(!BarPopover.blocksConceal(window: popover, layer: statusLevel, alpha: 0.01, bars: [bar]))
    }

    @Test func residentHostsAndDetachedPanelsDoNotHold() {
        for top in [CGFloat(-40), 0, 0.5, 20, 46] {
            let window = CGRect(x: 1000, y: top, width: 656, height: 973)
            #expect(!BarPopover.blocksConceal(window: window, layer: statusLevel, alpha: 1, bars: [bar]))
        }
        for layer in [3, 24, 26, 102] {
            #expect(!BarPopover.blocksConceal(window: popover, layer: layer, alpha: 1, bars: [bar]))
        }
    }

    @Test func popoversUseTheirOwnDisplayBand() {
        for top in [CGFloat(-1080), 982] {
            let otherBar = bar.offsetBy(dx: 2000, dy: top)
            let otherPopover = popover.offsetBy(dx: 2000, dy: top)
            #expect(BarPopover.blocksConceal(window: otherPopover, layer: statusLevel, alpha: 1, bars: [bar, otherBar]))
            #expect(!BarPopover.blocksConceal(window: otherPopover, layer: statusLevel, alpha: 1, bars: [bar]))
            let host = CGRect(x: otherBar.minX + 1000, y: otherBar.minY, width: 400, height: 300)
            #expect(!BarPopover.blocksConceal(window: host, layer: statusLevel, alpha: 1, bars: [bar, otherBar]))
        }
        // Only a sliver reaches the staggered neighbour; its centre belongs to the first display.
        let left = CGRect(x: 0, y: 0, width: 1000, height: 33)
        let right = CGRect(x: 1000, y: 200, width: 1000, height: 33)
        let straddlingPanel = CGRect(x: 750, y: 228, width: 400, height: 300)
        #expect(!BarPopover.blocksConceal(window: straddlingPanel, layer: statusLevel, alpha: 1, bars: [left, right]))
        for height in [CGFloat(24), 32] {
            let fullscreenBar = CGRect(x: 0, y: 0, width: 1512, height: height)
            #expect(BarPopover.blocksConceal(window: popover, layer: statusLevel, alpha: 1, bars: [fullscreenBar]))
        }
    }

    @Test func anchorBoundariesUseTheWholeBandAndAHalfOpenDisplayEdge() {
        for top in [CGFloat(21), 45] {
            let window = CGRect(x: popover.minX, y: top, width: popover.width, height: popover.height)
            #expect(BarPopover.blocksConceal(window: window, layer: statusLevel, alpha: 1, bars: [bar]))
        }
        let atLeftEdge = CGRect(x: -200, y: 28, width: 400, height: 300)
        let atRightEdge = CGRect(x: 1312, y: 28, width: 400, height: 300)
        #expect(BarPopover.blocksConceal(window: atLeftEdge, layer: statusLevel, alpha: 1, bars: [bar]))
        #expect(!BarPopover.blocksConceal(window: atRightEdge, layer: statusLevel, alpha: 1, bars: [bar]))
    }

    @Test func nativeMenusKeepTheirExistingHoldAwayFromTheBar() {
        let contextMenu = CGRect(x: 100, y: 500, width: 200, height: 300)
        #expect(BarPopover.blocksConceal(window: contextMenu, layer: menuLevel, alpha: 1, bars: []))
        let largeMenu = CGRect(x: 0, y: 0, width: 1800, height: 1400)
        #expect(BarPopover.blocksConceal(window: largeMenu, layer: menuLevel, alpha: 1, bars: []))
        #expect(!BarPopover.blocksConceal(window: contextMenu, layer: menuLevel, alpha: 0.01, bars: []))
        for size in [CGSize(width: 20, height: 300), CGSize(width: 200, height: 12)] {
            #expect(!BarPopover.blocksConceal(window: CGRect(origin: contextMenu.origin, size: size),
                                             layer: menuLevel, alpha: 1, bars: []))
        }
    }

    @Test func sliversAndScreenSizedStatusWindowsDoNotHold() {
        for size in [CGSize(width: 20, height: 626), CGSize(width: 401, height: 12),
                     CGSize(width: 900, height: 626), CGSize(width: 401, height: 1200)] {
            let window = CGRect(origin: popover.origin, size: size)
            #expect(!BarPopover.blocksConceal(window: window, layer: statusLevel, alpha: 1, bars: [bar]))
        }
        #expect(!BarPopover.blocksConceal(window: popover, layer: statusLevel, alpha: 1, bars: []))
        #expect(!BarPopover.blocksConceal(window: CGRect(x: 1000, y: 1, width: 200, height: 300),
                                         layer: statusLevel, alpha: 1, bars: [.zero]))
    }
}
