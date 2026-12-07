//
//  SpannedGeometry.swift
//  Aerial
//
//  The pure math behind spanned-mode layout, extracted from
//  DisplayDetection + the wallpaper extension's spannedLayerFrame() so
//  it can be unit-tested with synthetic screen configurations (this is
//  the corner-overlap bug family's home turf). Everything here is
//  side-effect free: inputs are global-Cocoa-coordinate screen frames
//  (NSScreen.frame style, y-up, main display's bottom-left at 0,0) and
//  margin values already converted to points.
//
//  Behavior notes preserved from the originals (characterization, not
//  cleanup):
//  - Bounding folds are seeded with 0, not the first screen — a layout
//    whose screens all sit at positive coordinates still extends to the
//    origin. Real layouts always include the main screen at (0,0), so
//    this only shows up with exotic active-screen filters.
//  - Border counting ("screens fully to the left/below") mirrors
//    detectBorders and fails the same way on tetris-like grids.
//

import Foundation
import CoreGraphics

enum SpannedGeometry {

    /// Count screens fully to the left of / fully below `frames[index]`.
    /// Port of `DisplayDetection.detectBorders` — used to inject the
    /// per-gap spanned margins into each screen's zeroed origin.
    ///
    /// `borderTolerance`: frames placed by physical size (`virtualFrames`) have edges that
    /// come out of arithmetic, and a display placed at `neighbour.minX - width` can end a
    /// hair past `neighbour.minX`. Compared exactly, that neighbour had no display to its
    /// left and lost its margin. Real frames are whole points, so half a point changes
    /// nothing for them.
    static let borderTolerance: CGFloat = 0.5
    static func borderCounts(for index: Int, frames: [CGRect]) -> (left: CGFloat, below: CGFloat) {
        let target = frames[index]
        var left: CGFloat = 0
        var below: CGFloat = 0
        for (i, frame) in frames.enumerated() where i != index {
            if frame.origin.x < target.origin.x && frame.maxX <= target.origin.x + borderTolerance {
                left += 1
            }
            if frame.origin.y < target.origin.y && frame.maxY <= target.origin.y + borderTolerance {
                below += 1
            }
        }
        return (left, below)
    }

    /// Min/max fold over frames, seeded with 0 (see header). The basis
    /// of both the global rect and the spanned canvas.
    static func boundingRect(frames: [CGRect]) -> CGRect {
        var minX: CGFloat = 0, minY: CGFloat = 0, maxX: CGFloat = 0, maxY: CGFloat = 0
        for frame in frames {
            if frame.origin.x < minX { minX = frame.origin.x }
            if frame.origin.y < minY { minY = frame.origin.y }
            if frame.maxX > maxX { maxX = frame.maxX }
            if frame.maxY > maxY { maxY = frame.maxY }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// A screen's origin re-based to the global rect's origin, plus the
    /// margin contribution of every screen gap to its left/below. Port
    /// of the `calculateZeroedOrigins` per-screen formula.
    static func zeroedOrigin(
        frame: CGRect,
        globalOrigin: CGPoint,
        borders: (left: CGFloat, below: CGFloat),
        leftMargin: CGFloat,
        belowMargin: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: frame.origin.x - globalOrigin.x + borders.left * leftMargin,
            y: frame.origin.y - globalOrigin.y + borders.below * belowMargin
        )
    }

    /// The spanned canvas: bounding fold over the ACTIVE screens,
    /// re-based to the global (all-screens) origin, with the total
    /// margin span added to the size. Port of the regular branch of
    /// `getZeroedActiveSpannedRect`.
    static func spannedCanvas(
        activeFrames: [CGRect],
        globalOrigin: CGPoint,
        widthMargin: CGFloat,
        heightMargin: CGFloat
    ) -> CGRect {
        let bounds = boundingRect(frames: activeFrames)
        return CGRect(
            x: bounds.origin.x - globalOrigin.x,
            y: bounds.origin.y - globalOrigin.y,
            width: bounds.width + widthMargin,
            height: bounds.height + heightMargin
        )
    }

    /// Where one display's canvas-sized layer sits in its own window's
    /// coordinate space: the canvas shifted so this screen's slice lands
    /// at the window origin. Port of the `spannedLayerFrame()` kernel.
    ///
    /// `scale` is the display's own points per canvas point (`physicalScale`): the canvas is
    /// laid out in the main display's points, and a display whose points are a different
    /// physical size sees it larger or smaller by that factor. 1 for the main display and
    /// for every display of its density.
    static func layerFrame(canvas: CGRect, zeroedOrigin: CGPoint, scale: CGFloat = 1) -> CGRect {
        CGRect(
            x: (canvas.origin.x - zeroedOrigin.x) * scale,
            y: (canvas.origin.y - zeroedOrigin.y) * scale,
            width: canvas.width * scale,
            height: canvas.height * scale
        )
    }

    // MARK: - Physical size

    // A point is not the same physical size on every display: 6.4 to the millimetre on a
    // 27-inch 4K display at its native resolution, 3.2 on a 34-inch 2560×1080 one. Laid out
    // in raw points, the video was drawn twice as large on the second, and the picture agreed
    // across the seam at one height only (Magic Window Air fork, 2026-12-03: aligned for one video, wrong for
    // the next). So the canvas is laid out in the MAIN display's points, each display taking
    // the room its physical size needs (`virtualFrames`), and each display's layer is scaled
    // back into its own points (`layerFrame`'s `scale`).

    /// A display's points per millimetre, from its size in points and the physical size it
    /// reports (`CGDisplayScreenSize`). Nil when it reports none (DisplayLink and other
    /// virtual displays report zero) or anything not finite.
    ///
    /// A display on its side may report its size unrotated: a size that is landscape where
    /// the points are portrait, or the reverse, is turned first. That matters only for a
    /// resolution of another shape than the panel, where the axes are looked at one by one.
    static func pointsPerMillimetre(points: CGSize, millimetres: CGSize) -> CGFloat? {
        guard points.width.isFinite, points.height.isFinite, points.width > 0, points.height > 0,
              millimetres.width.isFinite, millimetres.height.isFinite,
              millimetres.width > 0, millimetres.height > 0 else { return nil }
        var mm = millimetres
        if (points.width > points.height) != (mm.width > mm.height), mm.width != mm.height {
            mm = CGSize(width: mm.height, height: mm.width)
        }
        let across = points.width / mm.width, up = points.height / mm.height
        // The two axes differ by a percent or so (the reported size is rounded): their mean.
        // Further apart, the resolution is not the panel's shape, and the reported size is the
        // whole panel's. The picture is taken to fill one axis with bars along the other (a
        // 16:9 resolution on an ultrawide panel): that axis is the denser one. Against the
        // whole panel the mean made such a display 14% too sparse. A picture stretched to
        // fill has no one density, and no display of either kind has been tried.
        let density = max(across, up) > min(across, up) * (1 + shapeTolerance)
            ? max(across, up) : (across * up).squareRoot()
        return density.isFinite && density > 0 ? density : nil
    }

    /// How far a display's two axes may disagree about its density before its resolution is
    /// taken as a different shape from its panel.
    static let shapeTolerance: CGFloat = 0.05

    /// Diagonals a user may enter for a display, in inches.
    static let enteredDiagonals: ClosedRange<Double> = 5...200

    /// A display's physical size in millimetres from its diagonal in inches, split by a
    /// shape: the size the display reports when it reports one (a resolution can be another
    /// shape than the panel, and the diagonal is the panel's), otherwise its size in points.
    /// Nil for a diagonal outside `enteredDiagonals` or a shape that is not a size, and for a
    /// shape whose answer would not be one: sides so large or so small that their squares
    /// overflow or vanish gave a zero or an infinite size (found by the fuzz target; no
    /// display reports such a shape).
    static func physicalSize(diagonalInches: Double, shape points: CGSize) -> CGSize? {
        guard diagonalInches.isFinite, enteredDiagonals.contains(diagonalInches),
              points.width.isFinite, points.height.isFinite, points.width > 0, points.height > 0 else { return nil }
        let diagonalPoints = (points.width * points.width + points.height * points.height).squareRoot()
        let millimetres = CGFloat(diagonalInches) * 25.4
        let size = CGSize(width: millimetres * points.width / diagonalPoints, height: millimetres * points.height / diagonalPoints)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// The diagonal in inches of a physical size in millimetres. Nil when it is not a size,
    /// or when the diagonal would not be a length: 0 or infinite, for sides whose squares
    /// vanish or overflow.
    static func diagonalInches(millimetres: CGSize) -> Double? {
        guard millimetres.width.isFinite, millimetres.height.isFinite,
              millimetres.width > 0, millimetres.height > 0 else { return nil }
        let inches = Double((millimetres.width * millimetres.width + millimetres.height * millimetres.height).squareRoot() / 25.4)
        return inches.isFinite && inches > 0 ? inches : nil
    }

    /// Scales this far from the main display's are not believed, reported or entered: short
    /// of a canvas too large to lay out. the fork's reference two displays are 2 apart; a laptop beside an
    /// 85-inch TV is 0.2. It was 0.25…4 for reported sizes until 2026-12-03 (there: trust
    /// reported sizes). A correct size outside that could not be made to count, since
    /// entering the size a display reports is not an entry; and the setting is off by
    /// default, with each display's size beside it to correct.
    static let believedScales: ClosedRange<CGFloat> = 0.05...20
    /// Two of the same display report sizes a millimetre apart. Within this of 1 is 1, so
    /// that displays of one density are laid out exactly as before.
    static let sameDensityTolerance: CGFloat = 0.03

    /// A display's own points per point of the main display, at equal physical size. 1, which
    /// is the layout before physical sizes were used, whenever either density is unknown or
    /// the answer is not believable.
    static func physicalScale(density: CGFloat?, mainDensity: CGFloat?) -> CGFloat {
        guard let density, let mainDensity, density > 0, mainDensity > 0 else { return 1 }
        let scale = density / mainDensity
        guard scale.isFinite, believedScales.contains(scale) else { return 1 }
        return abs(scale - 1) <= sameDensityTolerance ? 1 : scale
    }

    /// Where each display sits on the canvas, in the main display's points: its frame at the
    /// size its physical size takes there (`frame.size / scale`), placed to follow the
    /// arrangement in System Settings.
    ///
    /// The arrangement is in points, so it cannot say where displays of different densities
    /// really sit. The rule: starting from the main display, each display stays touching the
    /// placed display it shares its longest edge with, and along that edge ends that are
    /// level stay level, centres that are level stay level, and anything else lies between
    /// or beyond those in proportion (`start`). A display that abuts nothing keeps its offset from
    /// the main display.
    ///
    /// With every scale 1 the result is `frames`, exactly.
    static func virtualFrames(frames: [CGRect], scales: [CGFloat], mainIndex: Int) -> [CGRect] {
        guard frames.count == scales.count, frames.indices.contains(mainIndex),
              scales.contains(where: { $0 != 1 }) else { return frames }

        func size(_ index: Int) -> CGSize {
            let scale = scales[index].isFinite && scales[index] > 0 ? scales[index] : 1
            return CGSize(width: frames[index].width / scale, height: frames[index].height / scale)
        }

        var placed = [CGRect?](repeating: nil, count: frames.count)
        placed[mainIndex] = CGRect(origin: frames[mainIndex].origin, size: size(mainIndex))

        // One display at a time: the one sharing the longest edge with a display already
        // placed, against that display. Taking each display's first neighbour instead put two
        // displays side by side above a laptop both against the laptop, each grown about its
        // own centre, and they overlapped; by the longest edge the second goes against the
        // first. Between equal edges a neighbour of the same scale wins, then the lower
        // index. Displays meeting only at a corner are placed once no shared edge is left.
        while true {
            var best: (child: Int, parent: Int, side: Side, overlap: CGFloat, sameScale: Bool)?
            for child in frames.indices where placed[child] == nil {
                for parent in frames.indices where placed[parent] != nil {
                    guard let found = abutment(of: frames[child], on: frames[parent]) else { continue }
                    let sameScale = scales[child] == scales[parent]
                    if let best, (found.overlap, sameScale ? 1 : 0) <= (best.overlap, best.sameScale ? 1 : 0) { continue }
                    best = (child, parent, found.side, found.overlap, sameScale)
                }
            }
            guard let best, let parentPlaced = placed[best.parent] else { break }
            placed[best.child] = place(size: size(best.child), child: frames[best.child], side: best.side,
                                       parent: frames[best.parent], parentPlaced: parentPlaced)
        }

        // A display touching nothing keeps its place in the arrangement (the main display
        // is placed at its own origin, so that is its offset from it too).
        return frames.indices.map { index in
            placed[index] ?? CGRect(origin: frames[index].origin, size: size(index))
        }
    }

    enum Side { case left, right, below, above }

    /// Which side of `parent` the display `child` sits against, by the longest shared edge,
    /// and how long that edge is: about zero for displays meeting only at a corner. Nil when
    /// they do not touch.
    static func abutment(of child: CGRect, on parent: CGRect) -> (side: Side, overlap: CGFloat)? {
        let tolerance: CGFloat = 1
        let overlapY = min(child.maxY, parent.maxY) - max(child.minY, parent.minY)
        let overlapX = min(child.maxX, parent.maxX) - max(child.minX, parent.minX)
        var best: (side: Side, overlap: CGFloat)?
        func consider(_ side: Side, touching: Bool, overlap: CGFloat) {
            guard touching, overlap >= -tolerance, overlap > (best?.overlap ?? -.infinity) else { return }
            best = (side, max(overlap, 0))
        }
        consider(.right, touching: abs(child.minX - parent.maxX) <= tolerance, overlap: overlapY)
        consider(.left, touching: abs(child.maxX - parent.minX) <= tolerance, overlap: overlapY)
        consider(.above, touching: abs(child.minY - parent.maxY) <= tolerance, overlap: overlapX)
        consider(.below, touching: abs(child.maxY - parent.minY) <= tolerance, overlap: overlapX)
        return best
    }

    /// Where a display starts along the edge it shares with its placed neighbour: `low` and
    /// `length` are the neighbour's along that edge, as arranged and as placed.
    ///
    /// The arrangement shows three ways two displays line up along an edge: their lower (or
    /// left) ends level, their centres level, their upper (or right) ends level. Each of the
    /// three in the arrangement gives the same on the canvas. Between two of them the display
    /// moves in proportion, so dragging it in System Settings never makes the picture jump.
    /// Beyond the outer two it keeps its distance from that end, measured in the neighbour's
    /// points: tops 48 points apart stay 48 of the neighbour's points apart.
    ///
    /// Two earlier rules, both 2026-12-03:
    /// - Keeping the centre's place on the neighbour made a realistic arrangement wrong:
    ///   the fork's reference portrait display is twice as tall on the canvas as in the arrangement, so
    ///   with its centre kept its top rose by a quarter of its height, and he had to drag it
    ///   1,600 points down to bring the top back to where it is.
    /// - Keeping the distance from whichever of the three was nearest jumped where the
    ///   nearest changed: about 1,300 canvas points for a two-point drag.
    /// The most canvas points a display may move for one point of dragging between its
    /// level-ends positions. Past this only the centres are kept, as for equal lengths. the fork's reference
    /// two displays are at 7.4 (400 points of arrangement for 2,960 of canvas), and that
    /// arrangement is the one seen working, so the limit is well above it.
    static let steepestPlacement: CGFloat = 16

    static func start(childLow: CGFloat, childLength: CGFloat, placedLength: CGFloat,
                      parentLow: CGFloat, parentLength: CGFloat,
                      parentPlacedLow: CGFloat, parentPlacedLength: CGFloat) -> CGFloat {
        let ratio = parentLength > 0 ? parentPlacedLength / parentLength : 1
        // Nothing changed size: the display is where it was, exactly.
        if ratio == 1, placedLength == childLength { return parentPlacedLow + (childLow - parentLow) }

        // The three, as where the display starts: in the arrangement, and on the canvas.
        let slack = parentLength - childLength, placedSlack = parentPlacedLength - placedLength
        var anchors: [(arranged: CGFloat, placed: CGFloat)] = [
            (parentLow, parentPlacedLow),
            (parentLow + slack / 2, parentPlacedLow + placedSlack / 2),
            (parentLow + slack, parentPlacedLow + placedSlack),
        ]
        // Displays the same length in the arrangement are level at both ends at once, and
        // cannot be on the canvas: their centres are what is kept. The same for a display
        // shorter than its neighbour in the arrangement and longer on the canvas, or the
        // reverse: keeping both ends would move it down as it is dragged up.
        //
        // And for displays nearly the same length in the arrangement and far apart on the
        // canvas (`steepestPlacement`): between the ends, a point's drag would move the
        // picture that many canvas points.
        if abs(slack) < 1 || (slack < 0) != (placedSlack < 0)
            || abs(placedSlack) > steepestPlacement * abs(slack) { anchors = [anchors[1]] }
        anchors.sort { $0.arranged < $1.arranged }

        guard let first = anchors.first, let last = anchors.last else { return parentPlacedLow }
        if childLow <= first.arranged { return first.placed + (childLow - first.arranged) * ratio }
        if childLow >= last.arranged { return last.placed + (childLow - last.arranged) * ratio }
        for (from, to) in zip(anchors, anchors.dropFirst()) where childLow <= to.arranged {
            let along = (childLow - from.arranged) / (to.arranged - from.arranged)
            return from.placed + (to.placed - from.placed) * along
        }
        return last.placed
    }

    /// The child's place against its placed parent: touching across the shared edge, and
    /// along it by `start`.
    private static func place(size: CGSize, child: CGRect, side: Side, parent: CGRect, parentPlaced: CGRect) -> CGRect {
        let x = start(childLow: child.minX, childLength: child.width, placedLength: size.width,
                      parentLow: parent.minX, parentLength: parent.width,
                      parentPlacedLow: parentPlaced.minX, parentPlacedLength: parentPlaced.width)
        let y = start(childLow: child.minY, childLength: child.height, placedLength: size.height,
                      parentLow: parent.minY, parentLength: parent.height,
                      parentPlacedLow: parentPlaced.minY, parentPlacedLength: parentPlaced.height)
        switch side {
        case .right: return CGRect(x: parentPlaced.maxX, y: y, width: size.width, height: size.height)
        case .left: return CGRect(x: parentPlaced.minX - size.width, y: y, width: size.width, height: size.height)
        case .above: return CGRect(x: x, y: parentPlaced.maxY, width: size.width, height: size.height)
        case .below: return CGRect(x: x, y: parentPlaced.minY - size.height, width: size.width, height: size.height)
        }
    }

    /// The part of the giant layer actually visible through a window of
    /// `windowSize` at the origin — nil when the layer misses the window
    /// entirely (the "NONE (layer misses window!)" case).
    static func visibleSlice(layerFrame: CGRect, windowSize: CGSize) -> CGRect? {
        let window = CGRect(origin: .zero, size: windowSize)
        let slice = layerFrame.intersection(window)
        return slice.isNull ? nil : slice
    }

    /// Per-display result of the full regular-path pipeline.
    struct DisplayLayout: Equatable {
        var zeroedOrigin: CGPoint
        var layerFrame: CGRect
        var visibleSlice: CGRect?
    }

    /// Run the whole regular-path pipeline (border counts → zeroed
    /// origins → canvas → per-display layer frames and slices) for a
    /// synthetic configuration. Convenience for tests and invariants;
    /// production code calls the pieces individually from
    /// DisplayDetection / the extension.
    static func spannedLayout(
        frames: [CGRect],
        activeIndices: Set<Int>? = nil,
        leftMargin: CGFloat = 0,
        belowMargin: CGFloat = 0,
        physicalScales: [CGFloat]? = nil,
        mainIndex: Int? = nil
    ) -> (canvas: CGRect, displays: [DisplayLayout]) {
        // The pipeline runs on the displays' places in the main display's points; `windows`
        // keeps their real sizes, which is what each one's window is.
        let windows = frames
        let scales = physicalScales.flatMap { $0.count == frames.count ? $0 : nil }
            ?? [CGFloat](repeating: 1, count: frames.count)
        let main = mainIndex ?? frames.firstIndex(where: { $0.origin == .zero }) ?? 0
        let frames = virtualFrames(frames: frames, scales: scales, mainIndex: main)
        let allBorders = frames.indices.map { borderCounts(for: $0, frames: frames) }
        let maxLeft = allBorders.map(\.left).max() ?? 0
        let maxBelow = allBorders.map(\.below).max() ?? 0
        let globalOrigin = boundingRect(frames: frames).origin

        let active = activeIndices ?? Set(frames.indices)
        let canvas = spannedCanvas(
            activeFrames: frames.indices.filter(active.contains).map { frames[$0] },
            globalOrigin: globalOrigin,
            widthMargin: maxLeft * leftMargin,
            heightMargin: maxBelow * belowMargin
        )

        let displays = frames.indices.map { index -> DisplayLayout in
            let origin = zeroedOrigin(
                frame: frames[index],
                globalOrigin: globalOrigin,
                borders: allBorders[index],
                leftMargin: leftMargin,
                belowMargin: belowMargin
            )
            let layer = layerFrame(canvas: canvas, zeroedOrigin: origin, scale: scales[index])
            return DisplayLayout(
                zeroedOrigin: origin,
                layerFrame: layer,
                visibleSlice: visibleSlice(layerFrame: layer, windowSize: windows[index].size)
            )
        }
        return (canvas, displays)
    }
}
