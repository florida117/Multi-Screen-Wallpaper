import AppKit
import CoreImage

/// One display's slot in the panorama, in span order. Consumed by the canvas
/// for previewing and by apply for rendering.
struct SpanSlot: Equatable {
    let name: String
    let aspect: CGFloat   // width / height, in points (scale-independent)
    let frame: CGRect     // global frame, for grid proportional mapping
    /// A laptop's own panel, drawn on the desk preview with a base, not a stand.
    let isBuiltIn: Bool
    /// The Core Graphics display ID, for looking up the device's own artwork.
    let displayID: CGDirectDisplayID?
}

/// What an apply puts on the wall: everything needed to render it again after a
/// display change, whatever the user has opened or adjusted since.
struct AppliedWallpaper: Codable, Equatable {
    let imagePath: String
    let zoom: CGFloat
    let offset: CGSize
    let splits: SplitMemory
    /// The image as it was when rendered, so a re-apply can still recognise its
    /// finished files once the image itself has been deleted or its drive ejected.
    /// Nil until rendered, and in what 1.5 and earlier saved.
    var imageExtent: CGRect?
    var imageModified: Date?
}

/// One display as the last configuration change left it, to tell a real change
/// from the many other things that post a screen-parameters notification.
private struct DisplayState: Equatable {
    let id: CGDirectDisplayID?
    let frame: CGRect
    let scale: CGFloat
}

/// Main-actor isolated: it drives the UI and talks to AppKit. The work that runs
/// in the background (decoding and rendering) lives in `nonisolated static`
/// helpers that touch none of its state.
@MainActor
final class WallpaperManager: ObservableObject {
    @Published var sourceImage: NSImage?
    /// A flat, downsampled raster of the source for SwiftUI previews. The source
    /// NSImage re-renders through Core Image every time it is drawn, which is
    /// far too slow for several live desk previews.
    @Published private(set) var sourceThumbnail: CGImage?
    /// The preset the current image and framing came from, if any.
    @Published private(set) var activePresetID: UUID?
    /// Interior split positions, always kept in ascending order. Drawing, hit
    /// testing, accessibility frames and rendering all index this array directly,
    /// so they only agree if the ordering invariant holds. Every writer preserves
    /// it: `evenFractions` is ordered, `CanvasNSView.setFraction` clamps between
    /// neighbours, and the restore path sorts what it reads back.
    @Published var splitFractions: [CGFloat] = [] { didSet { persistFractions() } }
    @Published private(set) var statusMessage: String = ""
    @Published private(set) var isError: Bool = false

    // MARK: Framing (zoom and pan)

    static let minZoom: CGFloat = 1
    static let maxZoom: CGFloat = 4

    /// How far into the image the span is cropped. 1 uses the whole image, which
    /// is exactly the behaviour that existed before framing was added.
    @Published var zoom: CGFloat = 1 {
        didSet {
            // Assigning a property inside its own didSet does not run the observer
            // again, so clamp in place and carry on with the rest of the body.
            let limited = min(max(zoom, Self.minZoom), Self.maxZoom)
            if limited != zoom { zoom = limited }
            guard zoom != oldValue else { return }
            // A smaller zoom leaves less room to pan, so the offset may no longer
            // be reachable; pulling it back in keeps the image covering every screen.
            offset = WallpaperGeometry.clampOffset(offset, to: panLimit)
            persistFraming()
        }
    }

    /// Pan, as a fraction of the full image measured from the centred position.
    ///
    /// How far it can go depends on the desk as well as the zoom, so a pan made
    /// on another desk may be more than this one allows. It is kept as it is, for
    /// when that desk is back; `effectiveOffset` is what applies here.
    @Published var offset: CGSize = .zero {
        didSet {
            let limited = WallpaperGeometry.clampOffset(offset, to: CGSize(width: 0.5, height: 0.5))
            if limited != offset { offset = limited }   // does not re-run didSet
            guard offset != oldValue else { return }
            persistFraming()
        }
    }

    /// How far the open image can be panned either way on this desk.
    private var panLimit: CGSize {
        guard let image = sourceImage else { return .zero }
        return WallpaperGeometry.panLimit(for: image.size, zoom: zoom, unionBox: unionBox)
    }

    /// The pan in use, within what this desk allows.
    private var effectiveOffset: CGSize { WallpaperGeometry.clampOffset(offset, to: panLimit) }

    /// Which part of the visible image is kept where it has to be trimmed, for
    /// the canvas; `displayCrops` works out the same for a render.
    var trimAlignment: CGPoint {
        guard let image = sourceImage else { return WallpaperGeometry.centred }
        return WallpaperGeometry.trimAlignment(for: image.size, zoom: zoom, offset: offset, unionBox: unionBox)
    }

    /// Less than this much room to pan is a rounding error, not something to offer.
    private static let leastPan: CGFloat = 0.001

    /// True when there is any room to pan: the image is zoomed in, or is a
    /// different shape from the desk and so has a part that is trimmed.
    var canPan: Bool { max(panLimit.width, panLimit.height) > Self.leastPan }

    /// Whether the framing differs from "whole image, centred".
    var isFramed: Bool { zoom != Self.minZoom || effectiveOffset != .zero }

    // MARK: Presets

    @Published private(set) var presets: [WallpaperPreset] = []
    /// Preset images that were missing when last checked. Views read this rather
    /// than the disk, which can block for a long time on a network volume.
    @Published private var missingImagePaths: Set<String> = []
    private var isCheckingImages = false
    private var recheckImages = false

    // Display arrangement, refreshed whenever the screen configuration changes.
    @Published private(set) var displayCount: Int = NSScreen.screens.count
    @Published private(set) var layout: DisplayLayout = DisplayLayout(arrangement: .row, axis: .horizontal, order: [])
    @Published private(set) var slots: [SpanSlot] = []
    @Published private(set) var unionBox: CGRect = .zero

    @Published private(set) var isProcessing: Bool = false
    @Published private(set) var isLoading: Bool = false

    /// True while either a decode or a render is running.
    var isBusy: Bool { isProcessing || isLoading }
    @Published var autoReapply: Bool = true { didSet { UserDefaults.standard.set(autoReapply, forKey: Keys.autoReapply) } }

    private var sourceURL: URL?
    /// What was most recently set as the wallpaper. Persisted, so a display change
    /// after a relaunch is still re-applied, and kept apart from the open image,
    /// so a reconfiguration never applies an image, preset, split or zoom the
    /// user has not applied themselves.
    private var applied: AppliedWallpaper? { didSet { persistApplied() } }
    /// The open image's splits on each desk it has been shown on.
    private var splitMemory = SplitMemory()
    private var displayStates: [DisplayState] = []
    private let ciContext = CIContext()

    /// Identifies the most recent image load, so a slow decode that finishes late
    /// cannot overwrite a newer one.
    private var loadGeneration = 0
    /// Set when a re-apply comes due while an apply is already running, so the
    /// newest arrangement still gets applied once the in-flight render finishes.
    private var reapplyQueuedWhileBusy = false
    private var pendingReapply: Task<Void, Never>?

    /// Whether `applied` has been seen on the wall since launch (or was just put
    /// there). Until then a re-apply could replace a wallpaper chosen elsewhere
    /// while the app was closed.
    private var wallpaperIsUp = false
    /// The displays seen showing it since the displays, Space or wallpaper last
    /// changed. One that stops for no such reason was given another wallpaper.
    private var displaysShowingIt: Set<CGDirectDisplayID> = []
    private var missedChecks = 0

    private enum Keys {
        static let lastImagePath = "lastImagePath"
        static let splitMemory = "splitMemory"
        static let applied = "appliedWallpaper"
        static let autoReapply = "autoReapply"
        static let zoom = "zoom"
        static let offsetX = "offsetX"
        static let offsetY = "offsetY"
        /// Written by 1.5 and earlier; read once, to carry a session over.
        static let legacySplitFractions = "splitFractions"
        static let legacyAppliedImagePath = "appliedImagePath"
    }

    private let wallpaperOpts: [NSWorkspace.DesktopImageOptionKey: Any] = [
        .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
        .allowClipping: true
    ]

    init() {
        autoReapply = UserDefaults.standard.object(forKey: Keys.autoReapply) as? Bool ?? true
        let stored = PresetStore.load()
        presets = stored.presets
        if let setAside = stored.setAside {
            setStatus("Saved presets could not be read; the file was kept as \(setAside.lastPathComponent).",
                      error: true)
        }
        refreshDisplays()
        loadSessionState()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Images are moved and put back while the user is in another app.
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshImageAvailability),
            name: NSApplication.didBecomeActiveNotification, object: nil)
        refreshImageAvailability()
        restoreLastSession()
        watchWallpaper()
    }

    deinit {
        // A pending re-apply and the wallpaper timer hold only weak references, so
        // they end on their own.
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Public

    func loadImage(from url: URL) {
        loadImage(from: url, preset: nil)
    }

    /// `preset`, when given, has its splits and framing restored once the decode
    /// lands. It travels with this load rather than living in shared state, so a
    /// load that is superseded can never hand its preset to the one that replaced it.
    private func loadImage(from url: URL, preset: WallpaperPreset?) {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        setStatus("Opening \(url.lastPathComponent)…", error: false)

        // Reading the file can block — see restoreLastSession for why — so the
        // decode stays off the main thread and the window keeps responding.
        let context = ciContext
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Uses the same CIImage pipeline as apply, so the preview honours EXIF
            // orientation exactly as the generated wallpaper will.
            let decoded = Self.decodePreview(from: url, context: context)
            let isMissing = decoded == nil && !FileManager.default.fileExists(atPath: url.path)

            DispatchQueue.main.async {
                guard let self, generation == self.loadGeneration else { return }
                self.isLoading = false
                guard let decoded else {
                    if let preset, isMissing {
                        self.setStatus("“\(preset.name)” is missing its image (\(preset.imageName)).", error: true)
                        self.refreshImageAvailability()
                    } else {
                        self.setStatus("Failed to open image.", error: true)
                    }
                    return
                }
                self.sourceImage = decoded.image
                self.sourceThumbnail = decoded.thumbnail
                self.activePresetID = preset?.id
                self.sourceURL = url
                UserDefaults.standard.set(url.path, forKey: Keys.lastImagePath)
                // The previous image's splits mean nothing on this one. A preset
                // brings its own, for this desk and any other it was used on.
                self.splitMemory = preset?.knownSplits ?? SplitMemory()

                if let preset {
                    self.applyFraming(zoom: preset.zoom, offset: preset.offset)
                    self.splitFractions = preset.fractions(for: self.currentSplitLayout)
                        ?? self.defaultFractionsForCurrentLayout()
                    self.setStatus("Loaded preset “\(preset.name)”.", error: false)
                } else {
                    self.applyFraming(zoom: Self.minZoom, offset: .zero)
                    self.resetFractions()
                    self.setStatus("Loaded: \(url.lastPathComponent)", error: false)
                }
            }
        }
    }

    /// Apply the open image as it is currently split and framed.
    func applyWallpapers() {
        guard let url = sourceURL else { return }
        render(AppliedWallpaper(imagePath: url.path, zoom: zoom, offset: offset, splits: splitMemory),
               automatic: false)
    }

    /// Render `wallpaper` for the displays now attached and set it. `automatic`
    /// marks a re-apply after a display change rather than one the user asked for.
    private func render(_ wallpaper: AppliedWallpaper, automatic: Bool) {
        // The cleanup pass after an apply would race a second one's output, so
        // only one runs at a time. The controls are disabled meanwhile; a
        // re-apply that comes due waits its turn.
        guard !isProcessing else {
            if automatic { reapplyQueuedWhileBusy = true }
            return
        }

        let screensRaw = NSScreen.screens
        guard !screensRaw.isEmpty else {
            setStatus("No displays detected.", error: true)
            return
        }

        let layout = WallpaperGeometry.analyzeLayout(frames: screensRaw.map(\.frame))
        let orderedScreens = layout.order.map { screensRaw[$0] }
        let count = orderedScreens.count

        let url = URL(fileURLWithPath: wallpaper.imagePath)
        let base = Self.outputBaseName(for: url)
        // Snapshot each screen's geometry here on the main thread. NSScreen is
        // AppKit, and reading it live from the render queue could mix a mid-render
        // reconfiguration's frames with the layout captured above. A
        // reconfiguration schedules its own re-apply, which sees the new state.
        let frames = orderedScreens.map(\.frame)
        // None remembered for this desk leaves the proportional defaults.
        let fractions = wallpaper.splits.fractions(
            for: SplitLayout(arrangement: layout.arrangement, axis: layout.axis, orderedFrames: frames)) ?? []
        // Screens are matched up again by ID once rendering is done: an NSScreen
        // belongs on the main thread, and a display that has gone by then is
        // simply skipped — its removal schedules a re-apply of its own.
        let displayIDs = orderedScreens.map(Self.displayID(of:))
        let pixelSizes = orderedScreens.map {
            CGSize(width: ($0.frame.width * $0.backingScaleFactor).rounded(),
                   height: ($0.frame.height * $0.backingScaleFactor).rounded())
        }

        let context = ciContext
        isProcessing = true
        setStatus("Applying wallpaper to \(count) display\(count == 1 ? "" : "s")…", error: false)

        DispatchQueue.global(qos: .userInitiated).async {
            var applyDir: URL?
            do {
                let names = (1...count).map { "\(base)_Screen\($0).png" }
                func plan(extent: CGRect, modified: Date?) throws -> (crops: [CGRect], manifest: Data) {
                    // The same crops the desk preview shows, from the same function.
                    let crops = WallpaperGeometry.displayCrops(
                        in: extent, zoom: wallpaper.zoom, offset: wallpaper.offset,
                        arrangement: layout.arrangement, axis: layout.axis,
                        fractions: fractions, orderedFrames: frames,
                        aspects: pixelSizes.map { $0.width / $0.height })
                    guard crops.count == count else { throw WallpaperError.renderFailed }
                    return (crops, try Self.renderManifest(image: url, modified: modified,
                                                           crops: crops, pixelSizes: pixelSizes))
                }

                // A re-apply that comes out the same as an earlier render uses its
                // files again. Docking and waking would otherwise add a folder each
                // time, until the ones other Spaces still show were pruned. The image
                // itself is not consulted: it may be gone, or no longer be the
                // picture that was applied.
                let rendered: AppliedWallpaper
                let dir: URL
                if automatic, let extent = wallpaper.imageExtent,
                   let existing = Self.existingRender(
                    matching: try plan(extent: extent, modified: wallpaper.imageModified).manifest, names: names) {
                    rendered = wallpaper
                    dir = existing
                } else {
                    guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                        throw FileManager.default.fileExists(atPath: url.path)
                            ? WallpaperError.renderFailed : .imageMissing(url.lastPathComponent)
                    }
                    let modified = Self.modificationDate(of: url)
                    if automatic, let asApplied = wallpaper.imageModified, asApplied != modified {
                        throw WallpaperError.imageChanged(url.lastPathComponent)
                    }
                    rendered = AppliedWallpaper(imagePath: wallpaper.imagePath, zoom: wallpaper.zoom,
                                                offset: wallpaper.offset, splits: wallpaper.splits,
                                                imageExtent: ci.extent, imageModified: modified)
                    let (crops, manifest) = try plan(extent: ci.extent, modified: modified)
                    dir = try Self.makeApplyDirectory()
                    applyDir = dir
                    for (i, name) in names.enumerated() {
                        try Self.cropAndSave(ci: ci, cropRect: crops[i], pixelSize: pixelSizes[i],
                                             to: dir.appendingPathComponent(name), context: context)
                    }
                    // Last, so a folder that has one is known to be complete.
                    try manifest.write(to: dir.appendingPathComponent(Self.manifestName))
                }
                let renderedURLs = names.map { dir.appendingPathComponent($0) }

                DispatchQueue.main.async {
                    defer { self.finishApply() }
                    let ws = NSWorkspace.shared
                    let current = NSScreen.screens
                    var anySet = false
                    var failures: [(display: String, error: Error)] = []
                    for (id, wURL) in zip(displayIDs, renderedURLs) {
                        guard let id, let screen = current.first(where: { Self.displayID(of: $0) == id })
                        else { continue }
                        let fresh = Self.freshURL(for: wURL, showing: ws.desktopImageURL(for: screen))
                        // One display refusing must not cost the others theirs.
                        do {
                            try ws.setDesktopImageURL(fresh, for: screen, options: self.wallpaperOpts)
                            anySet = true
                        } catch {
                            failures.append((screen.localizedName, error))
                        }
                    }
                    if anySet || failures.isEmpty {
                        // The wallpaper is up, whatever happens to the old files.
                        if self.applied != rendered { self.applied = rendered }
                        self.wallpaperIsUp = true
                        self.forgetWallpaperChecks()
                        // A re-apply never prunes: the user did not ask for it, so it
                        // must not cost another Space its wallpaper.
                        if !automatic { Self.pruneRenderedWallpapers(keeping: dir) }
                    }
                    if let first = failures.first {
                        let names = failures.map(\.display).joined(separator: ", ")
                        self.setStatus("Could not set the wallpaper on \(names): \(first.error.localizedDescription)",
                                       error: true)
                    } else {
                        self.setStatus("Applied to \(count) display\(count == 1 ? "" : "s").", error: false)
                    }
                }
            } catch {
                // Nothing from a failed render was ever set as a wallpaper, so its
                // partial output can go straight away.
                if let applyDir { try? FileManager.default.removeItem(at: applyDir) }
                DispatchQueue.main.async {
                    self.setStatus(error.localizedDescription, error: true)
                    self.finishApply()
                }
            }
        }
    }

    /// Reset split lines to the natural spacing for the current arrangement: each
    /// display gets a share of the image proportional to its own size, so the
    /// panorama lands at the same scale on every screen.
    func resetFractions() {
        splitFractions = defaultFractionsForCurrentLayout()
    }

    /// The default splits for the displays as currently arranged. `slots` is
    /// already in span order, which is what `defaultFractions` expects.
    private func defaultFractionsForCurrentLayout() -> [CGFloat] {
        WallpaperGeometry.defaultFractions(orderedFrames: slots.map(\.frame),
                                           arrangement: layout.arrangement,
                                           axis: layout.axis)
    }

    // MARK: - Framing

    /// Return to showing the whole image, centred.
    func resetFraming() {
        guard isFramed else { return }
        zoom = Self.minZoom
        offset = .zero
        setStatus("Framing reset to fit.", error: false)
    }

    /// Multiply the zoom, keeping it inside the supported range. Silent: a pinch
    /// emits a continuous stream of these, and announcing each one would flood
    /// VoiceOver. Callers announce once the gesture settles.
    func zoomBy(_ factor: CGFloat) {
        zoom = zoom * factor
    }

    /// Pan by a fraction of the *visible* region, so a drag tracks the cursor at
    /// every zoom level instead of accelerating as you zoom in. Silent, as above.
    func pan(dx: CGFloat, dy: CGFloat) {
        guard canPan else { return }
        let from = effectiveOffset
        offset = WallpaperGeometry.clampOffset(
            CGSize(width: from.width + dx / zoom, height: from.height + dy / zoom), to: panLimit)
    }

    /// Discrete zoom step from a menu command or keyboard shortcut, announced.
    func nudgeZoom(_ factor: CGFloat) {
        let before = zoom
        zoomBy(factor)
        Accessibility.announce(zoom == before ? "Zoom limit reached." : framingSummary)
    }

    /// Discrete pan step from a menu command or keyboard shortcut, announced.
    func nudgePan(dx: CGFloat, dy: CGFloat) {
        guard canPan else {
            Accessibility.announce("The whole image is already shown.")
            return
        }
        let before = effectiveOffset
        pan(dx: dx, dy: dy)
        Accessibility.announce(effectiveOffset == before ? "Edge of the image reached." : framingSummary)
    }

    /// Spoken description of the current zoom and pan.
    var framingSummary: String {
        guard isFramed else { return "Showing the whole image." }
        let summary = "Zoom \(Int((zoom * 100).rounded())) percent."
        // Report position within the pannable range, where 50 percent is centred,
        // on the axes that have one.
        let limit = panLimit, at = effectiveOffset
        var position: [String] = []
        if limit.width > Self.leastPan {
            position.append("horizontal \(Accessibility.percent((at.width / limit.width + 1) / 2)) percent")
        }
        if limit.height > Self.leastPan {
            position.append("vertical \(Accessibility.percent((1 - at.height / limit.height) / 2)) percent")
        }
        guard !position.isEmpty else { return summary }
        let joined = position.joined(separator: ", ")
        return "\(summary) \(joined.prefix(1).uppercased() + joined.dropFirst())."
    }

    // MARK: - Presets

    /// The open image's file name, for display.
    var sourceFileName: String? { sourceURL?.lastPathComponent }

    /// A sensible default when naming a preset: the one being edited, so saving a
    /// tweak updates it, or else the image's own filename.
    var suggestedPresetName: String {
        if let active = presets.first(where: { $0.id == activePresetID }) { return active.name }
        return sourceURL?.deletingPathExtension().lastPathComponent ?? ""
    }

    /// The name a preset saved as `name` ends up with.
    private func finalPresetName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? sourceURL?.deletingPathExtension().lastPathComponent ?? "" : trimmed
    }

    /// Which preset saving as `name` would replace: the active one if it has that
    /// name (two can share one after a rename), otherwise the first that does.
    private func indexOfPreset(named name: String) -> Int? {
        presets.firstIndex { $0.id == activePresetID && $0.name == name }
            ?? presets.firstIndex { $0.name == name }
    }

    /// The preset that saving as `name` would replace, when it is not the one
    /// being edited and the user should be asked first.
    func presetOverwritten(bySavingAs name: String) -> WallpaperPreset? {
        guard let idx = indexOfPreset(named: finalPresetName(name)),
              presets[idx].id != activePresetID else { return nil }
        return presets[idx]
    }

    /// Capture the current image, splits and framing under `name`.
    func savePreset(named name: String) {
        guard let url = sourceURL else {
            setStatus("Open an image before saving a preset.", error: true)
            return
        }
        let finalName = finalPresetName(name)

        var preset = WallpaperPreset(name: finalName,
                                     imagePath: url.path,
                                     splitFractions: splitFractions,
                                     splitLayout: currentSplitLayout,
                                     splitMemory: splitMemory,
                                     zoom: zoom,
                                     offset: offset)
        // Saving under an existing name replaces it, so re-saving after a tweak
        // updates the preset instead of silently accumulating duplicates.
        if let idx = indexOfPreset(named: finalName) {
            if presets[idx].id == activePresetID { preset.carryOverSplits(from: presets[idx]) }
            presets[idx] = preset
        } else {
            presets.append(preset)
        }
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        activePresetID = preset.id
        refreshImageAvailability()
        if persistPresets() { setStatus("Saved preset “\(finalName)”.", error: false) }
    }

    /// Restore a preset's image, splits and framing. The wallpaper is not applied;
    /// the user still confirms with Apply, so loading a preset is never destructive.
    func loadPreset(_ preset: WallpaperPreset) {
        // The decode is asynchronous, so the preset rides along and is applied when
        // the image lands — otherwise loadImage's reset would overwrite it.
        loadImage(from: preset.imageURL, preset: preset)
    }

    func deletePreset(_ preset: WallpaperPreset) {
        presets.removeAll { $0.id == preset.id }
        if activePresetID == preset.id { activePresetID = nil }
        if persistPresets() { setStatus("Deleted preset “\(preset.name)”.", error: false) }
    }

    func renamePreset(_ preset: WallpaperPreset, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = presets.firstIndex(where: { $0.id == preset.id }) else { return }
        presets[idx].name = trimmed
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        persistPresets()
    }

    /// Returns whether the presets were saved, so a caller does not report success
    /// over the error this shows when they were not.
    @discardableResult
    private func persistPresets() -> Bool {
        guard let error = PresetStore.save(presets) else { return true }
        setStatus("Could not save presets: \(error.localizedDescription)", error: true)
        return false
    }

    /// False once the preset's image was found to have been moved or deleted.
    func isAvailable(_ preset: WallpaperPreset) -> Bool {
        !missingImagePaths.contains(preset.imagePath)
    }

    /// Check in the background which preset images are still there.
    @objc private func refreshImageAvailability() {
        guard !isCheckingImages else {
            recheckImages = true
            return
        }
        isCheckingImages = true
        let paths = Set(presets.map(\.imagePath))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let missing = paths.filter { !FileManager.default.fileExists(atPath: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCheckingImages = false
                if missing != self.missingImagePaths { self.missingImagePaths = missing }
                if self.recheckImages {
                    self.recheckImages = false
                    self.refreshImageAvailability()
                }
            }
        }
    }

    // MARK: - Display changes

    @objc private func screensChanged() {
        let previous = (count: displayCount, arrangement: layout.arrangement,
                        splits: currentSplitLayout, displays: displayStates)
        refreshDisplays()
        // Keep the split lines consistent with the new arrangement: the ones the
        // user last had on it, or the defaults. The count alone is not enough to
        // tell: swapping a narrow and a wide display, or turning a row into a
        // column, keeps the count but makes the old splits hand each display the
        // wrong share. Moving displays without changing their order or size keeps
        // the user's splits.
        if previous.splits != currentSplitLayout || splitFractions.count != currentSplitLayout.splitCount {
            splitFractions = splitsForCurrentLayout()
        }
        // Connecting or removing a display rearranges the whole canvas; say so,
        // since a sighted user sees it happen and a VoiceOver user would not.
        if previous.count != displayCount || previous.arrangement != layout.arrangement {
            Accessibility.announce(arrangementSummary)
        }
        forgetWallpaperChecks()
        // macOS drops a spanned wallpaper when displays change. The Dock moving and
        // the like post this notification too, and leave the wallpaper alone.
        guard previous.displays != displayStates else { return }
        if !autoReapply {
            // It may have been dropped, and replaced by hand since.
            wallpaperIsUp = false
        } else if (applied != nil && wallpaperIsUp) || isProcessing || pendingReapply != nil {
            // An apply still running counts too: it may be the first, and it is
            // rendering for the displays as they were.
            scheduleReapply()
        }
    }

    // MARK: - Wallpapers chosen elsewhere

    /// Notice when the user picks another wallpaper outside the app, so a display
    /// change does not put the applied one back over it. macOS does not announce
    /// this, and by the time the displays change it is too late to tell their
    /// choice from macOS dropping the wallpaper, so look every few seconds; one
    /// look takes under a millisecond.
    private func watchWallpaper() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(forgetWallpaperChecks), name: name, object: nil)
        }
        checkWallpaper()
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            Task { @MainActor in self.checkWallpaper() }
        }
        timer.tolerance = 1
    }

    /// Start over: another Space has its own wallpaper, and macOS may drop ours
    /// when displays change or wake, so a display no longer showing it after one
    /// of those says nothing about what the user chose.
    @objc private func forgetWallpaperChecks() {
        displaysShowingIt = []
        missedChecks = 0
    }

    private func checkWallpaper() {
        guard applied != nil, !isProcessing, pendingReapply == nil,
              let own = try? AppSupport.directory().standardizedFileURL.path + "/" else { return }
        var attached: Set<CGDirectDisplayID> = [], showing: Set<CGDirectDisplayID> = []
        for screen in NSScreen.screens {
            guard let id = Self.displayID(of: screen) else { continue }
            attached.insert(id)
            if NSWorkspace.shared.desktopImageURL(for: screen)?.standardizedFileURL.path.hasPrefix(own) == true {
                showing.insert(id)
            }
        }
        if displaysShowingIt.intersection(attached).isSubset(of: showing) {
            missedChecks = 0
            displaysShowingIt.formUnion(showing)
            if !showing.isEmpty { wallpaperIsUp = true }
            return
        }
        // Twice in a row, in case a Space or display change is just under way and
        // its notification has yet to arrive.
        missedChecks += 1
        guard missedChecks >= 2 else { return }
        forgetWallpaperChecks()
        wallpaperIsUp = false
        applied = nil
        if autoReapply {
            setStatus("The wallpaper was changed outside the app, so it will not be re-applied automatically.",
                      error: false)
        }
    }

    /// Reconfiguring displays emits a burst of notifications — connecting a single
    /// monitor can fire several as the arrangement settles. Coalesce them so one
    /// apply runs against the final layout instead of one per notification.
    private func scheduleReapply() {
        pendingReapply?.cancel()
        pendingReapply = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingReapply = nil
            // Wait for a running apply, which may be about to change `applied`.
            guard !self.isProcessing else {
                self.reapplyQueuedWhileBusy = true
                return
            }
            guard self.autoReapply, self.wallpaperIsUp, let applied = self.applied else { return }
            self.render(applied, automatic: true)
        }
    }

    /// Clear the in-flight flag and run whatever was requested while we were busy.
    private func finishApply() {
        isProcessing = false
        if reapplyQueuedWhileBusy {
            reapplyQueuedWhileBusy = false
            scheduleReapply()
        }
    }

    /// Spoken description of the current display arrangement.
    var arrangementSummary: String {
        let noun = "\(displayCount) display\(displayCount == 1 ? "" : "s")"
        switch layout.arrangement {
        case .row where displayCount > 1: return "\(noun) detected, arranged in a row."
        case .column:                     return "\(noun) detected, arranged in a column."
        case .grid:                       return "\(noun) detected, arranged in a grid."
        default:                          return "\(noun) detected."
        }
    }

    /// The desk as the split lines see it.
    private var currentSplitLayout: SplitLayout {
        SplitLayout(arrangement: layout.arrangement, axis: layout.axis, orderedFrames: slots.map(\.frame))
    }

    /// The open image's splits for the displays as arranged now: the ones last
    /// used on this desk, or else the defaults.
    private func splitsForCurrentLayout() -> [CGFloat] {
        splitMemory.fractions(for: currentSplitLayout) ?? defaultFractionsForCurrentLayout()
    }

    /// The display frame the canvas should use when previewing slot `i`'s crop.
    /// Falls back to the union box, which makes `arrangedCrop` centre the crop —
    /// the right answer while the split count briefly outruns the known displays.
    func frame(forSlot i: Int) -> CGRect {
        i < slots.count ? slots[i].frame : unionBox
    }

    /// The Core Graphics display ID behind `screen`.
    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func refreshDisplays() {
        let screensRaw = NSScreen.screens
        let frames = screensRaw.map(\.frame)
        displayCount = screensRaw.count
        displayStates = screensRaw.map {
            DisplayState(id: Self.displayID(of: $0), frame: $0.frame, scale: $0.backingScaleFactor)
        }
        let l = WallpaperGeometry.analyzeLayout(frames: frames)
        layout = l
        unionBox = WallpaperGeometry.unionBox(frames)
        slots = l.order.map { idx in
            let s = screensRaw[idx]
            let displayID = Self.displayID(of: s)
            return SpanSlot(name: s.localizedName,
                            aspect: s.frame.width / max(s.frame.height, 1),
                            frame: s.frame,
                            isBuiltIn: displayID.map { CGDisplayIsBuiltin($0) != 0 } ?? false,
                            displayID: displayID)
        }
    }

    // MARK: - Desk preview

    /// Each display's share of the visible image along the split axis, in span
    /// order; empty for a grid, which is mapped by position rather than shares.
    var slotShares: [CGFloat] {
        let fractions = WallpaperGeometry.effectiveFractions(splitFractions, orderedFrames: slots.map(\.frame),
                                                             arrangement: layout.arrangement, axis: layout.axis)
        guard layout.arrangement != .grid, !slots.isEmpty else { return [] }
        let cuts: [CGFloat] = [0] + fractions + [1]
        return (0..<cuts.count - 1).map { cuts[$0 + 1] - cuts[$0] }
    }

    /// What each display will show, in span order, as unit rectangles of the
    /// source image (0...1, Y-up). Computed by the same function apply renders
    /// with, so the desk preview cannot disagree with the result.
    var deskCrops: [CGRect] {
        guard let size = sourceImage?.size, size.width > 0, size.height > 0 else { return [] }
        let crops = WallpaperGeometry.displayCrops(
            in: CGRect(origin: .zero, size: size), zoom: zoom, offset: offset,
            arrangement: layout.arrangement, axis: layout.axis,
            fractions: splitFractions, orderedFrames: slots.map(\.frame),
            aspects: slots.map(\.aspect))
        return crops.map {
            CGRect(x: $0.minX / size.width, y: $0.minY / size.height,
                   width: $0.width / size.width, height: $0.height / size.height)
        }
    }

    // MARK: - Persistence

    private func persistFractions() {
        splitMemory.remember(splitFractions, for: currentSplitLayout)
        UserDefaults.standard.set(try? JSONEncoder().encode(splitMemory), forKey: Keys.splitMemory)
    }

    private func persistApplied() {
        UserDefaults.standard.set(try? JSONEncoder().encode(applied), forKey: Keys.applied)
    }

    /// Read back the remembered splits and what is on the wall, carrying them over
    /// from the keys 1.5 used if this is the first launch since.
    private func loadSessionState() {
        let defaults = UserDefaults.standard
        func decoded<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }

        if let saved = decoded(SplitMemory.self, Keys.splitMemory) {
            splitMemory = saved
        } else if let legacy = defaults.array(forKey: Keys.legacySplitFractions) as? [Double] {
            splitMemory.remember(legacy.map { CGFloat($0) }.sorted(), for: currentSplitLayout)
        }

        if let saved = decoded(AppliedWallpaper.self, Keys.applied) {
            applied = saved
        } else if defaults.object(forKey: Keys.applied) == nil,   // not merely cleared since
                  let path = defaults.string(forKey: Keys.legacyAppliedImagePath),
                  path == defaults.string(forKey: Keys.lastImagePath) {
            let framing = savedFraming()
            applied = AppliedWallpaper(imagePath: path, zoom: framing.zoom, offset: framing.offset,
                                       splits: splitMemory)
        }
    }

    private func savedFraming() -> (zoom: CGFloat, offset: CGSize) {
        let defaults = UserDefaults.standard
        return (zoom: (defaults.object(forKey: Keys.zoom) as? Double).map { CGFloat($0) } ?? Self.minZoom,
                offset: CGSize(width:  CGFloat(defaults.double(forKey: Keys.offsetX)),
                               height: CGFloat(defaults.double(forKey: Keys.offsetY))))
    }

    private func persistFraming() {
        let defaults = UserDefaults.standard
        defaults.set(Double(zoom), forKey: Keys.zoom)
        defaults.set(Double(offset.width), forKey: Keys.offsetX)
        defaults.set(Double(offset.height), forKey: Keys.offsetY)
    }

    /// Set zoom and pan together. Zoom goes first because changing it pulls the
    /// offset in to what this desk allows, and a saved one is kept whole.
    private func applyFraming(zoom newZoom: CGFloat, offset newOffset: CGSize) {
        zoom = min(max(newZoom, Self.minZoom), Self.maxZoom)
        offset = newOffset
        // The observers save only a change, but what is stored may still be the
        // previous image's framing if its restore never landed.
        persistFraming()
    }

    private func restoreLastSession() {
        let defaults = UserDefaults.standard
        guard let path = defaults.string(forKey: Keys.lastImagePath) else { return }
        let url = URL(fileURLWithPath: path)
        let framing = savedFraming()

        // Opening the file can block for a long time — a cloud-backed file has to
        // be materialised first, and an unsandboxed app hitting a protected folder
        // waits on the system's permission prompt. On the main thread that stalls
        // launch before the window exists, so the restore happens in the
        // background and populates the canvas once it arrives.
        let generation = loadGeneration
        let context = ciContext

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard FileManager.default.fileExists(atPath: path),
                  let decoded = Self.decodePreview(from: url, context: context) else { return }

            DispatchQueue.main.async {
                // Drop the restore if the user opened something else meanwhile.
                guard let self, generation == self.loadGeneration else { return }
                self.sourceImage = decoded.image
                self.sourceThumbnail = decoded.thumbnail
                self.sourceURL = url
                self.applyFraming(zoom: framing.zoom, offset: framing.offset)
                self.splitFractions = self.splitsForCurrentLayout()
                // Keep an error from launch (unreadable presets) on screen rather
                // than replacing it with routine news.
                if !self.isError {
                    self.setStatus("Restored: \(url.lastPathComponent)", error: false)
                }
            }
        }
    }

    // MARK: - Rendering

    /// The full-resolution preview image plus a flat thumbnail of it, both from
    /// the same CIImage pipeline as apply so they honour EXIF orientation alike.
    nonisolated private static func decodePreview(from url: URL, context: CIContext)
        -> (image: NSImage, thumbnail: CGImage?)? {
        guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        let rep = NSCIImageRep(ciImage: ci)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)

        // 4096 on the long side keeps a 4× zoom across three displays sharp in the
        // small desk previews, at about 16 MB for a 4:1 panorama.
        let longSide = max(ci.extent.width, ci.extent.height)
        let scale = longSide > 0 ? min(1, 4096 / longSide) : 1
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let thumbnail = context.createCGImage(scaled, from: scaled.extent.integral)
        return (image, thumbnail)
    }

    /// Scale `cropRect` of the source to exactly `pixelSize` and write it as a PNG.
    nonisolated private static func cropAndSave(ci: CIImage, cropRect: CGRect, pixelSize: CGSize,
                                                to url: URL, context: CIContext) throws {
        let pixelW = pixelSize.width, pixelH = pixelSize.height
        guard cropRect.width > 0, cropRect.height > 0, pixelW > 0, pixelH > 0 else {
            throw WallpaperError.renderFailed
        }

        // Resample the clamped image and crop afterwards, to exactly the output
        // pixels. Cropping first would leave transparency just outside the crop,
        // and the scale's linear filter would blend it into the outermost rows and
        // columns — a faint dark line at every seam between displays.
        let processed = ci
            .clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .transformed(by: CGAffineTransform(scaleX: pixelW / cropRect.width,
                                               y:      pixelH / cropRect.height))
            .cropped(to: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))

        // PNG output needs an RGB space. CMYK and grayscale sources (print JPEGs,
        // greyscale scans) carry a space Core Image cannot write as RGBA, so they
        // fall back to sRGB. Wide-gamut (e.g. Display P3) sources keep their space
        // at 16-bit to avoid banding.
        let colorSpace: CGColorSpace
        if let source = ci.colorSpace, source.model == .rgb {
            colorSpace = source
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        let format: CIFormat = colorSpace.isWideGamutRGB ? .RGBA16 : .RGBA8

        try context.writePNGRepresentation(of: processed, to: url,
                                             format: format, colorSpace: colorSpace,
                                             options: [:])
    }

    // MARK: - Rendered file storage

    /// How many applies keep their rendered files, the current one included.
    /// `setDesktopImageURL` changes only the current Space, so other Spaces can
    /// still point at an earlier apply's files, and deleting those would blank
    /// them. Keeping a few recent sets covers that without growing forever; a
    /// Space left on an older set than this falls back to the system default.
    nonisolated private static let retainedApplies = 5

    nonisolated private static func renderedWallpapersDirectory() throws -> URL {
        let dir = try AppSupport.directory().appendingPathComponent("Rendered", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A new folder for one apply. A fresh path each time matters: the wallpaper
    /// agent caches by URL and can ignore a set to the URL it already shows, so
    /// re-applying after moving a split would otherwise leave the old slice up.
    nonisolated private static func makeApplyDirectory() throws -> URL {
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        // Zero-padded so name order is chronological order; the suffix only
        // guards against two applies landing in the same millisecond.
        let name = String(format: "%015lld-", millis) + UUID().uuidString.prefix(8)
        let dir = try renderedWallpapersDirectory().appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The source's file name, shortened if need be to leave room for what is
    /// added to it: a file name can be at most 255 bytes long.
    nonisolated static func outputBaseName(for image: URL) -> String {
        var name = image.deletingPathExtension().lastPathComponent
        while name.utf8.count > 200 { name.removeLast() }
        return name
    }

    nonisolated private static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Names the file in an apply folder that records what was rendered there.
    nonisolated private static let manifestName = "render.json"

    /// Identifies a render's output: the same manifest means the same pixels. The
    /// crops already account for the zoom, pan, splits and arrangement.
    nonisolated private static func renderManifest(image: URL, modified: Date?, crops: [CGRect],
                                                   pixelSizes: [CGSize]) throws -> Data {
        struct Manifest: Encodable {
            let imagePath: String
            let imageModified: Date?   // so an image edited in place is rendered again
            let crops: [CGRect]
            let pixelSizes: [CGSize]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]   // compared byte for byte
        return try encoder.encode(Manifest(imagePath: image.path,
                                           imageModified: modified,
                                           crops: crops, pixelSizes: pixelSizes))
    }

    /// An earlier apply's folder whose files are what `manifest` would render,
    /// marked as the most recently used so it is the last to be pruned.
    nonisolated private static func existingRender(matching manifest: Data, names: [String]) -> URL? {
        let fileManager = FileManager.default
        guard let dir = (try? renderFolders())?.first(where: { dir in
            (try? Data(contentsOf: dir.appendingPathComponent(manifestName))) == manifest
                && names.allSatisfy { fileManager.fileExists(atPath: dir.appendingPathComponent($0).path) }
        }) else { return nil }
        try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        return dir
    }

    /// `url`, or a second name for the same file if `url` is what the display
    /// already reports: the wallpaper agent can ignore being set to that.
    nonisolated private static func freshURL(for url: URL, showing current: URL?) -> URL {
        guard let current, current.standardizedFileURL.path == url.standardizedFileURL.path else { return url }
        let name = url.deletingPathExtension().lastPathComponent + "-alt." + url.pathExtension
        let alternate = url.deletingLastPathComponent().appendingPathComponent(name)
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: alternate.path),
           (try? fileManager.linkItem(at: url, to: alternate)) == nil { return url }
        return alternate
    }

    /// Every apply's folder, most recently used first.
    nonisolated private static func renderFolders() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey]
        return try FileManager.default
            .contentsOfDirectory(at: renderedWallpapersDirectory(), includingPropertiesForKeys: Array(keys),
                                 options: [.skipsHiddenFiles])
            .compactMap { url -> (url: URL, used: Date)? in
                guard let values = try? url.resourceValues(forKeys: keys), values.isDirectory == true
                else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.used > $1.used }
            .map(\.url)
    }

    /// Drop apply folders beyond the newest `retainedApplies`, never `current`.
    /// Best effort: a file that will not go is left for next time, since the
    /// wallpaper is already up and its apply has succeeded.
    nonisolated private static func pruneRenderedWallpapers(keeping current: URL) {
        let fileManager = FileManager.default
        guard let folders = try? renderFolders() else { return }
        let older = folders.filter { $0.lastPathComponent != current.lastPathComponent }
        for url in older.dropFirst(retainedApplies - 1) {
            try? fileManager.removeItem(at: url)
        }

        // Before per-apply folders, renders sat loose in the storage directory.
        // Treat them as the oldest set: kept until enough newer applies exist that
        // they would have been pruned anyway. Everything png/heic directly in that
        // directory was written by an apply, so it is safe to remove.
        guard older.count >= retainedApplies - 1,
              let directory = try? AppSupport.directory(),
              let legacy = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])
        else { return }
        for url in legacy where ["png", "heic"].contains(url.pathExtension.lowercased()) {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Update the status bar and speak the change. The status bar is the only
    /// feedback for loads, applies and errors, so without an announcement those
    /// outcomes are silent for VoiceOver users.
    func setStatus(_ msg: String, error: Bool) {
        statusMessage = msg
        isError = error
        Accessibility.announce(msg, priority: error ? .high : .medium)
    }

    enum WallpaperError: LocalizedError {
        case renderFailed
        case imageMissing(String)
        case imageChanged(String)
        var errorDescription: String? {
            switch self {
            case .renderFailed:           return "Failed to render image slice."
            case .imageMissing(let name): return "“\(name)” could not be found. Reconnect its drive or open the image again."
            case .imageChanged(let name): return "“\(name)” has changed since it was applied. Open it and apply it again to use it on this desk."
            }
        }
    }
}
