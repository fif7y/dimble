/// The pills Settings lists a switch for, by the name macOS gives each.
public enum LiveActivityRows {
    /// What runs now, in the bar's order, then what's turned off: the list
    /// prunes itself as activities end. Now Playing is the exception, always
    /// there and always first: it comes and goes with the music all day, and
    /// a switch that's gone when you look for it reads as a bug (#184).
    ///
    /// `nowPlaying`: its name, nil until macOS has shown it once.
    public static func names(running: [String], turnedOff: Set<String>, nowPlaying: String?) -> [String] {
        let pinned = nowPlaying.map { [$0] } ?? []
        let others = running.filter { $0 != nowPlaying }
        return pinned + others + turnedOff.subtracting(pinned + others).sorted()
    }
}
