import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 照片压缩：ImageIO 重编码（HEIC 优先），保留 EXIF/GPS 等元数据
enum PhotoCompressor {
    static func compress(data: Data, options: CompressionOptions) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw CompressionError.noData
        }
        if let srcType = CGImageSourceGetType(src) as String?, srcType == UTType.gif.identifier {
            return try compressAnimatedGif(data: data, options: options)
        }

        let targetUTI: CFString
        if options.format == .hevc, CGImageDestinationCreateWithData(NSMutableData(), UTType.heic.identifier as CFString, 1, nil) != nil {
            targetUTI = UTType.heic.identifier as CFString
        } else {
            targetUTI = UTType.jpeg.identifier as CFString
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, targetUTI, 1, nil) else {
            throw CompressionError.encodeFailed
        }

        if options.cap == .original {
            // 不改分辨率：走 AddImageFromSource，EXIF/色彩/HDR 信息原样保留
            let opts: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: effectiveQuality(options)
            ]
            CGImageDestinationAddImageFromSource(dest, src, 0, opts as CFDictionary)
        } else {
            // 需要缩放：先解码出缩放后的位图，再带上原属性写出
            let maxDim = options.cap.photoMaxDim ?? 1920
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDim,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let bitmap = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
                throw CompressionError.encodeFailed
            }
            var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
            // 缩放路径同样尊重用户滑杆细调（此前误用档位默认值，细调被静默忽略）
            props[kCGImageDestinationLossyCompressionQuality] = effectiveQuality(options)
            // 缩略图已应用 EXIF 方向（transform: true），原方向标签会导致二次旋转——重置为 1(UP)
            props[kCGImagePropertyOrientation] = 1
            CGImageDestinationAddImage(dest, bitmap, props as CFDictionary)
        }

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
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let maxDim = options.cap.photoMaxDim {
            thumbOpts[kCGImageSourceThumbnailMaxPixelSize] = maxDim
        }

        var addedFrames = 0
        for index in 0..<frameCount {
            let frame: CGImage?
            if options.cap.photoMaxDim != nil {
                frame = CGImageSourceCreateThumbnailAtIndex(src, index, thumbOpts as CFDictionary)
            } else {
                frame = CGImageSourceCreateImageAtIndex(src, index, nil)
            }
            guard let frame else { continue }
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
        guard addedFrames > 0, CGImageDestinationFinalize(dest), out.length > 0 else {
            throw CompressionError.encodeFailed
        }
        return out as Data
    }
}
