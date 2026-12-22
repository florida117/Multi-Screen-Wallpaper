import XCTest
import CoreGraphics
@testable import WallpaperGeometry

final class WallpaperGeometryTests: XCTestCase {

    // MARK: evenFractions

    func testEvenFractions() {
        XCTAssertEqual(WallpaperGeometry.evenFractions(count: 0), [])
        XCTAssertEqual(WallpaperGeometry.evenFractions(count: 1), [])
        XCTAssertEqual(WallpaperGeometry.evenFractions(count: 2), [0.5])
        let three = WallpaperGeometry.evenFractions(count: 3)
        XCTAssertEqual(three.count, 2)
        XCTAssertEqual(three[0], 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(three[1], 2.0 / 3.0, accuracy: 1e-9)
    }

    // MARK: proportionalFractions / defaultFractions

    func testProportionalFractionsMatchesEvenForEqualSpans() {
        let f = WallpaperGeometry.proportionalFractions(spans: [1000, 1000, 1000])
        XCTAssertEqual(f.count, 2)
        XCTAssertEqual(f[0], 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(f[1], 2.0 / 3.0, accuracy: 1e-9)
    }

    func testProportionalFractionsWeightsBySpan() {
        // 3440 + 2560 = 6000; the cut belongs at 3440/6000.
        let f = WallpaperGeometry.proportionalFractions(spans: [3440, 2560])
        XCTAssertEqual(f, [3440.0 / 6000.0])
    }

    func testProportionalFractionsAreAscending() {
        let f = WallpaperGeometry.proportionalFractions(spans: [1000, 3440, 2560, 800])
        XCTAssertEqual(f.count, 3)
        XCTAssertEqual(f, f.sorted())
        XCTAssertTrue(f.allSatisfy { $0 > 0 && $0 < 1 })
    }

    func testProportionalFractionsDegenerateInputs() {
        XCTAssertEqual(WallpaperGeometry.proportionalFractions(spans: []), [])
        XCTAssertEqual(WallpaperGeometry.proportionalFractions(spans: [1920]), [])
        // A non-positive span cannot be weighted; fall back to an even split.
        XCTAssertEqual(WallpaperGeometry.proportionalFractions(spans: [1920, 0]), [0.5])
    }

    func testDefaultFractionsUsesWidthForRowAndHeightForColumn() {
        let row = [CGRect(x: 0, y: 0, width: 3440, height: 1440),
                   CGRect(x: 3440, y: 0, width: 2560, height: 1440)]
        XCTAssertEqual(WallpaperGeometry.defaultFractions(orderedFrames: row, arrangement: .row, axis: .horizontal),
                       [3440.0 / 6000.0])

        let column = [CGRect(x: 0, y: 1080, width: 1920, height: 1080),
                      CGRect(x: 0, y: 0, width: 1920, height: 2160)]
        XCTAssertEqual(WallpaperGeometry.defaultFractions(orderedFrames: column, arrangement: .column, axis: .vertical),
                       [1080.0 / 3240.0])
    }

    func testDefaultFractionsEmptyForGridAndSingleDisplay() {
        let frames = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        XCTAssertEqual(WallpaperGeometry.defaultFractions(orderedFrames: frames, arrangement: .grid, axis: .horizontal), [])
        XCTAssertEqual(WallpaperGeometry.defaultFractions(orderedFrames: [frames[0]], arrangement: .row, axis: .horizontal), [])
    }

    /// The regression this whole change exists for: with displays of differing
    /// width, an even split makes each screen sample the source at a different
    /// rate, so the image visibly steps in scale at the seam.
    func testDefaultFractionsGiveEveryDisplayTheSameSamplingRate() {
        let frames = [CGRect(x: 0, y: 0, width: 3440, height: 1440),
                      CGRect(x: 3440, y: 0, width: 2560, height: 1440)]
        let extent = CGRect(x: 0, y: 0, width: 6000, height: 1600)

        /// Source pixels consumed per screen pixel, vertically, for each display.
        func samplingRates(cuts: [CGFloat]) -> [CGFloat] {
            (0..<2).map { i in
                let slice = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: i)
                let crop = WallpaperGeometry.centerCrop(slice, toAspect: frames[i].width / frames[i].height)
                return crop.height / frames[i].height
            }
        }

        let even = samplingRates(cuts: [0] + WallpaperGeometry.evenFractions(count: 2) + [1])
        XCTAssertNotEqual(even[0], even[1], accuracy: 0.01,
                          "an even split should NOT match here — that is the bug being fixed")

        let proportional = samplingRates(
            cuts: [0] + WallpaperGeometry.defaultFractions(orderedFrames: frames, arrangement: .row, axis: .horizontal) + [1])
        XCTAssertEqual(proportional[0], proportional[1], accuracy: 1e-9)
    }

    // MARK: visibleExtent / offset clamping

    func testVisibleExtentAtZoomOneIsTheWholeImage() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        XCTAssertEqual(WallpaperGeometry.visibleExtent(extent, zoom: 1, offset: .zero), extent)
        // Below 1 is treated as 1 rather than zooming out past the image.
        XCTAssertEqual(WallpaperGeometry.visibleExtent(extent, zoom: 0.5, offset: .zero), extent)
    }

    func testVisibleExtentAtZoomOneIgnoresOffset() {
        // Nothing to pan to when the whole image already fits.
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        XCTAssertEqual(WallpaperGeometry.visibleExtent(extent, zoom: 1, offset: CGSize(width: 0.4, height: 0.4)), extent)
    }

    func testVisibleExtentCentresWhenNotPanned() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        let v = WallpaperGeometry.visibleExtent(extent, zoom: 2, offset: .zero)
        XCTAssertEqual(v, CGRect(x: 1000, y: 250, width: 2000, height: 500))
    }

    func testVisibleExtentPansAndStaysInsideTheImage() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        // Max offset at 2x is (1 - 1/2)/2 = 0.25 of the extent.
        XCTAssertEqual(WallpaperGeometry.maxOffset(zoom: 2), 0.25, accuracy: 1e-9)

        let right = WallpaperGeometry.visibleExtent(extent, zoom: 2, offset: CGSize(width: 0.25, height: 0))
        XCTAssertEqual(right.maxX, extent.maxX, accuracy: 1e-6)

        // Beyond the limit clamps rather than running off the edge.
        let past = WallpaperGeometry.visibleExtent(extent, zoom: 2, offset: CGSize(width: 5, height: -5))
        XCTAssertEqual(past.maxX, extent.maxX, accuracy: 1e-6)
        XCTAssertEqual(past.minY, extent.minY, accuracy: 1e-6)
    }

    func testVisibleExtentAlwaysWithinExtent() {
        let extent = CGRect(x: 100, y: 50, width: 4000, height: 1000)
        for zoom in stride(from: 1.0 as CGFloat, through: 4.0, by: 0.25) {
            for dx in stride(from: -1.0 as CGFloat, through: 1.0, by: 0.2) {
                let v = WallpaperGeometry.visibleExtent(extent, zoom: zoom, offset: CGSize(width: dx, height: -dx))
                XCTAssertTrue(extent.contains(v.insetBy(dx: -1e-6, dy: -1e-6).intersection(extent)))
                XCTAssertGreaterThanOrEqual(v.minX, extent.minX - 1e-6)
                XCTAssertGreaterThanOrEqual(v.minY, extent.minY - 1e-6)
                XCTAssertLessThanOrEqual(v.maxX, extent.maxX + 1e-6)
                XCTAssertLessThanOrEqual(v.maxY, extent.maxY + 1e-6)
            }
        }
    }

    func testVisibleExtentPreservesAspectRatio() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        for zoom in [1.0, 1.5, 2.0, 3.7] as [CGFloat] {
            let v = WallpaperGeometry.visibleExtent(extent, zoom: zoom, offset: CGSize(width: 0.1, height: -0.05))
            XCTAssertEqual(v.width / v.height, extent.width / extent.height, accuracy: 1e-9)
        }
    }

    func testClampOffsetCollapsesToZeroAtZoomOne() {
        XCTAssertEqual(WallpaperGeometry.maxOffset(zoom: 1), 0)
        let c = WallpaperGeometry.clampOffset(CGSize(width: 0.9, height: -0.9), zoom: 1)
        XCTAssertEqual(c.width, 0)
        XCTAssertEqual(c.height, 0)
    }

    // MARK: analyzeLayout

    func testSingleDisplayIsRow() {
        let layout = WallpaperGeometry.analyzeLayout(frames: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        XCTAssertEqual(layout.arrangement, .row)
        XCTAssertEqual(layout.order, [0])
    }

    func testHorizontalRowEqualDisplays() {
        let frames = [
            CGRect(x: 0, y: 0, width: 1920, height: 1080),
            CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        ]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .row)
        XCTAssertEqual(layout.axis, .horizontal)
        XCTAssertEqual(layout.order, [0, 1])
    }

    func testRowSortedLeftToRightRegardlessOfInputOrder() {
        let frames = [
            CGRect(x: 1920, y: 0, width: 1920, height: 1080),  // right, given first
            CGRect(x: 0, y: 0, width: 1920, height: 1080),     // left
        ]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .row)
        XCTAssertEqual(layout.order, [1, 0])
    }

    func testRowWithMixedHeightsBottomAligned() {
        // 27" + 24" side by side, shorter fully within taller's vertical band.
        let frames = [
            CGRect(x: 0, y: 0, width: 2560, height: 1440),
            CGRect(x: 2560, y: 0, width: 1920, height: 1080),
        ]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .row)
    }

    func testVerticalColumn() {
        // Two displays stacked; top display has the larger maxY.
        let frames = [
            CGRect(x: 0, y: 0, width: 1920, height: 1080),      // bottom
            CGRect(x: 0, y: 1080, width: 1920, height: 1080),   // top
        ]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .column)
        XCTAssertEqual(layout.axis, .vertical)
        XCTAssertEqual(layout.order, [1, 0])  // top-to-bottom
    }

    func testGridLayout() {
        let frames = [
            CGRect(x: 0, y: 1080, width: 1920, height: 1080),      // top-left
            CGRect(x: 1920, y: 1080, width: 1920, height: 1080),   // top-right
            CGRect(x: 0, y: 0, width: 1920, height: 1080),         // bottom-left
            CGRect(x: 1920, y: 0, width: 1920, height: 1080),      // bottom-right
        ]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .grid)
        // Reading order: top band left-to-right, then bottom band.
        XCTAssertEqual(layout.order, [0, 1, 2, 3])
    }

    // MARK: sliceRect

    func testSliceRectHorizontal() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        let cuts: [CGFloat] = [0, 0.25, 1]
        let s0 = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: 0)
        let s1 = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: 1)
        XCTAssertEqual(s0, CGRect(x: 0, y: 0, width: 1000, height: 1000))
        XCTAssertEqual(s1, CGRect(x: 1000, y: 0, width: 3000, height: 1000))
    }

    func testSliceRectVerticalTopFirst() {
        let extent = CGRect(x: 0, y: 0, width: 1000, height: 4000)
        let cuts: [CGFloat] = [0, 0.25, 1]
        // Section 0 is the TOP of the image (highest Y).
        let top = WallpaperGeometry.sliceRect(in: extent, axis: .vertical, cuts: cuts, index: 0)
        let bottom = WallpaperGeometry.sliceRect(in: extent, axis: .vertical, cuts: cuts, index: 1)
        XCTAssertEqual(top, CGRect(x: 0, y: 3000, width: 1000, height: 1000))
        XCTAssertEqual(bottom, CGRect(x: 0, y: 0, width: 1000, height: 3000))
    }

    // MARK: centerCrop

    func testCenterCropTrimsWidthWhenSourceWider() {
        // Source 2:1, target 1:1 -> trim width, keep full height.
        let crop = WallpaperGeometry.centerCrop(CGRect(x: 0, y: 0, width: 200, height: 100), toAspect: 1)
        XCTAssertEqual(crop, CGRect(x: 50, y: 0, width: 100, height: 100))
    }

    func testCenterCropTrimsHeightWhenSourceTaller() {
        // Source 1:2, target 1:1 -> trim height, keep full width.
        let crop = WallpaperGeometry.centerCrop(CGRect(x: 0, y: 0, width: 100, height: 200), toAspect: 1)
        XCTAssertEqual(crop, CGRect(x: 0, y: 50, width: 100, height: 100))
    }

    func testCenterCropMatchingAspectIsNoOp() {
        let rect = CGRect(x: 10, y: 20, width: 160, height: 90)
        let crop = WallpaperGeometry.centerCrop(rect, toAspect: 160.0 / 90.0)
        XCTAssertEqual(crop.width, rect.width, accuracy: 1e-6)
        XCTAssertEqual(crop.height, rect.height, accuracy: 1e-6)
    }

    // MARK: alignedCrop / cropAlignment

    func testAlignedCropAtCentreMatchesCenterCrop() {
        // The whole change rests on this: centred alignment must be a no-op, or
        // every already-aligned setup would shift.
        let centre = CGPoint(x: 0.5, y: 0.5)
        for rect in [CGRect(x: 0, y: 0, width: 200, height: 100),
                     CGRect(x: 10, y: 20, width: 100, height: 200),
                     CGRect(x: -5, y: 3, width: 160, height: 90)] {
            for aspect in [0.5, 1.0, 1.777, 2.389] as [CGFloat] {
                XCTAssertEqual(WallpaperGeometry.alignedCrop(rect, toAspect: aspect, alignment: centre),
                               WallpaperGeometry.centerCrop(rect, toAspect: aspect))
            }
        }
    }

    func testAlignedCropSlidesTheTrimmedAxisOnly() {
        // Source 1:2, target 1:1 -> height is trimmed, so alignY moves the crop.
        let rect = CGRect(x: 0, y: 0, width: 100, height: 200)
        let bottom = WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0.5, y: 0))
        let top = WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0.5, y: 1))
        XCTAssertEqual(bottom, CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(top, CGRect(x: 0, y: 100, width: 100, height: 100))

        // alignX is irrelevant here because the width was not trimmed.
        XCTAssertEqual(WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0, y: 0.5)),
                       WallpaperGeometry.centerCrop(rect, toAspect: 1))
    }

    func testAlignedCropClampsOutOfRangeAlignment() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 200)
        XCTAssertEqual(WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0, y: -3)),
                       WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0, y: 0)))
        XCTAssertEqual(WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0, y: 9)),
                       WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: 0, y: 1)))
    }

    func testAlignedCropStaysInsideTheSourceRect() {
        let rect = CGRect(x: 7, y: 11, width: 300, height: 100)
        for a in stride(from: 0.0 as CGFloat, through: 1.0, by: 0.1) {
            let crop = WallpaperGeometry.alignedCrop(rect, toAspect: 1, alignment: CGPoint(x: a, y: a))
            XCTAssertGreaterThanOrEqual(crop.minX, rect.minX - 1e-9)
            XCTAssertLessThanOrEqual(crop.maxX, rect.maxX + 1e-9)
            XCTAssertGreaterThanOrEqual(crop.minY, rect.minY - 1e-9)
            XCTAssertLessThanOrEqual(crop.maxY, rect.maxY + 1e-9)
        }
    }

    // MARK: arrangedCrop

    func testArrangedCropIsCentreCropForUniformRow() {
        // Equal displays, bottom aligned: nothing may move, or every ordinary
        // setup would shift on upgrade.
        let frames = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        let slice = CGRect(x: 0, y: 0, width: 1500, height: 1400)
        for f in frames {
            XCTAssertEqual(WallpaperGeometry.arrangedCrop(slice, toAspect: 1920.0 / 1080.0,
                                                          frame: f, union: union, arrangement: .row),
                           WallpaperGeometry.centerCrop(slice, toAspect: 1920.0 / 1080.0))
        }
    }

    func testArrangedCropIsCentreCropForGrid() {
        let union = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        let cell = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
        let slice = CGRect(x: 0, y: 0, width: 1500, height: 1400)
        XCTAssertEqual(WallpaperGeometry.arrangedCrop(slice, toAspect: 1.6, frame: cell,
                                                      union: union, arrangement: .grid),
                       WallpaperGeometry.centerCrop(slice, toAspect: 1.6))
    }

    /// The property that matters: with proportional splits, a staggered row must
    /// share ONE linear map from desk space to image space, so a feature crossing
    /// the seam does not jump. Checked by mapping each display's physical centre
    /// into the image and requiring the results to agree.
    func testArrangedCropGivesContinuityAcrossAStaggeredSeam() {
        // 27" at desk level, 24" mounted higher (top edges aligned).
        let frames = [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                      CGRect(x: 2560, y: 360, width: 1920, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        let extent = CGRect(x: 0, y: 0, width: 3000, height: 1400)
        let cuts: [CGFloat] = [0] + WallpaperGeometry.defaultFractions(
            orderedFrames: frames, arrangement: .row, axis: .horizontal) + [1]

        var mapped: [CGFloat] = []
        var rates: [CGFloat] = []
        for i in 0..<2 {
            let slice = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: i)
            let aspect = frames[i].width / frames[i].height
            let crop = WallpaperGeometry.arrangedCrop(slice, toAspect: aspect, frame: frames[i],
                                                      union: union, arrangement: .row)
            let rate = crop.height / frames[i].height
            rates.append(rate)
            // Image Y that lands at the union's vertical centre on this display.
            mapped.append(crop.minY + (union.midY - frames[i].minY) * rate)
        }
        // Proportional splits give both displays the same sampling rate...
        XCTAssertEqual(rates[0], rates[1], accuracy: 1e-9)
        // ...and the shared mapping then puts the same image row at the same
        // physical height on both. The old centre crop failed this by ~36px.
        XCTAssertEqual(mapped[0], mapped[1], accuracy: 1e-6)
    }

    func testArrangedCropCentresWhenDisplaysShareACentreLine() {
        // A 1080 display centred beside a 1440 one shares its centre line, so the
        // centre band genuinely is correct and the crop must not move.
        let frames = [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                      CGRect(x: 2560, y: 180, width: 1920, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        let extent = CGRect(x: 0, y: 0, width: 3000, height: 1400)
        let cuts: [CGFloat] = [0] + WallpaperGeometry.defaultFractions(
            orderedFrames: frames, arrangement: .row, axis: .horizontal) + [1]
        let slice = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: 1)
        let aspect = frames[1].width / frames[1].height
        let crop = WallpaperGeometry.arrangedCrop(slice, toAspect: aspect, frame: frames[1],
                                                  union: union, arrangement: .row)
        XCTAssertEqual(crop.midY, WallpaperGeometry.centerCrop(slice, toAspect: aspect).midY, accuracy: 1e-6)
    }

    func testArrangedCropRaisesTheHigherDisplayAndLowersTheLower() {
        let tall = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let extent = CGRect(x: 0, y: 0, width: 3000, height: 1400)
        let aspect = 1920.0 / 1080.0

        func midY(smallY: CGFloat) -> CGFloat {
            let frames = [tall, CGRect(x: 2560, y: smallY, width: 1920, height: 1080)]
            let union = WallpaperGeometry.unionBox(frames)
            let cuts: [CGFloat] = [0] + WallpaperGeometry.defaultFractions(
                orderedFrames: frames, arrangement: .row, axis: .horizontal) + [1]
            let slice = WallpaperGeometry.sliceRect(in: extent, axis: .horizontal, cuts: cuts, index: 1)
            return WallpaperGeometry.arrangedCrop(slice, toAspect: aspect, frame: frames[1],
                                                  union: union, arrangement: .row).midY
        }
        // Top-aligned sits higher in the image than centred, which sits higher
        // than bottom-aligned. (Image Y is up, so higher display -> larger Y.)
        XCTAssertGreaterThan(midY(smallY: 360), midY(smallY: 180))
        XCTAssertGreaterThan(midY(smallY: 180), midY(smallY: 0))
    }

    func testArrangedCropStaysInsideTheSlice() {
        // An extreme arrangement must clamp rather than sample outside the image.
        let frames = [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                      CGRect(x: 2560, y: 5000, width: 1920, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        let slice = CGRect(x: 0, y: 0, width: 1200, height: 1400)
        let crop = WallpaperGeometry.arrangedCrop(slice, toAspect: 1920.0 / 1080.0,
                                                  frame: frames[1], union: union, arrangement: .row)
        XCTAssertGreaterThanOrEqual(crop.minY, slice.minY - 1e-9)
        XCTAssertLessThanOrEqual(crop.maxY, slice.maxY + 1e-9)
    }

    func testArrangedCropLeavesTheSplitAxisAlone() {
        // In a row the splits own the horizontal, so x must match the centre crop
        // even though the two displays sit at very different x positions.
        let frames = [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                      CGRect(x: 2560, y: 360, width: 1920, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        let slice = CGRect(x: 0, y: 0, width: 1200, height: 1400)
        let aspect = 1920.0 / 1080.0
        XCTAssertEqual(WallpaperGeometry.arrangedCrop(slice, toAspect: aspect, frame: frames[1],
                                                      union: union, arrangement: .row).minX,
                       WallpaperGeometry.centerCrop(slice, toAspect: aspect).minX, accuracy: 1e-9)
    }

    func testArrangedCropColumnFollowsHorizontalOffset() {
        // Transpose: stacked displays, the narrower one pushed to the right.
        let frames = [CGRect(x: 0, y: 1080, width: 2000, height: 1080),
                      CGRect(x: 1000, y: 0, width: 1000, height: 1080)]
        let union = WallpaperGeometry.unionBox(frames)
        // Slice wider than the target aspect, so the WIDTH is what gets trimmed.
        let slice = CGRect(x: 0, y: 0, width: 3000, height: 900)
        let aspect = 1000.0 / 1080.0
        let crop = WallpaperGeometry.arrangedCrop(slice, toAspect: aspect, frame: frames[1],
                                                  union: union, arrangement: .column)
        XCTAssertGreaterThan(crop.midX, WallpaperGeometry.centerCrop(slice, toAspect: aspect).midX)
        XCTAssertEqual(crop.minY, WallpaperGeometry.centerCrop(slice, toAspect: aspect).minY, accuracy: 1e-9)
    }

    // MARK: proportionalRect

    func testProportionalRectMapsGridCell() {
        let extent = CGRect(x: 0, y: 0, width: 4000, height: 2000)
        let union = CGRect(x: 0, y: 0, width: 3840, height: 2160)
        let topLeft = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
        let mapped = WallpaperGeometry.proportionalRect(in: extent, screenFrame: topLeft, unionBox: union)
        XCTAssertEqual(mapped.minX, 0, accuracy: 1e-6)
        XCTAssertEqual(mapped.width, 2000, accuracy: 1e-6)   // half of 4000
        XCTAssertEqual(mapped.height, 1000, accuracy: 1e-6)  // half of 2000
        XCTAssertEqual(mapped.minY, 1000, accuracy: 1e-6)    // top half (Y-up)
    }


    // MARK: displayCrops (shared by the renderer and the desk preview)

    func testDisplayCropsRowUnzoomedFillsEachSliceWhenAspectsMatch() {
        // Two 1600×900 displays side by side; a 3200×900 image fits them exactly.
        let frames = [CGRect(x: 0, y: 0, width: 1600, height: 900),
                      CGRect(x: 1600, y: 0, width: 1600, height: 900)]
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 3200, height: 900), zoom: 1, offset: .zero,
            arrangement: .row, axis: .horizontal, fractions: [0.5],
            orderedFrames: frames, aspects: [16.0 / 9.0, 16.0 / 9.0])
        XCTAssertEqual(crops.count, 2)
        XCTAssertEqual(crops[0], CGRect(x: 0, y: 0, width: 1600, height: 900))
        XCTAssertEqual(crops[1], CGRect(x: 1600, y: 0, width: 1600, height: 900))
    }

    func testDisplayCropsFallsBackToProportionalSplitsWhenCountIsWrong() {
        let frames = [CGRect(x: 0, y: 0, width: 3000, height: 1000),
                      CGRect(x: 3000, y: 0, width: 1000, height: 1000)]
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 4000, height: 1000), zoom: 1, offset: .zero,
            arrangement: .row, axis: .horizontal, fractions: [0.2, 0.4],   // stale: three displays' worth
            orderedFrames: frames, aspects: [3, 1])
        // Proportional: 3000/4000 of the width to the first display.
        XCTAssertEqual(crops[0].width, 3000, accuracy: 1e-6)
        XCTAssertEqual(crops[1].minX, 3000, accuracy: 1e-6)
    }

    func testDisplayCropsHonoursZoom() {
        let frames = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 1000, height: 1000), zoom: 2, offset: .zero,
            arrangement: .row, axis: .horizontal, fractions: [],
            orderedFrames: frames, aspects: [1])
        XCTAssertEqual(crops, [CGRect(x: 250, y: 250, width: 500, height: 500)])
    }

    func testDisplayCropsGridIgnoresSplitsAndMapsByPosition() {
        let frames = [CGRect(x: 0, y: 1000, width: 2000, height: 1000),
                      CGRect(x: 2000, y: 1000, width: 2000, height: 1000),
                      CGRect(x: 0, y: 0, width: 2000, height: 1000),
                      CGRect(x: 2000, y: 0, width: 2000, height: 1000)]
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 4000, height: 2000), zoom: 1, offset: .zero,
            arrangement: .grid, axis: .horizontal, fractions: [0.1, 0.2, 0.3],
            orderedFrames: frames, aspects: [2, 2, 2, 2])
        XCTAssertEqual(crops[1], CGRect(x: 2000, y: 1000, width: 2000, height: 1000))
        XCTAssertEqual(crops[2], CGRect(x: 0, y: 0, width: 2000, height: 1000))
    }

    func testDisplayCropsRejectsMismatchedAspects() {
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 100, height: 100), zoom: 1, offset: .zero,
            arrangement: .row, axis: .horizontal, fractions: [],
            orderedFrames: [CGRect(x: 0, y: 0, width: 10, height: 10)], aspects: [])
        XCTAssertEqual(crops, [])
    }

    // MARK: staggered rows and uniform grids

    func testStaggeredRowIsARow() {
        // A 14" MacBook Pro left of two Studio Displays, sitting 288pt lower.
        let frames = [CGRect(x: 0, y: 0, width: 2048, height: 1152),
                      CGRect(x: 2048, y: 0, width: 2048, height: 1152),
                      CGRect(x: -1512, y: -288, width: 1512, height: 982)]
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        XCTAssertEqual(layout.arrangement, .row)
        XCTAssertEqual(layout.order, [2, 0, 1])
    }

    func testStaggeredColumnIsAColumn() {
        let frames = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 600, y: 1080, width: 1920, height: 1080)]
        XCTAssertEqual(WallpaperGeometry.analyzeLayout(frames: frames).arrangement, .column)
    }

    func testCornerToCornerDisplaysAreAGrid() {
        // Tiles both ways and shares neither band: no axis to split along.
        let frames = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 1920, y: 1080, width: 1920, height: 1080)]
        XCTAssertEqual(WallpaperGeometry.analyzeLayout(frames: frames).arrangement, .grid)
    }

    func testLShapedDeskIsAGrid() {
        let frames = [CGRect(x: 0, y: 1080, width: 1920, height: 1080),
                      CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        XCTAssertEqual(WallpaperGeometry.analyzeLayout(frames: frames).arrangement, .grid)
    }

    func testGridCropsShareOneScaleWhenImageAspectDiffers() {
        // An L-shaped desk (union 3840×2160, 16:9) under a 4:3 image: every
        // crop must keep its display's aspect untrimmed and sample at one rate.
        let frames = [CGRect(x: 0, y: 1080, width: 1920, height: 1080),
                      CGRect(x: 0, y: 0, width: 1920, height: 1080),
                      CGRect(x: 1920, y: 0, width: 1920, height: 1080)]
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(x: 0, y: 0, width: 4000, height: 3000), zoom: 1, offset: .zero,
            arrangement: .grid, axis: .horizontal, fractions: [],
            orderedFrames: frames, aspects: [16.0 / 9.0, 16.0 / 9.0, 16.0 / 9.0])
        for crop in crops {
            XCTAssertEqual(crop.width, 2000, accuracy: 1e-6)
            XCTAssertEqual(crop.height, 1125, accuracy: 1e-6)
        }
        // Seams line up: the top display sits directly on the bottom-left one,
        // and the bottom pair share an edge, all inside the centred 16:9 band.
        XCTAssertEqual(crops[0].minY, crops[1].maxY, accuracy: 1e-6)
        XCTAssertEqual(crops[2].minX, crops[1].maxX, accuracy: 1e-6)
        XCTAssertEqual(crops[1].minY, 375, accuracy: 1e-6)
    }

    // MARK: images longer than the desk

    /// Crops with the default splits, in span order, with their frames.
    private func defaultCrops(image: CGSize, frames: [CGRect]) -> [(crop: CGRect, frame: CGRect)] {
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        let ordered = layout.order.map { frames[$0] }
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(origin: .zero, size: image), zoom: 1, offset: .zero,
            arrangement: layout.arrangement, axis: layout.axis, fractions: [],
            orderedFrames: ordered, aspects: ordered.map { $0.width / $0.height })
        return Array(zip(crops, ordered)).map { (crop: $0.0, frame: $0.1) }
    }

    func testWidePanoramaLosesItsEndsNotAStripAtTheSeam() {
        let result = defaultCrops(image: CGSize(width: 12000, height: 2000),
                                  frames: [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                                           CGRect(x: 2560, y: 0, width: 2560, height: 1440)])
        XCTAssertEqual(result[0].crop.maxX, 6000, accuracy: 1e-6)
        XCTAssertEqual(result[1].crop.minX, 6000, accuracy: 1e-6)
        XCTAssertEqual(result[0].crop.minX, 12000 - result[1].crop.maxX, accuracy: 1e-6)
        XCTAssertEqual(result[0].crop.height, 2000, accuracy: 1e-6)
    }

    func testWidePanoramaKeepsOneMappingAcrossMixedDisplays() {
        // Two Studio Displays with a shorter laptop sitting lower beside them.
        let result = defaultCrops(image: CGSize(width: 12000, height: 2000),
                                  frames: [CGRect(x: 0, y: 0, width: 2048, height: 1152),
                                           CGRect(x: 2048, y: 0, width: 2048, height: 1152),
                                           CGRect(x: -1512, y: -288, width: 1512, height: 982)])
        let rate = result[0].crop.width / result[0].frame.width
        for (crop, frame) in result {
            XCTAssertEqual(crop.width / frame.width, rate, accuracy: 1e-6)
            // Where the desk's origin lands in the image, worked out from each display.
            XCTAssertEqual(crop.minX - frame.minX * rate, result[0].crop.minX - result[0].frame.minX * rate, accuracy: 1e-6)
            XCTAssertEqual(crop.minY - frame.minY * rate, result[0].crop.minY - result[0].frame.minY * rate, accuracy: 1e-6)
        }
    }

    func testTallImageOnAColumnLosesItsEndsNotAStripAtTheSeam() {
        let result = defaultCrops(image: CGSize(width: 1000, height: 6000),
                                  frames: [CGRect(x: 0, y: 1080, width: 1920, height: 1080),
                                           CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        XCTAssertEqual(result[0].crop.minY, 3000, accuracy: 1e-6)
        XCTAssertEqual(result[1].crop.maxY, 3000, accuracy: 1e-6)
    }

    func testSplitRegionIsTheWholeImageUnlessItIsLongerThanTheDesk() {
        let desk = CGRect(x: 0, y: 0, width: 4000, height: 1000)
        let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let wide = CGRect(x: 0, y: 0, width: 6000, height: 1000)
        XCTAssertEqual(WallpaperGeometry.splitRegion(in: square, unionBox: desk, arrangement: .row), square)
        XCTAssertEqual(WallpaperGeometry.splitRegion(in: wide, unionBox: desk, arrangement: .row),
                       CGRect(x: 1000, y: 0, width: 4000, height: 1000))
        XCTAssertEqual(WallpaperGeometry.splitRegion(in: wide, unionBox: desk, arrangement: .grid), wide)
        XCTAssertEqual(WallpaperGeometry.splitRegion(in: wide, unionBox: .zero, arrangement: .row), wide)
    }

    // MARK: panning to the image's ends

    private let pair = [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                        CGRect(x: 2560, y: 0, width: 2560, height: 1440)]

    /// Crops on `pair` (or `frames`) with the pan pushed as far as it goes.
    private func pannedCrops(image: CGSize, frames: [CGRect], zoom: CGFloat,
                             towards direction: CGSize) -> [CGRect] {
        let layout = WallpaperGeometry.analyzeLayout(frames: frames)
        let ordered = layout.order.map { frames[$0] }
        let limit = WallpaperGeometry.panLimit(for: image, zoom: zoom, unionBox: WallpaperGeometry.unionBox(frames))
        return WallpaperGeometry.displayCrops(
            in: CGRect(origin: .zero, size: image), zoom: zoom,
            offset: CGSize(width: limit.width * direction.width, height: limit.height * direction.height),
            arrangement: layout.arrangement, axis: layout.axis, fractions: [],
            orderedFrames: ordered, aspects: ordered.map { $0.width / $0.height })
    }

    func testEveryEdgeOfTheImageCanBeReached() {
        let grid = [CGRect(x: 0, y: 1440, width: 2560, height: 1440), CGRect(x: 2560, y: 1440, width: 2560, height: 1440),
                    CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: 2560, y: 0, width: 2560, height: 1440)]
        let column = [CGRect(x: 0, y: 1440, width: 2560, height: 1440), CGRect(x: 0, y: 0, width: 2560, height: 1440)]
        let staggered = [CGRect(x: 0, y: 0, width: 2048, height: 1152), CGRect(x: 2048, y: 0, width: 2048, height: 1152),
                         CGRect(x: -1512, y: -288, width: 1512, height: 982)]
        for frames in [pair, grid, column, staggered, [pair[0]]] {
            for image in [CGSize(width: 12000, height: 2000), CGSize(width: 3000, height: 4000)] {
                for zoom in [1, 1.3, 2, 4] as [CGFloat] {
                    let low = WallpaperGeometry.unionBox(pannedCrops(image: image, frames: frames, zoom: zoom,
                                                                     towards: CGSize(width: -1, height: -1)))
                    let high = WallpaperGeometry.unionBox(pannedCrops(image: image, frames: frames, zoom: zoom,
                                                                      towards: CGSize(width: 1, height: 1)))
                    XCTAssertEqual(low.minX, 0, accuracy: 1e-6)
                    XCTAssertEqual(low.minY, 0, accuracy: 1e-6)
                    XCTAssertEqual(high.maxX, image.width, accuracy: 1e-6)
                    XCTAssertEqual(high.maxY, image.height, accuracy: 1e-6)
                    // And never past them.
                    XCTAssertGreaterThanOrEqual(high.minX, -1e-6)
                    XCTAssertLessThanOrEqual(low.maxX, image.width + 1e-6)
                }
            }
        }
    }

    func testPanningKeepsTheSeamWhole() {
        let crops = pannedCrops(image: CGSize(width: 12000, height: 2000), frames: pair, zoom: 1,
                                towards: CGSize(width: -1, height: 0))
        XCTAssertEqual(crops[0].maxX, crops[1].minX, accuracy: 1e-6)
        XCTAssertEqual(crops[0].width, crops[1].width, accuracy: 1e-6)
    }

    func testPanMovesTheDisplaysSteadilyPastTheVisibleRegionsLimit() {
        // At 2x the visible region stops at an offset of 0.25; the trim takes over
        // there, and the displays must keep moving at the same rate.
        let image = CGSize(width: 12000, height: 2000)
        func left(_ x: CGFloat) -> CGFloat {
            WallpaperGeometry.displayCrops(in: CGRect(origin: .zero, size: image), zoom: 2,
                                           offset: CGSize(width: x, height: 0), arrangement: .row, axis: .horizontal,
                                           fractions: [0.5], orderedFrames: pair, aspects: [16.0 / 9, 16.0 / 9])[0].minX
        }
        for x in [0.1, 0.2, 0.24, 0.3] as [CGFloat] {
            XCTAssertEqual(left(x + 0.02) - left(x), 0.02 * image.width, accuracy: 1e-6)
        }
    }

    func testNoPanWhenTheImageFitsTheDesk() {
        let limit = WallpaperGeometry.panLimit(for: CGSize(width: 5120, height: 1440), zoom: 1,
                                               unionBox: WallpaperGeometry.unionBox(pair))
        XCTAssertEqual(limit.width, 0, accuracy: 1e-9)
        XCTAssertEqual(limit.height, 0, accuracy: 1e-9)
        XCTAssertEqual(WallpaperGeometry.trimAlignment(for: CGSize(width: 5120, height: 1440), zoom: 1,
                                                       offset: CGSize(width: 0.4, height: 0.4),
                                                       unionBox: WallpaperGeometry.unionBox(pair)),
                       WallpaperGeometry.centred)
    }

    // MARK: SplitLayout / SplitMemory

    private func row(_ widths: [CGFloat]) -> SplitLayout {
        var x: CGFloat = 0
        let frames = widths.map { w -> CGRect in
            defer { x += w }
            return CGRect(x: x, y: 0, width: w, height: 1000)
        }
        return SplitLayout(arrangement: .row, axis: .horizontal, orderedFrames: frames)
    }

    func testSplitMemoryBringsBackSplitsAfterUndockingAndRedocking() {
        let docked = row([1512, 2560, 2560]), undocked = row([1512])
        var memory = SplitMemory()
        memory.remember([0.2, 0.7], for: docked)
        memory.remember([], for: undocked)   // a single display has no splits
        XCTAssertEqual(memory.fractions(for: docked), [0.2, 0.7])
        XCTAssertNil(memory.fractions(for: undocked))
    }

    func testSplitMemoryDistinguishesDesksWithTheSameNumberOfDisplays() {
        var memory = SplitMemory()
        memory.remember([0.69], for: row([3440, 1512]))
        XCTAssertNil(memory.fractions(for: row([1512, 3440])), "swapped")
        let column = SplitLayout(arrangement: .column, axis: .vertical,
                                 orderedFrames: [CGRect(x: 0, y: 1512, width: 1000, height: 3440),
                                                 CGRect(x: 0, y: 0, width: 1000, height: 1512)])
        XCTAssertNil(memory.fractions(for: column), "same spans, stacked")
    }

    func testSplitMemoryIgnoresSplitsThatCannotBelongToTheDesk() {
        var memory = SplitMemory()
        memory.remember([0.3, 0.6], for: row([1000, 1000]))
        XCTAssertNil(memory.fractions(for: row([1000, 1000])))

        let grid = SplitLayout(arrangement: .grid, axis: .horizontal,
                               orderedFrames: [CGRect(x: 0, y: 0, width: 10, height: 10),
                                               CGRect(x: 10, y: 10, width: 10, height: 10)])
        XCTAssertEqual(grid.splitCount, 0)
        memory.remember([0.5], for: grid)
        XCTAssertNil(memory.fractions(for: grid))
    }

    func testSplitMemorySurvivesEncoding() throws {
        var memory = SplitMemory()
        memory.remember([1.0 / 3.0], for: row([1000, 2000]))
        let decoded = try JSONDecoder().decode(SplitMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(decoded, memory)
    }
}
