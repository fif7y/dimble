// PlacementGeometry.swift
// Pure neighbour math for Apply's ⌘-drags (see ApplyPass for the
// measurement/verification context) — locked by PlacementGeometryTests.

import CoreGraphics

public enum PlacementGeometry {
    /// Center on the click, clamped to the display's margins near either edge.
    public static func centeredPanelX(pointerX: CGFloat, width: CGFloat,
                                      screenMinX: CGFloat, screenMaxX: CGFloat,
                                      margin: CGFloat) -> CGFloat {
        let minX = screenMinX + margin
        // A panel wider than the display less both margins would put the
        // far bound left of the near one and the clamp would invert.
        let maxX = max(screenMaxX - margin - width, minX)
        return min(max(pointerX - width / 2, minX), maxX)
    }

    /// Post-drag order check: the item must sit right of its left neighbor
    /// and left of its right one (mids pre-filtered to the item's band;
    /// a missing neighbor imposes no bound).
    public static func inSlot(x: CGFloat, leftMidX: CGFloat?, rightMidX: CGFloat?) -> Bool {
        if let leftMidX, x < leftMidX { return false }
        if let rightMidX, x > rightMidX { return false }
        return true
    }

    /// Target when both slot bounds are live: the midpoint of the bounds'
    /// CENTERS, from raw frames. Valid even when packed icons leave no edge
    /// gap — the drop only needs to land between the mids for the agent to
    /// slot between them (over a day of drags every between-centers drop
    /// landed, 2026-09-09). Hot-corner floor (200) and trailing clamp
    /// (maxX−60) keep the drop off the corners.
    public static func betweenCentersX(left: CGRect, right: CGRect, screenMaxX: CGFloat) -> CGFloat {
        min(max((left.midX + right.midX) / 2, 200), screenMaxX - 60)
    }

    /// Primary-display band membership: an AX walk can carry another
    /// display's bar (its own coordinate origin).
    public static func isPrimary(_ f: CGRect, screenMaxX: CGFloat) -> Bool {
        MenuBarGeometry.isInBand(f) && f.midX > 0 && f.midX < screenMaxX
    }

    /// Indices of the frames the native « holds. Trapped items report
    /// frames that overlap each other: one shared minX (2026-08-21: 8
    /// trapped separators at exactly one x) or staggered 5–6pt apart
    /// (2026-09-21: Velja 1044–1081, DBngin 1049–1073, a separator
    /// 1055–1081, the first real icon at 1087). Real neighbours overlap
    /// by at most ~2pt of AX padding (OpenClip 1087+36 next to Herd at
    /// 1121); phantoms by 18pt and more.
    ///
    /// With `owners` (each frame's bundle), one app's frames that overlap
    /// but sit further apart than phantoms do (`sameAppStagger`) are one
    /// item drawn too wide, and its leftmost frame stands for all of them
    /// (#225): mbc gave its title and its play/pause button both its whole
    /// 196pt width, 8–32pt apart, and the right one ran that far into the
    /// next app's icon.
    public static func overflowTrapped(_ frames: [CGRect], owners: [String?]? = nil) -> Set<Int> {
        let tolerance: CGFloat = 4
        func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat { min(a.maxX, b.maxX) - max(a.minX, b.minX) }
        var rep = Array(frames.indices)
        if let owners {
            for i in frames.indices {
                for j in frames.indices where j != i && owners[i] != nil && owners[j] == owners[i]
                    && overlap(frames[i], frames[j]) > tolerance
                    && abs(frames[i].minX - frames[j].minX) > sameAppStagger
                    && frames[j].minX < frames[rep[i]].minX {
                    rep[i] = j
                }
            }
        }
        let kept = frames.indices.filter { rep[$0] == $0 }
        var trapped = Set<Int>()
        for i in kept {
            for j in kept where j != i && overlap(frames[i], frames[j]) > tolerance {
                trapped.insert(i)
                break
            }
        }
        return Set(frames.indices.filter { trapped.contains(rep[$0]) })
    }

    /// The most one app's phantoms behind the « sit apart: one shared minX
    /// (2026-09-20), staggered 5–6pt at most (2026-09-21).
    static let sameAppStagger: CGFloat = 6

    /// `overflowTrapped` over a walk that still lists frames the bar no
    /// longer draws (`drawn[i]` false: an own item collapsing in place, an
    /// icon its section's conceal just put away). Such a frame never makes a
    /// drawn one read as behind the «: an idle Camera & mic collapsing onto
    /// the chevron took the chevron off the bar for every plan and stray
    /// read (2026-10-12). It is itself trapped wherever it overlaps, as before.
    public static func overflowTrapped(_ frames: [CGRect], drawn: [Bool], owners: [String?]? = nil) -> Set<Int> {
        let shown = frames.indices.filter { drawn[$0] }
        let amongShown = overflowTrapped(shown.map { frames[$0] }, owners: owners.map { o in shown.map { o[$0] } })
            .map { shown[$0] }
        return overflowTrapped(frames, owners: owners).filter { !drawn[$0] }.union(amongShown)
    }

    /// Hidden icons behind the « with an Always Hidden icon drawn right of
    /// them. The « takes the bar's left end, so they sit left of it: out of
    /// place, though nothing behind it has a frame that gives its order
    /// (#171). Only a phantom left of every drawn Always Hidden icon counts:
    /// two icons that overlap in mid-bar are no «. The clock and the others
    /// macOS keeps at the bar's end (`pinned`) sit right of everything
    /// whatever their section, and no Apply puts an icon right of them.
    public static func hiddenBehindOverflow(
        _ frames: [ItemID: CGRect], trapped: Set<ItemID>, pinned: (ItemID) -> Bool = { _ in false },
        section: (ItemID) -> Section
    ) -> Set<ItemID> {
        let drawn = frames.filter { !trapped.contains($0.key) && section($0.key) == .alwaysHidden && !pinned($0.key) }
        guard let left = drawn.map(\.value.minX).min() else { return [] }
        return trapped.filter { section($0) == .hidden && (frames[$0]?.minX ?? left) < left }
    }

    /// How many measured items the native « has trapped. The editor's
    /// overflow note reads this.
    public static func overflowTrappedCount(_ frames: [CGRect]) -> Int {
        overflowTrapped(frames).count
    }
}
