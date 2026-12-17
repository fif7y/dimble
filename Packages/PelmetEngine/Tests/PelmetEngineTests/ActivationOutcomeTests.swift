import Foundation
import Testing
@testable import PelmetEngine

/// A refusal's reason reaches the log (#212): macOS's words, and the errors
/// behind the outer one.
@Suite struct ActivationOutcomeTests {
    @Test func noErrorIsGranted() {
        #expect(ActivationOutcome(error: nil) == .granted)
    }

    @Test func aRefusalKeepsDomainCodeAndText() {
        let error = NSError(domain: "MBError", code: 3, userInfo: [NSLocalizedDescriptionKey: "Not permitted"])
        #expect(ActivationOutcome(error: error) == .refused("MBError 3: Not permitted"))
    }

    @Test func theErrorBehindItFollows() {
        let behind = NSError(domain: NSPOSIXErrorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing entitlement"])
        let error = NSError(domain: "MBError", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "Activation failed", NSDebugDescriptionErrorKey: "denied by policy", NSUnderlyingErrorKey: behind,
        ])
        #expect(ActivationOutcome.reason(error) == "MBError 3: Activation failed / denied by policy ← NSPOSIXErrorDomain 1: Missing entitlement")
    }
}
