import Testing
@testable import PelmetCore

@Suite struct MovePlanTests {
    let chevron = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.StatusItem")
    let a = ItemID.bundleKey("com.a"), b = ItemID.bundleKey("com.b"), c = ItemID.bundleKey("com.c")
    let d = ItemID.bundleKey("com.d"), v1 = ItemID.bundleKey("com.v1"), v2 = ItemID.bundleKey("com.v2")

    var roster: Roster {
        Roster(members: [a: .hidden, b: .hidden, c: .hidden, d: .alwaysHidden])
    }

    @Test func alreadyInOrderPlansNothing() {
        let plan = MovePlan.compute(
            bar: [d, a, b, c, chevron, v1, v2],
            edits: OrderEdits(order: [.hidden: [a, b, c]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves.isEmpty)
        #expect(plan.skipped.isEmpty)
    }

    @Test func oneItemOutOfPlaceIsOneMove() {
        // c drawn first: moving c alone beats moving a and b.
        let plan = MovePlan.compute(
            bar: [a, b, c, chevron, v1],
            edits: OrderEdits(order: [.hidden: [c, a, b]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves == [Move(item: c, after: nil, before: a)])
    }

    @Test func aTieDragsTheDroppedIcon() {
        // b dropped after c, or c dropped before b: one move either way, and
        // it is the icon the person dropped (Wi-Fi vs Sconce, 2026-10-12).
        let bar = [a, b, c, chevron, v1]
        let droppedB = MovePlan.compute(
            bar: bar, edits: OrderEdits(order: [.hidden: [a, c, b]], dropped: [b]),
            roster: roster, chevron: chevron
        )
        #expect(droppedB.moves == [Move(item: b, after: c, before: chevron)])
        let droppedC = MovePlan.compute(
            bar: bar, edits: OrderEdits(order: [.hidden: [a, c, b]], dropped: [c]),
            roster: roster, chevron: chevron
        )
        #expect(droppedC.moves == [Move(item: c, after: a, before: b)])
    }

    @Test func aDroppedIconNeverCostsAnExtraMove() {
        let plan = MovePlan.compute(
            bar: [a, b, c, chevron, v1],
            edits: OrderEdits(order: [.hidden: [c, a, b]], dropped: [a]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves == [Move(item: c, after: nil, before: a)])
    }

    @Test func reversalMovesAllButOne() {
        let plan = MovePlan.compute(
            bar: [a, b, c, chevron],
            edits: OrderEdits(order: [.hidden: [c, b, a]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves.count == 2)
        #expect(plan.moves.map(\.item).contains(a) == false || plan.moves.map(\.item).contains(c) == false)
    }

    @Test func interleavedVisibleItemCrossesTheChevron() {
        // Interleaved bar: v1 sits inside the hidden run. The plan is the
        // whole bar, so v1 is a move to its side even with no edit for
        // Visible; the hidden edit orders a and b with section-mate bounds.
        let plan = MovePlan.compute(
            bar: [b, v1, a, chevron, v2],
            edits: OrderEdits(order: [.hidden: [a, b]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves.contains(Move(item: v1, after: chevron, before: v2)))
        let hiddenMoves = plan.moves.filter { $0.item != v1 }
        #expect(hiddenMoves.map(\.item) == [a] || hiddenMoves.map(\.item) == [b])
        #expect(hiddenMoves.first?.after == nil || hiddenMoves.first?.before == chevron)
    }

    @Test func groupingAloneIsAMoveWithNoEdit() {
        // No drawing at all: an icon on the wrong side of the chevron still
        // counts (Apply lights up), a grouped bar plans nothing.
        let misplaced = MovePlan.compute(bar: [a, v1, b, chevron, v2], edits: OrderEdits(), roster: roster, chevron: chevron)
        #expect(misplaced.moves == [Move(item: v1, after: chevron, before: v2)])
        let grouped = MovePlan.compute(bar: [d, a, b, chevron, v1, v2], edits: OrderEdits(), roster: roster, chevron: chevron)
        #expect(grouped.moves.isEmpty)
    }

    @Test func unlistedMembersFollowTheDrawnOnes() {
        // Editor listed only b before a; c (unlisted) keeps its place after.
        let plan = MovePlan.compute(
            bar: [a, b, c, chevron],
            edits: OrderEdits(order: [.hidden: [b, a]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves == [Move(item: b, after: nil, before: a)])
    }

    @Test func offScreenAndPinnedAndOwnAreSkippedNotPlanned() {
        let siri = ItemID.bundleKey("com.apple.systemuiserver")
        let sep = ItemID.status(bundle: "app.fif7y.Pelmet", title: "Pelmet.Separator.X")
        var members = roster.members
        members[siri] = .hidden; members[sep] = .hidden
        let plan = MovePlan.compute(
            bar: [siri, sep, b, a, chevron],          // c is behind « (no frame)
            edits: OrderEdits(order: [.hidden: [c, a, b, siri, sep]]),
            roster: Roster(members: members), chevron: chevron,
            pinned: [siri], ownItems: [sep]
        )
        #expect(plan.skipped.contains { $0.0 == c && $0.1 == .notOnScreen })
        #expect(plan.skipped.contains { $0.0 == siri && $0.1 == .pinned })
        #expect(plan.skipped.contains { $0.0 == sep && $0.1 == .ownItem })
        #expect(plan.moves.allSatisfy { ![c, siri, sep].contains($0.item) })
    }

    // The clock drawn into Hidden still ends the bar: the visible icons left
    // of it are in place, not "after the clock".
    @Test func endPinnedItemInHiddenIsNoBound() {
        let clock = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.clock")
        var members = roster.members
        members[clock] = .hidden
        let plan = MovePlan.compute(
            bar: [c, chevron, v1, v2, clock],
            edits: OrderEdits(order: [.hidden: [c, clock]]),
            roster: Roster(members: members), chevron: chevron,
            pinned: [clock]
        )
        #expect(plan.moves.isEmpty)
        #expect(plan.skipped.contains { $0.0 == clock && $0.1 == .pinned })
    }

    @Test func tidyGroupsAroundTheChevronWithoutMovingIt() {
        // v1 parked in the hidden run, a and d parked right of the chevron.
        // Tidy is two runs around the chevron anchor: concealable [d, b, c, a]
        // (always-hidden first, then Hidden in bar order) and visible [v1, v2].
        let plan = MovePlan.compute(
            bar: [b, v1, c, chevron, a, v2, d],
            edits: OrderEdits(),
            roster: roster, chevron: chevron
        )
        let moved = Set(plan.moves.map(\.item))
        #expect(!moved.contains(chevron))
        // b, c, the chevron and v2 already read in order; d, a and v1 move
        // (v1 sits inside the hidden run and must cross the chevron).
        #expect(moved == [d, a, v1])
        #expect(plan.moves.contains(Move(item: v1, after: chevron, before: v2)))
        #expect(plan.moves.contains(Move(item: d, after: nil, before: b)))
        #expect(plan.moves.contains(Move(item: a, after: c, before: chevron)))
    }

    @Test func tidyUsesTheDrawnOrderForEditedSections() {
        let plan = MovePlan.compute(
            bar: [a, b, chevron, v1],
            edits: OrderEdits(order: [.hidden: [b, a]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves == [Move(item: b, after: nil, before: a)] || plan.moves == [Move(item: a, after: b, before: chevron)])
    }

    @Test func heaviestIncreasingPicksTheLongestRunAndKeepsHeavyMembers() {
        #expect(MovePlan.heaviestIncreasing([2, 0, 1, 3]) == [1, 2, 3])
        #expect(MovePlan.heaviestIncreasing([0, 1, 2]) == [0, 1, 2])
        #expect(MovePlan.heaviestIncreasing([2, 1, 0]).count == 1)
        // A heavy member out of place wins over the longer light run around it.
        #expect(MovePlan.heaviestIncreasing([1, 2, 0], weights: [1, 1, 10]) == [2])
    }

    @Test func nothingIsAimedPastThePinnedEnd() {
        // Gab's bar, 2026-09-25: the order kept Camera after the clock, and a
        // drop before Camera drew One Thing there too. Both land left of CC.
        let cc = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.controlcenter")
        let clock = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.clock")
        var members = roster.members
        for id in [v1, v2, cc, clock] { members[id] = .visible }
        let plan = MovePlan.compute(
            bar: [c, chevron, v2, v1, cc, clock],
            edits: OrderEdits(order: [.visible: [v2, cc, clock, v1]]),
            roster: Roster(members: members), chevron: chevron,
            pinned: [cc, clock]
        )
        #expect(plan.moves.isEmpty)
        let drop = MovePlan.compute(
            bar: [c, chevron, a, v2, v1, cc, clock],
            edits: OrderEdits(order: [.visible: [v2, cc, clock, a, v1]]),
            roster: Roster(members: members.merging([a: .visible]) { $1 }), chevron: chevron,
            pinned: [cc, clock]
        )
        // One swap of a and v2 (either may move), never a slot past CC.
        #expect(drop.moves.count == 1)
        #expect(drop.moves.allSatisfy { $0.after != clock && $0.after != cc && $0.before != nil })
    }

    @Test func pinnedHostMidBarIsOrderedAround() {
        // Pinned host sits between b and a; editor wants a, host, b.
        // The host never moves: a and b each cross it.
        let host = ItemID.bundleKey("com.apple.systemuiserver")
        var members = roster.members; members[host] = .hidden
        let plan = MovePlan.compute(
            bar: [b, host, a, chevron],
            edits: OrderEdits(order: [.hidden: [a, host, b]]),
            roster: Roster(members: members), chevron: chevron, pinned: [host]
        )
        #expect(Set(plan.moves.map(\.item)) == [a, b])
        #expect(plan.moves.contains(Move(item: a, after: nil, before: host)))
        #expect(plan.moves.contains(Move(item: b, after: host, before: chevron)))
        #expect(plan.skipped.contains { $0.0 == host && $0.1 == .pinned })
    }

    @Test func staleEntryInAnotherSectionDoesNotDuplicateTheRun() {
        // c was drawn in hidden, then moved to visible: the hidden edit still
        // lists it. Tidy must plan one run without c twice (this trapped).
        var roster = roster
        roster.assign(c, to: .visible)
        let plan = MovePlan.compute(
            bar: [d, a, b, c, chevron, v1],
            edits: OrderEdits(order: [.hidden: [c, a, b], .visible: [c, v1]]),
            roster: roster, chevron: chevron
        )
        #expect(plan.moves == [Move(item: c, after: chevron, before: v1)])
    }

    @Test func boundsAreKeptItemsOrEarlierMovers() {
        // Bar: c, a, b, d? — desired a, b, c means c moves; but with two
        // movers each bound must already be in place when its drag runs.
        // bar [b, c, a], desired [a, b, c]: keep one of them (say b or c),
        // the movers' bounds are never a not-yet-moved item.
        let plan = MovePlan.compute(
            bar: [b, c, a, chevron],
            edits: OrderEdits(order: [.hidden: [a, b, c]]),
            roster: roster, chevron: chevron
        )
        let movers = plan.moves.map(\.item)
        var placed = Set([b, c, a, chevron]).subtracting(movers)
        for move in plan.moves {
            if let after = move.after { #expect(placed.contains(after)) }
            if let before = move.before { #expect(placed.contains(before) && !movers.contains(before)) }
            placed.insert(move.item)
        }
    }

    // MARK: - Keep sections grouped (#80)

    @Test func straysAreTheIconsOnTheWrongSide() {
        // a hidden right of the chevron, v1 visible left of it.
        let bar = [b, v1, chevron, a, v2]
        let strays = MovePlan.strays(bar: bar, roster: roster, chevron: chevron)
        #expect(strays == [v1, a])
    }

    @Test func aGroupedBarHasNoStraysAndNoChevronMeansNone() {
        #expect(MovePlan.strays(bar: [d, a, b, chevron, v1, v2], roster: roster, chevron: chevron).isEmpty)
        #expect(MovePlan.strays(bar: [v1, a, v2], roster: roster, chevron: nil).isEmpty)
        // A chevron that is not on the bar is no boundary either.
        #expect(MovePlan.strays(bar: [v1, a, v2], roster: roster, chevron: chevron).isEmpty)
    }

    @Test func pinnedAndExemptItemsAreNeverStrays() {
        let bar = [a, chevron, b, v1]
        #expect(MovePlan.strays(bar: bar, roster: roster, chevron: chevron, pinned: [b]).isEmpty)
        #expect(MovePlan.strays(bar: bar, roster: roster, chevron: chevron, exempt: [b]).isEmpty)
    }

    @Test func aHiddenStrayLandsAtTheChevronEndOfItsSection() {
        // Relaunched hidden icon came back right of the chevron.
        let plan = MovePlan.strayPlan(bar: [a, chevron, v1, b, v2], roster: roster, chevron: chevron)
        #expect(plan.moves == [Move(item: b, after: a, before: chevron)])
        #expect(plan.skipped.isEmpty)
    }

    @Test func anAlwaysHiddenStrayGoesBeforeTheHiddenRun() {
        let plan = MovePlan.strayPlan(bar: [a, b, chevron, v1, d], roster: roster, chevron: chevron)
        #expect(plan.moves == [Move(item: d, after: nil, before: a)])
    }

    @Test func aVisibleStrayLandsRightOfTheChevron() {
        let plan = MovePlan.strayPlan(bar: [a, v1, b, chevron, v2], roster: roster, chevron: chevron)
        #expect(plan.moves == [Move(item: v1, after: chevron, before: v2)])
    }

    @Test func theStrayPlanNeverReSortsASection() {
        // Hidden is a, b left of the chevron but Always Hidden d sits
        // between them (an order the whole-bar run would fix) and c strays:
        // only c moves.
        let plan = MovePlan.strayPlan(bar: [a, d, b, chevron, c, v1], roster: roster, chevron: chevron)
        #expect(plan.moves.map(\.item) == [c])
    }

    @Test func aGroupedBarPlansNothing() {
        let plan = MovePlan.strayPlan(bar: [d, a, b, chevron, v1, v2], roster: roster, chevron: chevron)
        #expect(plan.moves.isEmpty)
    }

    @Test func manyStraysAreEachAMoveAndOnlyStrays() {
        let plan = MovePlan.strayPlan(bar: [v1, a, chevron, b, c, v2], roster: roster, chevron: chevron)
        #expect(Set(plan.moves.map(\.item)) == [v1, b, c])
    }

    // MARK: - Keep sections grouped: drawn slots (#80)

    @Test func anEditorStrayLandsInTheSlotItWasDroppedIn() {
        // c dropped between a and b in the editor: Hidden is drawn [a, c, b].
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c, v1], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [a, c, b]])
        )
        #expect(plan.moves == [Move(item: c, after: a, before: b)])
        #expect(plan.placements[c] == .drawn)
    }

    @Test func aStrayDrawnLastLandsAfterItsDrawnPredecessor() {
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [a, b, c]])
        )
        #expect(plan.moves == [Move(item: c, after: b, before: chevron)])
        #expect(plan.placements[c] == .drawn)
    }

    @Test func aVisibleStrayLandsInItsDrawnSlotNotAtTheChevron() {
        let v3 = ItemID.bundleKey("com.v3")
        let plan = MovePlan.strayPlan(
            bar: [a, v1, chevron, v2, v3], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.visible: [v2, v1, v3]])
        )
        #expect(plan.moves == [Move(item: v1, after: v2, before: v3)])
    }

    @Test func aMissingDrawnNeighbourFallsToTheNearestOneThatIsThere() {
        let ghost = ItemID.bundleKey("com.ghost")
        // Drawn [a, c, ghost, b]: ghost is not on the bar, b is.
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [a, c, ghost, b]])
        )
        #expect(plan.moves == [Move(item: c, after: a, before: b)])
        #expect(plan.placements[c] == .drawn)
    }

    @Test func aPinnedOrStrayNeighbourIsNoSlot() {
        // b is pinned and d belongs to another section: neither is a
        // neighbour for c, so it goes before a.
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c, d], roster: roster, chevron: chevron, pinned: [b],
            edits: OrderEdits(order: [.hidden: [c, b, d, a]])
        )
        #expect(plan.moves.first { $0.item == c } == Move(item: c, after: nil, before: a))
    }

    @Test func noUsableDrawnNeighbourFallsBackToTheChevronEnd() {
        let ghost = ItemID.bundleKey("com.ghost")
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [ghost, c]])
        )
        #expect(plan.moves == [Move(item: c, after: b, before: chevron)])
        #expect(plan.placements[c] == .drawnUnavailable)
    }

    @Test func aStrayWithNoEditKeepsTheChevronEnd() {
        // The drawing is about a and b only (a pending reorder): c, a fresh
        // registration, is not in it.
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [b, a]])
        )
        #expect(plan.moves == [Move(item: c, after: b, before: chevron)])
        #expect(plan.placements[c] == .chevronEdge)
    }

    @Test func pendingReordersOfOthersAreNeverPlanned() {
        // Hidden is drawn [b, a, c] with a and b in the wrong order on the
        // bar: only c moves.
        let plan = MovePlan.strayPlan(
            bar: [a, b, chevron, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [b, a, c]])
        )
        #expect(plan.moves.map(\.item) == [c])
    }

    @Test func twoStraysDrawnIntoOneGapChainInDrawnOrder() {
        // c, then b, dropped one after the other, both right of the chevron.
        let plan = MovePlan.strayPlan(
            bar: [a, chevron, b, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [a, c, b]])
        )
        #expect(plan.moves == [
            Move(item: c, after: a, before: chevron),
            Move(item: b, after: c, before: chevron),
        ])
    }

    @Test func aDrawnStrayDoesNotBoundTheOnesWithoutADrawing() {
        // c is drawn into the gap before a; b was never drawn and takes the
        // chevron end, bounded by items that stay, not by c.
        let plan = MovePlan.strayPlan(
            bar: [a, chevron, b, c], roster: roster, chevron: chevron,
            edits: OrderEdits(order: [.hidden: [c, a]])
        )
        #expect(plan.moves.contains(Move(item: c, after: nil, before: a)))
        #expect(plan.moves.contains(Move(item: b, after: a, before: chevron)))
        #expect(plan.placements[b] == .chevronEdge)
    }
}

@Suite struct OrderEditTouchTests {
    let camera = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.CameraMic")
    let media = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.MediaControls")
    let siri = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.Siri")
    let cc = ItemID.bundleKey("com.apple.controlcenter"), snib = ItemID.bundleKey("app.fif7y.Snib")

    @Test func anIconWhoseNeighboursStayIsUntouched() {
        // Siri leaves Visible: Camera keeps nothing on its left and Media on its right.
        let edits = OrderEdits(
            order: [.visible: [camera, media, cc], .hidden: [snib, siri]],
            previousSection: [siri: .visible],
            previousOrder: [.visible: [camera, media, siri, cc], .hidden: [snib]],
            dropped: [siri]
        )
        #expect(!edits.touches(camera))
        #expect(edits.touches(media))
        #expect(edits.touches(siri))
    }

    @Test func aDropBesideAnIconTouchesIt() {
        let edits = OrderEdits(order: [.visible: [camera, snib, media]], previousOrder: [.visible: [camera, media]], dropped: [snib])
        #expect(edits.touches(camera))
        #expect(edits.touches(media))
    }

    @Test func anIconInASectionWithNoEditIsUntouched() {
        let edits = OrderEdits(order: [.hidden: [siri, snib]], previousOrder: [.hidden: [snib, siri]])
        #expect(!edits.touches(camera))
        #expect(!OrderEdits().touches(camera))
    }

    @Test func anIconMissingFromTheOldOrderCountsAsTouched() {
        let edits = OrderEdits(order: [.visible: [camera, media]])
        #expect(edits.touches(camera))
    }
}

/// Dimble's icon at the right end (#168): no section's member, it lands
/// after the listed Visible icons and before Control Center and the clock.
@Suite struct RightEndButtonPlanTests {
    let chevron = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.StatusItem")
    let a = ItemID.bundleKey("com.a"), v1 = ItemID.bundleKey("com.v1"), v2 = ItemID.bundleKey("com.v2")
    var roster: Roster { Roster(members: [a: .hidden]) }

    let button = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.Button")
    let cc = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.controlcenter")
    let clock = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.clock")

    var rightEndRoster: Roster {
        var members = roster.members
        for id in [v1, v2, cc, clock] { members[id] = .visible }
        return Roster(members: members)
    }

    @Test func theRightEndButtonIsNoSectionsMemberButLandsAfterTheVisibleIcons() {
        #expect(button.isPelmetButton && !button.isPelmetChevron)
        #expect(rightEndRoster.section(of: button) == .visible)
        // Born at the bar's far left, as macOS lays out a new item: one move,
        // after the last listed Visible icon and before Control Center.
        let plan = MovePlan.compute(
            bar: [button, a, chevron, v1, v2, cc, clock],
            edits: OrderEdits(order: [.visible: [v1, v2, cc, clock]]),
            roster: rightEndRoster, chevron: chevron, pinned: [cc, clock]
        )
        #expect(plan.moves == [Move(item: button, after: v2, before: cc)])
    }

    @Test func theRightEndButtonInItsSlotPlansNothing() {
        let plan = MovePlan.compute(
            bar: [a, chevron, v1, v2, button, cc, clock],
            edits: OrderEdits(order: [.visible: [v1, v2, cc, clock]]),
            roster: rightEndRoster, chevron: chevron, pinned: [cc, clock]
        )
        #expect(plan.moves.isEmpty)
    }

    @Test func aVisibleIconLandsLeftOfTheRightEndButton() {
        // v2 drawn last in Visible, sitting left of the «: it goes after v1
        // and before Dimble's icon, never between it and Control Center.
        let plan = MovePlan.compute(
            bar: [v2, a, chevron, v1, button, cc, clock],
            edits: OrderEdits(order: [.visible: [v1, v2, cc, clock]]),
            roster: rightEndRoster, chevron: chevron, pinned: [cc, clock]
        )
        #expect(plan.moves == [Move(item: v2, after: v1, before: button)])
    }

    // The log on #210: Spotlight ⌘-dragged right of Dimble's icon, the
    // stored order unchanged by it (Spotlight is last either way), and every
    // pass dragged it back left of the icon.

    let spotlight = ItemID.bundleKey("com.apple.campo")

    func plan(_ bar: [ItemID], visible: [ItemID], next: ItemID?, own: Set<ItemID> = []) -> MovePlan.Plan {
        MovePlan.compute(
            bar: bar, edits: OrderEdits(order: [.visible: visible]), roster: rightEndRoster,
            chevron: chevron, pinned: [cc, clock], ownItems: own, rightOfButton: next
        )
    }

    @Test func anIconDroppedRightOfTheButtonStaysThere() {
        let bar = [a, chevron, v1, button, spotlight, cc, clock]
        // Nobody said so: the button is last, as before.
        #expect(plan(bar, visible: [v1, spotlight, cc, clock], next: nil).moves == [Move(item: spotlight, after: v1, before: button)])
        #expect(plan(bar, visible: [v1, spotlight, cc, clock], next: spotlight).moves.isEmpty)
        // The keeper's plan, every own icon an anchor: no drift either.
        #expect(plan(bar, visible: [v1, spotlight, cc, clock], next: spotlight, own: [button]).moves.isEmpty)
    }

    @Test func aButtonReadWithoutItsNameKeepsItsPlaceToo() {
        // The same log, 10:51:38: the walk read the button as `Item-0`, and
        // Spotlight was planned back left of it.
        let unnamed = ItemID(rawValue: "status:app.fif7y.Pelmet::Item-0")
        let bar = [a, chevron, v1, unnamed, spotlight, cc, clock]
        #expect(plan(bar, visible: [v1, spotlight, cc, clock], next: spotlight).moves.isEmpty)
        #expect(plan(bar, visible: [v1, spotlight, cc, clock], next: spotlight, own: [unnamed]).moves.isEmpty)
    }

    @Test func aChevronReadWithoutItsNameIsNotTheButton() {
        // #211's log, 20:25:15: there the nameless one was the chevron.
        let unnamed = ItemID(rawValue: "status:app.fif7y.Pelmet::Item-0")
        let plan = MovePlan.compute(
            bar: [a, unnamed, v1, spotlight, cc, clock], edits: OrderEdits(order: [.visible: [v1, spotlight, cc, clock]]),
            roster: rightEndRoster, chevron: nil, pinned: [cc, clock], rightOfButton: spotlight
        )
        #expect(!plan.moves.contains { $0.item == unnamed && $0.before == spotlight })
    }

    @Test func theButtonReturnsLeftOfTheIconItWasNextTo() {
        // Switched off and on again, it is born at the bar's far left.
        let plan = plan([button, a, chevron, v1, spotlight, cc, clock], visible: [v1, spotlight, cc, clock], next: spotlight)
        #expect(plan.moves == [Move(item: button, after: v1, before: spotlight)])
    }

    @Test func anIconDrawnAfterTheOnesRightOfTheButtonJoinsThem() {
        let plan = plan([a, chevron, v2, v1, button, spotlight, cc, clock], visible: [v1, spotlight, v2, cc, clock], next: spotlight)
        #expect(plan.moves == [Move(item: v2, after: spotlight, before: cc)])
    }

    @Test func withItsNeighbourGoneTheButtonKeepsTheRestOnItsRight() {
        // Spotlight left the bar (switched off in Control Center); v2, drawn
        // after it, is still right of the button.
        #expect(plan([a, chevron, v1, button, v2, cc, clock], visible: [v1, spotlight, v2, cc, clock], next: spotlight).moves.isEmpty)
        // Nothing left right of it: last, as before.
        #expect(plan([a, chevron, v1, v2, button, cc, clock], visible: [v1, v2, spotlight, cc, clock], next: spotlight).moves.isEmpty)
        // No longer in Visible at all: last.
        #expect(plan([a, chevron, v1, v2, button, cc, clock], visible: [v1, v2, cc, clock], next: spotlight).moves.isEmpty)
    }
}

/// Which icon Dimble's own sits left of, after a ⌘-drag on the bar (#210).
@Suite struct RightOfButtonTests {
    let button = ItemID(rawValue: "status:app.fif7y.Pelmet::Pelmet.Button")
    let iStat = ItemID.bundleKey("com.bjango.istatmenus.status"), spotlight = ItemID.bundleKey("com.apple.campo")
    let weather = ItemID.bundleKey("com.weather"), other = ItemID.bundleKey("com.other")
    let cc = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.controlcenter")
    let clock = ItemID.status(bundle: "com.apple.MenuBarAgent", title: "com.apple.menuextra.clock")

    /// `bar` left to right, the way the walk reads it after the drop.
    func next(dropped: ItemID, bar: [ItemID], order: [ItemID], was: ItemID? = nil) -> ItemID? {
        RightEndButton.next(dropped: dropped, bar: bar, visible: order, was: was)
    }

    @Test func aDropRightOfTheButtonIsRemembered() {
        #expect(next(dropped: spotlight, bar: [weather, iStat, button, spotlight, cc, clock], order: [weather, iStat, spotlight, cc, clock]) == spotlight)
    }

    @Test func aDropBackOnTheLeftForgetsIt() {
        #expect(next(dropped: spotlight, bar: [weather, spotlight, iStat, button, cc, clock], order: [weather, spotlight, iStat, cc, clock], was: spotlight) == nil)
        // Another icon still right of the button takes its place.
        #expect(next(dropped: spotlight, bar: [spotlight, iStat, button, other, cc, clock], order: [spotlight, iStat, other, cc, clock], was: spotlight) == other)
    }

    @Test func withTheRememberedIconOffTheBarTheNextOneIsTheLine() {
        // Spotlight remembered but off the bar, `other` right of the button.
        // Dragged left, it stays left: the line can't stay before Spotlight,
        // which `other` is still listed after.
        #expect(next(dropped: other, bar: [weather, other, button, cc], order: [weather, spotlight, other, cc], was: spotlight) == nil)
        // Listed before Spotlight by the drop, it is left of the line already.
        #expect(next(dropped: other, bar: [other, weather, button, cc], order: [other, weather, spotlight, cc], was: spotlight) == spotlight)
        // A second icon dropped further right moves no line…
        #expect(next(dropped: weather, bar: [button, other, weather, cc], order: [spotlight, other, weather, cc], was: spotlight) == spotlight)
        // …and neither does `other` let go where it stood.
        #expect(next(dropped: other, bar: [weather, button, other, cc], order: [weather, spotlight, other, cc], was: spotlight) == spotlight)
    }

    @Test func theRememberedIconDroppedOutOfVisibleIsForgotten() {
        #expect(next(dropped: spotlight, bar: [spotlight, weather, button, cc], order: [weather, cc], was: spotlight) == nil)
    }

    @Test func draggingTheButtonItselfCountsToo() {
        #expect(next(dropped: button, bar: [weather, iStat, button, spotlight, cc, clock], order: [weather, iStat, spotlight, cc, clock]) == spotlight)
        #expect(next(dropped: button, bar: [weather, iStat, spotlight, button, cc, clock], order: [weather, iStat, spotlight, cc, clock], was: spotlight) == nil)
    }

    @Test func aDropBetweenTheButtonAndItsNeighbourMovesTheLine() {
        #expect(next(dropped: other, bar: [iStat, button, other, spotlight, cc], order: [iStat, other, spotlight, cc], was: spotlight) == other)
        // Further right, the line stays where it was.
        #expect(next(dropped: other, bar: [iStat, button, spotlight, other, cc], order: [iStat, spotlight, other, cc], was: spotlight) == spotlight)
    }

    @Test func aDropElsewhereLeavesDriftAlone() {
        // `other` drifted right of the button by itself: a drag of another
        // icon doesn't adopt it.
        #expect(next(dropped: iStat, bar: [iStat, weather, button, other, cc], order: [iStat, weather, other, cc]) == nil)
        // No button on that bar (another display's, or behind the «).
        #expect(next(dropped: spotlight, bar: [iStat, spotlight, cc], order: [iStat, spotlight, cc], was: other) == other)
    }

    @Test func aWholeLayoutKeepsTheLineAfterTheSameIcons() {
        func next(_ old: [ItemID], _ new: [ItemID]) -> ItemID? { RightEndButton.next(laid: new, over: old, was: spotlight) }
        // The same layout set again, `other` not running: nothing moves.
        #expect(next([weather, spotlight, iStat, other, cc], [weather, spotlight, iStat, other, cc]) == spotlight)
        // One of those on its left now ends the bar: the button goes after it.
        #expect(next([weather, spotlight, iStat, cc], [spotlight, iStat, weather, cc]) == nil)
        // The two on its right swapped: it stays left of both.
        #expect(next([weather, spotlight, iStat, cc], [weather, iStat, spotlight, cc]) == iStat)
        // None of those on its left is in the layout: the end.
        #expect(next([weather, spotlight, cc], [spotlight, cc]) == nil)
        // It had none there: still left of them all.
        #expect(next([spotlight, iStat, cc], [iStat, spotlight, cc]) == iStat)
    }

    @Test func theEditorMovesTheLineOnWithTheIconItSatBefore() {
        // Drawn away, the icon after it takes the line; alone, nobody does.
        #expect(RightEndButton.next(drawn: spotlight, from: [iStat, spotlight, other, cc], to: [spotlight, iStat, other, cc], was: spotlight) == other)
        #expect(RightEndButton.next(drawn: spotlight, from: [iStat, spotlight, cc], to: [spotlight, iStat, cc], was: spotlight) == nil)
        #expect(RightEndButton.next(drawn: spotlight, from: [iStat, spotlight, cc], to: [iStat, cc], was: spotlight) == nil)
        // Another icon, or a drop back where it was, changes nothing.
        #expect(RightEndButton.next(drawn: iStat, from: [iStat, spotlight, cc], to: [spotlight, iStat, cc], was: spotlight) == spotlight)
        #expect(RightEndButton.next(drawn: spotlight, from: [iStat, spotlight, cc], to: [iStat, spotlight, cc], was: spotlight) == spotlight)
    }
}
