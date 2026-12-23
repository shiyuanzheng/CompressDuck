import AVFoundation
import CoreMedia
import Foundation

/// 视频压缩：预检单遍路由 + AVAssetExportSession / AVAssetReader-Writer 硬件编码
enum VideoCompressor {
    struct Output {
        let url: URL
        let bytes: Int64
        var usedBitrate: Int64? = nil
    }

    static func presetName(tier: QualityTier, cap: ResolutionCap, format: OutputFormat) -> String {
        let eff = effectiveMaxHeight(tier: tier, cap: cap)
        if format == OutputFormat.hevc {
            // HEVC 导出 preset 只有 2160/1080 两档；1080p 以下由 needsCustomPipeline
            // 路由到自定义管线（Reader/Writer 支持任意分辨率），这里不会收到 <1080 的 eff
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
        let a = tier.maxHeight
        let b = cap.maxHeight
        switch (a, b) {
        case (nil, nil):
            return Int.max
        case (let a?, nil):
            return a
        case (nil, let b?):
            return b
        case (let a?, let b?):
            return min(a, b)
        }
    }

    /// 按显示方向的短边计算缩放后像素尺寸（1920x1080 在 1080p 上限下保持 1920x1080，不会被误压成 1080x608）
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

    private struct VideoPreflight {
        let durationSeconds: Double
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let sourceBitrate: Double
        let sourceFps: Float
        let outputWidth: Int
        let outputHeight: Int
        let maxDim: Int?
        let targetBitrate: Int64
    }

    private static func preflight(asset: AVAsset, options: CompressionOptions) async throws -> VideoPreflight {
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
        let sourceBitrate = (estRate.isFinite && estRate > 0) ? estRate : 0
        let rawFps = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        let sourceFps = (rawFps.isFinite && rawFps > 0) ? rawFps : 0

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
            durationSeconds: durationSeconds,
            naturalSize: naturalSize,
            transform: transform,
            sourceBitrate: sourceBitrate,
            sourceFps: sourceFps,
            outputWidth: dims.width,
            outputHeight: dims.height,
            maxDim: maxDim,
            targetBitrate: targetBitrate
        )
    }

    static func compress(
        inputURL: URL,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let asset = AVAsset(url: inputURL)
        let info = try await preflight(asset: asset, options: options)
        let codec: AVVideoCodecType = options.format == .hevc ? .hevc : .h264
        let expectedFps: Int? = {
            if let cap = options.fps.value {
                return info.sourceFps > 0 ? min(cap, max(1, Int(info.sourceFps.rounded()))) : cap
            }
            return info.sourceFps > 0 ? max(1, Int(info.sourceFps.rounded())) : nil
        }()

        // 单遍直达路由：只有"高码率 + 显著降分辨率"才走系统 preset，其余直接进自定义管线避免双遍无用编码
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
           let presetOut = try await tryExportSession(
               asset: asset,
               inputURL: inputURL,
               preset: preset,
               shouldCancel: shouldCancel,
               onProgress: onProgress
           ) {
            let inBytes = FileManager.default.fileSize(at: inputURL)
            let floor = Int64(Double(inBytes) * 0.99)
            if inBytes == 0 || presetOut.bytes < floor {
                return presetOut
            }
            // preset 未达 1% 省幅（例如高效 HEVC 源），丢弃后直接走自定义管线按目标码率压缩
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
            shouldCancel: shouldCancel,
            onProgress: onProgress
        )
    }

    /// 尝试系统 AVAssetExportSession；非取消失败时返回 nil，由调用方自动降级到自定义管线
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
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 若音轨透传失败，自动强制转码为标准 AAC 重试一次（兼容非标 MP4/微信/下载视频）
            if includeAudio && !forceAudioReencode && !shouldCancel() && !Task.isCancelled {
                let hasAudioTrack = !((try? await AVAsset(url: inputURL).loadTracks(withMediaType: .audio)) ?? []).isEmpty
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
                    shouldCancel: shouldCancel,
                    onProgress: onProgress
                )
            }
            throw error
        }
    }

    private static func isAudioPassthroughSafe(_ subtype: FourCharCode) -> Bool {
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
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let asset = AVAsset(url: inputURL)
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
        let dims = targetDimensions(naturalSize: naturalSize, transform: transform, maxShortSide: maxDim)

        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + ".mov")
        try? FileManager.default.removeItem(at: outURL)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mov)

        let videoReaderOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
        )
        // 避免每帧整幅 YUV 像素内存拷贝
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
        }
        let videoWriterInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: NSNumber(value: dims.width),
                AVVideoHeightKey: NSNumber(value: dims.height),
                AVVideoCompressionPropertiesKey: compressionProps
            ]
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
            // 不兼容透传或强制重编码时：解码为 PCM 并重编码为标准 AAC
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

        // 预读首帧视频确定真实起始时间戳（兼容带 Edit List / 负 PTS / 非零起始的外部 MP4）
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
                    // 0 帧 = 空壳视频：文件有容器头所以 size > 0，但一帧画面都没有
                    if size > 0 && state.totalKeptFrames() > 0 {
                        finishOnce(.success(Output(url: outURL, bytes: size, usedBitrate: targetVideoBitrate)))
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

            // 音视频双独立队列并行，消除串行互相阻塞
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
                            let progress = rel / durationSeconds
                            onProgress(min(1, max(0, progress)))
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
                        // 丢弃完全早于会话起始时间的预卷音频样本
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

    /// 线程安全的管线终态守卫（保护多队列状态与 continuation 单次恢复）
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
