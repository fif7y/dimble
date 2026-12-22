import Foundation
import PelmetCore
import Testing
@testable import Pelmet

@MainActor
struct PicturePassCoverTests {
    /// With no clock in the walk nothing can say where a cover ends: hidden
    /// icons shown for their pictures would show on the bar.
    @Test func aPassWithNoCoverLeavesTheBarAloneAndLetsItGo() async {
        let appState = AppState()
        appState.screenRecordingGranted = true
        var showedIcons = false
        var finished = false
        let pass = Task { @MainActor in
            defer { finished = true }
            return await appState.transitions.picturePass([.hidden, .alwaysHidden])
        }
        while !finished {
            if appState.picturePassSections != nil { showedIcons = true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await pass.value == nil)
        #expect(!showedIcons)
        #expect(!appState.transitions.passInFlight)
    }
}
