import Foundation
import Testing
@testable import PelmetEngine

@Suite struct SharedWalkTests {
    /// Walks that wait to be let go, numbered in the order they start.
    actor Bar {
        private(set) var started = 0
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false
        func walk() async -> Int {
            started += 1
            let mine = started
            if !open { await withCheckedContinuation { held.append($0) } }
            return mine
        }
        func letGo() {
            open = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    @Test(.timeLimit(.minutes(1))) func callersBehindARunningWalkShareTheNextOne() async {
        let bar = Bar(), walks = SharedWalk<Int>()
        let first = Task { await walks.run { await bar.walk() } }
        while await bar.started < 1 { await Task.yield() }
        let rest = (0..<6).map { _ in Task { await walks.run { await bar.walk() } } }
        while await walks.asked < 7 { await Task.yield() }
        // One at a time: nothing else reads the bar meanwhile.
        #expect(await bar.started == 1)
        await bar.letGo()
        #expect(await first.value == 1)
        // Six callers, one walk, and never the one that was running.
        for task in rest { #expect(await task.value == 2) }
        #expect(await bar.started == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aCallAfterAWalkGetsItsOwn() async {
        let bar = Bar(), walks = SharedWalk<Int>()
        await bar.letGo()
        #expect(await walks.run { await bar.walk() } == 1)
        #expect(await walks.run { await bar.walk() } == 2)
    }
}
