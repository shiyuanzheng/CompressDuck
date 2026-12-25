import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// 视频压缩：预检单遍路由 + AVAssetExportSession / AVAssetReader-Writer 硬件编码
/// 优化：复用预检 AVAsset 与轨道元数据（消除重复加载）、保留容器元数据、帧级进度节流
enum VideoCompressor {
    struct Output {
        let url: URL
        let bytes: Int64
        var usedBitrate: Int64? = nil
        var durationSeconds: Double? = nil
    }

    static func presetName(tier: QualityTier, cap: ResolutionCap, format: OutputFormat) -> String {
        let eff = effectiveMaxHeight(tier: tier, cap: cap)
        if format == .hevc {
            if eff > 2160 { return AVAssetExportPresetHEVCHighestQuality }
            if eff >= 2160 { return AVAssetExportPresetHEVC3840x2160 }
            return AVAssetExportPresetHEVC1920x1080
        }
        if eff > 1080 { return AVAssetExportPresetHighestQuality }
        if eff >= 1080 { return AVAssetExportPreset1920x1080 }
        if eff >= 720 { return AVAssetExportPreset1280x720 }
        return AVAssetExportPreset640x480
    }

    static func effectiveMaxHeight(tier: QualityTier, cap: ResolutionCap) -> Int {
        switch (tier.maxHeight, cap.maxHeight) {
        case (nil, nil): return Int.max
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (let a?, let b?): return min(a, b)
        }
    }

    /// 按显示方向的短边计算缩放后像素尺寸（1920x1080 在 1080p 上限下保持 1920x1080）
    static func targetDimensions(
        naturalSize: CGSize,
        transform: CGAffineTransform,
        maxShortSide: Int?
    ) -> (width: Int, height: Int) {
        let rawW = abs(naturalSize.width)
        let rawH = abs(naturalSize.height)
        let safeW = (rawW.isFinite && rawW > 0) ? rawW : 2.0
        let safeH = (rawH.isFinite && rawH > 0) ? rawH : 2.0
        let displaySize = naturalSize.applying(transform)
        let dispShort = min(abs(displaySize.width), abs(displaySize.height))
        var w = safeW
        var h = safeH
        if let maxShortSide, maxShortSide > 0, dispShort.isFinite, dispShort > Double(maxShortSide) {
            let scale = Double(maxShortSide) / dispShort
            w = (w * scale / 2.0).rounded() * 2.0
            h = (h * scale / 2.0).rounded() * 2.0
        }
        let outW = max(2, (Int(w.rounded()) / 2) * 2)
        let outH = max(2, (Int(h.rounded()) / 2) * 2)
        return (outW, outH)
    }

    enum HDRTransfer: Equatable {
        case hlg
        case pq

        var avTransferFunction: String {
            switch self {
            case .hlg: return AVVideoTransferFunction_ITU_R_2100_HLG
            case .pq: return AVVideoTransferFunction_SMPTE_ST_2084_PQ
            }
        }
    }

    private struct VideoPreflight {
        let asset: AVAsset
        let videoTrack: AVAssetTrack
        let durationSeconds: Double
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let sourceBitrate: Double
        let sourceFps: Float
        let outputWidth: Int
        let outputHeight: Int
        let maxDim: Int?
        let targetBitrate: Int64
        let hdrTransfer: HDRTransfer?
    }

    private static func detectHDRTransfer(from descriptions: [CMFormatDescription]) -> HDRTransfer? {
        for desc in descriptions {
            guard let ext = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any],
                  let transfer = ext[kCMFormatDescriptionExtension_TransferFunction] as? String else {
                continue
            }
            if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
                return .hlg
            }
            if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                return .pq
            }
        }
        return nil
    }

    /// 目标视频码率的钳位：首遍与兜底重压共用，避免两处下限各自漂移。
    ///
    /// 编码器需要一个能出画面的最低码率，但**这个下限绝不能高过源码率**——
    /// 否则低码率源（低动态录屏、监控片段）会被钳到比原片更高的码率，
    /// 产物必然更大 → 判 skip → 用户看到"有空间却压不了"。
    /// 所以已知源码率时，下限取「常规下限」与「源码率的一半」的较小值。
    static func clampedVideoBitrate(
        _ desired: Double,
        sourceVideoBitrate: Double?,
        floor: Double = 150_000
    ) -> Int64 {
        let safeDesired = desired.isFinite ? desired : floor
        var effectiveFloor = floor
        if let src = sourceVideoBitrate, src.isFinite, src > 0 {
            effectiveFloor = min(floor, src * 0.5)
        }
        // 极低码率源下 effectiveFloor 可能很小，保底 1kbps 以免编码器拿到 0
        effectiveFloor = max(1_000, effectiveFloor)
        return Int64(max(effectiveFloor, min(safeDesired, 120_000_000)))
    }

    /// 期望输出帧率：帧率上限与源帧率取小（上限不得把视频变快），
    /// 没有上限时沿用源帧率。首遍与兜底重压必须用同一套帧率提示，两次产物才可比。
    static func expectedFrameRate(fpsCap: Int?, sourceFps: Float) -> Int? {
        if let cap = fpsCap, cap > 0 {
            return sourceFps > 0 ? min(cap, max(1, Int(sourceFps.rounded()))) : cap
        }
        return sourceFps > 0 ? max(1, Int(sourceFps.rounded())) : nil
    }

    /// 源码率基准：轨道码率优先；轨道码率拿不到（容器未写码率）时，
    /// 用文件总码率扣掉音频轨码率兜底。
    ///
    /// 目标码率的上限约束（`sourceBitrate × ratio`）必须建立在"真实视频码率"上：
    /// `estimatedDataRate` 缺失（容器未写码率）或失真时约束会消失，目标码率退化成
    /// 与源码率无关的面积模型，可能高于真实码率，编码结果反而比原文件大。
    ///
    /// 轨道码率可用时以它为准——它是最可信的单一来源，用文件估算做"取小"反而会因为
    /// 音频估算误差把目标码率压得过低，造成过度压缩、画质掉档。
    /// 兜底路径里音频要单独扣掉：音频按原样透传，用总码率会把音频算两遍。
    static func effectiveSourceBitrate(trackRate: Double, totalFileRate: Double, audioRate: Double) -> Double {
        let track = trackRate.isFinite && trackRate > 0 ? trackRate : 0
        if track > 0 { return track }
        let total = totalFileRate.isFinite && totalFileRate > 0 ? totalFileRate : 0
        guard total > 0 else { return 0 }
        // 音频最多按总码率的一半计：音频码率是独立估算值，估大了会把视频码率压得过低。
        // 这个上限只保护"首遍的目标码率"不要过度压缩；真正保证压得小的是
        // 兜底重压——它用首遍实测字节反推，不依赖这里的估算。
        let audio = min(max(0, audioRate.isFinite ? audioRate : 0), total * 0.5)
        return max(0, total - audio)
    }

    /// 音频轨码率（bps）。用于把文件总码率折算成视频码率——
    /// 直接用总码率会让音频被算两遍，音频占比高的素材仍然可能压不小。
    ///
    /// 只用可测来源：轨道 estimatedDataRate、未压缩 PCM 的 ASBD。
    /// 估不到就返回 0（按"音频码率未知"处理），不猜一个数——ALAC 无损音轨
    /// 常有 700~1100 kbps，按常见 AAC 的 128 kbps 猜会严重低估，
    /// 反而让兜底重压把音频算进视频预算、依旧压不小。
    static func estimateAudioBitrate(asset: AVAsset) async -> Double {
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard let track = tracks.first else { return 0 }
        let est = Double((try? await track.load(.estimatedDataRate)) ?? 0)
        if est.isFinite, est > 0 { return est }
        let descs = (try? await track.load(.formatDescriptions)) ?? []
        // 只有未压缩 PCM 能用 ASBD 估：压缩格式（AAC/ALAC）的 ASBD 描述的是
        // 解码后的 PCM，会把音频码率严重高估
        var asbdRate = 0.0
        for desc in descs where CMFormatDescriptionGetMediaSubType(desc) == kAudioFormatLinearPCM {
            guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { continue }
            let bits = asbd.mBitsPerChannel > 0 ? Double(asbd.mBitsPerChannel) : 16
            asbdRate = max(asbdRate, asbd.mSampleRate * Double(asbd.mChannelsPerFrame) * bits)
        }
        return asbdRate
    }

    /// 读取源视频的音频码率与帧率，供兜底重压对齐参数
    static func inspectSource(ofFileAt url: URL) async -> (audioBitrate: Double, frameRate: Float) {
        let asset = AVAsset(url: url)
        let audioBitrate = await estimateAudioBitrate(asset: asset)
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var frameRate: Float = 0
        if let track = tracks.first {
            let raw = (try? await track.load(.nominalFrameRate)) ?? 0
            frameRate = (raw.isFinite && raw > 0) ? raw : 0
        }
        return (audioBitrate, frameRate)
    }

    private static func preflight(asset: AVAsset, options: CompressionOptions, inputURL: URL) async throws -> VideoPreflight {
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw CompressionError.encodeFailed
        }
        let assetDur = (try? await asset.load(.duration))?.seconds ?? 0
        let trackDur = (try? await videoTrack.load(.timeRange))?.duration.seconds ?? 0
        let durationSeconds = (assetDur.isFinite && assetDur > 0) ? assetDur : trackDur
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw CompressionError.encodeFailed
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let estRate = Double((try? await videoTrack.load(.estimatedDataRate)) ?? 0)
        let trackRate = (estRate.isFinite && estRate > 0) ? estRate : 0
        // 实际输入文件的总码率（含音轨与容器开销）。estimatedDataRate 缺失时，
        // 只靠它做上限约束会让目标码率退化成纯面积模型，可能高于源码率 →
        // 产物比原文件还大 → 被上层判成"已是最优"，用户表现为"有空间却压不了"。
        let fileBytes = FileManager.default.fileSize(at: inputURL)
        let totalRate = durationSeconds > 0 ? Double(fileBytes) * 8.0 / durationSeconds : 0
        let audioRate = await estimateAudioBitrate(asset: asset)
        let sourceBitrate = effectiveSourceBitrate(trackRate: trackRate, totalFileRate: totalRate, audioRate: audioRate)
        let rawFps = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        let sourceFps = (rawFps.isFinite && rawFps > 0) ? rawFps : 0
        let formatDescs = (try? await videoTrack.load(.formatDescriptions)) ?? []
        let hdrTransfer = detectHDRTransfer(from: formatDescs)

        let effH = effectiveMaxHeight(tier: options.tier, cap: options.cap)
        let maxDim = effH == Int.max ? nil : effH
        let dims = targetDimensions(naturalSize: naturalSize, transform: transform, maxShortSide: maxDim)
        let targetBitrate = options.videoBitrate(
            durationSeconds: durationSeconds,
            outputWidth: dims.width,
            outputHeight: dims.height,
            sourceBitrate: sourceBitrate > 0 ? sourceBitrate : nil,
            sourceFps: sourceFps > 0 ? sourceFps : nil
        )
        return VideoPreflight(
            asset: asset,
            videoTrack: videoTrack,
            durationSeconds: durationSeconds,
            naturalSize: naturalSize,
            transform: transform,
            sourceBitrate: sourceBitrate,
            sourceFps: sourceFps,
            outputWidth: dims.width,
            outputHeight: dims.height,
            maxDim: maxDim,
            targetBitrate: targetBitrate,
            hdrTransfer: hdrTransfer
        )
    }

    static func compress(
        inputURL: URL,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let asset = AVAsset(url: inputURL)
        let info = try await preflight(asset: asset, options: options, inputURL: inputURL)
        let codec: AVVideoCodecType = options.format == .hevc ? .hevc : .h264
        let expectedFps = VideoCompressor.expectedFrameRate(fpsCap: options.fps.value, sourceFps: info.sourceFps)

        // 单遍直达路由：只有"高码率 + 显著降分辨率"才走系统 preset，其余直接进自定义管线
        let displaySize = info.naturalSize.applying(info.transform)
        let sourceShort = min(abs(displaySize.width), abs(displaySize.height))
        let preset = presetName(tier: options.tier, cap: options.cap, format: options.format)
        let significantDownscale = info.maxDim.map { sourceShort > Double($0) + 100 } ?? false
        let highSourceBitrate = info.sourceBitrate > Double(info.targetBitrate) * 2.0
        let shouldTryPreset = !options.needsCustomPipeline
            && significantDownscale
            && highSourceBitrate
            && AVAssetExportSession.exportPresets(compatibleWith: asset).contains(preset)

        if shouldTryPreset,
           var presetOut = try await tryExportSession(
               asset: asset,
               inputURL: inputURL,
               preset: preset,
               shouldCancel: shouldCancel,
               onProgress: onProgress
           ) {
            let inBytes = FileManager.default.fileSize(at: inputURL)
            let floor = CompressionOptions.skipFloor(inputBytes: inBytes)
            if inBytes == 0 || presetOut.bytes < floor {
                presetOut.durationSeconds = info.durationSeconds
                return presetOut
            }
            try? FileManager.default.removeItem(at: presetOut.url)
        }

        return try await exportCustom(
            inputURL: inputURL,
            codec: codec,
            maxDim: info.maxDim,
            targetVideoBitrate: info.targetBitrate,
            includeAudio: options.audio == .keep,
            fpsCap: options.fps.value,
            expectedFps: expectedFps,
            preserveHDR: options.preserveHDR,
            preflight: info,
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )
    }

    private static func tryExportSession(
        asset: AVAsset,
        inputURL: URL,
        preset: String,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output? {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            return nil
        }
        let inputExt = inputURL.pathExtension.lowercased()
        let preferredType: AVFileType = (inputExt == "mp4" || inputExt == "m4v") ? .mp4 : .mov
        let fileType: AVFileType
        if session.supportedFileTypes.contains(preferredType) {
            fileType = preferredType
        } else if session.supportedFileTypes.contains(.mov) {
            fileType = .mov
        } else if session.supportedFileTypes.contains(.mp4) {
            fileType = .mp4
        } else {
            return nil
        }
        let outExt = fileType == .mp4 ? "mp4" : "mov"
        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + "." + outExt)
        session.outputURL = outURL
        session.outputFileType = fileType
        session.shouldOptimizeForNetworkUse = false
        session.exportAsynchronously {}
        var last = -1.0
        while true {
            if Task.isCancelled || shouldCancel() {
                session.cancelExport()
            }
            let p = Double(session.progress)
            if p != last {
                last = p
                onProgress(p)
            }
            let status = session.status
            if status == .completed {
                onProgress(1.0)
                break
            }
            if status == .failed || status == .cancelled {
                try? FileManager.default.removeItem(at: outURL)
                if Task.isCancelled || shouldCancel() {
                    throw CancellationError()
                }
                DuckLog.compress.info("ExportSession 失败，降级自定义管线: \(session.error?.localizedDescription ?? "unknown")")
                return nil
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        let size = FileManager.default.fileSize(at: outURL)
        if size <= 0 {
            try? FileManager.default.removeItem(at: outURL)
            return nil
        }
        return Output(url: outURL, bytes: size, usedBitrate: nil)
    }

    // MARK: 自定义管线（AVAssetReader/Writer）：支持任意分辨率/码率/音轨兼容/帧率上限

    static func exportCustom(
        inputURL: URL,
        codec: AVVideoCodecType,
        maxDim: Int?,
        targetVideoBitrate: Int64,
        includeAudio: Bool,
        fpsCap: Int?,
        expectedFps: Int? = nil,
        forceAudioReencode: Bool = false,
        preserveHDR: Bool = true,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        try await exportCustom(
            inputURL: inputURL,
            codec: codec,
            maxDim: maxDim,
            targetVideoBitrate: targetVideoBitrate,
            includeAudio: includeAudio,
            fpsCap: fpsCap,
            expectedFps: expectedFps,
            forceAudioReencode: forceAudioReencode,
            preserveHDR: preserveHDR,
            preflight: nil,
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )
    }

    private static func exportCustom(
        inputURL: URL,
        codec: AVVideoCodecType,
        maxDim: Int?,
        targetVideoBitrate: Int64,
        includeAudio: Bool,
        fpsCap: Int?,
        expectedFps: Int?,
        forceAudioReencode: Bool = false,
        preserveHDR: Bool = true,
        preflight: VideoPreflight?,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        do {
            return try await exportCustomOnce(
                inputURL: inputURL,
                codec: codec,
                maxDim: maxDim,
                targetVideoBitrate: targetVideoBitrate,
                includeAudio: includeAudio,
                fpsCap: fpsCap,
                expectedFps: expectedFps,
                forceAudioReencode: forceAudioReencode,
                preserveHDR: preserveHDR,
                preflight: preflight,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if preserveHDR && codec == .hevc && !shouldCancel() && !Task.isCancelled {
                DuckLog.compress.info("10-bit HDR 编码失败，降级 8-bit SDR 重试: \(error.localizedDescription)")
                return try await exportCustom(
                    inputURL: inputURL,
                    codec: codec,
                    maxDim: maxDim,
                    targetVideoBitrate: targetVideoBitrate,
                    includeAudio: includeAudio,
                    fpsCap: fpsCap,
                    expectedFps: expectedFps,
                    forceAudioReencode: forceAudioReencode,
                    preserveHDR: false,
                    preflight: preflight,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
            }
            if includeAudio && !forceAudioReencode && !shouldCancel() && !Task.isCancelled {
                let asset = preflight?.asset ?? AVAsset(url: inputURL)
                let hasAudioTrack = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
                guard hasAudioTrack else { throw error }
                DuckLog.compress.info("自定义管线首次失败，尝试强制 AAC 音轨重编码: \(error.localizedDescription)")
                return try await exportCustomOnce(
                    inputURL: inputURL,
                    codec: codec,
                    maxDim: maxDim,
                    targetVideoBitrate: targetVideoBitrate,
                    includeAudio: true,
                    fpsCap: fpsCap,
                    expectedFps: expectedFps,
                    forceAudioReencode: true,
                    preserveHDR: preserveHDR,
                    preflight: preflight,
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
            }
            throw error
        }
    }

    /// 音轨能否原样搬运（不重编码）进 .mov：AAC / ALAC / PCM 可直接透传，
    /// 其余格式必须重编码成 AAC，否则只能在产物里丢掉音轨。
    static func isAudioPassthroughSafe(_ subtype: FourCharCode) -> Bool {
        subtype == kAudioFormatMPEG4AAC
            || subtype == kAudioFormatAppleLossless
            || subtype == kAudioFormatLinearPCM
    }

    private static func nearestAACSampleRate(_ raw: Double) -> Double {
        let supported: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
        guard raw.isFinite, raw > 0 else { return 44100 }
        return supported.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? 44100
    }

    private static func exportCustomOnce(
        inputURL: URL,
        codec: AVVideoCodecType,
        maxDim: Int?,
        targetVideoBitrate: Int64,
        includeAudio: Bool,
        fpsCap: Int?,
        expectedFps: Int?,
        forceAudioReencode: Bool,
        preserveHDR: Bool,
        preflight: VideoPreflight?,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let asset = preflight?.asset ?? AVAsset(url: inputURL)
        let videoTrack: AVAssetTrack
        let durationSeconds: Double
        let transform: CGAffineTransform
        let dims: (width: Int, height: Int)
        let hdrTransfer: HDRTransfer?

        if let preflight {
            videoTrack = preflight.videoTrack
            durationSeconds = preflight.durationSeconds
            transform = preflight.transform
            dims = (preflight.outputWidth, preflight.outputHeight)
            hdrTransfer = preflight.hdrTransfer
        } else {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CompressionError.encodeFailed
            }
            let assetDur = (try? await asset.load(.duration))?.seconds ?? 0
            let trackDur = (try? await track.load(.timeRange))?.duration.seconds ?? 0
            let dur = (assetDur.isFinite && assetDur > 0) ? assetDur : trackDur
            guard dur.isFinite, dur > 0 else {
                throw CompressionError.encodeFailed
            }
            let naturalSize = try await track.load(.naturalSize)
            videoTrack = track
            durationSeconds = dur
            transform = try await track.load(.preferredTransform)
            dims = targetDimensions(naturalSize: naturalSize, transform: transform, maxShortSide: maxDim)
            let descs = (try? await track.load(.formatDescriptions)) ?? []
            hdrTransfer = detectHDRTransfer(from: descs)
        }

        let activeHDR: HDRTransfer? = (preserveHDR && codec == .hevc) ? hdrTransfer : nil

        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + ".mov")
        try? FileManager.default.removeItem(at: outURL)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mov)
        if let meta = try? await asset.load(.metadata), !meta.isEmpty {
            writer.metadata = meta
        }

        let pixelFormat: OSType = activeHDR != nil
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoReaderOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: pixelFormat)
            ]
        )
        videoReaderOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoReaderOutput) else { throw CompressionError.encodeFailed }
        reader.add(videoReaderOutput)

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: NSNumber(value: targetVideoBitrate),
            AVVideoMaxKeyFrameIntervalDurationKey: NSNumber(value: 2.0)
        ]
        if let expectedFps, expectedFps > 0 {
            compressionProps[AVVideoExpectedSourceFrameRateKey] = NSNumber(value: expectedFps)
        }
        if codec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        } else if activeHDR != nil {
            compressionProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }

        var videoOutputSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: NSNumber(value: dims.width),
            AVVideoHeightKey: NSNumber(value: dims.height),
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        if let activeHDR {
            videoOutputSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: activeHDR.avTransferFunction,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }
        let videoWriterInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: videoOutputSettings
        )
        videoWriterInput.transform = transform
        videoWriterInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoWriterInput) else { throw CompressionError.encodeFailed }
        writer.add(videoWriterInput)

        var audioReaderOutput: AVAssetReaderTrackOutput?
        var audioWriterInput: AVAssetWriterInput?
        if includeAudio, let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let formatDescs = (try? await audioTrack.load(.formatDescriptions)) ?? []
            let formatHint = formatDescs.first
            let subtype = formatHint.map { CMFormatDescriptionGetMediaSubType($0) }
            let canPassthrough = !forceAudioReencode && subtype.map(isAudioPassthroughSafe) == true

            if canPassthrough {
                let rOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                rOut.alwaysCopiesSampleData = false
                let wIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formatHint)
                wIn.expectsMediaDataInRealTime = false
                if reader.canAdd(rOut), writer.canAdd(wIn) {
                    reader.add(rOut)
                    writer.add(wIn)
                    audioReaderOutput = rOut
                    audioWriterInput = wIn
                }
            }
            if audioReaderOutput == nil {
                let asbd = formatHint.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
                let outSampleRate = nearestAACSampleRate(asbd?.mSampleRate ?? 44100)
                let srcChannels = Int(asbd?.mChannelsPerFrame ?? 2)
                let outChannels = srcChannels <= 1 ? 1 : 2
                let audioReadSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: outSampleRate,
                    AVNumberOfChannelsKey: outChannels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                let audioWriteSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: outSampleRate,
                    AVNumberOfChannelsKey: outChannels,
                    AVEncoderBitRateKey: outChannels == 1 ? 64_000 : 128_000
                ]
                let rOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioReadSettings)
                rOut.alwaysCopiesSampleData = false
                let wIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioWriteSettings)
                wIn.expectsMediaDataInRealTime = false
                if reader.canAdd(rOut), writer.canAdd(wIn) {
                    reader.add(rOut)
                    writer.add(wIn)
                    audioReaderOutput = rOut
                    audioWriterInput = wIn
                }
            }
        }

        guard reader.startReading() else {
            try? FileManager.default.removeItem(at: outURL)
            throw reader.error ?? CompressionError.encodeFailed
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: outURL)
            throw writer.error ?? CompressionError.encodeFailed
        }

        guard let firstVideoSB = videoReaderOutput.copyNextSampleBuffer() else {
            let err = reader.error ?? CompressionError.encodeFailed
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outURL)
            throw err
        }
        let rawFirstPTS = CMSampleBufferGetPresentationTimeStamp(firstVideoSB)
        let sessionStartTime = (rawFirstPTS.isValid && rawFirstPTS.isNumeric) ? rawFirstPTS : .zero
        writer.startSession(atSourceTime: sessionStartTime)

        let hasAudio = (audioReaderOutput != nil && audioWriterInput != nil)
        let progressThrottle = ProgressThrottle(minInterval: 0.05, minDelta: 0.005)

        return try await withCheckedThrowingContinuation { cont in
            let state = PipelineFinishState()
            func finishOnce(_ result: Result<Output, Error>) {
                guard state.markFinished() else { return }
                switch result {
                case .success(let output): cont.resume(returning: output)
                case .failure(let error): cont.resume(throwing: error)
                }
            }
            func abort(with error: Error) {
                guard state.markAborted() else { return }
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: outURL)
                finishOnce(.failure(error))
            }

            func handleWriterDone() {
                if writer.status == .completed {
                    let size = FileManager.default.fileSize(at: outURL)
                    if size > 0 && state.totalKeptFrames() > 0 {
                        onProgress(1.0)
                        finishOnce(.success(Output(
                            url: outURL,
                            bytes: size,
                            usedBitrate: targetVideoBitrate,
                            durationSeconds: durationSeconds
                        )))
                    } else {
                        try? FileManager.default.removeItem(at: outURL)
                        finishOnce(.failure(CompressionError.encodeFailed))
                    }
                } else if writer.status == .cancelled {
                    try? FileManager.default.removeItem(at: outURL)
                    finishOnce(.failure(CancellationError()))
                } else {
                    try? FileManager.default.removeItem(at: outURL)
                    finishOnce(.failure(writer.error ?? CompressionError.encodeFailed))
                }
            }

            func maybeFinishWriting() {
                if state.markWritingIfReady(hasAudio: hasAudio) {
                    writer.finishWriting { handleWriterDone() }
                }
            }

            let videoQueue = DispatchQueue(label: "duck.export.video")
            let audioQueue = DispatchQueue(label: "duck.export.audio")

            var pendingFirstVideo: CMSampleBuffer? = firstVideoSB
            var lastKept = -1.0
            videoWriterInput.requestMediaDataWhenReady(on: videoQueue) {
                while videoWriterInput.isReadyForMoreMediaData {
                    if state.isAbortedOrFinished() { return }
                    if shouldCancel() {
                        abort(with: CancellationError())
                        return
                    }
                    let sb: CMSampleBuffer
                    if let first = pendingFirstVideo {
                        sb = first
                        pendingFirstVideo = nil
                    } else if let next = videoReaderOutput.copyNextSampleBuffer() {
                        sb = next
                    } else {
                        if reader.status == .failed {
                            abort(with: reader.error ?? CompressionError.encodeFailed)
                            return
                        }
                        videoWriterInput.markAsFinished()
                        state.markVideoDone()
                        break
                    }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                    var keep = true
                    if let fpsCap, fpsCap > 0, pts.isFinite {
                        if lastKept >= 0, pts - lastKept < 1.0 / Double(fpsCap) - 0.001 {
                            keep = false
                        }
                    }
                    if keep {
                        if pts.isFinite { lastKept = pts }
                        if !videoWriterInput.append(sb) {
                            abort(with: writer.error ?? reader.error ?? CompressionError.encodeFailed)
                            return
                        }
                        state.incrementKeptFrames()
                        if durationSeconds > 0, pts.isFinite {
                            let rel = pts - sessionStartTime.seconds
                            let progress = min(1, max(0, rel / durationSeconds))
                            if progressThrottle.shouldEmit(progress) {
                                onProgress(progress)
                            }
                        }
                    }
                }
                maybeFinishWriting()
            }

            if let rOut = audioReaderOutput, let wIn = audioWriterInput {
                let startSeconds = sessionStartTime.seconds
                wIn.requestMediaDataWhenReady(on: audioQueue) {
                    while wIn.isReadyForMoreMediaData {
                        if state.isAbortedOrFinished() { return }
                        if shouldCancel() {
                            abort(with: CancellationError())
                            return
                        }
                        guard let sb = rOut.copyNextSampleBuffer() else {
                            if reader.status == .failed {
                                abort(with: reader.error ?? CompressionError.encodeFailed)
                                return
                            }
                            wIn.markAsFinished()
                            state.markAudioDone()
                            break
                        }
                        let aPts = CMSampleBufferGetPresentationTimeStamp(sb)
                        if aPts.isValid && aPts.isNumeric && startSeconds.isFinite && aPts.seconds < startSeconds {
                            let aDur = CMSampleBufferGetDuration(sb)
                            if aDur.isValid && aDur.isNumeric && (aPts.seconds + aDur.seconds) <= startSeconds {
                                continue
                            }
                        }
                        if !wIn.append(sb) {
                            abort(with: writer.error ?? reader.error ?? CompressionError.encodeFailed)
                            return
                        }
                    }
                    maybeFinishWriting()
                }
            }
        }
    }

    /// 线程安全的管线终态守卫
    private final class PipelineFinishState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var writingMarked = false
        private var videoDone = false
        private var audioDone = false
        private var keptFrames = 0
        private var aborted = false

        func incrementKeptFrames() {
            lock.lock()
            keptFrames += 1
            lock.unlock()
        }

        func totalKeptFrames() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return keptFrames
        }

        func markVideoDone() {
            lock.lock()
            videoDone = true
            lock.unlock()
        }

        func markAudioDone() {
            lock.lock()
            audioDone = true
            lock.unlock()
        }

        func markAborted() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if aborted || finished { return false }
            aborted = true
            return true
        }

        func isAbortedOrFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return aborted || finished
        }

        func markWritingIfReady(hasAudio: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !aborted, !finished, !writingMarked, videoDone, (!hasAudio || audioDone) else { return false }
            writingMarked = true
            return true
        }

        func markFinished() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }
    }
}
