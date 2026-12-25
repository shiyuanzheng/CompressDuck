import Foundation

// MARK: - 基础枚举

enum MediaKind: String, Codable {
    case video
    case photo
}

enum JobStatus: String {
    case pending
    case running
    case done
    case skipped
    case failed
    case canceled   // 用户主动取消：不参与断点续压，历史页可手动"重新压缩"
}

// MARK: - 压缩档位（参考 VideoDuck 的 High / Medium / Low，让三档"真的不一样"）

enum QualityTier: String, CaseIterable, Identifiable {
    case high
    case medium
    case low

    var id: String { rawValue }

    var title: String {
        switch self {
        case .high: return "高画质"
        case .medium: return "均衡（推荐）"
        case .low: return "极限压缩"
        }
    }

    var subtitle: String {
        switch self {
        case .high: return "画质几乎无损，文件相对较大"
        case .medium: return "画质与体积的平衡点"
        case .low: return "体积最小，画质下降较明显"
        }
    }

    /// 视频分辨率上限（nil = 保持原始）
    var maxHeight: Int? {
        switch self {
        case .high: return nil
        case .medium: return 1080
        case .low: return 720
        }
    }

    /// 照片有损压缩质量
    var photoQuality: Double {
        switch self {
        case .high: return 0.85
        case .medium: return 0.7
        case .low: return 0.5
        }
    }
}

// MARK: - 分辨率上限

enum ResolutionCap: String, CaseIterable, Identifiable {
    case original
    case uhd
    case f1080
    case f720
    case f480

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "保持原始"
        case .uhd: return "4K"
        case .f1080: return "1080p"
        case .f720: return "720p"
        case .f480: return "480p"
        }
    }

    var maxHeight: Int? {
        switch self {
        case .original: return nil
        case .uhd: return 2160
        case .f1080: return 1080
        case .f720: return 720
        case .f480: return 480
        }
    }

    var photoMaxDim: Int? {
        switch self {
        case .original: return nil
        case .uhd: return 3840
        case .f1080: return 1920
        case .f720: return 1280
        case .f480: return 854
        }
    }
}

// MARK: - 输出格式（视频: HEVC/H.264，照片: HEIC/JPEG）

enum OutputFormat: String, CaseIterable, Identifiable {
    case hevc
    case h264

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hevc: return "高效格式（体积更小）"
        case .h264: return "通用格式（兼容性更好）"
        }
    }
}

// MARK: - 音频与帧率（走自定义管线时生效）

enum AudioOption: String, CaseIterable, Identifiable {
    case keep
    case remove

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keep: return "保留音轨"
        case .remove: return "移除音轨"
        }
    }
}

enum FpsCap: String, CaseIterable, Identifiable {
    case original
    case f30
    case f24

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "保持原始"
        case .f30: return "30 帧/秒"
        case .f24: return "24 帧/秒"
        }
    }

    var value: Int? {
        switch self {
        case .original: return nil
        case .f30: return 30
        case .f24: return 24
        }
    }
}

// MARK: - 一次压缩所用的完整选项

struct CompressionOptions {
    var tier: QualityTier
    var cap: ResolutionCap
    var format: OutputFormat
    var audio: AudioOption = .keep
    var fps: FpsCap = .original
    var targetVideoBytes: Int64? = nil
    var photoQualityOverride: Double? = nil
    var preserveHDR: Bool = true
}

extension CompressionOptions {
    /// "压不小就不动它"的判定比例：产物字节数 ≥ 原片 × 该比例即视为没压小，保持原样。
    /// 全局唯一真源——照片、视频、导出 preset 三条路径共用同一门槛，避免各自漂移。
    static let skipFloorRatio: Double = 0.99

    /// 判定"确实压小了"的字节门槛
    static func skipFloor(inputBytes: Int64) -> Int64 {
        Int64(Double(inputBytes) * skipFloorRatio)
    }

    /// 视频是否需要走自定义管线（导出会话不支持：目标体积 / 移除音轨 / 帧率上限，
    /// 以及 HEVC 的 1080p 以下档位——HEVC 导出 preset 最小只到 1920x1080）
    var needsCustomPipeline: Bool {
        let effH = VideoCompressor.effectiveMaxHeight(tier: tier, cap: cap)
        let hevcSub1080 = format == .hevc && effH < 1080
        return targetVideoBytes != nil || audio == .remove || fps != .original || hevcSub1080
    }

    /// 视频目标码率：体积优先用目标反推（totalBits / duration）；画质优先按分辨率面积与画质档位估算
    func videoBitrate(durationSeconds: Double?) -> Int64 {
        if let target = targetVideoBytes, let d = durationSeconds, d > 0 {
            let totalBitsPerSecond = (Double(target) * 8.0 * 0.98) / d
            let audioBitsPerSecond = audio == .keep ? 128_000.0 : 0.0
            let videoBps = totalBitsPerSecond - audioBitsPerSecond
            return Int64(max(200_000, min(videoBps, 120_000_000)))
        }
        let effH = Double(VideoCompressor.effectiveMaxHeight(tier: tier, cap: cap))
        let capped = effH.isFinite ? min(effH, 2160) : 2160
        let area = capped * capped * (16.0 / 9.0)
        return Int64(max(150_000, min(area * targetBpp * 30.0, 120_000_000)))
    }

    /// 结合实际输出分辨率、帧率与源视频码率计算目标码率，避免低码率源被越压越大
    func videoBitrate(
        durationSeconds: Double?,
        outputWidth: Int,
        outputHeight: Int,
        sourceBitrate: Double?,
        sourceFps: Float? = nil
    ) -> Int64 {
        if targetVideoBytes != nil, let d = durationSeconds, d > 0 {
            return videoBitrate(durationSeconds: d)
        }
        let pixels = Double(max(2, outputWidth) * max(2, outputHeight))
        let effectiveFps: Double = {
            if let capFps = fps.value {
                if let s = sourceFps, s > 0 {
                    return min(Double(capFps), Double(s))
                }
                return Double(capFps)
            }
            if let s = sourceFps, s > 0 { return Double(s) }
            return 30.0
        }()
        // 60fps 按适度增益处理，避免直接翻倍
        let fpsFactor = max(0.7, min(1.5, pow(max(10.0, effectiveFps) / 30.0, 0.55)))
        let areaBased = pixels * targetBpp * 30.0 * fpsFactor
        var desired = areaBased
        if let src = sourceBitrate, src > 0 {
            let sourceCap = src * sourceBitrateRatio
            desired = min(desired, sourceCap)
        }
        return VideoCompressor.clampedVideoBitrate(desired, sourceVideoBitrate: sourceBitrate)
    }

    /// 目标 bpp（每像素比特数）：让高/均衡/极限三档在同一分辨率下也有明确区分
    private var targetBpp: Double {
        switch (format, tier) {
        case (.hevc, .high): return 0.065
        case (.hevc, .medium): return 0.045
        case (.hevc, .low): return 0.030
        case (.h264, .high): return 0.110
        case (.h264, .medium): return 0.075
        case (.h264, .low): return 0.050
        }
    }

    /// 相对源视频码率上限比例，确保低码率源也能真正变小
    private var sourceBitrateRatio: Double {
        switch (format, tier) {
        case (.hevc, .high): return 0.72
        case (.hevc, .medium): return 0.50
        case (.hevc, .low): return 0.35
        case (.h264, .high): return 0.85
        case (.h264, .medium): return 0.65
        case (.h264, .low): return 0.45
        }
    }

    /// 粗略预估输出体积（设置页"预计可省"）
    func estimateBytes(kind: MediaKind, inputBytes: Int64, duration: Double?) -> Int64 {
        guard inputBytes > 0 else { return 0 }
        if kind == .video {
            if let target = targetVideoBytes {
                return min(target, inputBytes)
            }
            guard let d = duration, d > 0 else {
                return legacyFactorEstimate(kind: kind, inputBytes: inputBytes)
            }
            let bitrate = videoBitrate(durationSeconds: d)
            let est = Int64(Double(bitrate) / 8.0 * d)
            return min(max(1, est), inputBytes)
        }
        let quality = photoQualityOverride ?? tier.photoQuality
        let base = legacyFactorEstimate(kind: kind, inputBytes: inputBytes)
        let tierQ = tier.photoQuality
        guard tierQ > 0 else { return base }
        return Int64(Double(base) * (quality / tierQ))
    }

    private func legacyFactorEstimate(kind: MediaKind, inputBytes: Int64) -> Int64 {
        let factor: Double
        switch (kind, format, tier) {
        case (.video, .hevc, .high): factor = 0.62
        case (.video, .hevc, .medium): factor = 0.40
        case (.video, .hevc, .low): factor = 0.26
        case (.video, .h264, .high): factor = 0.78
        case (.video, .h264, .medium): factor = 0.55
        case (.video, .h264, .low): factor = 0.38
        case (.photo, .hevc, .high): factor = 0.60
        case (.photo, .hevc, .medium): factor = 0.45
        case (.photo, .hevc, .low): factor = 0.32
        case (.photo, .h264, .high): factor = 0.72
        case (.photo, .h264, .medium): factor = 0.55
        case (.photo, .h264, .low): factor = 0.40
        }
        return Int64(Double(inputBytes) * factor)
    }

    static func estimate(items: [PickedItem], options: CompressionOptions) -> Int64 {
        items.reduce(0) { $0 + options.estimateBytes(kind: $1.kind, inputBytes: $1.size, duration: $1.duration) }
    }
}

// MARK: - 错误

enum CompressionError: LocalizedError {
    case exportInitFailed
    case encodeFailed
    case noData
    case assetGone
    case unsupportedFile
    case unsupportedContainer(String)
    case sourceGone
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .exportInitFailed: return "无法初始化压缩器，该文件可能不受支持"
        case .encodeFailed: return "压缩失败，文件格式可能不受支持"
        case .noData: return "无法读取原始文件"
        case .assetGone: return "素材已不在相册中"
        case .unsupportedFile: return "暂不支持的文件类型"
        case .unsupportedContainer(let ext):
            return "暂不支持 \(ext.uppercased()) 格式视频（iOS 原生仅支持 MOV / MP4 / M4V / 3GP）"
        case .sourceGone: return "源文件已不存在"
        case .saveFailed: return "保存到相册失败"
        }
    }
}

// MARK: - 设置键

enum SettingsKeys {
    static let defaultTier = "settings.defaultTier"
    static let defaultCap = "settings.defaultCap"
    static let defaultFormat = "settings.defaultFormat"
    static let defaultAudio = "settings.defaultAudio"
    static let defaultFps = "settings.defaultFps"
    static let autoSave = "settings.autoSave"
    static let autoResume = "settings.autoResume"
    static let skipLivePhoto = "settings.skipLivePhoto"
    static let preserveHDR = "settings.preserveHDR"
}
