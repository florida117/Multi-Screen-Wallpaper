import XCTest
import CoreGraphics
@testable import WallpaperGeometry

/// PresetStore, always against a throwaway directory so the tests never touch
/// the real presets in Application Support.
final class PresetStoreTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PresetStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var presetsFile: URL { dir.appendingPathComponent(PresetStore.filename) }

    private func sample(_ name: String) -> WallpaperPreset {
        WallpaperPreset(name: name, imagePath: "/tmp/\(name).jpg", splitFractions: [0.3, 0.7],
                        zoom: 1.5, offset: CGSize(width: 0.1, height: -0.05),
                        createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testMissingFileLoadsEmptyWithoutSettingAnythingAside() {
        let result = PresetStore.load(in: dir)
        XCTAssertEqual(result.presets, [])
        XCTAssertNil(result.setAside)
    }

    func testSaveThenLoadRoundTrips() {
        let presets = [sample("Beach"), sample("Mountains")]
        XCTAssertNil(PresetStore.save(presets, in: dir))
        let result = PresetStore.load(in: dir)
        XCTAssertEqual(result.presets, presets)
        XCTAssertNil(result.setAside)
        XCTAssertEqual(result.presets.first?.offset, CGSize(width: 0.1, height: -0.05))
    }

    func testUnreadableFileIsSetAsideNotLost() throws {
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: presetsFile)

        let result = PresetStore.load(in: dir)
        XCTAssertEqual(result.presets, [])
        let backup = try XCTUnwrap(result.setAside)
        XCTAssertEqual(try Data(contentsOf: backup), damaged, "the original bytes must survive")
        XCTAssertFalse(FileManager.default.fileExists(atPath: presetsFile.path))
    }

    func testSavingAfterAnUnreadableLoadKeepsTheBackup() throws {
        let damaged = Data("[{\"id\": 42}]".utf8)   // valid JSON, wrong shape
        try damaged.write(to: presetsFile)

        let backup = try XCTUnwrap(PresetStore.load(in: dir).setAside)
        XCTAssertNil(PresetStore.save([sample("Fresh")], in: dir))

        XCTAssertEqual(try Data(contentsOf: backup), damaged)
        XCTAssertEqual(PresetStore.load(in: dir).presets.map(\.name), ["Fresh"])
    }

    // MARK: Which desk a preset's splits are for

    private func row(_ widths: [CGFloat]) -> SplitLayout {
        SplitLayout(arrangement: .row, axis: .horizontal,
                    orderedFrames: widths.map { CGRect(x: 0, y: 0, width: $0, height: 1000) })
    }

    func testPresetSplitsApplyOnlyToTheDeskTheyWereMadeFor() {
        var preset = sample("Beach")
        preset.splitLayout = row([1000, 2000, 1500])
        XCTAssertEqual(preset.fractions(for: row([1000, 2000, 1500])), [0.3, 0.7])
        XCTAssertNil(preset.fractions(for: row([2000, 1000, 1500])), "same count, different desk")
        XCTAssertNil(preset.fractions(for: row([1000])))
    }

    /// Presets from 1.5 and earlier have no layout; they must still load, with
    /// their splits matched by count as they always were.
    func testPresetsSavedWithoutALayoutStillLoad() throws {
        let old = """
        [{"createdAt": 1000, "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "imagePath": "/tmp/a.jpg",
          "name": "Old", "offsetX": 0, "offsetY": 0, "splitFractions": [0.7, 0.3], "zoom": 1}]
        """
        try Data(old.utf8).write(to: presetsFile)
        let preset = try XCTUnwrap(PresetStore.load(in: dir).presets.first)
        XCTAssertNil(preset.splitLayout)
        XCTAssertEqual(preset.fractions(for: row([1000, 2000, 1500])), [0.3, 0.7])
        XCTAssertNil(preset.fractions(for: row([1000, 2000])))
    }
}
