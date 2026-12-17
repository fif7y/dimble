// RefusalCheck.swift
// Simpler requests, asked once after macOS refused to hide icons.

import Foundation
import PelmetCore

/// A reason alone may not say what macOS objects to. Asked again with less
/// (no app, Dimble alone, no system item), an accepted one means the request
/// is the problem, none means Dimble is: one user's log then settles it,
/// where each test build costs a day (macOS 27.4 beta 1, #212). Each accepted
/// request is dropped at once. Nothing here runs while macOS says yes.
enum RefusalCheck {
    static func run(bundles: [String]) async {
        PelmetLog.log("refusal: asking \(AssessmentMode.apiDescription.split(whereSeparator: \.isWhitespace).joined(separator: " "))")
        let own = [Bundle.main.bundleIdentifier ?? "app.fif7y.Pelmet"]
        for (name, system, apps) in [
            ("no app", SystemItem.allCases, []), ("Dimble alone", SystemItem.allCases, own), ("the same \(bundles.count) apps, no system item", [], bundles),
        ] {
            let box = AgentBarEngine.ActivationBox()
            let handle = AssessmentMode.activate(allowing: system, bundleIDs: apps) { box.resolve(ActivationOutcome(error: $0)) }
            let outcome = handle == nil ? .noAnswer : await box.wait(deadline: .seconds(EngineTiming.activationDeadline))
            handle?.invalidate()
            PelmetLog.log("refusal: with \(name) → \(handle == nil ? "couldn't ask" : outcome.text)")
        }
    }
}
