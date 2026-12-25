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

    func testUnsupportedVideoContainersRejected() {
        let dir = FileManager.default.temporaryDirectory
        for ext in ["mkv", "avi", "webm", "flv"] {
            let url = dir.appending(path: "t_\(UUID().uuidString).\(ext)")
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data([0x1])))
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertNil(MediaLibrary.mediaKind(of: url), "\(ext) 不应被标记为受支持")
        }
    }

    // MARK: 目标尺寸（短边语义）

    func testTargetDimensionsUsesShortSide() {
        // 1920x1080 横屏在 1080p 上限下应保持 1920x1080，而非误缩到 1080x608
        let fhd = VideoCompressor.targetDimensions(naturalSize: CGSize(width: 1920, height: 1080), transform: .identity, maxShortSide: 1080)
        XCTAssertEqual(fhd.width, 1920)
        XCTAssertEqual(fhd.height, 1080)

        // 1080x1920 竖屏在 1080p 上限下应保持 1080x1920
        let portrait = VideoCompressor.targetDimensions(naturalSize: CGSize(width: 1080, height: 1920), transform: .identity, maxShortSide: 1080)
        XCTAssertEqual(portrait.width, 1080)
        XCTAssertEqual(portrait.height, 1920)

        // 3840x2160 4K 压 1080p -> 1920x1080
        let down = VideoCompressor.targetDimensions(naturalSize: CGSize(width: 3840, height: 2160), transform: .identity, maxShortSide: 1080)
        XCTAssertEqual(down.width, 1920)
        XCTAssertEqual(down.height, 1080)

        // 1920x1080 旋转 90° 压 720p -> 1280x720
        let rot = VideoCompressor.targetDimensions(
            naturalSize: CGSize(width: 1920, height: 1080),
            transform: CGAffineTransform(rotationAngle: .pi / 2),
            maxShortSide: 720
        )
        XCTAssertEqual(rot.width, 1280)
        XCTAssertEqual(rot.height, 720)
    }

    // MARK: 源码率感知与档位区分

    func testVideoBitrateRespectsSourceBitrateAndTier() {
        let med = CompressionOptions(tier: .medium, cap: .f1080, format: .hevc)
        let high = CompressionOptions(tier: .high, cap: .f1080, format: .hevc)
        let low = CompressionOptions(tier: .low, cap: .f1080, format: .hevc)

        // 低码率 1.5Mbps 1080p 视频：均衡档应低于源码率（不会越压越大）
        let medLowSrc = med.videoBitrate(durationSeconds: 60, outputWidth: 1920, outputHeight: 1080, sourceBitrate: 1_500_000, sourceFps: 30)
        XCTAssertLessThan(medLowSrc, 1_500_000)

        // 同分辨率高码率源：高 > 均衡 > 极限
        let bHigh = high.videoBitrate(durationSeconds: 60, outputWidth: 1920, outputHeight: 1080, sourceBitrate: 20_000_000, sourceFps: 30)
        let bMed = med.videoBitrate(durationSeconds: 60, outputWidth: 1920, outputHeight: 1080, sourceBitrate: 20_000_000, sourceFps: 30)
        let bLow = low.videoBitrate(durationSeconds: 60, outputWidth: 1920, outputHeight: 1080, sourceBitrate: 20_000_000, sourceFps: 30)
        XCTAssertGreaterThan(bHigh, bMed)
        XCTAssertGreaterThan(bMed, bLow)
    }

    // MARK: 图片输出魔数扩展名识别

    func testPhotoOutputExtensionDetection() {
        XCTAssertEqual(PhotoCompressor.outputExtension(for: Data([0xFF, 0xD8, 0xFF, 0xE0]), fallback: "heic"), "jpg")
        XCTAssertEqual(PhotoCompressor.outputExtension(for: Data([0x89, 0x50, 0x4E, 0x47]), fallback: "jpg"), "png")
        XCTAssertEqual(PhotoCompressor.outputExtension(for: Data("GIF89a".utf8), fallback: "jpg"), "gif")
        let heicHeader = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypheic".utf8)
        XCTAssertEqual(PhotoCompressor.outputExtension(for: heicHeader, fallback: "jpg"), "heic")
        XCTAssertEqual(PhotoCompressor.outputExtension(for: Data([0x01, 0x02]), fallback: "jpg"), "jpg")
    }

    // MARK: 清理保护与导入时间戳

    func testCleanupRespectsExcludedPaths() throws {
        CleanupService.ensureDir()
        let oldDate = Date().addingTimeInterval(-7200)
        let protectedURL = FileManager.duckTemp.appending(path: "test_prot_\(UUID().uuidString).mp4")
        let staleURL = FileManager.duckTemp.appending(path: "test_stale_\(UUID().uuidString).mp4")
        XCTAssertTrue(FileManager.default.createFile(atPath: protectedURL.path, contents: Data([0x1])))
        XCTAssertTrue(FileManager.default.createFile(atPath: staleURL.path, contents: Data([0x1])))
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: protectedURL.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleURL.path)
        defer {
            try? FileManager.default.removeItem(at: protectedURL)
            try? FileManager.default.removeItem(at: staleURL)
        }
        CleanupService.cleanLeftovers(olderThan: 3600, excludingPaths: [protectedURL.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleURL.path))
    }

    func testImportFileRefreshesModificationDate() throws {
        let dir = FileManager.default.temporaryDirectory
        let src = dir.appending(path: "old_import_\(UUID().uuidString).mp4")
        XCTAssertTrue(FileManager.default.createFile(atPath: src.path, contents: Data([0x0, 0x1, 0x2, 0x3])))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: src.path)
        defer { try? FileManager.default.removeItem(at: src) }
        let picked = try MediaLibrary.importFile(from: src)
        defer {
            if let url = picked.fileURL { try? FileManager.default.removeItem(at: url) }
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: picked.id)[.modificationDate]) as? Date
        XCTAssertNotNil(mtime)
        if let mtime {
            XCTAssertLessThan(abs(mtime.timeIntervalSinceNow), 10)
        }
    }

    // MARK: 相册大小缓存增量失效

    func testSizeScanCacheFreshness() {
        let now = Date().timeIntervalSince1970
        let legacyValid = SizeScanCache.Entry(size: 1024, name: "legacy.jpg", modifiedAt: nil)
        let legacyEmpty = SizeScanCache.Entry(size: 0, name: "legacy_empty.jpg", modifiedAt: nil)
        let stamped = SizeScanCache.Entry(size: 2048, name: "a.mp4", modifiedAt: now)

        XCTAssertTrue(SizeScanCache.isFresh(entry: legacyValid, assetModifiedAt: now))
        XCTAssertFalse(SizeScanCache.isFresh(entry: legacyEmpty, assetModifiedAt: now))
        XCTAssertTrue(SizeScanCache.isFresh(entry: stamped, assetModifiedAt: now + 0.1))
        XCTAssertFalse(SizeScanCache.isFresh(entry: stamped, assetModifiedAt: now + 5.0))
        XCTAssertTrue(SizeScanCache.isFresh(entry: stamped, assetModifiedAt: nil))
    }

    func testSizeScanCacheMergeAndInvalidate() {
        let idKeep = "test-keep-\(UUID().uuidString)"
        let idRemoved = "test-removed-\(UUID().uuidString)"
        let idChanged = "test-changed-\(UUID().uuidString)"
        defer {
            SizeScanCache.invalidate(removedIDs: [idKeep, idRemoved, idChanged], changedIDs: [])
        }

        let now = Date().timeIntervalSince1970
        SizeScanCache.mergeAndSave(entries: [
            idKeep: SizeScanCache.Entry(size: 111, name: "keep.jpg", modifiedAt: now),
            idRemoved: SizeScanCache.Entry(size: 222, name: "rm.jpg", modifiedAt: now),
            idChanged: SizeScanCache.Entry(size: 333, name: "chg.mp4", modifiedAt: now)
        ])

        SizeScanCache.invalidate(removedIDs: [idRemoved], changedIDs: [idChanged])
        let after = SizeScanCache.load().entries
        XCTAssertEqual(after[idKeep]?.size, 111)
        XCTAssertNil(after[idRemoved])
        XCTAssertNil(after[idChanged])
    }

    // MARK: 格式化

    func testFmtDurationAndPercent() {
        XCTAssertEqual(Fmt.duration(83), "1:23")
        XCTAssertEqual(Fmt.duration(3600), "1:00:00")
        XCTAssertEqual(Fmt.duration(-5), "0:00")
        XCTAssertEqual(Fmt.durationShort(-5), "")
        XCTAssertEqual(Fmt.percent(0.75), "75%")
    }

    // MARK: 并发工具（AtomicOnce / CancelFlag / ProgressThrottle）

    func testAtomicOnceMarksExactlyOnce() {
        let once = AtomicOnce()
        XCTAssertTrue(once.tryMark())
        XCTAssertFalse(once.tryMark())
    }

    func testCancelFlagInvokesHandlersImmediatelyAndOnce() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add(_ n: Int) {
                lock.lock()
                value += n
                lock.unlock()
            }
            var current: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let flag = CancelFlag()
        let counter = Counter()
        flag.onCancel { counter.add(1) }
        XCTAssertEqual(counter.current, 0)
        XCTAssertFalse(flag.isCanceled)

        flag.cancel()
        XCTAssertTrue(flag.isCanceled)
        XCTAssertEqual(counter.current, 1)

        // 重复 cancel 不应重复触发
        flag.cancel()
        XCTAssertEqual(counter.current, 1)

        // 已取消后再注册应立即触发
        flag.onCancel { counter.add(10) }
        XCTAssertEqual(counter.current, 11)
    }

    func testProgressThrottleFiltersBurstAndAllowsCompletion() {
        let throttle = ProgressThrottle(minInterval: 10.0, minDelta: 0.1)
        XCTAssertTrue(throttle.shouldEmit(0.0))
        XCTAssertFalse(throttle.shouldEmit(0.02))
        XCTAssertTrue(throttle.shouldEmit(0.15))
        XCTAssertFalse(throttle.shouldEmit(0.16))
        XCTAssertTrue(throttle.shouldEmit(1.0))
    }

    // MARK: 单遍统计聚合 RecordStats

    func testRecordStatsSinglePassAggregation() {
        let opts = CompressionOptions(tier: .medium, cap: .f1080, format: .hevc)
        let r1 = CompressionRecord(assetLocalID: "a1", filename: "1.mov", kind: .video, inputBytes: 1000, options: opts)
        r1.statusRaw = JobStatus.done.rawValue
        r1.outputBytes = 400
        r1.outputAssetLocalID = "out1"

        let r2 = CompressionRecord(assetLocalID: "a2", filename: "2.jpg", kind: .photo, inputBytes: 500, options: opts)
        r2.statusRaw = JobStatus.done.rawValue
        r2.outputBytes = 300
        r2.outputAssetLocalID = "out2"
        r2.replacedOriginal = true

        let r3 = CompressionRecord(assetLocalID: "a3", filename: "3.mov", kind: .video, inputBytes: 800, options: opts)
        r3.statusRaw = JobStatus.pending.rawValue

        let r4 = CompressionRecord(assetLocalID: "a4", filename: "4.mov", kind: .video, inputBytes: 900, options: opts)
        r4.statusRaw = JobStatus.skipped.rawValue

        let stats = RecordStats(records: [r1, r2, r3, r4])
        XCTAssertEqual(stats.doneCount, 2)
        XCTAssertEqual(stats.totalFreed, 800)
        XCTAssertEqual(stats.totalInput, 1500)
        XCTAssertEqual(stats.pendingRecords.count, 1)
        XCTAssertEqual(stats.pendingDeleteRecords.count, 1)
        XCTAssertEqual(stats.pendingDeleteBytes, 600)
    }

    // MARK: 10-bit HDR 与灵动岛状态模型

    func testHDRTransferAVMappingAndRecordPersistence() {
        XCTAssertEqual(VideoCompressor.HDRTransfer.hlg.avTransferFunction, AVVideoTransferFunction_ITU_R_2100_HLG)
        XCTAssertEqual(VideoCompressor.HDRTransfer.pq.avTransferFunction, AVVideoTransferFunction_SMPTE_ST_2084_PQ)

        let opts = CompressionOptions(tier: .high, cap: .uhd, format: .hevc, preserveHDR: false)
        let rec = CompressionRecord(assetLocalID: "hdr1", filename: "hdr.mov", kind: .video, inputBytes: 50_000_000, options: opts)
        XCTAssertFalse(rec.options.preserveHDR)
    }

    func testLiveActivityContentStateCodable() throws {
        let state = CompressionActivityAttributes.ContentState(
            progress: 0.65,
            completedCount: 3,
            totalCount: 5,
            freedBytes: 120_000_000,
            currentFilename: "IMG_001.MOV",
            isFinished: false
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(CompressionActivityAttributes.ContentState.self, from: data)
        XCTAssertEqual(decoded, state)
    }
}
