// PillFit.swift
// Which of live mode's pill copies fit in the cover, side by side. A pill
// that isn't whole isn't drawn: on a 1512 pt display the hidden icons coming
// out left the cover 52 pt between the notch and them, and a 61 pt Now
// Playing pill lost its left end at the notch (#222, 1.2.0-beta.9).

import Foundation

public enum PillFit {
    public struct Pill: Equatable, Sendable {
        public var width: Double
        public var since: Date
        public init(width: Double, since: Date) {
            self.width = width; self.since = since
        }
    }

    /// The pills to draw, as indices in the given order. The ones that
    /// started first go first. `margin` is kept free at the cover's start,
    /// but a pill on its own may use it.
    public static func keep(_ pills: [Pill], gap: Double, room: Double, margin: Double) -> [Int] {
        var fit = Array(pills.indices)
        func need() -> Double { fit.reduce(0) { $0 + pills[$1].width } + gap * Double(max(0, fit.count - 1)) }
        while !fit.isEmpty, need() > room - (fit.count > 1 ? margin : 0) {
            guard let oldest = fit.min(by: { (pills[$0].since, $0) < (pills[$1].since, $1) }) else { break }
            fit.removeAll { $0 == oldest }
        }
        return fit
    }
}
