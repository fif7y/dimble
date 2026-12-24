// SharedWalk.swift
// One walk of the bar at a time, and one waiting behind it that every caller
// who asks meanwhile shares.
//
// Each caller used to queue a walk of its own. With three displays and a Live
// Activity on, up to seven stood in line, each about a second long, and live
// mode waited for the last one (2026-12-24).

actor SharedWalk<Value: Sendable> {
    private var running = false
    private var next: Task<Value, Never>?
    private var idle: [CheckedContinuation<Void, Never>] = []
    /// How many callers have asked (the test waits for them all).
    private(set) var asked = 0

    /// A walk that starts after this call: the one waiting, or a new one.
    /// Never the one already running, which may have read the bar before what
    /// the caller wants to see.
    func run(_ walk: @escaping @Sendable () async -> Value) async -> Value {
        asked += 1
        if let next { return await next.value }
        let task = Task { await self.turn(walk) }
        next = task
        return await task.value
    }

    private func turn(_ walk: @Sendable () async -> Value) async -> Value {
        while running { await withCheckedContinuation { idle.append($0) } }
        running = true
        // From here on it reads the bar: whoever asks now gets the one after.
        next = nil
        let value = await walk()
        running = false
        let waiting = idle
        idle = []
        waiting.forEach { $0.resume() }
        return value
    }
}
