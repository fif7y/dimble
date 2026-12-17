import Testing
@testable import PelmetCore

@Suite struct LiveActivityRowsTests {
    let shield = "System & App Protection Override"

    @Test func nowPlayingStaysListedWhenNothingPlays() {
        #expect(LiveActivityRows.names(running: [], turnedOff: [], nowPlaying: "Now Playing") == ["Now Playing"])
        #expect(LiveActivityRows.names(running: ["Sports"], turnedOff: [shield], nowPlaying: "Now Playing")
            == ["Now Playing", "Sports", shield])
    }

    @Test func itsRowDoesNotMoveWhenTheMusicStartsOrStops() {
        let playing = LiveActivityRows.names(running: ["Sports", "Now Playing"], turnedOff: [], nowPlaying: "Now Playing")
        let stopped = LiveActivityRows.names(running: ["Sports"], turnedOff: [], nowPlaying: "Now Playing")
        #expect(playing == ["Now Playing", "Sports"])
        #expect(stopped == playing)
    }

    @Test func turnedOffItIsListedOnce() {
        #expect(LiveActivityRows.names(running: [], turnedOff: ["Now Playing", shield], nowPlaying: "Now Playing")
            == ["Now Playing", shield])
        #expect(LiveActivityRows.names(running: ["Now Playing"], turnedOff: ["Now Playing"], nowPlaying: "Now Playing")
            == ["Now Playing"])
    }

    /// macOS 27.2 has no such pill, so it never gets a name there.
    @Test func withNoNameForItTheListIsWhatRunsAndWhatIsOff() {
        #expect(LiveActivityRows.names(running: ["Uber", "Sports"], turnedOff: [shield, "Sports", "myVW"], nowPlaying: nil)
            == ["Uber", "Sports", shield, "myVW"])
        #expect(LiveActivityRows.names(running: [], turnedOff: [], nowPlaying: nil).isEmpty)
    }
}
