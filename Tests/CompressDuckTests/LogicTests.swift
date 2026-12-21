import XCTest
import AVFoundation
@testable import CompressDuck

final class LogicTests: XCTestCase {

    // MARK: 预设映射

    func testPresetMappingHEVC() {
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .high, cap: .original, format: .hevc),
            AVAssetExportPresetHEVCHighestQuality
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .medium, cap: .original, format: .hevc),
            AVAssetExportPresetHEVC1920x1080
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .low, cap: .original, format: .hevc),
            AVAssetExportPresetHEVC1920x1080
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .high, cap: .uhd, format: .hevc),
            AVAssetExportPresetHEVC3840x2160
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .medium, cap: .uhd, format: .hevc),
            AVAssetExportPresetHEVC1920x1080
        )
    }

    func testPresetMappingH264() {
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .high, cap: .original, format: .h264),
            AVAssetExportPresetHighestQuality
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .medium, cap: .original, format: .h264),
            AVAssetExportPreset1920x1080
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .low, cap: .original, format: .h264),
            AVAssetExportPreset1280x720
        )
        XCTAssertEqual(
            VideoCompressor.presetName(tier: .low, cap: .f480, format: .h264), // eff=480 → 640x480 分支
            AVAssetExportPreset640x480
        )
    }

    func testEffectiveMaxHeight() {
        XCTAssertEqual(VideoCompressor.effectiveMaxHeight(tier: .high, cap: .original), Int.max)
        XCTAssertEqual(VideoCompressor.effectiveMaxHeight(tier: .medium, cap: .original), 1080)
        XCTAssertEqual(VideoCompressor.effectiveMaxHeight(tier: .high, cap: .f720), 720)
        XCTAssertEqual(VideoCompressor.effectiveMaxHeight(tier: .low, cap: .uhd), 720)
    }

    // MARK: 自定义管线判定

    func testNeedsCustomPipeline() {
        var o = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        XCTAssertFalse(o.needsCustomPipeline)
        o.audio = .remove
        XCTAssertTrue(o.needsCustomPipeline)
        o.audio = .keep
        o.fps = .f30
        XCTAssertTrue(o.needsCustomPipeline)
        o.fps = .original
        o.targetVideoBytes = 25 * 1024 * 1024
        XCTAssertTrue(o.needsCustomPipeline)
    }

    // MARK: 目标码率

    func testVideoBitrateTargetSize() {
        var o = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        o.targetVideoBytes = 25 * 1024 * 1024
        let withAudio = o.videoBitrate(durationSeconds: 60)
        let expectedWithAudio = Int64((Double(25 * 1024 * 1024) * 8.0 * 0.98) / 60.0 - 128_000.0)
        XCTAssertEqual(withAudio, expectedWithAudio)

        o.audio = .remove
        let withoutAudio = o.videoBitrate(durationSeconds: 60)
        let expectedWithoutAudio = Int64((Double(25 * 1024 * 1024) * 8.0 * 0.98) / 60.0)
        XCTAssertEqual(withoutAudio, expectedWithoutAudio)
        XCTAssertGreaterThan(withoutAudio, withAudio)
    }

    func testVideoBitrateClamp() {
        var o = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        o.targetVideoBytes = 1000  // 太小，应被钳到 200kbps
        XCTAssertEqual(o.videoBitrate(durationSeconds: 60), 200_000)
        o.targetVideoBytes = Int64(1) << 40
        XCTAssertEqual(o.videoBitrate(durationSeconds: 60), 120_000_000)
    }

    // MARK: 估算

    func testEstimateMonotonicByTier() {
        let items: [PickedItem] = [
            PickedItem(id: "v", kind: .video, size: 100_000_000, filename: "v.mov", asset: nil, fileURL: nil, duration: 60)
        ]
        let high = CompressionOptions.estimate(items: items, options: CompressionOptions(tier: .high, cap: .original, format: .hevc))
        let med = CompressionOptions.estimate(items: items, options: CompressionOptions(tier: .medium, cap: .original, format: .hevc))
        let low = CompressionOptions.estimate(items: items, options: CompressionOptions(tier: .low, cap: .original, format: .hevc))
        XCTAssertGreaterThan(high, med)
        XCTAssertGreaterThan(med, low)
    }
    func testEstimateTargetMode() {

        let items: [PickedItem] = [
            PickedItem(id: "v", kind: .video, size: 500_000_000, filename: "v.mov", asset: nil, fileURL: nil, duration: 30)
        ]
        var o = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        o.targetVideoBytes = 25 * 1024 * 1024
        let est = CompressionOptions.estimate(items: items, options: o)
        XCTAssertEqual(est, 25 * 1024 * 1024)
    }

    func testPhotoQualityOverrideAffectsEstimate() {
        let items: [PickedItem] = [
            PickedItem(id: "p", kind: .photo, size: 4_000_000, filename: "p.heic", asset: nil, fileURL: nil)
        ]
        var o = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let base = CompressionOptions.estimate(items: items, options: o)
        o.photoQualityOverride = 0.95
        let higher = CompressionOptions.estimate(items: items, options: o)
        XCTAssertGreaterThan(higher, base)
    }

    // MARK: 文件类型判断

    func testMediaKindByExtension() throws {
        let dir = FileManager.default.temporaryDirectory
        let videoURL = dir.appending(path: "t_\(UUID().uuidString).mov")
        let photoURL = dir.appending(path: "t_\(UUID().uuidString).heic")
        let unknownURL = dir.appending(path: "t_\(UUID().uuidString).txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: videoURL.path, contents: Data([0x1])))
        XCTAssertTrue(FileManager.default.createFile(atPath: photoURL.path, contents: Data([0x1])))
        XCTAssertTrue(FileManager.default.createFile(atPath: unknownURL.path, contents: Data([0x1])))
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: photoURL)
            try? FileManager.default.removeItem(at: unknownURL)
        }
        XCTAssertEqual(MediaLibrary.mediaKind(of: videoURL), .video)
        XCTAssertEqual(MediaLibrary.mediaKind(of: photoURL), .photo)
        XCTAssertEqual(MediaLibrary.mediaKind(of: unknownURL), nil)
    }

    // MARK: 格式化

    func testFmtDurationAndPercent() {
        XCTAssertEqual(Fmt.duration(83), "1:23")
        XCTAssertEqual(Fmt.duration(3600), "1:00:00")
        XCTAssertEqual(Fmt.percent(0.75), "75%")
    }
}
