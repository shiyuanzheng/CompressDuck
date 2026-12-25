import Foundation
import CoreGraphics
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
    /// GIF 编码器没有质量参数，同分辨率重编码的产物常常 ≈ 原文件，会被上层判成"未改动"。
    /// 这里在压不小的时候逐档降尺寸重试，直到产物真的比原文件小，或再怎么降都压不动为止。
    private static func compressGif(data: Data, options: CompressionOptions) throws -> Data {
        var best = try compressAnimatedGif(data: data, maxDim: options.cap.photoMaxDim)
        let floor = Int64(Double(data.count) * 0.99)
        print("GIF-DIAG 原图 \(data.count) 首遍 \(best.count) floor \(floor) 提前返回? \(Int64(best.count) < floor)")
        if Int64(best.count) < floor { return best }
        // 以当前产物的实际尺寸为基准逐档降：首遍可能已受分辨率上限约束，
        // 拿原图尺寸算目标反而比首遍还大，白白多编一次还更费。
        // 最多降 3 档，避免在"怎么降都压不动"的素材上反复编码。
        for _ in 0..<3 {
            guard let frame = gifFirstFrame(of: best) else { break }
            let nextDim = gifShrinkMaxDim(pixelWidth: frame.width, pixelHeight: frame.height)
            guard nextDim > 0, nextDim < max(frame.width, frame.height) else { break }
            guard let candidate = try? compressAnimatedGif(data: data, maxDim: nextDim) else { break }
            let candFrame = gifFirstFrame(of: candidate)
            print("GIF-DIAG 档 nextDim \(nextDim) 候选 \(candidate.count) 当前最优 \(best.count) 候选尺寸 \(candFrame.map { "\($0.width)x\($0.height)" } ?? "nil")")
            if candidate.count < best.count {
                best = candidate
                if Int64(best.count) < floor { return best }
            } else {
                // 再降一档也不更小（重编码的调色板噪声可能抵消缩放收益），停止
                break
            }
        }
        return best
    }

    /// GIF 缩放兜底的最长边上限：原图最长边的 80%（不低于 240）
    static func gifShrinkMaxDim(pixelWidth: Int, pixelHeight: Int) -> Int {
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return 0 }
        return max(240, Int(Double(longest) * 0.8))
    }

    /// 把帧按最长边缩到不超过 maxDim。
    ///
    /// 自己缩放而不是用 ImageIO 的缩略图 API：后者对 GIF 不保证真的缩小，
    /// 可能原样返回整帧，"降一档尺寸"这层兜底就会静默失效（动图永远压不动）。
    /// 返回 nil 表示无法缩放，调用方应保留原帧。
    static func scaledFrame(_ image: CGImage, maxDim: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard maxDim > 0, longest > maxDim else { return image }
        let scale = Double(maxDim) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        // GIF 输出是 8 位索引色，统一转到设备 RGB 空间作画，避免调色板空间建不出上下文
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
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

        var addedFrames = 0
        for index in 0..<frameCount {
            autoreleasepool {
                guard let raw = CGImageSourceCreateImageAtIndex(
                    src, index, [kCGImageSourceShouldCache: false] as CFDictionary
                ) else { return }
                // 缩放自己算（ImageIO 的缩略图 API 对 GIF 不保证真的缩小，可能原样返回整帧）
                let frame: CGImage
                if let maxDim, let scaled = scaledFrame(raw, maxDim: maxDim) {
                    frame = scaled
                } else {
                    frame = raw
                }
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
