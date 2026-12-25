import XCTest
import AVFoundation
import CoreMedia
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import CompressDuck

/// 压缩不变量（Compression Invariants）
///
/// 这些是"压缩鸭"对用户的硬承诺，任何改动压缩管线的提交都必须让它们继续成立：
/// 1. 压不小就不动它：产物不比原片小就保持原样，且不计入"腾出的空间"
/// 2. 目标码率不得高于源码率——否则产物必然比原片大，用户看到的是"有空间却压不了"
/// 3. 只降不升：分辨率与帧率都不得把素材放大
/// 4. 音轨要么原样搬运（AAC/ALAC/PCM），要么重编码，绝不静默丢轨
/// 5. 动图能压小时必须真的压小；压不小时保留原尺寸，绝不输出更大的文件
/// 6. 音频码率估不到就按未知处理，不能猜——猜小了会把音频挤进视频预算
/// 7. 多帧动图不得被拆坏：帧数、每帧画布尺寸都要保住
final class CompressionInvariantsTests: XCTestCase {

    // MARK: INV-1 压不小就不动它（阈值唯一 + 不计入腾出空间）

    func testSkipFloorIsTheSingleThreshold() {
        XCTAssertEqual(CompressionOptions.skipFloorRatio, 0.99, accuracy: 0.0001)
        XCTAssertEqual(CompressionOptions.skipFloor(inputBytes: 1_000), 990)
        XCTAssertEqual(CompressionOptions.skipFloor(inputBytes: 0), 0)
        // 比门槛小才算真的压小了
        XCTAssertLessThan(989, CompressionOptions.skipFloor(inputBytes: 1_000))
        // 正好卡在门槛：判为"没压小"，保持原样
        XCTAssertGreaterThanOrEqual(990, CompressionOptions.skipFloor(inputBytes: 1_000))
    }

    func testUnchangedOrFailedFilesDoNotCountAsFreed() {
        let opts = CompressionOptions(tier: .medium, cap: .original, format: .hevc)

        // 跳过的文件（没压小、保持原样）不能算成"腾出了整个文件"
        let skipped = CompressionRecord(assetLocalID: "a", filename: "a.mov", kind: .video, inputBytes: 1_000, options: opts)
        skipped.statusRaw = JobStatus.skipped.rawValue
        skipped.outputBytes = 1_000
        XCTAssertEqual(skipped.savedBytes, 0)
        XCTAssertNil(skipped.savingsPercent)

        // 失败的任务同理
        let failed = CompressionRecord(assetLocalID: "b", filename: "b.mov", kind: .video, inputBytes: 1_000, options: opts)
        failed.statusRaw = JobStatus.failed.rawValue
        failed.outputBytes = 500
        XCTAssertEqual(failed.savedBytes, 0)
        XCTAssertNil(failed.savingsPercent)

        // 真正压成的才计入
        let done = CompressionRecord(assetLocalID: "c", filename: "c.mov", kind: .video, inputBytes: 1_000, options: opts)
        done.statusRaw = JobStatus.done.rawValue
        done.outputBytes = 400
        XCTAssertEqual(done.savedBytes, 600)
        XCTAssertEqual(done.savingsPercent ?? 0, 0.6, accuracy: 0.0001)
    }

    // MARK: INV-2 目标码率不得高于源码率

    func testTargetBitrateStaysUnderSourceWhenContainerRateMissing() {
        // 容器没写码率时（轨道码率为 0），源码率基准退化为文件视频码率
        // （文件总码率扣掉音频轨码率）。目标码率必须落在这个基准之下，
        // 否则产物必然比原片大。
        let totalFileRate: Double = 1_200_000
        let audioRate: Double = 128_000
        let videoRate = VideoCompressor.effectiveSourceBitrate(
            trackRate: 0,
            totalFileRate: totalFileRate,
            audioRate: audioRate
        )
        XCTAssertEqual(videoRate, 1_072_000)

        let opts = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let bitrate = opts.videoBitrate(
            durationSeconds: 20,
            outputWidth: 1920,
            outputHeight: 1080,
            sourceBitrate: videoRate,
            sourceFps: 30
        )
        XCTAssertLessThan(Double(bitrate), videoRate, "目标码率高于源码率 → 产物会比原片大")
    }

    func testTargetBitrateNeverExceedsSourceBitrateInAnyTier() {
        let source: Double = 8_000_000
        for tier in QualityTier.allCases {
            for format in OutputFormat.allCases {
                let opts = CompressionOptions(tier: tier, cap: .original, format: format)
                let bitrate = opts.videoBitrate(
                    durationSeconds: 60,
                    outputWidth: 1920,
                    outputHeight: 1080,
                    sourceBitrate: source,
                    sourceFps: 30
                )
                XCTAssertLessThan(
                    Double(bitrate), source,
                    "\(tier.rawValue)/\(format.rawValue) 的目标码率不低于源码率"
                )
            }
        }
    }

    /// INV-2 的低码率区间：常规下限（150k/120k）不得把目标码率顶到源码率之上。
    ///
    /// 这是"有空间却压不了"的一个成因：低动态录屏/监控片段源码率可能只有
    /// 50~200kbps，若下限硬钳到 150k，首遍产物比原片大；兜底重压的 120k
    /// 下限同样高于源，两遍都白跑，最终判 skip。
    func testTargetBitrateStaysUnderSourceForLowBitrateSources() {
        for source in [50_000.0, 100_000.0, 200_000.0] {
            for tier in QualityTier.allCases {
                for format in OutputFormat.allCases {
                    let opts = CompressionOptions(tier: tier, cap: .original, format: format)
                    let bitrate = opts.videoBitrate(
                        durationSeconds: 20,
                        outputWidth: 1920,
                        outputHeight: 1080,
                        sourceBitrate: source,
                        sourceFps: 30
                    )
                    XCTAssertLessThan(
                        Double(bitrate), source,
                        "源 \(Int(source))bps / \(tier.rawValue)/\(format.rawValue)：目标 \(bitrate) 被下限顶到源码率之上"
                    )
                }
            }
        }
    }

    /// 首遍与兜底重压共用同一套钳位：两者的下限都不得高过源码率。
    func testBitrateFloorNeverExceedsSourceInBothPasses() {
        let source = 100_000.0
        // 首遍下限 150k、兜底下限 120k，都必须让位给源码率
        let firstPass = VideoCompressor.clampedVideoBitrate(
            source * 0.5, sourceVideoBitrate: source, floor: 150_000
        )
        let retryPass = VideoCompressor.clampedVideoBitrate(
            source * 0.85, sourceVideoBitrate: source, floor: 120_000
        )
        XCTAssertLessThan(Double(firstPass), source, "首遍下限顶高了目标码率")
        XCTAssertLessThan(Double(retryPass), source, "兜底下限顶高了目标码率")

        // 源码率未知时保留常规下限（不能凭空压低正常素材的画质）
        XCTAssertEqual(
            VideoCompressor.clampedVideoBitrate(1_000, sourceVideoBitrate: nil, floor: 150_000),
            150_000
        )
        // 高码率源不受影响：下限仍是常规值，目标由 desired 决定
        XCTAssertEqual(
            VideoCompressor.clampedVideoBitrate(4_000_000, sourceVideoBitrate: 8_000_000, floor: 150_000),
            4_000_000
        )
        // 上限仍然生效
        XCTAssertEqual(
            VideoCompressor.clampedVideoBitrate(1e12, sourceVideoBitrate: nil),
            120_000_000
        )
    }

    // MARK: INV-3 只降不升

    func testTargetDimensionsNeverUpscales() {
        // 源比上限还小：不得放大
        let small = VideoCompressor.targetDimensions(
            naturalSize: CGSize(width: 640, height: 480),
            transform: .identity,
            maxShortSide: 1080
        )
        XCTAssertEqual(small.width, 640)
        XCTAssertEqual(small.height, 480)

        // 上限为 nil：保持原始
        let keep = VideoCompressor.targetDimensions(
            naturalSize: CGSize(width: 3840, height: 2160),
            transform: .identity,
            maxShortSide: nil
        )
        XCTAssertEqual(keep.width, 3840)
        XCTAssertEqual(keep.height, 2160)
    }

    func testExpectedFrameRateNeverExceedsSource() {
        // 上限与源帧率取小：不得把视频变快
        XCTAssertEqual(VideoCompressor.expectedFrameRate(fpsCap: 30, sourceFps: 60), 30)
        XCTAssertEqual(VideoCompressor.expectedFrameRate(fpsCap: 24, sourceFps: 30), 24)
        // 源帧率本身更低时，上限不得把它拉高
        XCTAssertEqual(VideoCompressor.expectedFrameRate(fpsCap: 30, sourceFps: 24), 24)
        // 没有上限：沿用源帧率
        XCTAssertEqual(VideoCompressor.expectedFrameRate(fpsCap: nil, sourceFps: 59.94), 60)
        // 源帧率未知
        XCTAssertNil(VideoCompressor.expectedFrameRate(fpsCap: nil, sourceFps: 0))
        XCTAssertEqual(VideoCompressor.expectedFrameRate(fpsCap: 30, sourceFps: 0), 30)
    }

    // MARK: INV-4 音轨：要么原样搬运，要么重编码

    func testAudioPassthroughOnlyForSafeSubtypes() {
        // 可以原样搬进 .mov 的格式
        XCTAssertTrue(VideoCompressor.isAudioPassthroughSafe(kAudioFormatMPEG4AAC))
        XCTAssertTrue(VideoCompressor.isAudioPassthroughSafe(kAudioFormatAppleLossless))
        XCTAssertTrue(VideoCompressor.isAudioPassthroughSafe(kAudioFormatLinearPCM))

        // 其余格式绝不能被当成"可原样搬运"——否则会静默丢轨
        let opus: FourCharCode = 0x4F707573  // 'Opus'
        XCTAssertFalse(VideoCompressor.isAudioPassthroughSafe(opus))
        let amr: FourCharCode = 0x616D7220    // 'amr '
        XCTAssertFalse(VideoCompressor.isAudioPassthroughSafe(amr))
    }

    // MARK: INV-5 动图也要能压下去

    func testScaledFrameActuallyShrinksToMaxDim() throws {
        let size = 480
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let image = try XCTUnwrap(ctx.makeImage())

        // 缩到 384：最长边必须真的变成 384
        let scaled = try XCTUnwrap(PhotoCompressor.scaledFrame(image, maxDim: 384))
        XCTAssertEqual(max(scaled.width, scaled.height), 384)

        // 目标不小于原图时原样返回（不放大）
        let keep = try XCTUnwrap(PhotoCompressor.scaledFrame(image, maxDim: 960))
        XCTAssertEqual(keep.width, size)
        XCTAssertEqual(keep.height, size)
    }

    func testAnimatedGifShrinksAndGetsSmaller() throws {
        // 素材必须是"缩尺寸确实能压小"的那种：大块纯色 + 小调色板。
        // 高熵噪点/多色渐变不适用（见 INV-5b），先验证前提成立，
        // 免得素材漂移后本用例静默退化成空断言。
        let gifData = try Self.makeColorBlockGif(size: 480)
        let original = gifData as Data
        let shrunk = try PhotoCompressor.compressAnimatedGif(data: original, maxDim: 384)
        XCTAssertLessThan(shrunk.count, original.count, "素材前提不成立：缩小后并没有更小")

        let options = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let out = try PhotoCompressor.compress(data: original, options: options)

        XCTAssertTrue(PhotoCompressor.isGif(data: out), "产物必须是 GIF")
        let frame = try XCTUnwrap(
            CGImageSourceCreateWithData(out as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        )
        XCTAssertLessThanOrEqual(max(frame.width, frame.height), 384, "降尺寸兜底没生效")
        XCTAssertLessThan(out.count, original.count, "动图压不动：产物不比原文件小")
    }

    /// INV-5b 缩小尺寸不等于字节更小：高熵噪点缩到 80% 后，插值引入新颜色、
    /// 破坏 GIF 的 LZW 行程压缩，重编码反而更大（CI 实测 480px 64989 → 384px 69607）。
    /// 这种情况必须保留原尺寸产物，不能为了"看起来压了"输出一个更大的文件。
    func testGifShrinkIsRejectedWhenItWouldGrow() throws {
        let noise = try Self.makeNoiseGif(size: 480)
        let original = noise as Data
        // 先确认这份素材确实是"缩小反而更大"，否则本用例就没在测拒绝分支
        let shrunk = try PhotoCompressor.compressAnimatedGif(data: original, maxDim: 384)
        XCTAssertGreaterThan(shrunk.count, original.count, "素材前提不成立：缩小后并没有更大")

        let options = CompressionOptions(tier: .medium, cap: .original, format: .hevc)
        let out = try PhotoCompressor.compress(data: original, options: options)
        XCTAssertTrue(PhotoCompressor.isGif(data: out), "产物必须是 GIF")
        XCTAssertLessThanOrEqual(out.count, original.count, "缩小后更大就不该采用")
        // 钉住"确实试过缩小、并且拒绝了它"：产物必须仍是原尺寸，
        // 而不是只断言"没变大"（那样删掉整个兜底循环也能通过）
        let outFrame = try XCTUnwrap(
            CGImageSourceCreateWithData(out as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        )
        XCTAssertEqual(max(outFrame.width, outFrame.height), 480, "更大的缩小候选被采用了")
    }

    // MARK: INV-6 音频预算：估不到时不能猜

    /// estimateAudioBitrate 只用可测来源（轨道 estimatedDataRate、未压缩 PCM 的 ASBD）。
    /// 取不到就返回 0（"未知"），绝不猜一个数——ALAC 无损常有 700~1100 kbps，
    /// 按常见 AAC 的 128 kbps 猜会把音频挤进视频预算，兜底重压依旧压不小。
    ///
    /// 这里覆盖"完全取不到音轨"这条路径。压缩格式（AAC/ALAC）在
    /// estimatedDataRate 为 0 时也走同一出口（PCM-only 的 ASBD 分支跳过它们），
    /// 但那需要真实媒体素材，单测里造不出来，留待真机验证。
    func testAudioBitrateIsZeroWhenNoTrackAvailable() async {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "invariants_no_audio_\(UUID().uuidString).mov")
        let asset = AVAsset(url: url)  // 文件不存在 → 取不到任何音轨
        let rate = await VideoCompressor.estimateAudioBitrate(asset: asset)
        XCTAssertEqual(rate, 0, "取不到音轨时必须按未知处理，不能猜")
    }

    // MARK: INV-7 多帧动图：帧数、画布尺寸、帧延迟都不得丢

    /// 多帧 GIF 逐帧重编码后：帧数不变、每帧尺寸一致（都等于画布）、
    /// 字节更小。这条钉住"自己用 CGContext 缩放"不会把动图拆坏。
    /// 用 480px 而非 240px：gifShrinkMaxDim 有 240 下限，240px 素材正好卡在
    /// 临界点上，兜底会因"再降一档不小于当前"而放弃，测不到想测的路径。
    func testMultiFrameGifKeepsFrameCountAndCanvasSize() throws {
        let original = try Self.makeMultiFrameGif(size: 480, frames: 4)
        let srcCount = CGImageSourceCreateWithData(original as CFData, nil)
            .map { CGImageSourceGetCount($0) } ?? -1
        XCTAssertEqual(srcCount, 4, "素材应有 4 帧")

        let out = try PhotoCompressor.compressAnimatedGif(data: original, maxDim: 384)
        let outSrc = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(outSrc), 4, "帧数丢了")
        for i in 0..<CGImageSourceGetCount(outSrc) {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(outSrc, i, nil), "第 \(i) 帧解不出来")
            XCTAssertEqual(frame.width, 384, "第 \(i) 帧宽不是画布宽")
            XCTAssertEqual(frame.height, 384, "第 \(i) 帧高不是画布高")
        }
        XCTAssertLessThan(out.count, original.count, "多帧动图也该压得小")
    }

    /// 验证一个此前未证实的前提：ImageIO 解码 GIF 时是否已把帧合成到全画布。
    /// 若返回的是局部更新矩形（帧差分未合成），自己缩放就会错位/缩过头。
    /// 素材为多帧整幅重绘型；逐帧断言解码尺寸等于首帧（画布）尺寸。
    /// 边界：尚未用 ffmpeg 局部更新型素材直接验证，那条留作后续。
    func testImageIODecodesGifFramesAtFullCanvasSize() throws {
        let original = try Self.makeMultiFrameGif(size: 480, frames: 3)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(src), 3)
        // 画布尺寸从首帧取：GIF 的顶层属性字典里 PixelWidth/PixelHeight 并不总有值
        let firstFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let canvasW = firstFrame.width
        let canvasH = firstFrame.height
        XCTAssertEqual(canvasW, 480)
        XCTAssertEqual(canvasH, 480)
        for i in 0..<CGImageSourceGetCount(src) {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, i, nil))
            XCTAssertEqual(frame.width, canvasW, "第 \(i) 帧不是全画布宽——ImageIO 返回了局部矩形")
            XCTAssertEqual(frame.height, canvasH, "第 \(i) 帧不是全画布高——ImageIO 返回了局部矩形")
        }
    }

    // MARK: 目标体积模式的估计

    func testTargetSizeEstimateIsCappedByInput() {
        let items: [PickedItem] = [
            PickedItem(id: "v", kind: .video, size: 10_000_000, filename: "v.mov", asset: nil, fileURL: nil, duration: 30)
        ]
        var opts = CompressionOptions(tier: .medium, cap: .original, format: .hevc)

        // 目标比原片小：以目标为准
        opts.targetVideoBytes = 5 * 1024 * 1024
        XCTAssertEqual(CompressionOptions.estimate(items: items, options: opts), 5 * 1024 * 1024)

        // 目标比原片大：按原片封顶（不会预估出比原片还大的产物）
        opts.targetVideoBytes = 25 * 1024 * 1024
        XCTAssertEqual(CompressionOptions.estimate(items: items, options: opts), 10_000_000)
    }

    func testQualityModeEstimateNeverExceedsInput() {
        let items: [PickedItem] = [
            PickedItem(id: "v", kind: .video, size: 10_000_000, filename: "v.mov", asset: nil, fileURL: nil, duration: 30)
        ]
        for tier in QualityTier.allCases {
            let est = CompressionOptions.estimate(
                items: items,
                options: CompressionOptions(tier: tier, cap: .original, format: .hevc)
            )
            XCTAssertLessThanOrEqual(est, 10_000_000, "\(tier.rawValue) 档预估出了比原片还大的体积")
        }
    }

    // MARK: 工具

    /// 造一张"缩尺寸确实能压小"的 GIF：6 色固定调色板 + 12x12 大色块。
    /// 色数远低于 GIF 的 256 色上限，可无损索引化；缩小时色块边界减少，
    /// LZW 行程压缩效率提升，产物真的更小。
    ///
    /// 不能用高熵噪点或 hue 渐变（几十种连续色值）——那两类缩放插值会引入新颜色、
    /// 破坏行程压缩，重编码反而更大（CI 实测噪点 64989→69607、多色渐变 7755→7755）。
    /// 那种素材上"保留原尺寸"才是正确行为，见 INV-5b。
    private static func makeColorBlockGif(size: Int) throws -> NSMutableData {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // 大块纯色 + 固定的小调色板（6 色，12x12 网格）：色块边界在缩小时减少，
        // LZW 行程压缩效率提升，产物真的更小。
        // 不能用 hue 渐变生成几十种颜色——那和高熵噪点一样，缩小后插值引入
        // 新颜色、破坏行程压缩，重编码反而更大（本用例曾因此红过：7755 → 7755）。
        let palette: [(CGFloat, CGFloat, CGFloat)] = [
            (0.85, 0.20, 0.20), (0.20, 0.55, 0.85), (0.95, 0.75, 0.15),
            (0.25, 0.70, 0.35), (0.55, 0.30, 0.70), (0.10, 0.10, 0.10)
        ]
        let grid = 12
        let cell = size / grid
        var idx = 0
        for row in 0..<grid {
            for col in 0..<grid {
                let c = palette[idx % palette.count]
                ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
                ctx.fill(CGRect(x: col * cell, y: row * cell, width: cell, height: cell))
                idx += 1
            }
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let gifData = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return gifData
    }

    /// 造一张多帧 GIF：每帧整幅重绘、内容不同（色块位置随帧移动）
    private static func makeMultiFrameGif(size: Int, frames: Int) throws -> Data {
        let palette: [(CGFloat, CGFloat, CGFloat)] = [
            (0.85, 0.20, 0.20), (0.20, 0.55, 0.85), (0.95, 0.75, 0.15),
            (0.25, 0.70, 0.35), (0.55, 0.30, 0.70), (0.10, 0.10, 0.10)
        ]
        let gifData = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, frames, nil)
        )
        let grid = 12
        let cell = size / grid
        for f in 0..<frames {
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            var idx = f
            for row in 0..<grid {
                for col in 0..<grid {
                    let c = palette[idx % palette.count]
                    ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
                    ctx.fill(CGRect(x: col * cell, y: row * cell, width: cell, height: cell))
                    idx += 1
                }
            }
            let image = try XCTUnwrap(ctx.makeImage())
            let props: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]
            ]
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return gifData as Data
    }

    /// 造一张高熵噪点 GIF：与 makeColorBlockGif 相对，用于验证"缩小被正确拒绝"
    private static func makeNoiseGif(size: Int) throws -> NSMutableData {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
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
        let image = try XCTUnwrap(ctx.makeImage())
        let gifData = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return gifData
    }
}
