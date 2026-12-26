// ScreenCaptures.swift
// Every ScreenCaptureKit request Dimble makes goes through here (the dev
// panel shot aside), so one refusal stops them all. macOS answers each
// refused request with its "would like to record this computer's screen"
// dialog, and CGPreflightScreenCaptureAccess goes on saying yes to a process
// it said yes to: with the grant taken away under a running Dimble, the
// dialog came back about ten times in two minutes (#233).

import AppKit
import PelmetEngine
import ScreenCaptureKit

@MainActor
final class ScreenCaptures {
    static let shared = ScreenCaptures(
        preflight: { CGPreflightScreenCaptureAccess() },
        readAgain: { await ScreenCaptures.readInNewProcess() && !ScreenCaptures.debugRefuses }
    )

    /// macOS refused a request, and nothing has said since that the grant is
    /// back.
    private(set) var refused = false
    /// The grant went or came back.
    var onChange: (() -> Void)?

    private let preflight: () -> Bool
    private let readAgain: () async -> Bool
    private let poll: Duration
    /// Refusals after which the grant read as given all along.
    private var unexplained = 0
    private var loggedErrors: Set<String> = []

    init(preflight: @escaping () -> Bool, readAgain: @escaping () async -> Bool, poll: Duration = AppTiming.refusedGrantPoll) {
        self.preflight = preflight
        self.readAgain = readAgain
        self.poll = poll
    }

    var isGranted: Bool { !refused && preflight() }

    /// `defaults write app.fif7y.Pelmet pelmet.debug.refuseCaptures -bool YES`
    /// plays Screen Recording turned off under a running Dimble: macOS
    /// refuses, and the grant still reads as given.
    private static var debugRefuses: Bool { UserDefaults.standard.bool(forKey: "pelmet.debug.refuseCaptures") }
    private var debugRefusals = 0

    func run<T>(_ what: String, _ request: () async throws -> T) async throws -> T {
        guard isGranted else { throw SCStreamError(.userDeclined) }
        do {
            if Self.debugRefuses {
                debugRefusals += 1
                PelmetLog.log("screen: debug refusal \(debugRefusals) (\(what))")
                throw SCStreamError(.userDeclined)
            }
            return try await request()
        } catch let error as SCStreamError where error.code == .userDeclined {
            noteRefusal(what)
            throw error
        } catch {
            // Most callers drop the error: a refusal that came as another one
            // would leave no trace. Once each.
            let error = error as NSError
            if loggedErrors.insert("\(error.domain) \(error.code)").inserted {
                PelmetLog.log("screen: a capture failed (\(what)) — \(error.domain) \(error.code), \(error.localizedDescription)")
            }
            throw error
        }
    }

    private func noteRefusal(_ what: String) {
        // Requests already on their way are refused too.
        guard !refused else { return }
        refused = true
        PelmetLog.log("screen: macOS refused a capture (\(what)) — no more until Screen Recording is back")
        // The refusal's dialog was the ask.
        ScreenRecordingAccess.noteAsked()
        Task {
            onChange?()
            await waitForGrant()
        }
    }

    /// Asks a new process, which macOS gives the current answer and no
    /// dialog. A grant that never read as off is believed once: a refusal in
    /// passing must not cost the pictures until a relaunch, and a read that
    /// is wrong must not bring the dialog back for good. The first read comes
    /// at once: a grant given back from the dialog within a poll was off too.
    private func waitForGrant() async {
        var readOff = !(await readAgain())
        PelmetLog.log("screen: a new process reads Screen Recording as \(readOff ? "off" : "on")")
        while true {
            try? await Task.sleep(for: poll)
            guard await readAgain() else { readOff = true; continue }
            if !readOff {
                unexplained += 1
                guard unexplained == 1 else {
                    PelmetLog.log("screen: refused again with Screen Recording on — no captures until a relaunch")
                    return
                }
            }
            refused = false
            PelmetLog.log("screen: Screen Recording is \(readOff ? "back" : "on after all") — captures again")
            onChange?()
            return
        }
    }

    /// A child process is asked on Dimble's behalf, so this is Dimble's own
    /// grant. The helper answers with its exit status (`PelmetItems/main.swift`).
    private static func readInNewProcess() async -> Bool {
        let process = Process()
        process.executableURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/DimbleItems-Hidden.app/Contents/MacOS/DimbleItems-Hidden")
        process.arguments = [ScreenCaptures.readArgument]
        return await withCheckedContinuation { done in
            process.terminationHandler = { done.resume(returning: $0.terminationReason == .exit && $0.terminationStatus == 0) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                PelmetLog.log("screen: couldn't re-read the grant — \(error.localizedDescription)")
                done.resume(returning: false)
            }
        }
    }

    private static let readArgument = "--screen-recording"

    // MARK: Requests

    static func windows() async throws -> SCShareableContent {
        try await shared.run("windows") {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
    }

    static func still(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) async throws -> CGImage {
        try await shared.run("still") {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }

    static func start(_ stream: SCStream) async throws {
        try await shared.run("stream") { try await stream.startCapture() }
    }
}
