//
//  SpannedGeometryTests.swift
//  AerialTests
//
//  Tests for the pure spanned-mode layout math (SpannedGeometry) —
//  extracted from DisplayDetection + the wallpaper extension's
//  spannedLayerFrame(). The golden fixtures reproduce real-world
//  configurations from the corner-overlap investigation logs:
//
//  - "guillaume-2x1440p": two 2560×1440 side by side; expectations are
//    byte-for-byte the 🧭 self-check lines from
//    /Users/Shared/Aerial/Logs/wallpaper.txt (2026-07-07).
//  - "tester-4-display": the portrait-left 4-display layout from the
//    logs040726 report (📺 found lines, 2026-07-04) — main 1440p,
//    second 1440p to its right, MacBook below-right, 1440×2560
//    portrait at (-1440, -712).
//

import Testing
import Foundation
import CoreGraphics
@testable import Aerial

@Suite("Spanned Geometry")
struct SpannedGeometryTests {

    // MARK: - Kernel pieces

    @Test("layerFrame shifts the canvas by the screen's zeroed origin")
    func layerFrameKernel() {
        let canvas = CGRect(x: 0, y: 0, width: 5120, height: 1440)
        let frame = SpannedGeometry.layerFrame(canvas: canvas, zeroedOrigin: CGPoint(x: 2560, y: 0))
        #expect(frame == CGRect(x: -2560, y: 0, width: 5120, height: 1440))
    }

    @Test("visibleSlice clips the layer to the window, nil on a miss")
    func visibleSliceKernel() {
        let window = CGSize(width: 2560, height: 1440)
        #expect(
            SpannedGeometry.visibleSlice(
                layerFrame: CGRect(x: -2560, y: 0, width: 5120, height: 1440),
                windowSize: window
            ) == CGRect(x: 0, y: 0, width: 2560, height: 1440)
        )
        // The "NONE (layer misses window!)" case from the 🧭 self-check.
        #expect(
            SpannedGeometry.visibleSlice(
                layerFrame: CGRect(x: -7000, y: 0, width: 5120, height: 1440),
                windowSize: window
            ) == nil
        )
    }

    @Test("boundingRect fold is seeded at zero (characterized quirk)")
    func boundingRectSeedQuirk() {
        // A lone frame at positive coordinates still pulls the bounds
        // back to the origin — DisplayDetection has always folded from
        // (0,0,0,0). Harmless in practice (the main screen sits at 0,0)
        // but pinned here so a "cleanup" doesn't silently change canvas
        // math for active-screen subsets.
        let bounds = SpannedGeometry.boundingRect(frames: [CGRect(x: 2560, y: 0, width: 2560, height: 1440)])
        #expect(bounds == CGRect(x: 0, y: 0, width: 5120, height: 1440))
    }

    // MARK: - Golden fixture: Guillaume's 2×2560×1440 side by side

    @Test("two side-by-side 1440p displays match the logged 🧭 values")
    func guillaumeTwoDisplays() {
        let frames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),     // did=3 (main)
            CGRect(x: 2560, y: 0, width: 2560, height: 1440),  // did=6
        ]
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: frames)

        #expect(canvas == CGRect(x: 0, y: 0, width: 5120, height: 1440))

        // 🧭 spanned did=3 raw=(0,0,2560,1440) zeroedOrigin=(0,0)
        //    layerFrame=(0,0,5120,1440) visibleSlice=(0,0,2560,1440)
        #expect(displays[0].zeroedOrigin == CGPoint(x: 0, y: 0))
        #expect(displays[0].layerFrame == CGRect(x: 0, y: 0, width: 5120, height: 1440))
        #expect(displays[0].visibleSlice == CGRect(x: 0, y: 0, width: 2560, height: 1440))

        // 🧭 spanned did=6 raw=(2560,0,2560,1440) zeroedOrigin=(2560,0)
        //    layerFrame=(-2560,0,5120,1440) visibleSlice=(0,0,2560,1440)
        #expect(displays[1].zeroedOrigin == CGPoint(x: 2560, y: 0))
        #expect(displays[1].layerFrame == CGRect(x: -2560, y: 0, width: 5120, height: 1440))
        #expect(displays[1].visibleSlice == CGRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    // MARK: - Golden fixture: tester's 4-display portrait-left layout

    /// 📺 found (logs040726): main 1440p at origin, 1440p right,
    /// MacBook 1512×982 below-right, portrait 1440×2560 at (-1440,-712).
    private let testerFrames = [
        CGRect(x: 0, y: 0, width: 2560, height: 1440),        // did=2 main
        CGRect(x: 2560, y: 0, width: 2560, height: 1440),     // did=3 right (overlap reports)
        CGRect(x: 2560, y: -982, width: 1512, height: 982),   // did=1 MacBook
        CGRect(x: -1440, y: -712, width: 1440, height: 2560), // did=20 portrait
    ]

    @Test("tester 4-display layout: canvas, origins, slices")
    func testerFourDisplays() {
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: testerFrames)

        // Union spans x ∈ [-1440, 5120], y ∈ [-982, 1848].
        #expect(canvas == CGRect(x: 0, y: 0, width: 6560, height: 2830))

        #expect(displays[0].zeroedOrigin == CGPoint(x: 1440, y: 982))
        #expect(displays[1].zeroedOrigin == CGPoint(x: 4000, y: 982))
        #expect(displays[2].zeroedOrigin == CGPoint(x: 4000, y: 0))
        #expect(displays[3].zeroedOrigin == CGPoint(x: 0, y: 270))

        #expect(displays[1].layerFrame == CGRect(x: -4000, y: -982, width: 6560, height: 2830))
        #expect(displays[3].layerFrame == CGRect(x: 0, y: -270, width: 6560, height: 2830))

        // Every window is fully covered by its slice — a partial slice
        // here is exactly the wrong-slice / corner-overlap symptom.
        for (index, display) in displays.enumerated() {
            #expect(
                display.visibleSlice == CGRect(origin: .zero, size: testerFrames[index].size),
                "display \(index) not fully covered"
            )
        }
    }

    @Test("tester 4-display layout: slices tile the canvas without overlap")
    func testerFourDisplaysInvariants() {
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: testerFrames)

        // Map each window-space slice into canvas space: the canvas
        // point behind window point w is w + zeroedOrigin (canvas
        // origin is 0 here).
        let canvasSlices: [CGRect] = displays.compactMap { display in
            display.visibleSlice?.offsetBy(
                dx: display.zeroedOrigin.x,
                dy: display.zeroedOrigin.y
            )
        }
        #expect(canvasSlices.count == displays.count)

        for slice in canvasSlices {
            #expect(canvas.contains(slice), "slice \(slice) escapes the canvas")
        }
        for i in canvasSlices.indices {
            for j in canvasSlices.indices where j > i {
                let overlap = canvasSlices[i].intersection(canvasSlices[j])
                #expect(
                    overlap.isNull || overlap.isEmpty,
                    "slices \(i) and \(j) overlap in canvas space: \(overlap)"
                )
            }
        }
    }

    // MARK: - Margins

    @Test("horizontal margin widens the canvas and opens a bezel gap")
    func horizontalMargin() {
        let frames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),
            CGRect(x: 2560, y: 0, width: 2560, height: 1440),
        ]
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: frames, leftMargin: 100)

        #expect(canvas == CGRect(x: 0, y: 0, width: 5220, height: 1440))
        // Right display shifts by the margin; the canvas band
        // x ∈ [2560, 2660] falls "behind the bezel" on no display.
        #expect(displays[1].zeroedOrigin == CGPoint(x: 2660, y: 0))
        #expect(displays[1].layerFrame == CGRect(x: -2660, y: 0, width: 5220, height: 1440))
        #expect(displays[0].visibleSlice == CGRect(x: 0, y: 0, width: 2560, height: 1440))
        #expect(displays[1].visibleSlice == CGRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    // MARK: - Active-screen subsets

    @Test("inactive screens keep their layer but the canvas folds actives only")
    func activeSubset() {
        let frames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),
            CGRect(x: 2560, y: 0, width: 2560, height: 1440),
        ]
        // Only the right display active (e.g. secondaryOnly). The
        // zero-seeded fold still anchors the canvas at x=0 (see
        // boundingRectSeedQuirk) — pinned as-is.
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: frames, activeIndices: [1])

        #expect(canvas == CGRect(x: 0, y: 0, width: 5120, height: 1440))
        #expect(displays[1].visibleSlice == CGRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    // MARK: - Physical size

    /// The fork's reference two displays (2026-12-03): a 27-inch 4K at its native 3840×2160 points and a
    /// 34-inch 2560×1080 on its side to the right. A point on the second is twice the size.
    private let joshFrames = [
        CGRect(x: 0, y: 0, width: 3840, height: 2160),        // main, 598 × 341 mm
        CGRect(x: 3840, y: -971, width: 1080, height: 2560),  // portrait, 339 × 803 mm
    ]

    @Test("a display's density comes from its reported size, turned when it is reported unrotated")
    func pointsPerMillimetre() throws {
        let main = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 3840, height: 2160), millimetres: CGSize(width: 598.38, height: 340.77)))
        #expect(abs(main - 6.378) < 0.01)
        let portrait = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1080, height: 2560), millimetres: CGSize(width: 338.67, height: 802.77)))
        #expect(abs(portrait - 3.189) < 0.01)
        // The same display reporting its size as if it were not on its side.
        let unrotated = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1080, height: 2560), millimetres: CGSize(width: 802.77, height: 338.67)))
        #expect(unrotated == portrait)

        // 1920 × 1080 on an ultrawide panel, bars at the sides: the height is what is filled.
        let barred = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1920, height: 1080), millimetres: CGSize(width: 800, height: 335)))
        #expect(abs(barred - 1080.0 / 335) < 0.001)
        // The same panel on its side, its size reported unrotated: turned, then the same.
        let barredOnItsSide = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1080, height: 1920), millimetres: CGSize(width: 800, height: 335)))
        #expect(abs(barredOnItsSide - barred) < 0.001)
        // Axes within the tolerance are a rounded size: the mean, as before.
        let rounded = try #require(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1920, height: 1080), millimetres: CGSize(width: 600, height: 330)))
        #expect(abs(rounded - (3.2 * (1080.0 / 330)).squareRoot()) < 0.001)

        #expect(SpannedGeometry.pointsPerMillimetre(points: CGSize(width: 1920, height: 1080), millimetres: .zero) == nil)
        #expect(SpannedGeometry.pointsPerMillimetre(points: .zero, millimetres: CGSize(width: 500, height: 300)) == nil)
        #expect(SpannedGeometry.pointsPerMillimetre(
            points: CGSize(width: 1920, height: 1080), millimetres: CGSize(width: CGFloat.nan, height: 300)) == nil)
    }

    @Test("a scale is 1 unless both densities are known, believable and really different")
    func physicalScale() {
        #expect(abs(SpannedGeometry.physicalScale(density: 3.189, mainDensity: 6.378) - 0.5) < 0.001)
        #expect(SpannedGeometry.physicalScale(density: nil, mainDensity: 6.378) == 1)
        #expect(SpannedGeometry.physicalScale(density: 3.189, mainDensity: nil) == 1)
        // Believed a long way, reported or entered (a laptop beside a large TV), not without limit.
        #expect(SpannedGeometry.physicalScale(density: 24, mainDensity: 4) == 6)
        #expect(SpannedGeometry.physicalScale(density: 0.5, mainDensity: 4) == 0.125)
        #expect(SpannedGeometry.physicalScale(density: 0.1, mainDensity: 4) == 1)
        #expect(SpannedGeometry.physicalScale(density: 100, mainDensity: 4) == 1)
        // Two of the same display, reported a millimetre apart.
        #expect(SpannedGeometry.physicalScale(density: 4.29, mainDensity: 4.27) == 1)
        #expect(SpannedGeometry.physicalScale(density: 4.6, mainDensity: 4.27) != 1)
    }

    @Test("displays of one density are placed exactly where they are")
    func virtualFramesUnchangedAtOneDensity() {
        #expect(SpannedGeometry.virtualFrames(frames: testerFrames, scales: [1, 1, 1, 1], mainIndex: 0) == testerFrames)
        let plain = SpannedGeometry.spannedLayout(frames: testerFrames)
        let scaled = SpannedGeometry.spannedLayout(frames: testerFrames, physicalScales: [1, 1, 1, 1])
        #expect(plain.canvas == scaled.canvas)
        #expect(plain.displays == scaled.displays)
        // A scale list of the wrong length is ignored.
        #expect(SpannedGeometry.spannedLayout(frames: testerFrames, physicalScales: [0.5]).displays == plain.displays)
    }

    @Test("The fork's two reference displays: the portrait one takes twice the room, its top where it was")
    func joshVirtualFrames() {
        let placed = SpannedGeometry.virtualFrames(frames: joshFrames, scales: [1, 0.5], mainIndex: 0)
        #expect(placed[0] == joshFrames[0])
        // Still touching the main display's right edge. Its top was the end nearest the main
        // display's (571 points below it), and is still 571 of the main display's points below.
        #expect(placed[1] == CGRect(x: 3840, y: 1589 - 5120, width: 2160, height: 5120))

        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: joshFrames, physicalScales: [1, 0.5])
        #expect(canvas == CGRect(x: 0, y: 0, width: 6000, height: 5691))
        #expect(displays[0].layerFrame == CGRect(x: 0, y: -3531, width: 6000, height: 5691))
        // The same canvas, at half size in the portrait display's larger points.
        #expect(displays[1].layerFrame == CGRect(x: -1920, y: 0, width: 3000, height: 2845.5))
        #expect(displays[0].visibleSlice == CGRect(x: 0, y: 0, width: 3840, height: 2160))
        #expect(displays[1].visibleSlice == CGRect(x: 0, y: 0, width: 1080, height: 2560))
    }

    @Test("The fork's two reference displays: the picture is one physical size and continuous across the seam")
    func joshSeamIsContinuous() {
        let (canvas, displays) = SpannedGeometry.spannedLayout(frames: joshFrames, physicalScales: [1, 0.5])
        let density: [CGFloat] = [6.4, 3.2]   // points per millimetre
        // Millimetres of screen per canvas point: the same on both displays.
        let mmPerCanvasPoint = displays.indices.map { (displays[$0].layerFrame.width / canvas.width) / density[$0] }
        #expect(abs(mmPerCanvasPoint[0] - mmPerCanvasPoint[1]) < 1e-9)

        // Where a canvas point lands in a display's window, in that display's own points.
        func windowPoint(_ canvasPoint: CGPoint, on index: Int) -> CGPoint {
            let scale = displays[index].layerFrame.width / canvas.width
            return CGPoint(x: displays[index].layerFrame.minX + canvasPoint.x * scale,
                           y: displays[index].layerFrame.minY + canvasPoint.y * scale)
        }
        // Two heights on the canvas at the seam (canvas x = 3840), both showing on both
        // displays. Each lands on the main display's right edge and the portrait display's
        // left edge, and the distance between them in millimetres is the same on each side:
        // a horizon lined up at one height is lined up at every height.
        let low = CGPoint(x: 3840, y: 3600), high = CGPoint(x: 3840, y: 5000)
        for point in [low, high] {
            #expect(windowPoint(point, on: 0).x == joshFrames[0].width)
            #expect(windowPoint(point, on: 1).x == 0)
            #expect((0...joshFrames[0].height).contains(windowPoint(point, on: 0).y))
            #expect((0...joshFrames[1].height).contains(windowPoint(point, on: 1).y))
        }
        let rise = [0, 1].map { (windowPoint(high, on: $0).y - windowPoint(low, on: $0).y) / density[$0] }
        #expect(abs(rise[0] - rise[1]) < 1e-9)
        // In raw points the two sides disagree by a factor of two: what this replaces.
        let raw = SpannedGeometry.spannedLayout(frames: joshFrames)
        let rawRise = [0, 1].map { (raw.displays[$0].layerFrame.height / raw.canvas.height) * 1400 / density[$0] }
        #expect(abs(rawRise[1] / rawRise[0] - 2) < 1e-9)
    }

    @Test("two displays side by side above a laptop stay side by side")
    func siblingsDoNotOverlap() {
        // A MacBook as the main display (5 points per mm) under two 2560×1440 displays
        // (4.29): each takes more room, and the second goes against the first, not the laptop.
        let frames = [
            CGRect(x: 0, y: 0, width: 1512, height: 982),          // main
            CGRect(x: -1804, y: 982, width: 2560, height: 1440),   // above, left
            CGRect(x: 756, y: 982, width: 2560, height: 1440),     // above, right
        ]
        let scale: CGFloat = 4.29 / 5
        let placed = SpannedGeometry.virtualFrames(frames: frames, scales: [1, scale, scale], mainIndex: 0)
        #expect(abs(placed[1].width - 2560 / scale) < 1e-9)
        #expect(placed[1].minY == 982)
        // Touching each other, level, with nothing drawn twice.
        #expect(abs(placed[2].minX - placed[1].maxX) < 1e-9)
        #expect(abs(placed[2].midY - placed[1].midY) < 1e-9)
        #expect(placed[1].intersection(placed[2]).width < 1e-9)
    }

    @Test("a display that stops reporting its size keeps the density it last had")
    func densityIsRemembered() {
        func screens() -> [Screen] {
            [Screen(id: 3, width: 3840, height: 2160, bottomLeftFrame: joshFrames[0], isMain: true, backingScaleFactor: 1, uuid: "main"),
             Screen(id: 2, width: 1080, height: 2560, bottomLeftFrame: joshFrames[1], isMain: false, backingScaleFactor: 1, uuid: "side")]
        }
        let sizes: [CGDirectDisplayID: CGSize] = [3: CGSize(width: 598.38, height: 340.77), 2: CGSize(width: 338.67, height: 802.77)]
        let memory = DisplayDetection.PhysicalSizeMemory()

        let first = screens()
        DisplayDetection.applyPhysicalSizes(to: first, enabled: true, memory: memory) { sizes[$0] ?? .zero }
        // Waking: neither display reports a size. The layout does not change.
        let waking = screens()
        DisplayDetection.applyPhysicalSizes(to: waking, enabled: true, memory: memory) { _ in .zero }
        #expect(waking.map(\.spannedScale) == first.map(\.spannedScale))
        #expect(waking.map(\.spannedFrame) == first.map(\.spannedFrame))

        // A size seen while another viewing mode was on is remembered too.
        let other = DisplayDetection.PhysicalSizeMemory()
        DisplayDetection.applyPhysicalSizes(to: screens(), enabled: false, memory: other) { sizes[$0] ?? .zero }
        let later = screens()
        DisplayDetection.applyPhysicalSizes(to: later, enabled: true, memory: other) { _ in .zero }
        #expect(abs(later[1].spannedScale - 0.5) < 0.001)
    }

    @Test("a display stays against the side it abuts, on every side")
    func virtualFramesOnEverySide() {
        let main = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        func placed(_ other: CGRect) -> CGRect {
            SpannedGeometry.virtualFrames(frames: [main, other], scales: [1, 0.5], mainIndex: 0)[1]
        }
        // Left, centred: twice the size, still touching, still centred.
        #expect(placed(CGRect(x: -500, y: 250, width: 500, height: 500)) == CGRect(x: -1000, y: 0, width: 1000, height: 1000))
        // Above, centred.
        #expect(placed(CGRect(x: 750, y: 1000, width: 500, height: 500)) == CGRect(x: 500, y: 1000, width: 1000, height: 1000))
        // Below, centred.
        #expect(placed(CGRect(x: 750, y: -500, width: 500, height: 500)) == CGRect(x: 500, y: -1000, width: 1000, height: 1000))
        // Meeting only at the upper right corner: placed against the right side.
        #expect(placed(CGRect(x: 2000, y: 1000, width: 500, height: 500)).minX == 2000)
        // Touching nothing: its offset from the main display is kept.
        #expect(placed(CGRect(x: 3000, y: 0, width: 500, height: 500)) == CGRect(x: 3000, y: 0, width: 1000, height: 1000))
    }

    @Test("ends and centres that are level stay level, and a display beyond them keeps its distance")
    func levelStaysLevel() {
        let main = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        func placed(y: CGFloat) -> CGRect {
            SpannedGeometry.virtualFrames(frames: [main, CGRect(x: 3840, y: y, width: 1080, height: 2560)],
                                          scales: [1, 0.5], mainIndex: 0)[1]
        }
        // Tops level in the arrangement: level on the canvas.
        #expect(placed(y: -400).maxY == 2160)
        // The portrait display's top 345 points (54 mm) below the 4K display's, as the fork's reference
        // sit: it stays 345 of the 4K display's points below, and reaches far below it.
        #expect(placed(y: -745) == CGRect(x: 3840, y: 1815 - 5120, width: 2160, height: 5120))
        // Bottoms level: level. Above that, its bottom keeps its distance.
        #expect(placed(y: 0).minY == 0)
        #expect(placed(y: 300).minY == 300)
        // Centred: centred.
        #expect(placed(y: -200).midY == 1080)
        // Half way between tops level and centred: half way between them on the canvas.
        let halfWay = placed(y: -300).minY
        #expect(abs(halfWay - (-2220)) < 1e-9, "\(halfWay)")
    }

    @Test("displays nearly the same length in the arrangement and far apart on the canvas keep their centres")
    func steepPlacementKeepsCentres() {
        let main = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        func start(_ y: CGFloat, height: CGFloat, scale: CGFloat) -> CGFloat {
            SpannedGeometry.virtualFrames(frames: [main, CGRect(x: 3840, y: y, width: 1080, height: height)],
                                          scales: [1, scale], mainIndex: 0)[1].minY
        }
        // 2,100 points beside 2,160, half the size on the canvas: 60 points of arrangement
        // for 1,110 of canvas, past the limit. A point of drag is a point of canvas, and
        // centres level stay level.
        #expect(abs(start(30, height: 2100, scale: 2) - 555) < 0.001)
        #expect(abs(start(31, height: 2100, scale: 2) - start(30, height: 2100, scale: 2) - 1) < 0.001)
        #expect(abs(start(0, height: 2100, scale: 2) - 525) < 0.001)
        // The fork's reference displays, at 7.4, keep their level ends.
        #expect(abs(start(0, height: 2560, scale: 0.5)) < 0.001)
        #expect(abs(start(-400, height: 2560, scale: 0.5) - (2160 - 5120)) < 0.001)
    }

    @Test("dragging a display in the arrangement never makes the picture jump")
    func placementIsContinuous() {
        let main = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        func start(_ y: CGFloat, height: CGFloat, scale: CGFloat) -> CGFloat {
            SpannedGeometry.virtualFrames(frames: [main, CGRect(x: 3840, y: y, width: 1080, height: height)],
                                          scales: [1, scale], mainIndex: 0)[1].minY
        }
        // Taller and shorter than its neighbour, larger and smaller on the canvas. A point of
        // drag moves the display by at most the steepest stretch between two of the three.
        for (height, scale) in [(2560, 0.5), (2560, 2), (1440, 0.5), (1440, 1.5), (2100, 0.5)] as [(CGFloat, CGFloat)] {
            // (1440, 0.5) is shorter in the arrangement and longer on the canvas: centres only.
            let slack = 2160 - height, placedSlack = 2160 - height / scale
            let steepest = ((slack < 0) == (placedSlack < 0) ? max(1, placedSlack / slack) : 1) + 1e-6
            // Every place where the two still share an edge: beyond those they do not abut.
            var last = start(-height + 2, height: height, scale: scale)
            for y in stride(from: -height + 3, through: 2158, by: 1) {
                let next = start(y, height: height, scale: scale)
                #expect(next >= last, "height \(height) scale \(scale) y \(y)")
                #expect(next - last <= steepest, "height \(height) scale \(scale) y \(y): \(next - last)")
                last = next
            }
        }
    }

    @Test("displays the same length in the arrangement keep their centres")
    func equalLengthsKeepCentres() {
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        func placed(y: CGFloat) -> CGRect {
            SpannedGeometry.virtualFrames(frames: [main, CGRect(x: 2560, y: y, width: 2560, height: 1440)],
                                          scales: [1, 0.8], mainIndex: 0)[1]
        }
        #expect(placed(y: 0).midY == 720)
        #expect(placed(y: 100).midY == 820)
    }

    @Test("a margin is kept beside a display placed by its physical size")
    func marginsSurvivePlacement() {
        // Three in a row, the main display rightmost, the other two a third less dense: the
        // leftmost is placed at its neighbour's left edge less its own width, which need not
        // add back to that edge exactly.
        let frames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            CGRect(x: -3840, y: 0, width: 1920, height: 1080),
        ]
        let scales: [CGFloat] = [1, 0.7, 0.7]
        let placed = SpannedGeometry.virtualFrames(frames: frames, scales: scales, mainIndex: 0)
        #expect(SpannedGeometry.borderCounts(for: 0, frames: placed).left == 2)
        #expect(SpannedGeometry.borderCounts(for: 1, frames: placed).left == 1)
        #expect(SpannedGeometry.borderCounts(for: 2, frames: placed).left == 0)
        // A hair past the edge is still beside it; half a display is not.
        let hair = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: -100 + 1e-9, y: 0, width: 100, height: 100)]
        #expect(SpannedGeometry.borderCounts(for: 0, frames: hair).left == 1)
        let overlapping = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: -50, y: 0, width: 100, height: 100)]
        #expect(SpannedGeometry.borderCounts(for: 0, frames: overlapping).left == 0)

        let layout = SpannedGeometry.spannedLayout(frames: frames, leftMargin: 100, physicalScales: scales, mainIndex: 0)
        // Two gaps of 100 on the canvas, and each display past them by as many as lie to its left.
        #expect(abs(layout.canvas.width - (2560 + 2 * 1920 / 0.7 + 200)) < 1e-6)
        #expect(abs(layout.displays[0].zeroedOrigin.x - (2 * 1920 / 0.7 + 200)) < 1e-6)
        #expect(abs(layout.displays[1].zeroedOrigin.x - (1920 / 0.7 + 100)) < 1e-6)
    }

    @Test("a display that comes back in another resolution uses its remembered size, not its old density")
    func rememberedSizeFollowsResolution() {
        let main = Screen(id: 1, width: 2560, height: 1440, bottomLeftFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                          isMain: true, backingScaleFactor: 1, uuid: "main")
        func side(width: Int, height: Int) -> Screen {
            Screen(id: 2, width: width, height: height,
                   bottomLeftFrame: CGRect(x: 2560, y: 0, width: CGFloat(width), height: CGFloat(height)),
                   isMain: false, backingScaleFactor: 1, uuid: "side")
        }
        let sizes: [CGDirectDisplayID: CGSize] = [1: CGSize(width: 597, height: 336), 2: CGSize(width: 800, height: 450)]
        let memory = DisplayDetection.PhysicalSizeMemory()
        let before = side(width: 2560, height: 1440)
        DisplayDetection.applyPhysicalSizes(to: [main, before], enabled: true, memory: memory) { sizes[$0] ?? .zero }
        // Now at 1920×1080, and not reporting a size on this detection.
        let after = side(width: 1920, height: 1080)
        DisplayDetection.applyPhysicalSizes(to: [main, after], enabled: true, memory: memory) { $0 == 1 ? sizes[1]! : .zero }
        #expect(abs(after.spannedScale - before.spannedScale * 0.75) < 1e-9)
        // The same room on the canvas at either resolution: it is the same sheet of glass.
        #expect(abs(after.spannedFrame.width - before.spannedFrame.width) < 1e-6)
    }

    @Test("a display reached through another follows the one it abuts")
    func virtualFramesChain() {
        let frames = [
            CGRect(x: 0, y: 0, width: 1000, height: 1000),      // main
            CGRect(x: 1000, y: 0, width: 500, height: 1000),    // half density: 1000 wide placed
            CGRect(x: 1500, y: 0, width: 1000, height: 1000),   // main's density, beyond it
        ]
        let placed = SpannedGeometry.virtualFrames(frames: frames, scales: [1, 0.5, 1], mainIndex: 0)
        #expect(placed[1] == CGRect(x: 1000, y: -500, width: 1000, height: 2000))
        #expect(placed[2].minX == 2000)
        #expect(placed[2].midY == placed[1].midY)
    }

    @Test("detection fills each screen's place and scale from the sizes the displays report")
    func detectionAppliesPhysicalSizes() {
        func screens() -> [Screen] {
            [Screen(id: 3, width: 3840, height: 2160, bottomLeftFrame: joshFrames[0], isMain: true, backingScaleFactor: 1),
             Screen(id: 2, width: 1080, height: 2560, bottomLeftFrame: joshFrames[1], isMain: false, backingScaleFactor: 1)]
        }
        let sizes: [CGDirectDisplayID: CGSize] = [3: CGSize(width: 598.38, height: 340.77), 2: CGSize(width: 338.67, height: 802.77)]

        let on = screens()
        DisplayDetection.applyPhysicalSizes(to: on, enabled: true, memory: .init()) { sizes[$0] ?? .zero }
        #expect(on[0].spannedScale == 1)
        #expect(on[0].spannedFrame == joshFrames[0])
        #expect(abs(on[1].spannedScale - 0.5) < 0.001)
        #expect(abs(on[1].spannedFrame.width - 2160) < 1)
        #expect(abs(on[1].spannedFrame.maxY - joshFrames[1].maxY) < 1e-6)

        // Off, which is the default: the layout before physical sizes.
        let off = screens()
        DisplayDetection.applyPhysicalSizes(to: off, enabled: false, memory: .init()) { sizes[$0] ?? .zero }
        #expect(off.map(\.spannedScale) == [1, 1])
        #expect(off.map(\.spannedFrame) == joshFrames)

        // A main display that reports no size (DisplayLink): the same.
        let unknown = screens()
        DisplayDetection.applyPhysicalSizes(to: unknown, enabled: true, memory: .init()) { $0 == 2 ? sizes[2]! : .zero }
        #expect(unknown.map(\.spannedScale) == [1, 1])
        #expect(unknown.map(\.spannedFrame) == joshFrames)
    }

    @Test("a display's size from the diagonal the user entered")
    func physicalSizeFromDiagonal() throws {
        // A 29-inch 2560 × 1080 display: 26.7 × 11.3 in.
        let landscape = try #require(SpannedGeometry.physicalSize(diagonalInches: 29, shape: CGSize(width: 2560, height: 1080)))
        #expect(abs(landscape.width / 25.4 - 26.72) < 0.01)
        #expect(abs(landscape.height / 25.4 - 11.27) < 0.01)
        // On its side: the same, turned.
        let portrait = try #require(SpannedGeometry.physicalSize(diagonalInches: 29, shape: CGSize(width: 1080, height: 2560)))
        #expect(abs(portrait.width - landscape.height) < 1e-9 && abs(portrait.height - landscape.width) < 1e-9)
        #expect(abs(try #require(SpannedGeometry.diagonalInches(millimetres: portrait)) - 29) < 1e-9)

        #expect(SpannedGeometry.physicalSize(diagonalInches: 4.9, shape: CGSize(width: 2560, height: 1080)) == nil)
        #expect(SpannedGeometry.physicalSize(diagonalInches: 201, shape: CGSize(width: 2560, height: 1080)) == nil)
        #expect(SpannedGeometry.physicalSize(diagonalInches: .nan, shape: CGSize(width: 2560, height: 1080)) == nil)
        #expect(SpannedGeometry.physicalSize(diagonalInches: 29, shape: .zero) == nil)
        #expect(SpannedGeometry.diagonalInches(millimetres: .zero) == nil)
        // Sides whose squares overflow or vanish: no size and no diagonal, where there was a
        // zero or an infinite one.
        let huge = CGSize(width: 1e200, height: 1e200)
        let tiny = CGSize(width: CGFloat.leastNonzeroMagnitude, height: CGFloat.leastNonzeroMagnitude)
        #expect(SpannedGeometry.physicalSize(diagonalInches: 29, shape: huge) == nil)
        #expect(SpannedGeometry.physicalSize(diagonalInches: 29, shape: tiny) == nil)
        #expect(SpannedGeometry.diagonalInches(millimetres: huge) == nil)
        #expect(SpannedGeometry.diagonalInches(millimetres: tiny) == nil)
    }

    @Test("an entered diagonal is used in place of the size a display reports")
    func enteredSizeBeatsReported() throws {
        func screens() -> [Screen] {
            [Screen(id: 3, width: 3840, height: 2160, bottomLeftFrame: joshFrames[0], isMain: true, backingScaleFactor: 1, uuid: "main"),
             Screen(id: 2, width: 1080, height: 2560, bottomLeftFrame: joshFrames[1], isMain: false, backingScaleFactor: 1, uuid: "side")]
        }
        // The fork author's LG: a 29-inch display reporting a 34-inch model's size.
        let sizes: [CGDirectDisplayID: CGSize] = [3: CGSize(width: 598.38, height: 340.77), 2: CGSize(width: 338.67, height: 802.77)]
        let memory = DisplayDetection.PhysicalSizeMemory()

        let reported = screens()
        DisplayDetection.applyPhysicalSizes(to: reported, enabled: true, diagonals: [:], memory: memory) { sizes[$0] ?? .zero }
        #expect(abs(reported[1].spannedScale - 0.5) < 0.001)
        #expect(abs((reported[1].reportedDiagonalInches ?? 0) - 34.3) < 0.05)
        #expect(abs((reported[0].reportedDiagonalInches ?? 0) - 27.1) < 0.05)
        #expect(!reported[1].usesEnteredSize)

        // 29 entered: it is used, over the reported size and the remembered one.
        let entered = screens()
        DisplayDetection.applyPhysicalSizes(to: entered, enabled: true, diagonals: ["side": 29], memory: memory) { sizes[$0] ?? .zero }
        #expect(abs(entered[1].spannedScale - 0.591) < 0.002)
        #expect(entered[1].usesEnteredSize && !entered[0].usesEnteredSize)
        #expect(abs((entered[1].reportedDiagonalInches ?? 0) - 34.3) < 0.05)
        #expect(abs(entered[1].spannedFrame.height - 2560 / entered[1].spannedScale) < 1e-6)

        // The main display's own size can be entered: every other scale follows.
        let mainEntered = screens()
        DisplayDetection.applyPhysicalSizes(to: mainEntered, enabled: true, diagonals: ["main": 32, "side": 29], memory: memory) { sizes[$0] ?? .zero }
        #expect(mainEntered[0].spannedScale == 1)
        #expect(abs(mainEntered[1].spannedScale - 0.591 * 32 / 27.11) < 0.005)

        // The margins' centimetre follows the main display's entered size, and only that.
        #expect(DisplayDetection.enteredCentimetreInPoints(reported) == nil)
        #expect(DisplayDetection.enteredCentimetreInPoints(entered) == nil)
        let centimetre = try #require(DisplayDetection.enteredCentimetreInPoints(mainEntered))
        #expect(abs(centimetre - 3840 / (32 * 2.54 * 3840 / (3840 * 3840 + 2160 * 2160).squareRoot())) < 0.5)   // 54.2; the reported shape is not quite 16:9
        #expect(abs(centimetre - 3840 / 59.838) > 5)   // not the reported width's 64.2

        // A display that reports nothing, with a size entered.
        let silent = screens()
        DisplayDetection.applyPhysicalSizes(to: silent, enabled: true, diagonals: ["side": 29], memory: .init()) { $0 == 3 ? sizes[3]! : .zero }
        #expect(abs(silent[1].spannedScale - 0.591) < 0.002)
        #expect(silent[1].reportedDiagonalInches == nil)

        // An entry that is not a size is ignored.
        let bad = screens()
        DisplayDetection.applyPhysicalSizes(to: bad, enabled: true, diagonals: ["side": 2], memory: memory) { sizes[$0] ?? .zero }
        #expect(abs(bad[1].spannedScale - 0.5) < 0.001 && !bad[1].usesEnteredSize)

        // Off: nothing is laid out by size, entered or not; the reported size is still read.
        let off = screens()
        DisplayDetection.applyPhysicalSizes(to: off, enabled: false, diagonals: ["side": 29], memory: memory) { sizes[$0] ?? .zero }
        #expect(off.map(\.spannedScale) == [1, 1])
        #expect(off.map(\.spannedFrame) == joshFrames)
        #expect(off[1].reportedDiagonalInches != nil && !off[1].usesEnteredSize)
        let mainOff = screens()
        DisplayDetection.applyPhysicalSizes(to: mainOff, enabled: false, diagonals: ["main": 32], memory: memory) { sizes[$0] ?? .zero }
        #expect(DisplayDetection.enteredCentimetreInPoints(mainOff) == nil)

        // A laptop beside a large TV.
        func pair() -> [Screen] {
            [Screen(id: 1, width: 1512, height: 982, bottomLeftFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true, backingScaleFactor: 2, uuid: "laptop"),
             Screen(id: 4, width: 1920, height: 1080, bottomLeftFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1080), isMain: false, backingScaleFactor: 1, uuid: "tv")]
        }
        let tvSizes: [CGDirectDisplayID: CGSize] = [1: CGSize(width: 302, height: 196), 4: CGSize(width: 1882, height: 1058)]
        // The TV's own reported size counts, with nothing entered: typing the size a display
        // reports is not an entry, so a narrower range for reported sizes left no way to use it.
        let reportedTV = pair()
        DisplayDetection.applyPhysicalSizes(to: reportedTV, enabled: true, diagonals: [:], memory: .init()) { tvSizes[$0] ?? .zero }
        #expect(abs(reportedTV[1].spannedScale - 0.204) < 0.003 && !reportedTV[1].usesEnteredSize)
        let enteredTV = pair()
        DisplayDetection.applyPhysicalSizes(to: enteredTV, enabled: true, diagonals: ["tv": 85], memory: .init()) { tvSizes[$0] ?? .zero }
        #expect(abs(enteredTV[1].spannedScale - 0.204) < 0.003 && enteredTV[1].usesEnteredSize)

        // A 16:9 resolution on a 21:9 panel: the entered diagonal is the panel's, so it is
        // split by the reported shape and the picture fills the panel's height.
        func barred() -> [Screen] {
            [Screen(id: 3, width: 3840, height: 2160, bottomLeftFrame: joshFrames[0], isMain: true, backingScaleFactor: 1, uuid: "main"),
             Screen(id: 5, width: 1920, height: 1080, bottomLeftFrame: CGRect(x: 3840, y: 0, width: 1920, height: 1080), isMain: false, backingScaleFactor: 1, uuid: "wide")]
        }
        let wideSizes: [CGDirectDisplayID: CGSize] = [3: sizes[3]!, 5: CGSize(width: 802.77, height: 338.67)]
        let panel = barred()
        DisplayDetection.applyPhysicalSizes(to: panel, enabled: true, diagonals: ["wide": 29], memory: .init()) { wideSizes[$0] ?? .zero }
        let panelHeight = 29 * 25.4 * 338.67 / (802.77 * 802.77 + 338.67 * 338.67).squareRoot()
        let mainDensity = ((3840 / 598.38) * (2160 / 340.77)).squareRoot()
        #expect(abs(panel[1].spannedScale - (1080 / panelHeight) / mainDensity) < 0.002)
    }

    @Test("physical sizing is off unless the setting says so, and settings from before it still decode")
    func physicalSizeSettingDefaultsOff() throws {
        #expect(DisplaySettings.default.spannedPhysicalSize == nil)
        #expect(DisplaySettings.default.displayDiagonals == nil)
        let old = Data(#"{"intDisplayMode":0,"intViewingMode":2,"intAspectMode":0,"displayMarginsAdvanced":false,"horizontalMargin":0,"verticalMargin":0,"advancedMargins":""}"#.utf8)
        let decoded = try JSONDecoder().decode(DisplaySettings.self, from: old)
        #expect(decoded.spannedPhysicalSize == nil && decoded.displayDiagonals == nil)
        var edited = decoded
        edited.spannedPhysicalSize = true
        edited.displayDiagonals = ["side": 29]
        let back = try JSONDecoder().decode(DisplaySettings.self, from: JSONEncoder().encode(edited))
        #expect(back.spannedPhysicalSize == true && back.displayDiagonals == ["side": 29])
    }
}

@Suite("Display size entry")
struct DisplaySizeEntryTests {
    @Test("The size field's text, to and from a diagonal")
    func displaySizeFieldText() {
        let us = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE")
        #expect(DisplaySizeText.text(29, locale: us) == "29" && DisplaySizeText.text(34.3, locale: us) == "34.3")
        #expect(DisplaySizeText.text(34.3, locale: de) == "34,3" && DisplaySizeText.text(nil) == "")
        #expect(DisplaySizeText.entry(" 29 ", locale: us) == .size(29) && DisplaySizeText.entry("34,3", locale: de) == .size(34.3))
        // Either decimal mark, whatever the Mac's format.
        #expect(DisplaySizeText.entry("29.5", locale: de) == .size(29.5) && DisplaySizeText.entry("34,3", locale: us) == .size(34.3))
        #expect(DisplaySizeText.entry("", locale: us) == .empty && DisplaySizeText.entry("big", locale: us) == .notANumber)
        // Set has something to do as soon as the text is not the stored size.
        #expect(DisplaySizeText.same("34.3", 34.3, locale: us) && DisplaySizeText.same("", nil, locale: us))
        #expect(!DisplaySizeText.same("29", 34.3, locale: us) && !DisplaySizeText.same("", 29, locale: us))
        #expect(!DisplaySizeText.same("2", nil, locale: us) && !DisplaySizeText.same("x", 29, locale: us))
        // A stored 29.25 shows as 29.2 or 29.3: unedited, that is still the stored size.
        #expect(DisplaySizeText.same(DisplaySizeText.text(29.25, locale: us), 29.25, locale: us))
    }

    @Test("A typed size is stored, clears the entry, or is refused")
    func outcome() {
        let inch = DisplaySizeUnit.inches
        #expect(DisplaySizeEntry.outcome(.size(29), reported: 34.3, unit: inch) == .store(29))
        // No reported size: any size in range is an entry.
        #expect(DisplaySizeEntry.outcome(.size(85), reported: nil, unit: inch) == .store(85))
        // The reported size typed back, or an empty field, is not an entry.
        #expect(DisplaySizeEntry.outcome(.size(34.3), reported: 34.3, unit: inch) == .clear)
        #expect(DisplaySizeEntry.outcome(.empty, reported: 34.3, unit: inch) == .clear)
        #expect(DisplaySizeEntry.outcome(.empty, reported: nil, unit: inch) == .clear)
        // Not a number, not finite, or out of range.
        #expect(DisplaySizeEntry.outcome(.notANumber, reported: 27, unit: inch) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(.infinity), reported: 27, unit: inch) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(.nan), reported: 27, unit: inch) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(4.9), reported: 27, unit: inch) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(200.1), reported: 27, unit: inch) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(5), reported: 27, unit: inch) == .store(5))
        #expect(DisplaySizeEntry.outcome(.size(200), reported: 27, unit: inch) == .store(200))
    }

    @Test("Centimetres are typed and shown, inches stored")
    func centimetres() {
        let cm = DisplaySizeUnit.centimetres
        // 68.6 cm is a 27-inch display.
        #expect(DisplaySizeEntry.shown(inches: 27, unit: cm) == 68.6)
        #expect(DisplaySizeEntry.outcome(.size(75), reported: 68.6, unit: cm) == .store(75 / 2.54))
        // What was stored shows again as what was typed.
        #expect(DisplaySizeEntry.shown(inches: 75 / 2.54, unit: cm) == 75)
        // The reported size typed back, in centimetres, clears the entry.
        #expect(DisplaySizeEntry.outcome(.size(68.6), reported: 68.6, unit: cm) == .clear)
        // The range is the same sizes: 5 to 200 inches.
        #expect(cm.accepted == 13...508 && DisplaySizeUnit.inches.accepted == 5...200)
        #expect(DisplaySizeEntry.outcome(.size(13), reported: nil, unit: cm) == .store(13 / 2.54))
        #expect(DisplaySizeEntry.outcome(.size(508), reported: nil, unit: cm) == .store(200))
        #expect(DisplaySizeEntry.outcome(.size(12), reported: nil, unit: cm) == .refuse)
        #expect(DisplaySizeEntry.outcome(.size(509), reported: nil, unit: cm) == .refuse)
    }

    @Test("The unit follows the region's measurement system")
    func unit() {
        #expect(DisplaySizeUnit.current(locale: Locale(identifier: "en_US")) == .inches)
        #expect(DisplaySizeUnit.current(locale: Locale(identifier: "en_GB")) == .inches)
        #expect(DisplaySizeUnit.current(locale: Locale(identifier: "fr_FR")) == .centimetres)
        #expect(DisplaySizeUnit.current(locale: Locale(identifier: "de_DE")) == .centimetres)
    }

    @Test("A diagonal is shown to one decimal")
    func shown() {
        let inch = DisplaySizeUnit.inches
        #expect(DisplaySizeEntry.shown(inches: 26.96, unit: inch) == 27)
        #expect(DisplaySizeEntry.shown(inches: 34.34, unit: inch) == 34.3)
        #expect(DisplaySizeEntry.shown(inches: nil, unit: inch) == nil)
        #expect(DisplaySizeEntry.shown(inches: .nan, unit: inch) == nil)
    }
}

@Suite("Advanced Per-Display Margins")
struct AdvancedMarginTests {

    @Test("AdvancedMargin JSON round-trips")
    func roundTrip() throws {
        // Origins from the tester's 4-display layout — negative
        // coordinates and fractional offsets must survive.
        let margin = AdvancedMargin(displays: [
            DisplayAdvancedMargin(zleft: -1440, ztop: -712, offsetleft: 2.5, offsettop: -1),
            DisplayAdvancedMargin(zleft: 0, ztop: 0, offsetleft: 0, offsettop: 0),
        ])
        let data = try JSONEncoder().encode(margin)
        let decoded = try JSONDecoder().decode(AdvancedMargin.self, from: data)
        #expect(decoded == margin)
    }

    @Test("legacy raw-string formats fail to decode (gate falls back to empty)")
    func legacyStringsRejected() {
        // The pre-4.1 UI let users type these; the engine's gate
        // (`displayMarginsAdvanced && !displays.isEmpty`) relies on them
        // decoding to nothing rather than garbage.
        for legacy in ["0,0,0,0;1,2,3,4", "top,left,bottom,right", ""] {
            let decoded = legacy.data(using: .utf8).flatMap {
                try? JSONDecoder().decode(AdvancedMargin.self, from: $0)
            }
            #expect(decoded == nil, "'\(legacy)' should not decode")
        }
    }
}

// MARK: - Appex CoreGraphics enumeration helpers

@Suite("Display topology (appex CoreGraphics enumeration)")
struct DisplayTopologyTests {

    @Test("CG bounds flip to Cocoa frames about the main display height")
    func cgToCocoaFlip() {
        // The 2026-08-22 four-display bundle: CG bounds from the window
        // dump, Cocoa frames from system-info.txt (main = 2560×1440).
        let mainH: CGFloat = 1440
        #expect(DisplayDetection.cocoaFrame(fromCGBounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), mainHeight: mainH)
                == CGRect(x: 0, y: 0, width: 2560, height: 1440))
        // MacBook below-right of main
        #expect(DisplayDetection.cocoaFrame(fromCGBounds: CGRect(x: 2560, y: 1440, width: 1512, height: 982), mainHeight: mainH)
                == CGRect(x: 2560, y: -982, width: 1512, height: 982))
        // Portrait DisplayLink DELL left of main, top edge above main
        #expect(DisplayDetection.cocoaFrame(fromCGBounds: CGRect(x: -1440, y: -408, width: 1440, height: 2560), mainHeight: mainH)
                == CGRect(x: -1440, y: -712, width: 1440, height: 2560))
        // Second 1440p to the right, same height: unchanged
        #expect(DisplayDetection.cocoaFrame(fromCGBounds: CGRect(x: 2560, y: 0, width: 2560, height: 1440), mainHeight: mainH)
                == CGRect(x: 2560, y: 0, width: 2560, height: 1440))
    }

    @Test("topology signature is order-independent and changes with the set")
    func topologySignature() {
        let a = Screen(id: 1, width: 2560, height: 1440,
                       bottomLeftFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                       isMain: true, backingScaleFactor: 2)
        let b = Screen(id: 4, width: 1440, height: 2560,
                       bottomLeftFrame: CGRect(x: -1440, y: -712, width: 1440, height: 2560),
                       isMain: false, backingScaleFactor: 1)
        #expect(DisplayDetection.topologySignature(of: [a, b]) == DisplayDetection.topologySignature(of: [b, a]))
        #expect(DisplayDetection.topologySignature(of: [a]) != DisplayDetection.topologySignature(of: [a, b]))
        #expect(DisplayDetection.topologySignature(of: []) == "")
        // The same monitor re-numbered after wake (DisplayLink 4 → 5) is a change
        let b2 = Screen(id: 5, width: 1440, height: 2560,
                        bottomLeftFrame: b.bottomLeftFrame,
                        isMain: false, backingScaleFactor: 1)
        #expect(DisplayDetection.topologySignature(of: [a, b]) != DisplayDetection.topologySignature(of: [a, b2]))
        // A rearrangement (same ids, moved frame) is a change too
        let bMoved = Screen(id: 4, width: 1440, height: 2560,
                            bottomLeftFrame: CGRect(x: 2560, y: -712, width: 1440, height: 2560),
                            isMain: false, backingScaleFactor: 1)
        #expect(DisplayDetection.topologySignature(of: [a, b]) != DisplayDetection.topologySignature(of: [a, bMoved]))
    }
}
