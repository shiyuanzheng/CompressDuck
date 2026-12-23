import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 照片压缩：ImageIO 重编码（HEIC 优先），保留 EXIF/GPS 等元数据，兼容同格式重编与异构格式降级
enum PhotoCompressor {
    static func compress(data: Data, options: CompressionOptions) throws -> Data {
        try autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw CompressionError.noData
            }
            let srcType = CGImageSourceGetType(src) as String?
            if srcType == UTType.gif.identifier {
                return try compressAnimatedGif(data: data, options: options)
            }

            let targetUTI: CFString
            if options.format == .hevc,
               CGImageDestinationCreateWithData(NSMutableData(), UTType.heic.identifier as CFString, 1, nil) != nil {
                targetUTI = UTType.heic.identifier as CFString
            } else {
                targetUTI = UTType.jpeg.identifier as CFString
            }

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

            // 2. 同格式重编、缩放模式、AddImageFromSource 失败或未能压小时，走解码重绘确保质量系数真实生效
            if best == nil || (data.count > 0 && Int64(best?.count ?? 0) >= floor) {
                do {
                    let decoded = try encodeByDecoding(src: src, targetUTI: targetUTI, maxDim: maxDim, quality: baseQuality)
                    if best == nil || decoded.count < (best?.count ?? Int.max) {
                        best = decoded
                    }
                } catch {
                    if firstError == nil { firstError = error }
                }
            }

            // 3. 若用户未手动锁死质量滑杆且仍未低于 99%（如 iPhone HEIC 在 0.85 档位反弹），温柔降质再试一次
            if options.photoQualityOverride == nil,
               data.count > 0,
               (best == nil || Int64(best?.count ?? 0) >= floor) {
                let stepped = max(0.38, baseQuality - 0.15)
                if stepped < baseQuality - 0.01 {
                    if let retry = try? encodeByDecoding(src: src, targetUTI: targetUTI, maxDim: maxDim, quality: stepped) {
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

    private static func encodeByDecoding(
        src: CGImageSource,
        targetUTI: CFString,
        maxDim: Int?,
        quality: Double
    ) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, targetUTI, 1, nil) else {
            throw CompressionError.encodeFailed
        }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImageDestinationLossyCompressionQuality] = quality

        let bitmap: CGImage
        let pixelW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let targetMax = maxDim ?? (max(pixelW, pixelH) > 0 ? max(pixelW, pixelH) : nil)

        if let targetMax {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
                kCGImageSourceShouldCache: false
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                bitmap = thumb
                // 缩略图已应用 EXIF 方向（transform: true），重置方向标签避免二次旋转
                props[kCGImagePropertyOrientation] = 1
            } else if let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) {
                bitmap = raw
            } else {
                throw CompressionError.encodeFailed
            }
        } else if let raw = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) {
            bitmap = raw
        } else {
            throw CompressionError.encodeFailed
        }

        CGImageDestinationAddImage(dest, bitmap, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0 else {
            throw CompressionError.encodeFailed
        }
        return out as Data
    }

    /// 判断数据是否为 GIF 格式（用于临时文件后缀与格式识别）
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

    /// 动图 GIF：逐帧缩放重编码（保留每帧延迟；GIF 为调色板格式，无质量系数，
    /// 收益主要来自分辨率上限；若不改尺寸则大概率触发「已是最优」跳过）
    static func compressAnimatedGif(data: Data, options: CompressionOptions) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw CompressionError.noData
        }
        let frameCount = CGImageSourceGetCount(src)
        guard frameCount > 0 else { throw CompressionError.encodeFailed }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw CompressionError.encodeFailed
        }

        // 保留原 GIF 循环次数（如无限循环 0）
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
        if let maxDim = options.cap.photoMaxDim {
            thumbOpts[kCGImageSourceThumbnailMaxPixelSize] = maxDim
        }

        var addedFrames = 0
        for index in 0..<frameCount {
            autoreleasepool {
                let frame: CGImage?
                if options.cap.photoMaxDim != nil {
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
