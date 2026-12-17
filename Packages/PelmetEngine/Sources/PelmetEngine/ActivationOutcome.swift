// ActivationOutcome.swift
// What macOS answered when asked to hide icons.

import Foundation

/// A refusal used to reach the log as "FAILED" alone: macOS 27.4 beta 1
/// refuses every time, and three users' logs couldn't say why (#212).
public enum ActivationOutcome: Equatable, Sendable {
    case granted
    /// macOS's own reason.
    case refused(String)
    /// No answer before the deadline.
    case noAnswer

    public init(error: Error?) {
        self = error.map { .refused(Self.reason($0)) } ?? .granted
    }

    /// As the log says it.
    var text: String {
        switch self {
        case .granted: "accepted"
        case .refused(let reason): "macOS refused: \(reason)"
        case .noAnswer: "no answer"
        }
    }

    /// Domain, code and text, then the error behind it and the one behind
    /// that: the outer one often only says that it failed.
    static func reason(_ error: Error) -> String {
        var parts: [String] = []
        var next: Error? = error
        while let error = next as NSError?, parts.count < 4 {
            var texts = [error.localizedDescription]
            for key in [NSLocalizedFailureReasonErrorKey, NSDebugDescriptionErrorKey] {
                if let text = error.userInfo[key] as? String, !texts.contains(where: { $0.contains(text) }) { texts.append(text) }
            }
            parts.append("\(error.domain) \(error.code): \(texts.joined(separator: " / "))")
            next = error.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return parts.joined(separator: " ← ")
    }
}
