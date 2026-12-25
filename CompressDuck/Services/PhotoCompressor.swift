import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 照片压缩：ImageIO 重编码（HEIC 优先），单次解码复用（避免二次降质重试重复解码）、保留 EXIF/GPS 并修正 TIFF 方向标签
enum PhotoCompressor {
    /// 缓存设备 HEIC 编码能力，避免每张图重复创建临时 CGImageDestination 探测
    private static let supportsHEIC: Bool = {
        CGImageDestinationCreateWithData(NSMutableData(), UTType.heic.identifier as CFString, 1, nil) != nil
    }()

    private struct DecodedBitmap {
        let image: CGImage
        let properties: [CFString: Any]
    }

    static func compress(data: Data, options: CompressionOptions) throws -> Data {
        try autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw CompressionError.noData
            }
            let srcType = CGImageSourceGetType(src) as String?
            if srcType == UTType.gif.identifier {
                return try compressGif(data: data, options: options)
            }

            let targetUTI: CFString = (options.format == .hevc && supportsHEIC)
                ? (UTType.heic.identifier as CFString)
                : (UTType.jpeg.identifier as CFString)

            let baseQuality = effectiveQuality(options)
            let floor = Int64(Double(data.count) * 0.99)
            let maxDim = options.cap.photoMaxDim
            let isSameFormat = (srcType != nil && srcType == (targetUTI as String))

            var best: Data?
            var firstError: Error?

            // 1. 不同格式且保持原始分辨率时，先尝试 AddImageFromSource 保留 HDR/辅助数据
            if maxDim == nil && !isSameFormat {
                do {
                    best = try encodeFromSource(src: src, targetUTI: targetUTI, quality: baseQuality)
                } catch {
                    firstError = error
                }
            }

            // 2. 同格式重编、缩放模式、AddImageFromSource 失败或未能压小时，单次解码并在后续重试中复用 CGImage
            var decodedCache: DecodedBitmap?
            if best == nil || (data.count > 0 && Int64(best?.count ?? 0) >= floor) {
                do {
                    let decoded = try decodeBitmap(src: src, maxDim: maxDim)
                    decodedCache = decoded
                    let encoded = try encodeBitmap(decoded, targetUTI: targetUTI, quality: baseQuality)
                    if best == nil || encoded.count < (best?.count ?? Int.max) {
                        best = encoded
                    }
                } catch {
                    if firstError == nil { firstError = error }
                }
            }

            // 3. 若用户未手动锁死质量滑杆且仍未低于 99%，直接复用已解码的 CGImage 降质重编一次（零重复解码）
            if options.photoQualityOverride == nil,
               data.count > 0,
               (best == nil || Int64(best?.count ?? 0) >= floor) {
                let stepped = max(0.38, baseQuality - 0.15)
                if stepped < baseQuality - 0.01 {
                    let bitmapToUse = decodedCache ?? (try? decodeBitmap(src: src, maxDim: maxDim))
                    if let bitmapToUse,
                       let retry = try? encodeBitmap(bitmapToUse, targetUTI: targetUTI, quality: stepped) {
                        if best == nil || retry.count < (best?.count ?? Int.max) {
                            best = retry
                        }
                    }
                }
            }

            guard let result = best, !result.isEmpty else {
                throw firstError ?? CompressionError.encodeFailed
            }
            return result
        }
    }

    private static func encodeFromSource(src: CGImageSource, targetUTI: CFString, quality: Double) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, targetUTI, 1, nil) else {
            throw CompressionError.encodeFailed
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImageFromSource(dest, src, 0, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0 else {
            throw CompressionError.encodeFailed
        }
        return out as Data
    }

    private static func decodeBitmap(src: CGImageSource, maxDim: Int?) throws -> DecodedBitmap {
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let pixelW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let needsResize = maxDim.map { max(pixelW, pixelH) > $0 } ?? false

        if needsResize, let targetMax = maxDim {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
                kCGImageSourceShouldCache: false
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                // 缩略图已应用 EXIF 方向：同步重置顶层与 TIFF 方向标签并移除旧像素尺寸，避免二次旋转
                props[kCGImagePropertyOrientation] = 1
                if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    tiff[kCGImagePropertyTIFFOrientation] = 1
                    props[kCGImagePropertyTIFFDictionary] = tiff
                }
                props.removeValue(forKey: kCGImagePropertyPixelWidth)
                props.removeValue(forKey: kCGImagePropertyPixelHeight)
                return DecodedBitmap(image: thumb, properties: props)
            }
        }

        guard let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw CompressionError.encodeFailed
        }
        return DecodedBitmap(image: raw, properties: props)
    }

    private static func encodeBitmap(_ decoded: DecodedBitmap, targetUTI: CFString, quality: Double) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, targetUTI, 1, nil) else {
            throw CompressionError.encodeFailed
        }
        var props = decoded.properties
        props[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, decoded.image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0 else {
            throw CompressionError.encodeFailed
        }
        return out as Data
    }

    /// 判断数据是否为 GIF 格式
    static func isGif(data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let header = String(decoding: data.prefix(6), as: UTF8.self)
        return header == "GIF87a" || header == "GIF89a"
    }

    /// 按输出字节魔数识别真实图片扩展名，避免 HEIC 回退 JPEG 时后缀错配
    static func outputExtension(for data: Data, fallback: String) -> String {
        if isGif(data: data) { return "gif" }
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return "png"
        }
        if bytes.count >= 12,
           String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self).lowercased()
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) {
                return "heic"
            }
        }
        return fallback
    }

    /// 照片质量：档位默认 + 用户滑杆细调
    static func effectiveQuality(_ options: CompressionOptions) -> Double {
        if let q = options.photoQualityOverride, q > 0.3, q < 1.0 {
            return q
        }
        return options.tier.photoQuality
    }

    /// 动图 GIF：逐帧缩放重编码（保留每帧延迟与循环次数）
    ///
    /// GIF 编码器没有质量参数，同分辨率重编码的产物常常 ≈ 原文件，会被上层判成"已是最优"。
    /// 这里在压不小的时候主动降一档尺寸再试一次，避免动图完全压不动。
    private static func compressGif(data: Data, options: CompressionOptions) throws -> Data {
        let first = try compressAnimatedGif(data: data, maxDim: options.cap.photoMaxDim)
        let floor = Int64(Double(data.count) * 0.99)
        // 已经明显压小了就直接用
        if Int64(first.count) < floor {
            DuckLog.compress.info("GIF 诊断: 首遍 \(first.count) < floor \(floor)（原 \(data.count)），直接返回")
            return first
        }
        // 否则以首遍产物的实际尺寸为基准再降一档：首遍可能已受分辨率上限约束，
        // 拿原图尺寸算目标反而比首遍还大，白白多编一次还更费
        guard let firstFrame = gifFirstFrame(of: first) else {
            DuckLog.compress.info("GIF 诊断: 首遍 \(first.count) 原 \(data.count)，首帧解码失败，返回首遍")
            return first
        }
        let shrinkDim = gifShrinkMaxDim(pixelWidth: firstFrame.width, pixelHeight: firstFrame.height)
        DuckLog.compress.info("GIF 诊断: 首遍 \(first.count) 原 \(data.count) floor \(floor) 首帧 \(firstFrame.width)x\(firstFrame.height) 缩放上限 \(shrinkDim)")
        guard shrinkDim > 0, shrinkDim < max(firstFrame.width, firstFrame.height) else {
            DuckLog.compress.info("GIF 诊断: 缩放上限 \(shrinkDim) 不满足条件，返回首遍")
            return first
        }
        let second = try compressAnimatedGif(data: data, maxDim: shrinkDim)
        DuckLog.compress.info("GIF 诊断: 二遍 \(second.count) vs 首遍 \(first.count)")
        // 缩小版更小就用缩小版，否则保留首遍产物（绝不返回原始未压缩数据）
        return second.count < first.count ? second : first
    }

    /// GIF 缩放兜底的最长边上限：原图最长边的 80%（不低于 240）
    static func gifShrinkMaxDim(pixelWidth: Int, pixelHeight: Int) -> Int {
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return 0 }
        return max(240, Int(Double(longest) * 0.8))
    }

    /// GIF 的首帧图像：从解码结果取宽高，属性字典里的 PixelWidth/PixelHeight 并不总是有值
    private static func gifFirstFrame(of data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) > 0 else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func compressAnimatedGif(data: Data, maxDim: Int?) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw CompressionError.noData
        }
        let frameCount = CGImageSourceGetCount(src)
        guard frameCount > 0 else { throw CompressionError.encodeFailed }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw CompressionError.encodeFailed
        }

        if let srcProps = CGImageSourceCopyProperties(src, nil) as? [CFString: Any],
           let gifProps = srcProps[kCGImagePropertyGIFDictionary] as? [CFString: Any],
           let loopCount = gifProps[kCGImagePropertyGIFLoopCount] as? Int {
            let destProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFLoopCount: loopCount
                ]
            ]
            CGImageDestinationSetProperties(dest, destProps as CFDictionary)
        }

        var thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        if let maxDim {
            thumbOpts[kCGImageSourceThumbnailMaxPixelSize] = maxDim
        }

        var addedFrames = 0
        for index in 0..<frameCount {
            autoreleasepool {
                let frame: CGImage?
                if maxDim != nil {
                    frame = CGImageSourceCreateThumbnailAtIndex(src, index, thumbOpts as CFDictionary)
                } else {
                    frame = CGImageSourceCreateImageAtIndex(src, index, [kCGImageSourceShouldCache: false] as CFDictionary)
                }
                guard let frame else { return }
                var delay = 0.1
                if let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any],
                   let gifInfo = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                    if let unclamped = gifInfo[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0 {
                        delay = unclamped
                    } else if let clamped = gifInfo[kCGImagePropertyGIFDelayTime] as? Double, clamped > 0 {
                        delay = clamped
                    }
                }
                let frameProps: [CFString: Any] = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFDelayTime: delay
                    ]
                ]
                CGImageDestinationAddImage(dest, frame, frameProps as CFDictionary)
                addedFrames += 1
            }
        }
        guard addedFrames > 0, CGImageDestinationFinalize(dest), out.length > 0 else {
            throw CompressionError.encodeFailed
        }
        return out as Data
    }
}
