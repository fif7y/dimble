import Testing
@testable import PelmetCore

@Suite struct PillIDTests {
    @Test func bothKindsOfPillAreToldByTheirPrefix() {
        #expect(PillID.isPill("live-activity-pill-com.apple.chrono.WidgetRenderer-Activities"))
        #expect(PillID.isPill("av-module-pill-5E9DE1A5-0000"))
    }

    @Test func anIconIsNoPill() {
        #expect(!PillID.isPill(nil))
        #expect(!PillID.isPill(""))
        #expect(!PillID.isPill("com.apple.menuextra.audiovideo"))
        #expect(!PillID.isPill("com.apple.menuextra.clock"))
    }
}
