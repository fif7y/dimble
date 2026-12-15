// AccessPaneTests.swift
// 27.3 renamed the list Dimble's grant sits in; 27.2 keeps its wording (#208).

import Foundation
import Testing
@testable import PelmetCore

struct AccessPaneTests {
    private func pane(_ major: Int, _ minor: Int, _ patch: Int = 0) -> AccessPane {
        .on(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch))
    }

    @Test func upTo272ItIsAccessibility() {
        #expect(pane(27, 0) == .accessibility)
        #expect(pane(27, 0, 1) == .accessibility)
        #expect(pane(27, 2) == .accessibility)
        #expect(pane(27, 2, 9) == .accessibility)
    }

    @Test func from273ItIsTheOverrideList() {
        #expect(pane(27, 3) == .protectionOverride)
        #expect(pane(27, 3, 1) == .protectionOverride)
        #expect(pane(27, 10) == .protectionOverride)
        #expect(pane(28, 0) == .protectionOverride)
    }
}
