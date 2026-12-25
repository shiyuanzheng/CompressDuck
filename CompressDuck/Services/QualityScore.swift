import Foundation
import CoreGraphics
import ImageIO
import UIKit

/// 画质评分（简化版）：原图与压缩件各缩到 64x64 灰度，计算归一化像素差的 PSNR。
/// PSNR > 42dB ≈ 视觉无损 → 95+ 分；28dB ≈ 明显可见 → 70 分左右。
enum QualityScore {
    private static let sharedThumbOpts: CFDictionary = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 64,
        kCGImageSourceShouldCache: false
    ] as CFDictionary

    private static let graySpace = CGColorSpaceCreateDeviceGray()

    static func score(original: Data, compressed: Data) -> Int? {
        autoreleasepool { () -> Int? in
            guard let srcA = CGImageSourceCreateWithData(original as CFData, nil),
                  let cgA = CGImageSourceCreateThumbnailAtIndex(srcA, 0, sharedThumbOpts) else { return nil }
            guard let srcB = CGImageSourceCreateWithData(compressed as CFData, nil),
                  let cgB = CGImageSourceCreateThumbnailAtIndex(srcB, 0, sharedThumbOpts) else { return nil }
            guard let grayA = grayscale(cgA), let grayB = grayscale(cgB) else { return nil }
            let psnr = computePSNR(grayA, grayB)
            let normalized = (psnr - 26.0) / 24.0
            let mapped = Int(normalized * 34.0 + 65.0)
            return max(50, min(99, mapped))
        }
    }

    private static func grayscale(_ cg: CGImage) -> [UInt8]? {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side)
        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels
    }

    private static func computePSNR(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var sumSq: Int64 = 0
        for i in 0..<a.count {
            let d = Int64(a[i]) - Int64(b[i])
            sumSq &+= d * d
        }
        guard sumSq > 0 else { return 60 }
        let mse = Double(sumSq) / Double(a.count)
        return 10.0 * log10((255.0 * 255.0) / mse)
    }
}
