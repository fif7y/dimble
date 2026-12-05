// ItemPictures.swift
// One picture per item for the panel's tiles: the icon as the bar draws it,
// keyed out against the empty bar so it sits on glass with no bar around it
// (ported from the tray's TrayPictures). Kept across launches in the user's
// cache folder (#104). Nothing here captures: the picture pass hands
// pictures in (TransitionCoordinator.picturePass).

import AppKit
import ImageIO
import PelmetCore
import PelmetEngine
import UniformTypeIdentifiers

@MainActor
final class ItemPictures {
    struct Picture {
        let image: CGImage
        /// Points on the display it was taken on.
        let size: CGSize
        let takenAt: Date
        /// One colour, as most bar glyphs are: the tile tints it for the
        /// panel's own appearance, since the bar it was taken on can be
        /// dark over a light panel or the other way round.
        let isMonochrome: Bool
        /// The bar draws a coloured capsule behind it, macOS's sign that the
        /// item is on (Screen Mirroring in use, #125). The mask leaves the
        /// capsule out, so the tile puts the sign in the glyph's colour.
        let isHighlighted: Bool
        /// The same icon cut from a sharper display's bar (#156), for a
        /// panel there: the main display's 1x picture read blurry on a 2x
        /// built-in, and the built-in's picture alone read soft on the 1x
        /// main display. For a 1x one-colour picture with none, the picture
        /// enlarged for a 2x display (`withEnlargedCopy`). Nil when the main
        /// display is the sharpest.
        var sharper: Copy?

        struct Copy {
            let image: CGImage
            /// Points on the display it was taken on.
            let size: CGSize
            /// Made from the 1x picture (`withEnlargedCopy`), not cut from
            /// a bar.
            var isEnlarged = false
        }

        /// Whether no cut from a bar is sharp on a display of `scale`: the
        /// enlarged copy is not one. The tile draws the app's icon there
        /// when it has one to show (#156).
        func lacksSharpCut(onScale scale: CGFloat) -> Bool {
            let cuts = [Copy(image: image, size: size)] + (sharper.map { [$0] } ?? [])
            return PanelPictureFrame.lacksSharpCut(
                pixelsPerPoint: cuts.filter { !$0.isEnlarged }.map { CGFloat($0.image.width) / max($0.size.width, 1) },
                displayScale: scale)
        }

        /// The copy a panel on a display of `scale` draws.
        func drawn(onScale scale: CGFloat) -> Copy {
            let copies = [Copy(image: image, size: size)] + (sharper.map { [$0] } ?? [])
            let index = PanelPictureFrame.copyIndex(
                pixelsPerPoint: copies.map { CGFloat($0.image.width) / max($0.size.width, 1) }, displayScale: scale)
            return copies[index ?? 0]
        }
    }

    /// Past this a picture is retaken on the next open: an app can redraw
    /// its icon (a badge, a new state) while it is hidden and nothing tells
    /// Pelmet. One pass every 15 minutes of use at most. The old picture
    /// stays on its tile until the new one lands: dropped at expiry, every
    /// tile turned app icon for the pass's second (#81).
    static let maxAge: TimeInterval = 900
    /// A highlight says something about now and nothing tells Pelmet when it
    /// ends, so it is looked at again sooner.
    static let highlightedMaxAge: TimeInterval = 30

    private var pictures: [ItemID: Picture] = [:]
    /// Light or dark, as the pictures were taken. A one-colour picture is
    /// tinted for the panel; a coloured one keeps the bar's own look (white
    /// parts from a dark bar on light glass), so a switch drops those.
    private var takenDark: Bool?
    /// The write after a store, held a moment so a pass's batches go as one.
    private var saveTask: Task<Void, Never>?

    /// Whether a picture can be retaken (Screen Recording). Without it the
    /// kept ones are never checked or replaced: an old picture stayed up as
    /// a fragment of the bar for as long as the grant was off (#156), so
    /// none is handed out and the tiles draw their stand-ins. The pictures
    /// stay kept for when the grant is back.
    var canRetake: () -> Bool = { true }

    init() {
        load()
    }

    /// The latest picture, however old: `isStale` says when to retake it.
    func picture(for key: ItemID) -> Picture? {
        guard canRetake() else { return nil }
        dropColouredOnAppearanceChange()
        return pictures[key]
    }

    func isStale(_ picture: Picture) -> Bool {
        -picture.takenAt.timeIntervalSinceNow >= (picture.isHighlighted ? Self.highlightedMaxAge : Self.maxAge)
    }

    func store(_ new: [ItemID: Picture]) {
        dropColouredOnAppearanceChange()
        // Debug: `-pelmet.debug.picturesAt1x 1` stores every one-colour
        // picture shrunk to 1x, as a 1x main display's bar gives it, so the
        // enlarged copy can be seen on a 2x built-in alone; `2` shrinks it
        // and gives none (beta.5's blur).
        let at1x = UserDefaults.standard.integer(forKey: "pelmet.debug.picturesAt1x")
        let new = at1x > 0 ? new.mapValues(Self.shrunkTo1x) : new
        let given = at1x == 2 ? new : new.mapValues(Self.withEnlargedCopy)
        let enlarged = given.filter { $0.value.sharper != nil && new[$0.key]?.sharper == nil }.count
        if enlarged > 0 { PelmetLog.log("panel: \(enlarged) 1x picture(s) given an enlarged copy for a 2x display") }
        pictures.merge(given) { _, latest in latest }
        scheduleSave()
    }

    /// A 1x one-colour picture with no sharper copy gets one enlarged from
    /// it while a 2x display is attached (#156): an icon the built-in's bar
    /// doesn't draw clear (past its notch or Island, behind its «) is only
    /// cut on the 1x main display, and scaled smoothly it read blurry there.
    private static func withEnlargedCopy(_ picture: Picture) -> Picture {
        guard picture.isMonochrome, picture.sharper == nil,
              CGFloat(picture.image.width) / max(picture.size.width, 1) < 1.5,
              NSScreen.screens.contains(where: { $0.backingScaleFactor >= 2 }),
              let image = enlarged(picture.image)
        else { return picture }
        var out = picture
        out.sharper = Picture.Copy(image: image, size: picture.size, isEnlarged: true)
        return out
    }

    /// Debug (`pelmet.debug.picturesAt1x`): a 2x one-colour picture at 1x,
    /// each pixel the mean of four, with no sharper copy.
    private static func shrunkTo1x(_ picture: Picture) -> Picture {
        let w = picture.image.width / 2, h = picture.image.height / 2
        guard picture.isMonochrome, CGFloat(picture.image.width) / max(picture.size.width, 1) > 1.5, w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4 * w,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return picture }
        ctx.interpolationQuality = .medium
        ctx.draw(picture.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let image = ctx.makeImage() else { return picture }
        return Picture(image: image, size: picture.size, takenAt: picture.takenAt,
                       isMonochrome: true, isHighlighted: picture.isHighlighted)
    }

    /// `image` at twice its size, its clean edges pulled tight
    /// (`MaskEnlargement`). Black: a one-colour picture is drawn as a
    /// template, by its alpha alone.
    static func enlarged(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let source = rgba(image, width: w, height: h),
              let ctx = CGContext(data: nil, width: 2 * w, height: 2 * h, bitsPerComponent: 8, bytesPerRow: 8 * w,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data
        else { return nil }
        defer { withExtendedLifetime(source.context) {} }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 2 * w, height: 2 * h))
        let px = data.bindMemory(to: UInt8.self, capacity: 16 * w * h)
        let tight = MaskEnlargement.tighten(
            smooth: (0..<(4 * w * h)).map { px[$0 * 4 + 3] },
            source: (0..<(w * h)).map { source.pixels[$0 * 4 + 3] }, width: w, height: h)
        for (i, a) in tight.enumerated() {
            px[i * 4] = 0
            px[i * 4 + 1] = 0
            px[i * 4 + 2] = 0
            px[i * 4 + 3] = a
        }
        return ctx.makeImage()
    }

    private func dropColouredOnAppearanceChange() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let before = takenDark
        takenDark = dark
        guard let before, before != dark else { return }
        let coloured = pictures.filter { !$0.value.isMonochrome }.map(\.key)
        guard !coloured.isEmpty else { return }
        for key in coloured { pictures[key] = nil }
        PelmetLog.log("panel: \(dark ? "dark" : "light") mode, \(coloured.count) coloured picture(s) dropped")
        scheduleSave()
    }

    // MARK: - Kept across launches

    /// Pictures were memory only, so the first open after a launch drew app
    /// icons for the second the pass took, and the row's tiles jumped to
    /// their pictures' widths when they landed (#104). The last session's
    /// pictures are kept in the user's own cache folder and drawn from the
    /// first frame: each is past `maxAge` by then, so the pass retakes it as
    /// it does any stale picture, and a tile's width holds unless the icon
    /// itself changed. Nothing a pass could not take again, in a folder the
    /// system may clear; a picture is one of the user's own bar icons, keyed
    /// out, never the bar around it.
    private static var keptURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(PelmetBundle.mainID, isDirectory: true)
            .appendingPathComponent("panel-pictures.plist")
    }

    /// Past this a kept picture is not loaded or written: an icon from a
    /// month ago is likelier wrong than right, and the file stays small.
    private static let keepFor: TimeInterval = 30 * 24 * 3600

    private struct Kept: Codable {
        struct Entry: Codable {
            let key: String
            let png: Data
            let width: Double
            let height: Double
            let takenAt: Date
            let isMonochrome: Bool
            /// Nil in a file from before highlights.
            let isHighlighted: Bool?
            /// The sharper display's copy (#156), nil when there is none.
            let sharperPNG: Data?
            let sharperWidth: Double?
            let sharperHeight: Double?
            /// Nil in a file from before the copy said which it was.
            let sharperEnlarged: Bool?
        }
        let dark: Bool
        let entries: [Entry]
        /// Nil in a file from before epochs.
        let epoch: Int?
    }

    /// Kept pictures from an earlier epoch are not loaded. 2: until build 98
    /// an icon alone behind the native « was filmed as if it were clear, so
    /// a kept picture could be the « itself, and a bar with no room never
    /// retook it (#153). Nothing in a picture says which ones those are.
    private static let keptEpoch = 2

    /// Every way this comes back empty says why: a Row that drew stand-ins
    /// after each launch on one Mac logged nothing here (#156).
    private func load() {
        guard let url = Self.keptURL else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            PelmetLog.log("panel: no kept pictures — no file at \(Self.shortPath(url))")
            return
        }
        let kept: Kept
        do {
            kept = try PropertyListDecoder().decode(Kept.self, from: Data(contentsOf: url))
        } catch {
            PelmetLog.log("panel: kept pictures unreadable — \(Self.describe(error))")
            return
        }
        guard (kept.epoch ?? 1) >= Self.keptEpoch else {
            PelmetLog.log("panel: \(kept.entries.count) kept picture(s) dropped — taken before an icon alone behind the « was told from a clear one")
            try? FileManager.default.removeItem(at: url)
            return
        }
        var loaded: [ItemID: Picture] = [:]
        var old = 0, broken = 0
        for entry in kept.entries {
            guard -entry.takenAt.timeIntervalSinceNow < Self.keepFor else { old += 1; continue }
            guard let image = Self.image(fromPNG: entry.png) else { broken += 1; continue }
            var sharper: Picture.Copy?
            if let png = entry.sharperPNG, let width = entry.sharperWidth, let height = entry.sharperHeight,
               let image = Self.image(fromPNG: png) {
                sharper = Picture.Copy(image: image, size: CGSize(width: width, height: height), isEnlarged: entry.sharperEnlarged ?? false)
            }
            loaded[ItemID(rawValue: entry.key)] = Picture(
                image: image, size: CGSize(width: entry.width, height: entry.height),
                takenAt: entry.takenAt, isMonochrome: entry.isMonochrome, isHighlighted: entry.isHighlighted ?? false,
                sharper: sharper)
        }
        guard !loaded.isEmpty else {
            PelmetLog.log("panel: none of \(kept.entries.count) kept picture(s) loaded — \(old) older than 30 days, \(broken) unreadable")
            return
        }
        pictures = loaded
        takenDark = kept.dark
        PelmetLog.log("panel: \(loaded.count) picture(s) kept from the last launch")
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// The first write of a launch says so, and every failure says why,
    /// once each: the next launch's load line then tells a file that was
    /// never written from one something took away (#156).
    private func save() {
        guard let url = Self.keptURL, let dark = takenDark else { return }
        var unencoded = 0
        let entries = pictures.compactMap { key, picture -> Kept.Entry? in
            guard -picture.takenAt.timeIntervalSinceNow < Self.keepFor else { return nil }
            guard let png = Self.png(picture.image) else { unencoded += 1; return nil }
            let sharper = picture.sharper.flatMap { copy in Self.png(copy.image).map { (copy, $0) } }
            return Kept.Entry(key: key.rawValue, png: png, width: picture.size.width, height: picture.size.height,
                              takenAt: picture.takenAt, isMonochrome: picture.isMonochrome, isHighlighted: picture.isHighlighted,
                              sharperPNG: sharper?.1, sharperWidth: sharper.map { Double($0.0.size.width) },
                              sharperHeight: sharper.map { Double($0.0.size.height) },
                              sharperEnlarged: sharper.map(\.0.isEnlarged))
        }
        do {
            let data = try PropertyListEncoder().encode(Kept(dark: dark, entries: entries, epoch: Self.keptEpoch))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            let failure = Self.describe(error)
            if failure != lastSaveFailure {
                lastSaveFailure = failure
                PelmetLog.log("panel: pictures not kept for the next launch — \(failure)")
            }
            return
        }
        lastSaveFailure = nil
        guard !savedThisLaunch || unencoded != lastUnencoded else { return }
        savedThisLaunch = true
        lastUnencoded = unencoded
        let note = unencoded > 0 ? ", \(unencoded) with no PNG left out" : ""
        PelmetLog.log("panel: \(entries.count) picture(s) kept for the next launch at \(Self.shortPath(url))\(note)")
    }

    /// Whether a write landed this launch, how many pictures it left out,
    /// and the last write's failure: each is logged when it changes.
    private var savedThisLaunch = false
    private var lastUnencoded = 0
    private var lastSaveFailure: String?

    private static func shortPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private static func describe(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code): \(error.localizedDescription)"
    }

    private static func image(fromPNG data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Drawn once more first: a picture cut from a stream frame does not
    /// serialize as it is (as `dumpPass` found).
    private static func png(_ image: CGImage) -> Data? {
        guard let bitmap = rgba(image, width: image.width, height: image.height) else { return nil }
        defer { withExtendedLifetime(bitmap.context) {} }
        guard let copy = bitmap.context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, copy, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// `snap` is one item's column of a keyed-out strip, trimmed to the
    /// glyph's own pixels: an AX frame is not centred on what its item draws
    /// (Control Center's Sound sat left in its cell), and the tile centres
    /// the glyph itself. `raw` and `background` are the same column as
    /// filmed and on the empty bar: a one-colour glyph is un-blended from
    /// them into a mask the tile tints (the keyed column keeps each
    /// antialiased edge whole, in the bar's colour: a dark fringe on light
    /// glass). Nil when the column is blank.
    static func picture(from snap: ConcealGhostOverlay.BarSnapshot, raw: CGImage?, background: CGImage?) -> Picture? {
        let image = snap.image
        guard snap.windowFrame.width > 0 else { return nil }
        let mask = raw.flatMap { raw in background.flatMap { flatMask(raw: raw, background: $0) } }
        // The box is read off the mask when there is one: the capsule the
        // bar draws behind an item drops out of the mask but stays in the
        // keyed column as faint ink, and a 17pt glyph in a 38pt capsule made
        // a 42pt row tile (Vorssaint, #102).
        let source = mask?.image ?? image
        guard let ink = inkBounds(of: source), let trimmed = source.cropping(to: ink) else { return nil }
        let scale = CGFloat(image.width) / snap.windowFrame.width
        return Picture(
            image: trimmed,
            size: CGSize(width: CGFloat(trimmed.width) / scale, height: CGFloat(trimmed.height) / scale),
            takenAt: snap.takenAt,
            isMonochrome: mask != nil,
            isHighlighted: mask?.isHighlighted ?? false)
    }

    /// The box around the item's own ink, padded by one pixel. Ink is any
    /// pixel with alpha. A run of ink columns that touches the crop's edge
    /// and is see-through or narrow next to the widest run is a neighbour's
    /// capsule spilling over (Velja's, OpenClip's) and is left out. Nil when
    /// the picture is blank.
    /// How much of an empty-bar column is not bar (`BarReference.inkShare`).
    /// Nil when the column can't be read.
    static func referenceInk(_ background: CGImage) -> Double? {
        let w = background.width, h = background.height
        guard let bitmap = rgba(background, width: w, height: h) else { return nil }
        defer { withExtendedLifetime(bitmap.context) {} }
        return BarReference.inkShare(bitmap.pixels, width: w, height: h)
    }

    /// How much of an empty-bar column the filmed one (`raw`, same size)
    /// can't explain as bar (`BarReference.unexplainedShare`).
    static func referenceUnexplained(_ background: CGImage, raw: CGImage) -> Double? {
        let w = background.width, h = background.height
        guard raw.width == w, raw.height == h,
              let empty = rgba(background, width: w, height: h), let filmed = rgba(raw, width: w, height: h)
        else { return nil }
        defer { withExtendedLifetime(empty.context) {}; withExtendedLifetime(filmed.context) {} }
        return BarReference.unexplainedShare(empty: empty.pixels, raw: filmed.pixels, width: w, height: h)
    }

    private static func inkBounds(of image: CGImage) -> CGRect? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let bitmap = rgba(image, width: w, height: h) else { return nil }
        defer { withExtendedLifetime(bitmap.context) {} }
        // Rows are counted from the top there; CGImage cropping is too.
        guard let box = InkBox.bounds(bitmap.pixels, width: w, height: h) else { return nil }
        return CGRect(x: box.x, y: box.y, width: box.width, height: box.height)
    }

    private struct Mask {
        let image: CGImage
        let isHighlighted: Bool
    }

    /// A one-colour glyph as a white mask, or nil when it is not one: every
    /// clearly changed pixel lighter than the bar (or every one darker),
    /// barely any colour of its own (`inkTint`). Faint changes get no say: a
    /// window under the bar that gained focus since the empty bar was taken
    /// shades the bar's bottom rows a few levels, which refused a white
    /// glyph its mask (#127). Each pixel's alpha is how far it is from the bar, over how
    /// far the glyph's core is: antialiased edges come out partial, not in
    /// the bar's colour, and a grey capsule inside the frame comes out as a
    /// faint fill (one the frame cuts through drops out, `capsuleFill`).
    private static func flatMask(raw: CGImage, background: CGImage) -> Mask? {
        let w = raw.width, h = raw.height
        // Both drawn once, for both reads.
        guard w > 0, h > 0, background.width == w, background.height == h,
              let rawBitmap = rgba(raw, width: w, height: h), let barBitmap = rgba(background, width: w, height: h)
        else { return nil }
        defer { withExtendedLifetime((rawBitmap.context, barBitmap.context)) {} }
        let s = rawBitmap.pixels, b = barBitmap.pixels
        // A sharp wallpaper's edges come out of a bar that sits a fraction
        // of a pixel off the strip as faint streaks (#156, 1x).
        BarReference.nearestBar(b, raw: s, width: w, height: h)
        // Measured from a capsule first. One that leaves no glyph is read
        // from the bar as before: a text widget whose strokes touch both
        // sides reads as a capsule too.
        return flatMask(s, b, width: w, height: h, fromCapsule: true)
            ?? flatMask(s, b, width: w, height: h, fromCapsule: false)
    }

    /// `s` the item as filmed, `b` the empty bar, RGBA8 of one size.
    /// `fromCapsule`: nil when the crop cuts through no capsule.
    private static func flatMask(_ s: UnsafeMutablePointer<UInt8>, _ b: UnsafeMutablePointer<UInt8>,
                                 width w: Int, height h: Int, fromCapsule: Bool) -> Mask? {
        // A capsule the bar draws behind the item, wider than its frame
        // (Velja's and Herd's on macOS 27): measured from its fill rather
        // than the bar, the capsule drops out and the glyph is left. A
        // tinted one (over a purple wallpaper) failed the check below, and
        // the tile showed the capsule cut square at the frame (2026-10-12).
        let fill: CapsuleFill?
        if fromCapsule {
            guard let found = capsuleFill(s, b, width: w, height: h) else { return nil }
            fill = found
        } else {
            fill = nil
        }
        var strong = 0, tinted = 0, lighter = 0, darker = 0
        var tintedLight = 0, tintedDark = 0
        var spread = [Int](repeating: 0, count: 256)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            guard distance(s, b, i) >= 26 else { continue }
            strong += 1
            let dl = luma(s, i) - luma(b, i)
            if dl > 0 { lighter += 1 } else if dl < 0 { darker += 1 }
            spread[min(255, abs(dl))] += 1
            if inkTint(s, b, i, sign: 1) > 60 { tintedLight += 1 }
            if inkTint(s, b, i, sign: -1) > 60 { tintedDark += 1 }
        }
        let sign = lighter * 20 >= strong * 19 ? 1 : darker * 20 >= strong * 19 ? -1 : 0
        guard sign != 0 else { return nil }
        tinted = sign > 0 ? tintedLight : tintedDark
        func base(_ i: Int) -> Int {
            guard let fill else { return luma(b, i) }
            return sign > 0 ? max(luma(b, i), fill.luma + 4) : min(luma(b, i), fill.luma - 4)
        }
        if fill != nil {
            strong = 0
            spread = [Int](repeating: 0, count: 256)
            for i in stride(from: 0, to: w * h * 4, by: 4) {
                let dl = (luma(s, i) - base(i)) * sign
                guard dl >= 26 else { continue }
                strong += 1
                spread[min(255, dl)] += 1
            }
        }
        guard strong > 0, fill != nil || tinted * 10 <= strong else { return nil }
        // The core's distance from the bar: the strong pixels' 90th
        // percentile, so a stray pixel does not set it.
        var seen = 0, peak = 255
        for level in 0...255 {
            seen += spread[level]
            if seen * 10 >= strong * 9 { peak = level; break }
        }
        guard peak >= 40 else { return nil }
        if let fill {
            // The glyph's antialiased rim is a blend with the capsule's
            // colour, tinted whenever the capsule is: only the core is
            // judged (Herd's H, a fifth of its pixels tinted, none in the
            // core). A saturated capsule keeps that blend bright enough to
            // reach the core (Screen Mirroring in use, a fifth of it, #125),
            // so a pixel counts only when it is no blend of ink and capsule.
            var core = 0
            tinted = 0
            for i in stride(from: 0, to: w * h * 4, by: 4) where (luma(s, i) - base(i)) * sign >= peak / 2 {
                core += 1
                if chroma(s, i) > 40, inkTint(s, i, over: fill.color, sign: sign) > 60 { tinted += 1 }
            }
            guard tinted * 10 <= core else { return nil }
        }
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data
        else { return nil }
        let out = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let dl = (luma(s, i) - base(i)) * sign
            let a = UInt8(clamping: max(0, min(255, dl * 255 / peak)))
            out[i] = a; out[i + 1] = a; out[i + 2] = a; out[i + 3] = a
        }
        return ctx.makeImage().map { Mask(image: $0, isHighlighted: fill?.isColoured ?? false) }
    }

    private struct CapsuleFill {
        let luma: Int
        let color: (r: Int, g: Int, b: Int)
        /// More colour than the bar behind it. A see-through capsule (Velja's,
        /// Herd's) can only wash the bar's colour out, so this one has its own.
        let isColoured: Bool
    }

    /// A capsule's fill when the crop cuts through one: a third or more of
    /// both side columns changed from the bar (Velja's 18pt capsule is 36 of
    /// a 39pt column's 78 rows). Their median by luma, so the capsule's
    /// antialiased rim does not set it. Nil when either side is the bar, as
    /// it is around a glyph alone.
    private static func capsuleFill(_ s: UnsafeMutablePointer<UInt8>, _ b: UnsafeMutablePointer<UInt8>, width w: Int, height h: Int) -> CapsuleFill? {
        guard w > 4 else { return nil }
        var changed: [Int] = []
        for x in [1, w - 2] {
            let column = (0..<h).map { ($0 * w + x) * 4 }.filter { distance(s, b, $0) >= 26 }
            guard column.count * 3 >= h else { return nil }
            changed += column
        }
        let middle = changed.sorted { luma(s, $0) < luma(s, $1) }[changed.count / 2]
        return CapsuleFill(luma: luma(s, middle), color: (Int(s[middle]), Int(s[middle + 1]), Int(s[middle + 2])),
                           isColoured: chroma(s, middle) - chroma(b, middle) >= 40)
    }

    private static func luma(_ p: UnsafeMutablePointer<UInt8>, _ i: Int) -> Int {
        (Int(p[i]) * 3 + Int(p[i + 1]) * 6 + Int(p[i + 2])) / 10
    }

    /// How far pixel `i` is from plain ink over the bar, 0 when it is white
    /// (`sign` > 0) or black ink at some alpha: the spread of the alpha each
    /// channel gives. Measured on its own colour, Wi-Fi's dim arcs over a
    /// purple bar read tinted, the glyph failed the check and its tile kept
    /// the bar's purple; un-blended they spread 3 at most, a red or blue
    /// glyph 170 and up (2026-10-12). A channel the bar already holds near
    /// the ink's end says nothing and is left out.
    private static func inkTint(_ s: UnsafeMutablePointer<UInt8>, _ b: UnsafeMutablePointer<UInt8>, _ i: Int, sign: Int) -> Int {
        inkTint(s, i, over: (Int(b[i]), Int(b[i + 1]), Int(b[i + 2])), sign: sign)
    }

    /// The same, over one colour: a capsule's fill.
    private static func inkTint(_ s: UnsafeMutablePointer<UInt8>, _ i: Int, over ground: (r: Int, g: Int, b: Int), sign: Int) -> Int {
        var lo = Int.max, hi = Int.min
        func channel(_ offset: Int, _ level: Int) {
            let pixel = Int(s[i + offset])
            let room = sign > 0 ? 255 - level : level
            guard room >= 24 else { return }
            let alpha = (sign > 0 ? pixel - level : level - pixel) * 255 / room
            lo = min(lo, alpha); hi = max(hi, alpha)
        }
        channel(0, ground.r); channel(1, ground.g); channel(2, ground.b)
        return hi >= lo ? hi - lo : 0
    }

    private static func chroma(_ p: UnsafeMutablePointer<UInt8>, _ i: Int) -> Int {
        Int(max(p[i], p[i + 1], p[i + 2])) - Int(min(p[i], p[i + 1], p[i + 2]))
    }

    /// The largest channel difference of pixel `i` between two bitmaps.
    static func distance(_ s: UnsafeMutablePointer<UInt8>, _ b: UnsafeMutablePointer<UInt8>, _ i: Int) -> Int {
        max(abs(Int(s[i]) - Int(b[i])), abs(Int(s[i + 1]) - Int(b[i + 1])), abs(Int(s[i + 2]) - Int(b[i + 2])))
    }

    typealias Bitmap = (context: CGContext, pixels: UnsafeMutablePointer<UInt8>)

    /// RGBA8 premultiplied, top row first. The context owns the pixels:
    /// keep it while reading them. The pass's film compares its frames with
    /// it too; the cover's cut-out keeps its own (BGRA, sRGB, top-anchored).
    static func rgba(_ image: CGImage, width w: Int, height h: Int) -> Bitmap? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (ctx, data.bindMemory(to: UInt8.self, capacity: w * h * 4))
    }
}
