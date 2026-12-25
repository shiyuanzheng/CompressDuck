import XCTest
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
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

    // MARK: 源码率兜底（"有空间却压不了"的根因修复）

    func testEffectiveSourceBitrateFallsBackToFileRate() {
        // 轨道码率可用时以它为准（保持原有行为，避免文件估算误差把目标码率压得过低）
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: 7_500_000, totalFileRate: 8_000_000, audioRate: 128_000), 7_500_000)
        // estimatedDataRate 缺失（容器没写码率）时，用文件总码率扣掉音频兜底
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: 0, totalFileRate: 1_200_000, audioRate: 128_000), 1_072_000)
        // 音频估算失真时最多按总码率的一半计，避免把视频码率压得过低（过度压缩）
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: 0, totalFileRate: 1_000_000, audioRate: 900_000), 500_000)
        // 总码率也拿不到时返回 0，调用方按"无约束"处理
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: 0, totalFileRate: 0, audioRate: 0), 0)
        // 非法值按缺失处理
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: .nan, totalFileRate: 1_000_000, audioRate: 0), 1_000_000)
        XCTAssertEqual(VideoCompressor.effectiveSourceBitrate(trackRate: -1, totalFileRate: 1_000_000, audioRate: 0), 1_000_000)
    }

    func testTargetBitrateStaysBelowSourceWhenTrackRateMissing() {
        // 场景：低码率源（容器未写码率 → estimatedDataRate = 0），默认参数
        let fileBytes: Int64 = 3_000_000
        let duration = 20.0
        let totalRate = Double(fileBytes) * 8.0 / duration      // 总码率 1.2 Mbps
        let audioRate = 128_000.0
        let source = VideoCompressor.effectiveSourceBitrate(trackRate: 0, totalFileRate: totalRate, audioRate: audioRate)
        XCTAssertEqual(source, 1_072_000)

        let opts = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let bitrate = opts.videoBitrate(
            durationSeconds: duration,
            outputWidth: 1920,
            outputHeight: 1080,
            sourceBitrate: source,
            sourceFps: 30
        )
        // 目标码率必须明显低于源码率，否则编码产物会比原片大 → 被判"已是最优"
        XCTAssertLessThan(Double(bitrate), source)
        XCTAssertLessThan(Double(bitrate), source * 0.6)

        // 反证：没有文件码率兜底时退化成纯面积模型，目标码率反而高于源码率
        let areaOnly = opts.videoBitrate(
            durationSeconds: duration,
            outputWidth: 1920,
            outputHeight: 1080,
            sourceBitrate: nil,
            sourceFps: 30
        )
        XCTAssertGreaterThan(Double(areaOnly), source)
    }

    // MARK: GIF 缩放兜底

    /// 造一张高熵测试帧（GIF 同尺寸重编码压不小的那种内容）
    private func makeTestFrame(size: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            "无法创建绘图上下文"
        )
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        for _ in 0..<4000 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            ctx.setFillColor(
                red: CGFloat((seed >> 33) % 256) / 255.0,
                green: CGFloat((seed >> 41) % 256) / 255.0,
                blue: CGFloat((seed >> 49) % 256) / 255.0,
                alpha: 1
            )
            ctx.fill(CGRect(
                x: CGFloat((seed >> 17) % UInt64(size)),
                y: CGFloat((seed >> 23) % UInt64(size)),
                width: 12,
                height: 12
            ))
        }
        return try XCTUnwrap(ctx.makeImage(), "无法生成测试图像")
    }

    /// 造一张大色块 GIF（真实动图的典型内容：LZW 能压住行程）。
    /// 不用高熵噪声：实测噪声图缩到 80% 后插值产生新颜色、破坏行程压缩，
    /// 重编码反而更大（480px 64989 字节 → 384px 69607 字节），
    /// 那种素材上"缩小"本来就不该被采用。
    private func makeTestGIF(size: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            "无法创建绘图上下文"
        )
        let palette: [(CGFloat, CGFloat, CGFloat)] = [
            (0.85, 0.20, 0.20), (0.20, 0.55, 0.85), (0.95, 0.75, 0.15),
            (0.25, 0.70, 0.35), (0.55, 0.30, 0.70), (0.10, 0.10, 0.10)
        ]
        let tile = size / 12
        var idx = 0
        for row in 0..<12 {
            for col in 0..<12 {
                let c = palette[idx % palette.count]
                ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
                ctx.fill(CGRect(x: col * tile, y: row * tile, width: tile, height: tile))
                idx += 1
            }
        }
        let image = try XCTUnwrap(ctx.makeImage(), "无法生成测试图像")
        let gifData = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 1, nil),
            "无法创建 GIF 编码器"
        )
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return gifData as Data
    }

    /// 钉住根因：缩放必须自己算，不能靠 ImageIO 的缩略图 API（对 GIF 可能原样返回整帧）
    func testScaledFrameActuallyShrinks() throws {
        let frame = try makeTestFrame(size: 480)
        let scaled = try XCTUnwrap(PhotoCompressor.scaledFrame(frame, maxDim: 384), "缩放失败")
        XCTAssertEqual(max(scaled.width, scaled.height), 384)
        // 不放大：目标尺寸不小于原图时原样返回
        let unchanged = try XCTUnwrap(PhotoCompressor.scaledFrame(frame, maxDim: 480))
        XCTAssertEqual(max(unchanged.width, unchanged.height), 480)
        // 非方形按比例
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 800,
            height: 400,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let wide = try XCTUnwrap(ctx.makeImage())
        let scaledWide = try XCTUnwrap(PhotoCompressor.scaledFrame(wide, maxDim: 400))
        XCTAssertEqual(scaledWide.width, 400)
        XCTAssertEqual(scaledWide.height, 200)
    }

    func testGifShrinkMaxDim() {
        XCTAssertEqual(PhotoCompressor.gifShrinkMaxDim(pixelWidth: 800, pixelHeight: 600), 640)
        XCTAssertEqual(PhotoCompressor.gifShrinkMaxDim(pixelWidth: 100, pixelHeight: 100), 240)
        XCTAssertEqual(PhotoCompressor.gifShrinkMaxDim(pixelWidth: 0, pixelHeight: 0), 0)
    }

    func testGifCompressionProducesSmallerOutput() throws {
        let original = try makeTestGIF(size: 480)
        let options = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let out = try PhotoCompressor.compress(data: original, options: options)
        let magic = String(decoding: out.prefix(6), as: UTF8.self)
        let outFrame = CGImageSourceCreateWithData(out as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let outMaxDim = outFrame.map { max($0.width, $0.height) } ?? -1
        let detail = "原图 \(original.count) → 输出 \(out.count)，最长边 \(outMaxDim)"

        XCTAssertTrue(magic.hasPrefix("GIF"), detail)
        // 缩放兜底确实生效：输出最长边降到原图的 80%（480 → 384）
        XCTAssertEqual(outMaxDim, 384, detail)
        XCTAssertLessThan(out.count, original.count, detail)
    }

    /// 钉住"缩小未必更小"这条不变量：高熵噪声图缩到 80% 后重编码反而更大
    /// （插值引入新颜色、破坏 LZW 行程压缩）。此时必须保留原尺寸产物，
    /// 不能为了"看起来压了"而输出一个更大的文件。
    func testGifShrinkIsRejectedWhenItWouldGrow() throws {
        let noise = try makeNoiseGIF(size: 480)
        let options = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let out = try PhotoCompressor.compress(data: noise, options: options)
        XCTAssertLessThanOrEqual(out.count, noise.count, "缩小后更大就不该采用")
        XCTAssertTrue(PhotoCompressor.isGif(data: out))
    }

    /// 高熵噪声 GIF：与 makeTestGIF 的色块内容相对，用于验证"缩小被正确拒绝"
    private func makeNoiseGIF(size: Int) throws -> Data {
        let image = try makeTestFrame(size: size)
        let gifData = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 1, nil),
            "无法创建 GIF 编码器"
        )
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return gifData as Data
    }

    // MARK: 跳过原因文案

    func testSkipReasonExplainsActualRatio() {
        // 产物比原片大
        XCTAssertTrue(Fmt.skipReason(inputBytes: 1000, outputBytes: 1200).contains("还大 20%"))
        // 产物略小于原片（skip 判定覆盖 0.99~1.0 这一段，是最常见的场景）
        let marginal = Fmt.skipReason(inputBytes: 1000, outputBytes: 995)
        XCTAssertTrue(marginal.contains("小 1%"), marginal)
        XCTAssertFalse(marginal.contains("0%"), marginal)
        // 完全没变小：不能出现"0%"
        let flat = Fmt.skipReason(inputBytes: 1000, outputBytes: 1000)
        XCTAssertFalse(flat.contains("0%"), flat)
        // 尺寸缺失
        XCTAssertTrue(Fmt.skipReason(inputBytes: 0, outputBytes: 0).contains("保持原样"))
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
