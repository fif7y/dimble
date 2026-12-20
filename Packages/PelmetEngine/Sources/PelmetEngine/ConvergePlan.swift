// ConvergePlan.swift
// The pure decision half of AgentBarEngine.converge(): everything that can
// be computed from inputs without touching AX, the private API, or actor
// state. The actor gathers inputs, calls `compute`, and executes the plan —
// which is what makes the engine's brain unit-testable.

import Foundation
import PelmetCore

struct ConvergePlan: Equatable {
    /// Carried concealed IDs that must be dropped, with reasons (for logging).
    var stale: [ItemID: ItemIdentityResolver.StaleReason]
    /// Live ∪ surviving carried — the "existing" set convergence reasons over.
    var observedIDs: [ItemID]
    /// Bundles the assertion must conceal.
    var concealable: Set<String>
    /// System items leaving the system allowlist.
    var hiddenSystem: Set<SystemItem>
    /// System items staying on the allowlist.
    var allowedSystem: [SystemItem]
    /// True when there is nothing to hide and extras may return, or a lift
    /// asks for the assertion to go: drop it entirely instead of swapping.
    var dropAssertion: Bool
    /// The bundle allowlist for the new assertion (empty when dropping).
    var allowedBundles: Set<String>
    /// The concealed set to stamp on the snapshot after the swap.
    var concealed: Set<ItemID>
    /// Third-party items carried, no longer concealed only because their
    /// section is out. The engine carries them into the next converge with
    /// the concealed set: a full reveal can push an icon behind the native
    /// «, out of the AX tree, and the conceal after it found it neither
    /// live nor carried, so presses and presence checks lost it (review
    /// ALT-1). Pruned like any carried id (app quit, stale alias), and let
    /// go when an item press finds no icon for it with the « expanded
    /// (AgentBarEngine.forget).
    var setAside: Set<ItemID>

    static func compute(
        model: SectionModel,
        liveIDs: Set<ItemID>,
        carriedConcealed: Set<ItemID>,
        runningBundles: Set<String>,
        revealedSections: Set<PelmetCore.Section>,
        revealedItems: Set<ItemID> = [],
        steadyExtras: Bool,
        lifted: Bool = false,
        pillsWantBar: Bool = false,
        exemptBundles: Set<String>
    ) -> ConvergePlan {
        let stale = ItemIdentityResolver.staleCarriedIDs(
            carried: carriedConcealed,
            liveIDs: liveIDs,
            runningBundles: runningBundles,
            exemptBundles: exemptBundles
        )
        let carried = carriedConcealed.subtracting(stale.keys)
        let observedIDs = Array(liveIDs.union(carried))
        var concealable = model.concealableBundleIDs(
            observedItems: observedIDs,
            revealing: revealedSections
        )
        // The model's word, independent of observation: a bundle ASSIGNED to
        // a non-revealed section stays concealable while its app runs, even
        // when its item is neither live (it's concealed — that's the point)
        // nor carried (the carried set is bookkeeping and can be lost). An
        // observation-only plan computed concealable=[] whenever carried
        // dropped, swapped in an allow-all assertion, and flashed every
        // hidden section until the correcting converge landed.
        let mustShow = model.mustShowBundles(
            observedItems: observedIDs,
            revealing: revealedSections
        )
        for (id, section) in model.assignments {
            guard section != .visible, !revealedSections.contains(section),
                  let bundle = id.bundleID,
                  runningBundles.contains(bundle),
                  !exemptBundles.contains(bundle),
                  !mustShow.contains(bundle)
            else { continue }
            concealable.insert(bundle)
        }

        // Single items revealed on their own (a press): their bundle comes
        // back, their section stays concealed.
        for id in revealedItems {
            if let bundle = id.bundleID { concealable.remove(bundle) }
        }
        let revealedSystem = Set(revealedItems.compactMap { MenuBarPolicy.systemItem(for: $0) })

        // System items assigned to a non-revealed section leave the system
        // allowlist — this is how Sound/battery/etc. become hideable. An
        // explicit `.visible` assignment must never hide (that section is by
        // definition never "revealed" — it's always on screen).
        let hiddenSystem = Set(model.assignments.compactMap { id, section -> SystemItem? in
            guard section != .visible, !revealedSections.contains(section) else { return nil }
            guard let system = MenuBarPolicy.systemItem(for: id), !revealedSystem.contains(system) else { return nil }
            return system
        })
        let allowedSystem = SystemItem.allCases.filter { !hiddenSystem.contains($0) }

        // A lift (#106) lets it go whatever is assigned where: MenuBarAgent
        // keeps Live Activity pills off the bar under ANY assertion, an
        // allow-all one included. With nothing of the user's to hide, steady
        // extras alone don't keep it while an activity runs (#218): live mode
        // has no « to draw the pills beside, and a recording's Stop button
        // would be out of reach until Dimble quits.
        // "Nothing of the user's" is the model's word, not this pass's: a
        // full reveal also leaves `concealable` empty, and dropping there
        // turned every hover into an extras flash and a fresh assertion.
        let onlyExtras = concealable.isEmpty && hiddenSystem.isEmpty
        let userHidesNothing = !model.assignments.contains { id, section in
            guard section != .visible else { return false }
            // macOS's own icons first: their bundle, MenuBarAgent, is exempt.
            if MenuBarPolicy.systemItem(for: id) != nil { return true }
            if let bundle = id.bundleID {
                return runningBundles.contains(bundle) && !exemptBundles.contains(bundle)
            }
            return false
        }
        let dropAssertion = lifted || (onlyExtras && (!steadyExtras || (pillsWantBar && userHidesNothing)))

        // Allowlist = every third-party bundle except the concealable. Built
        // from ALL running apps, not just observed items — a bundle without a
        // status item is a harmless allow, and it means an app launched after
        // this converge shows its new icon instead of being swallowed.
        var allowedBundles = Set<String>()
        if !dropAssertion {
            for id in observedIDs {
                if let bundle = id.bundleID, !concealable.contains(bundle) {
                    allowedBundles.insert(bundle)
                }
            }
            for bundle in runningBundles where !concealable.contains(bundle) {
                allowedBundles.insert(bundle)
            }
        }

        let concealed = Set(observedIDs.filter { id in
            if let system = MenuBarPolicy.systemItem(for: id) {
                return hiddenSystem.contains(system)
            }
            guard let bundle = id.bundleID else { return false }
            return concealable.contains(bundle)
        })

        let setAside = Set(carried.filter { id in
            guard let bundle = id.bundleID, !exemptBundles.contains(bundle),
                  !concealed.contains(id) else { return false }
            return revealedSections.contains(model.section(of: id))
        })

        return ConvergePlan(
            stale: stale,
            observedIDs: observedIDs,
            concealable: concealable,
            hiddenSystem: hiddenSystem,
            allowedSystem: allowedSystem,
            dropAssertion: dropAssertion,
            allowedBundles: allowedBundles,
            concealed: dropAssertion ? [] : concealed,
            setAside: setAside
        )
    }
}
