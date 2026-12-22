import CoreGraphics
import Foundation

// MARK: - Display arrangement model
//
// Pure, AppKit-free geometry used by both the wallpaper renderer and the
// interactive canvas. Keeping it dependency-free lets it be unit-tested
// directly (see the WallpaperGeometryTests SwiftPM package).

/// The axis along which a panorama is divided between displays.
public enum SplitAxis: Equatable, Sendable {
    /// Displays sit in a left-to-right row; the image is divided by vertical cuts.
    case horizontal
    /// Displays are stacked top-to-bottom; the image is divided by horizontal cuts.
    case vertical
}

/// How the connected displays are physically arranged on the desk.
public enum DisplayArrangement: String, Codable, Equatable, Sendable {
    /// A clean horizontal row — divide the image with draggable vertical split lines.
    case row
    /// A clean vertical column — divide the image with draggable horizontal split lines.
    case column
    /// Anything else (e.g. a 2×2 grid). Split lines don't apply; each display is
    /// mapped to the image region matching its physical position instead.
    case grid
}

/// The result of classifying a set of display frames.
public struct DisplayLayout: Equatable, Sendable {
    public let arrangement: DisplayArrangement
    /// The dominant split axis. Meaningful for `.row`/`.column`; `.horizontal`
    /// as a placeholder for `.grid` (which doesn't use split lines).
    public let axis: SplitAxis
    /// Indices into the input `frames`, in span order (first = leftmost / topmost).
    public let order: [Int]

    public init(arrangement: DisplayArrangement, axis: SplitAxis, order: [Int]) {
        self.arrangement = arrangement
        self.axis = axis
        self.order = order
    }
}

// MARK: - Remembering splits

/// The desk a set of split positions was made for: how the displays are arranged
/// and how much of the split axis each one takes up, in span order. Splits only
/// make sense on a desk that matches; the number of displays alone is not enough,
/// since swapping a wide and a narrow one would hand each the other's share.
public struct SplitLayout: Equatable, Codable, Sendable {
    public let arrangement: DisplayArrangement
    /// Whole points; empty for a grid, which has no splits.
    public let spans: [Int]

    /// `orderedFrames` must be in span order (as `DisplayLayout.order` gives them).
    public init(arrangement: DisplayArrangement, axis: SplitAxis, orderedFrames: [CGRect]) {
        self.arrangement = arrangement
        self.spans = arrangement == .grid ? [] : orderedFrames.map {
            Int((axis == .horizontal ? $0.width : $0.height).rounded())
        }
    }

    /// How many split lines this desk has.
    public var splitCount: Int { max(spans.count - 1, 0) }

    fileprivate var key: String {
        "\(arrangement.rawValue):" + spans.map(String.init).joined(separator: ",")
    }
}

/// The split positions last used on each desk, so unplugging a display and
/// plugging it back in brings the user's own splits back, not the defaults.
public struct SplitMemory: Equatable, Codable, Sendable {
    private var splits: [String: [CGFloat]] = [:]

    public init() {}

    /// The splits last used on `layout`, in ascending order.
    public func fractions(for layout: SplitLayout) -> [CGFloat]? {
        guard let saved = splits[layout.key], saved.count == layout.splitCount else { return nil }
        return saved.sorted()
    }

    /// Ignored when the splits cannot belong to `layout`: the wrong number of
    /// them, or a desk with none to remember.
    public mutating func remember(_ fractions: [CGFloat], for layout: SplitLayout) {
        guard !fractions.isEmpty, fractions.count == layout.splitCount else { return }
        splits[layout.key] = fractions
    }
}

public enum WallpaperGeometry {

    /// Evenly-spaced interior split fractions for `screens` displays (empty for 0/1).
    public static func evenFractions(count screens: Int) -> [CGFloat] {
        guard screens > 1 else { return [] }
        return (1..<screens).map { CGFloat($0) / CGFloat(screens) }
    }

    /// Interior split fractions that give each display a share of the image
    /// proportional to its own extent along the split axis.
    ///
    /// An even split hands every display the same slice regardless of how wide it
    /// is, so a narrow screen next to a wide one has to magnify its slice further
    /// to fill itself — and the image steps in scale at the seam. Weighting by
    /// display size makes every screen sample the source at the same rate, which
    /// is what keeps a panorama continuous across the join.
    ///
    /// Falls back to an even split if any span is non-positive.
    public static func proportionalFractions(spans: [CGFloat]) -> [CGFloat] {
        guard spans.count > 1 else { return [] }
        guard spans.allSatisfy({ $0 > 0 }) else { return evenFractions(count: spans.count) }
        let total = spans.reduce(0, +)
        var running: CGFloat = 0
        return spans.dropLast().map { span in
            running += span
            return running / total
        }
    }

    /// The split fractions a layout should start from.
    ///
    /// `orderedFrames` must already be in span order (as `DisplayLayout.order`
    /// gives them). Grids have no split lines, so they get none.
    public static func defaultFractions(orderedFrames: [CGRect],
                                        arrangement: DisplayArrangement,
                                        axis: SplitAxis) -> [CGFloat] {
        guard arrangement != .grid, orderedFrames.count > 1 else { return [] }
        let spans = orderedFrames.map { axis == .horizontal ? $0.width : $0.height }
        return proportionalFractions(spans: spans)
    }

    // MARK: - Zoom and pan

    /// The largest offset magnitude that keeps the zoomed window inside the image,
    /// as a fraction of the full extent. Zero at `zoom <= 1`, where the whole image
    /// is already visible and there is nothing to pan to.
    public static func maxOffset(zoom: CGFloat) -> CGFloat {
        let z = max(1, zoom)
        return (1 - 1 / z) / 2
    }

    /// Clamp a pan offset to the range that keeps the image covering every display.
    public static func clampOffset(_ offset: CGSize, zoom: CGFloat) -> CGSize {
        let m = maxOffset(zoom: zoom)
        return CGSize(width:  min(max(offset.width,  -m), m),
                      height: min(max(offset.height, -m), m))
    }

    /// The sub-rectangle of `extent` that remains visible at `zoom`, panned by
    /// `offset` (a fraction of the full extent, measured from the centre).
    ///
    /// The result is always fully inside `extent`, so panning can never expose an
    /// edge: every display is guaranteed real image rather than blank margin.
    /// `zoom` of 1 with a zero offset returns `extent` unchanged, which is what
    /// makes the un-zoomed path identical to the original behaviour.
    public static func visibleExtent(_ extent: CGRect, zoom: CGFloat, offset: CGSize) -> CGRect {
        guard extent.width > 0, extent.height > 0 else { return extent }
        let z = max(1, zoom)
        let w = extent.width / z, h = extent.height / z
        let slackX = extent.width - w, slackY = extent.height - h
        let clamped = clampOffset(offset, zoom: z)
        // Offset is measured from the centred position, in units of the full extent.
        let x = extent.minX + slackX / 2 + clamped.width * extent.width
        let y = extent.minY + slackY / 2 + clamped.height * extent.height
        return CGRect(x: min(max(x, extent.minX), extent.minX + slackX),
                      y: min(max(y, extent.minY), extent.minY + slackY),
                      width: w, height: h)
    }

    /// How far the image can be panned either way before its edge reaches the
    /// displays, as a fraction of its full size on each axis.
    ///
    /// This goes past `maxOffset` when the image is a different shape from the
    /// desk. What is visible at `zoom` is then more than the displays can show, so
    /// once it has reached the image's edge there is still a trimmed part to bring
    /// in (see `trimAlignment`). Without that, the image's ends could never be shown.
    public static func panLimit(for image: CGSize, zoom: CGFloat, unionBox u: CGRect) -> CGSize {
        let limit = maxOffset(zoom: zoom)
        guard image.width > 0, image.height > 0, u.width > 0, u.height > 0 else {
            return CGSize(width: limit, height: limit)
        }
        let z = max(1, zoom)
        let shown = centerCrop(CGRect(x: 0, y: 0, width: image.width / z, height: image.height / z),
                               toAspect: u.width / u.height)
        return CGSize(width: max(limit, (1 - shown.width / image.width) / 2),
                      height: max(limit, (1 - shown.height / image.height) / 2))
    }

    /// Clamp a pan offset to `limit` either way on each axis.
    public static func clampOffset(_ offset: CGSize, to limit: CGSize) -> CGSize {
        CGSize(width: min(max(offset.width, -limit.width), limit.width),
               height: min(max(offset.height, -limit.height), limit.height))
    }

    /// Which part of the visible image to keep where it has to be trimmed: 0...1
    /// per axis, 0 being left/bottom and 1 right/top.
    ///
    /// Centred until a pan has taken the visible region to the image's edge. The
    /// rest of the pan, up to `panLimit`, then goes into sliding the trim along.
    public static func trimAlignment(for image: CGSize, zoom: CGFloat, offset: CGSize,
                                     unionBox: CGRect) -> CGPoint {
        let inner = maxOffset(zoom: zoom)
        let limit = panLimit(for: image, zoom: zoom, unionBox: unionBox)
        func unit(_ offset: CGFloat, _ limit: CGFloat) -> CGFloat {
            let room = limit - inner
            guard room > 1e-6 else { return 0.5 }   // nothing trimmed on this axis
            let beyond = min(max(abs(offset) - inner, 0), room) / room
            return 0.5 + (offset < 0 ? -beyond : beyond) / 2
        }
        return CGPoint(x: unit(offset.width, limit.width), y: unit(offset.height, limit.height))
    }

    /// The bounding box that encloses every display frame.
    public static func unionBox(_ frames: [CGRect]) -> CGRect {
        guard !frames.isEmpty else { return .zero }
        let minX = frames.map(\.minX).min()!
        let minY = frames.map(\.minY).min()!
        let maxX = frames.map(\.maxX).max()!
        let maxY = frames.map(\.maxY).max()!
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Classify how the given display frames are arranged (global coordinates, Y-up).
    ///
    /// A row is detected when the displays' widths tile horizontally, whether or
    /// not they share a common vertical band; a column is the transpose. Anything
    /// else is a grid.
    public static func analyzeLayout(frames: [CGRect]) -> DisplayLayout {
        let indices = Array(frames.indices)
        guard frames.count > 1 else {
            return DisplayLayout(arrangement: .row, axis: .horizontal, order: indices)
        }

        let u = unionBox(frames)
        let sumW = frames.map(\.width).reduce(0, +)
        let sumH = frames.map(\.height).reduce(0, +)
        let maxW = frames.map(\.width).max()!
        let maxH = frames.map(\.height).max()!

        func approx(_ a: CGFloat, _ b: CGFloat, dim: CGFloat) -> Bool {
            abs(a - b) <= max(4.0, 0.05 * dim)
        }

        let tilesHorizontally = approx(u.width, sumW, dim: u.width)
        let sharesVertically  = approx(u.height, maxH, dim: u.height)
        let tilesVertically   = approx(u.height, sumH, dim: u.height)
        let sharesHorizontally = approx(u.width, maxW, dim: u.width)

        // Side by side with no overlap is a row even when the displays are
        // staggered vertically (a laptop sitting below its external displays,
        // say): `arrangedCrop` keeps the image continuous across the stagger.
        // Sharing a band only breaks the tie when the frames tile both ways.
        let isRow    = tilesHorizontally && (sharesVertically || !tilesVertically)
        let isColumn = tilesVertically && (sharesHorizontally || !tilesHorizontally)

        let leftToRight = indices.sorted { frames[$0].minX < frames[$1].minX }
        // Top of the image maps to the physically highest display (largest maxY).
        let topToBottom = indices.sorted { frames[$0].maxY > frames[$1].maxY }

        if isRow && !isColumn {
            return DisplayLayout(arrangement: .row, axis: .horizontal, order: leftToRight)
        }
        if isColumn && !isRow {
            return DisplayLayout(arrangement: .column, axis: .vertical, order: topToBottom)
        }
        if isRow && isColumn {
            return DisplayLayout(arrangement: .row, axis: .horizontal, order: leftToRight)
        }

        // Grid: order in reading order (top band first, left-to-right within a band).
        let readingOrder = indices.sorted {
            if abs(frames[$0].maxY - frames[$1].maxY) > max(4.0, 0.05 * u.height) {
                return frames[$0].maxY > frames[$1].maxY
            }
            return frames[$0].minX < frames[$1].minX
        }
        return DisplayLayout(arrangement: .grid, axis: .horizontal, order: readingOrder)
    }

    /// The source sub-rectangle of `extent` for section `index`, given sorted cut
    /// fractions `cuts` (which must start at 0 and end at 1).
    ///
    /// For `.horizontal` the cut varies left→right; for `.vertical` it varies
    /// top→down, so cut 0 corresponds to the top of the image (highest Y).
    public static func sliceRect(in extent: CGRect, axis: SplitAxis, cuts: [CGFloat], index i: Int) -> CGRect {
        switch axis {
        case .horizontal:
            let x0 = extent.minX + extent.width * cuts[i]
            let x1 = extent.minX + extent.width * cuts[i + 1]
            return CGRect(x: x0, y: extent.minY, width: x1 - x0, height: extent.height)
        case .vertical:
            let yTop = extent.maxY - extent.height * cuts[i]
            let yBot = extent.maxY - extent.height * cuts[i + 1]
            return CGRect(x: extent.minX, y: yBot, width: extent.width, height: yTop - yBot)
        }
    }

    /// The alignment that trims equally from both sides.
    public static let centred = CGPoint(x: 0.5, y: 0.5)

    /// Center-crop `rect` to `targetAspect` (width / height), trimming the longer axis.
    public static func centerCrop(_ rect: CGRect, toAspect targetAspect: CGFloat) -> CGRect {
        alignedCrop(rect, toAspect: targetAspect, alignment: centred)
    }

    /// Crop `rect` to `targetAspect`, sliding the crop along whichever axis gets
    /// trimmed. `alignment` runs 0...1 per axis — 0 is left/bottom, 1 is right/top,
    /// and 0.5 is centred, which reproduces `centerCrop` exactly.
    ///
    /// Only one axis is ever trimmed, so only the corresponding component of
    /// `alignment` has any effect.
    public static func alignedCrop(_ rect: CGRect, toAspect targetAspect: CGFloat,
                                   alignment: CGPoint) -> CGRect {
        guard rect.width > 0, rect.height > 0, targetAspect > 0 else { return rect }
        func unit(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1) }

        let srcAspect = rect.width / rect.height
        if srcAspect > targetAspect {
            let w = rect.height * targetAspect
            return CGRect(x: rect.minX + (rect.width - w) * unit(alignment.x), y: rect.minY,
                          width: w, height: rect.height)
        } else {
            let h = rect.width / targetAspect
            return CGRect(x: rect.minX, y: rect.minY + (rect.height - h) * unit(alignment.y),
                          width: rect.width, height: h)
        }
    }

    /// Crop `rect` to `targetAspect`, positioning it so that every display shares
    /// one linear mapping from physical desk space to image space. A display
    /// mounted higher than its neighbour therefore shows a correspondingly higher
    /// band of the image, and a feature crossing the seam stays continuous.
    ///
    /// Only the axis the split lines do *not* control is taken from the
    /// arrangement. In a row the splits already decide horizontal placement, so
    /// letting the arrangement move the crop horizontally too would fight them;
    /// only the vertical follows the desk. A column is the transpose. Grids are
    /// already positioned by `proportionalRect`, so they crop centred.
    ///
    /// Note this cannot be expressed as a fixed 0...1 alignment computed from the
    /// frames alone: each display has a different amount of slack between its
    /// slice and its crop, so the same fraction means a different offset on each.
    /// The mapping has to be built from the crop size, which is why this returns a
    /// rectangle rather than an alignment.
    ///
    /// Uniformly aligned displays reduce to the centre crop exactly, so this only
    /// moves anything for arrangements that really are staggered. `alignment` (see
    /// `trimAlignment`) slides the desk as a whole when the user pans that far.
    public static func arrangedCrop(_ rect: CGRect, toAspect targetAspect: CGFloat,
                                    frame: CGRect, union: CGRect,
                                    arrangement: DisplayArrangement,
                                    alignment: CGPoint = centred) -> CGRect {
        guard rect.width > 0, rect.height > 0, targetAspect > 0 else { return rect }
        guard arrangement != .grid else { return centerCrop(rect, toAspect: targetAspect) }
        let crop = alignedCrop(rect, toAspect: targetAspect, alignment: alignment)
        // Where the desk's lower or left edge goes. A desk with no room to slide
        // stays centred, and its crops are clamped to `rect` below.
        func bandStart(_ start: CGFloat, slack: CGFloat, _ unit: CGFloat) -> CGFloat {
            start + slack * (slack > 0 ? unit : 0.5)
        }

        let srcAspect = rect.width / rect.height
        switch arrangement {
        case .row:
            // The vertical is free only when height is what gets trimmed.
            guard srcAspect <= targetAspect, frame.height > 0, union.height > 0 else { return crop }
            let cropH = crop.height
            // Image units consumed per point of physical height. Equal across
            // displays when the splits are proportional, which is what makes the
            // shared mapping continuous rather than merely ordered.
            let rate = cropH / frame.height
            let bandMinY = bandStart(rect.minY, slack: rect.height - rate * union.height, alignment.y)
            let y = bandMinY + rate * (frame.minY - union.minY)
            return CGRect(x: crop.minX,
                          y: min(max(y, rect.minY), rect.maxY - cropH),
                          width: crop.width, height: cropH)

        case .column:
            guard srcAspect >= targetAspect, frame.width > 0, union.width > 0 else { return crop }
            let cropW = crop.width
            let rate = cropW / frame.width
            let bandMinX = bandStart(rect.minX, slack: rect.width - rate * union.width, alignment.x)
            let x = bandMinX + rate * (frame.minX - union.minX)
            return CGRect(x: min(max(x, rect.minX), rect.maxX - cropW),
                          y: crop.minY,
                          width: cropW, height: crop.height)

        case .grid:
            return crop
        }
    }

    // MARK: - Whole-arrangement crops

    /// The part of `extent` that a row or column's split lines divide.
    ///
    /// An image longer than the desk along the split axis has more in it than the
    /// displays can show. The excess comes off the two outer ends here, before
    /// splitting: left to `arrangedCrop`, each slice would lose its share from both
    /// sides, and the image would skip a strip at every seam. An image that is not
    /// longer than the desk is returned whole, as is any grid (see `gridCell`).
    /// `alignment` (see `trimAlignment`) decides how the excess is shared between
    /// the two ends.
    public static func splitRegion(in extent: CGRect, unionBox u: CGRect,
                                   arrangement: DisplayArrangement,
                                   alignment: CGPoint = centred) -> CGRect {
        guard extent.width > 0, extent.height > 0, u.width > 0, u.height > 0 else { return extent }
        let deskAspect = u.width / u.height, aspect = extent.width / extent.height
        var trimmed: CGRect { alignedCrop(extent, toAspect: deskAspect, alignment: alignment) }
        switch arrangement {
        case .row:    return aspect > deskAspect ? trimmed : extent
        case .column: return aspect < deskAspect ? trimmed : extent
        case .grid:   return extent
        }
    }

    /// The splits an apply actually uses: none for a grid, the user's when they
    /// fit the displays, and the proportional defaults when the count is wrong
    /// (a display was connected or removed since they were set).
    public static func effectiveFractions(_ fractions: [CGFloat], orderedFrames: [CGRect],
                                          arrangement: DisplayArrangement, axis: SplitAxis) -> [CGFloat] {
        guard arrangement != .grid else { return [] }
        guard fractions.count == max(orderedFrames.count - 1, 0) else {
            return defaultFractions(orderedFrames: orderedFrames, arrangement: arrangement, axis: axis)
        }
        return fractions
    }

    /// The part of `imageExtent` each display receives, in span order. This is
    /// the one place the renderer and the desk preview both take their crops
    /// from, so the preview shows exactly what an apply will set.
    ///
    /// Zoom and pan pick the visible region, whose excess over the desk's length
    /// is trimmed by `splitRegion`; splits (or, for a grid, physical position)
    /// divide what is left; each piece is then trimmed to `aspects[i]`
    /// (width / height) and positioned by the arrangement, as `arrangedCrop`
    /// describes. Returns an empty array if `aspects` does not match the frames.
    public static func displayCrops(in imageExtent: CGRect, zoom: CGFloat, offset: CGSize,
                                    arrangement: DisplayArrangement, axis: SplitAxis,
                                    fractions: [CGFloat], orderedFrames: [CGRect],
                                    aspects: [CGFloat]) -> [CGRect] {
        guard !orderedFrames.isEmpty, aspects.count == orderedFrames.count else { return [] }
        let ext = visibleExtent(imageExtent, zoom: zoom, offset: offset)
        let union = unionBox(orderedFrames)
        let alignment = trimAlignment(for: imageExtent.size, zoom: zoom, offset: offset, unionBox: union)
        let region = splitRegion(in: ext, unionBox: union, arrangement: arrangement, alignment: alignment)
        let cuts: [CGFloat] = [0] + effectiveFractions(fractions, orderedFrames: orderedFrames,
                                                       arrangement: arrangement, axis: axis) + [1]
        return orderedFrames.indices.map { i in
            let slice = arrangement == .grid
                ? gridCell(in: ext, screenFrame: orderedFrames[i], unionBox: union, alignment: alignment)
                : sliceRect(in: region, axis: axis, cuts: cuts, index: i)
            return arrangedCrop(slice, toAspect: aspects[i], frame: orderedFrames[i],
                                union: union, arrangement: arrangement, alignment: alignment)
        }
    }

    /// The region of `extent` a grid display receives. The union box is first
    /// fitted to `extent` at its own aspect (trimming the image's excess as
    /// `alignment` says, equally from both sides unless panned further),
    /// so every display samples the image at the same scale on both axes and a
    /// feature crossing any seam stays continuous. Mapping the union straight onto
    /// the extent instead would stretch one axis whenever their aspects differ.
    public static func gridCell(in extent: CGRect, screenFrame f: CGRect, unionBox u: CGRect,
                                alignment: CGPoint = centred) -> CGRect {
        guard u.width > 0, u.height > 0 else { return extent }
        let region = alignedCrop(extent, toAspect: u.width / u.height, alignment: alignment)
        return proportionalRect(in: region, screenFrame: f, unionBox: u)
    }

    /// The region of `extent` that corresponds to `screenFrame`'s physical position
    /// within `unionBox`, scaled independently on each axis.
    public static func proportionalRect(in extent: CGRect, screenFrame f: CGRect, unionBox u: CGRect) -> CGRect {
        guard u.width > 0, u.height > 0 else { return extent }
        let nx = (f.minX - u.minX) / u.width
        let ny = (f.minY - u.minY) / u.height
        return CGRect(x: extent.minX + extent.width * nx,
                      y: extent.minY + extent.height * ny,
                      width:  extent.width * (f.width / u.width),
                      height: extent.height * (f.height / u.height))
    }
}
