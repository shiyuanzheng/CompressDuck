import Foundation
import CoreGraphics
import ImageIO
import UIKit

/// 画质评分（简化版）：原图与压缩件各缩到 64x64 灰度，计算归一化像素差的 PSNR。
/// PSNR > 42dB ≈ 视觉无损 → 95+ 分；28dB ≈ 明显可见 → 70 分左右。
/// 只做粗粒度提示，不承诺客观准确。
enum QualityScore {
    static func score(original: Data, compressed: Data) -> Int? {
        return autoreleasepool { () -> Int? in
            let options = thumbOpts() as CFDictionary
            guard let srcA = CGImageSourceCreateWithData(original as CFData, nil),
                  let cgA = CGImageSourceCreateThumbnailAtIndex(srcA, 0, options) else { return nil }
            guard let srcB = CGImageSourceCreateWithData(compressed as CFData, nil),
                  let cgB = CGImageSourceCreateThumbnailAtIndex(srcB, 0, options) else { return nil }
            guard let grayA = grayscale(cgA), let grayB = grayscale(cgB) else { return nil }
            let psnr = computePSNR(grayA, grayB)
            // PSNR → 0..100 线性映射（26dB≈65 分，50dB≈99 分）
            let normalized = (psnr - 26.0) / 24.0
            let mapped = Int(normalized * 34.0 + 65.0)
            return max(50, min(99, mapped))
        }
    }

    private static func thumbOpts() -> [CFString: Any] {
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCache: false
        ]
    }

    private static func grayscale(_ cg: CGImage) -> [UInt8]? {
        // 统一绘制到固定 64x64 灰度缓冲，避免两图因宽高舍入差 1 像素导致 PSNR 计算失败
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side)
        let ctx = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
        guard let ctx else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels
    }

    private static func computePSNR(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var mse = 0.0
        for i in 0..<a.count {
            let d = Double(Int(a[i]) - Int(b[i]))
            mse += d * d
        }
        mse /= Double(a.count)
        guard mse > 0 else { return 60 }
        return 10 * log10(255 * 255 / mse)
    }
}
