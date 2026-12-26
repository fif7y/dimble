// ScreenCapturesTests.swift
// Screen Recording turned off under a running Dimble (#233): macOS answers
// each refused request with its dialog.

import ScreenCaptureKit
import Testing
@testable import Pelmet

@MainActor struct ScreenCapturesTests {
    /// The grant as a new process reads it, and what macOS answers.
    final class Mac {
        var on = true, refuses = false, asked = 0
        func answer() throws { asked += 1; if refuses { throw SCStreamError(.userDeclined) } }
    }

    func captures(_ mac: Mac, poll: Duration = .milliseconds(5)) -> ScreenCaptures {
        ScreenCaptures(preflight: { true }, readAgain: { mac.on }, poll: poll)
    }

    func waits(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func afterARefusalNothingAsksAgain() async {
        let mac = Mac(), captures = captures(mac, poll: .seconds(60))
        mac.refuses = true
        for _ in 0..<20 { _ = try? await captures.run("windows") { try mac.answer() } }
        #expect(mac.asked == 1)
        #expect(!captures.isGranted)
    }

    /// Any other failure (a display gone, a stream that couldn't start) says
    /// nothing about the grant.
    @Test func anotherFailureKeepsAsking() async {
        let captures = captures(Mac(), poll: .seconds(60))
        var asked = 0
        for _ in 0..<3 {
            _ = try? await captures.run("windows") { asked += 1; throw SCStreamError(.failedToStart) }
        }
        #expect(asked == 3)
        #expect(captures.isGranted)
    }

    @Test func withoutTheGrantNothingAsks() async {
        let captures = ScreenCaptures(preflight: { false }, readAgain: { false })
        var asked = 0
        _ = try? await captures.run("windows") { asked += 1 }
        #expect(asked == 0)
        #expect(!captures.refused)
    }

    @Test func capturesComeBackWithTheGrant() async {
        let mac = Mac(), captures = captures(mac)
        var told: [Bool] = []
        captures.onChange = { [unowned captures] in told.append(captures.isGranted) }
        // Off, back on, twice: each time it's off is a real one.
        for round in 1...2 {
            mac.on = false; mac.refuses = true
            _ = try? await captures.run("windows") { try mac.answer() }
            try? await Task.sleep(for: .milliseconds(60))
            #expect(captures.refused)
            mac.on = true; mac.refuses = false
            await waits { !captures.refused }
            #expect(captures.isGranted)
            #expect(told.count == round * 2)
        }
        #expect(told == [false, true, false, true])
        #expect(mac.asked == 2)
    }

    /// Refused with the grant on: tried again once, then left alone.
    @Test func aRefusalWithTheGrantOnIsBelievedOnce() async {
        let mac = Mac(), captures = captures(mac)
        mac.refuses = true
        _ = try? await captures.run("windows") { try mac.answer() }
        await waits { !captures.refused }
        #expect(captures.isGranted)
        for _ in 0..<5 {
            _ = try? await captures.run("windows") { try mac.answer() }
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(captures.refused)
        #expect(mac.asked == 2)
    }

    /// Turned back on from the dialog before the first poll: each one was
    /// still a real off, however often it happens.
    @Test func aQuickGrantIsNotARefusalInPassing() async {
        let mac = Mac(), captures = captures(mac, poll: .milliseconds(80))
        for _ in 0..<3 {
            mac.on = false; mac.refuses = true
            _ = try? await captures.run("windows") { try mac.answer() }
            try? await Task.sleep(for: .milliseconds(20))
            mac.on = true; mac.refuses = false
            await waits { !captures.refused }
            #expect(captures.isGranted)
        }
    }
}
