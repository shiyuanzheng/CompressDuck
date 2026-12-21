import AVFoundation
import Foundation

/// 视频压缩：AVAssetExportSession + 硬件编码（HEVC 优先），保留源元数据
enum VideoCompressor {
    struct Output {
        let url: URL
        let bytes: Int64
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

    static func compress(
        inputURL: URL,
        options: CompressionOptions,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        if options.needsCustomPipeline {
            let dur = (try? await AVAsset(url: inputURL).load(.duration))?.seconds
            let bitrate = options.videoBitrate(durationSeconds: dur)
            let codec: AVVideoCodecType = options.format == .hevc ? .hevc : .h264
            // 分辨率上限与 preset 路径同语义：min(tier, cap)；保持原始时为 nil
            let effH = VideoCompressor.effectiveMaxHeight(tier: options.tier, cap: options.cap)
            let maxDim = effH == Int.max ? nil : effH
            return try await exportCustom(
                inputURL: inputURL,
                codec: codec,
                maxDim: maxDim,
                targetVideoBitrate: bitrate,
                includeAudio: options.audio == .keep,
                fpsCap: options.fps.value,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
        }
        let asset = AVAsset(url: inputURL)
        let preset = presetName(tier: options.tier, cap: options.cap, format: options.format)
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw CompressionError.exportInitFailed
        }
        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + ".mov")
        session.outputURL = outURL
        session.outputFileType = .mov
        session.shouldOptimizeForNetworkUse = false
        session.exportAsynchronously() {}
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
                throw session.error ?? CompressionError.encodeFailed
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        let size = FileManager.default.fileSize(at: outURL)
        if size <= 0 {
            try? FileManager.default.removeItem(at: outURL)
            throw CompressionError.encodeFailed
        }
        // preset 对高效源（如 iPhone 原生 HEVC）会为"最高质量"重编码出更大的文件——
        // 此时按目标码率走自定义管线再压一次，否则用户永远只看到"已是最优"
        let inBytes = FileManager.default.fileSize(at: inputURL)
        if inBytes > 0, size >= inBytes {
            let dur = (try? await asset.load(.duration))?.seconds
            let effH = effectiveMaxHeight(tier: options.tier, cap: options.cap)
            let maxDim = effH == Int.max ? nil : effH
            let retry = try? await exportCustom(
                inputURL: inputURL,
                codec: options.format == .hevc ? .hevc : .h264,
                maxDim: maxDim,
                targetVideoBitrate: options.videoBitrate(durationSeconds: dur),
                includeAudio: options.audio == .keep,
                fpsCap: options.fps.value,
                shouldCancel: shouldCancel,
                onProgress: onProgress
            )
            if let retry {
                if retry.bytes < size {
                    try? FileManager.default.removeItem(at: outURL)
                    return retry
                }
                // 自定义管线也没更小：丢弃它，保留 preset 产物
                try? FileManager.default.removeItem(at: retry.url)
            }
        }
        return Output(url: outURL, bytes: size)
    }

    // MARK: 自定义管线（AVAssetReader/Writer）：目标体积、移除音轨、帧率上限

    static func exportCustom(
        inputURL: URL,
        codec: AVVideoCodecType,
        maxDim: Int?,
        targetVideoBitrate: Int64,
        includeAudio: Bool,
        fpsCap: Int?,
        shouldCancel: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let asset = AVAsset(url: inputURL)
        let duration = try await asset.load(.duration)
        let durationSeconds = duration.seconds
        guard durationSeconds > 0 else { throw CompressionError.encodeFailed }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw CompressionError.encodeFailed
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)

        CleanupService.ensureDir()
        let outURL = FileManager.duckTemp.appending(path: "out_" + UUID().uuidString + ".mov")
        try? FileManager.default.removeItem(at: outURL)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mov)

        let displaySize = naturalSize.applying(transform)
        var w = abs(naturalSize.width)
        var h = abs(naturalSize.height)
        if let maxDim, maxDim > 0 {
            let dispMax = max(abs(displaySize.width), abs(displaySize.height))
            if dispMax > Double(maxDim) {
                let scale = Double(maxDim) / dispMax
                w = (w * scale / 2).rounded() * 2
                h = (h * scale / 2).rounded() * 2
            }
        }
        let outW = max(2, (Int(w) / 2) * 2)
        let outH = max(2, (Int(h) / 2) * 2)

        let videoReaderOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
        )
        guard reader.canAdd(videoReaderOutput) else { throw CompressionError.encodeFailed }
        reader.add(videoReaderOutput)

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: NSNumber(value: targetVideoBitrate)
        ]
        if codec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoWriterInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: NSNumber(value: outW),
                AVVideoHeightKey: NSNumber(value: outH),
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
            let rOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            if reader.canAdd(rOut) {
                reader.add(rOut)
                let wIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
                if writer.canAdd(wIn) {
                    writer.add(wIn)
                    audioReaderOutput = rOut
                    audioWriterInput = wIn
                }
            }
        }

        guard reader.startReading() else { throw reader.error ?? CompressionError.encodeFailed }
        guard writer.startWriting() else { throw writer.error ?? CompressionError.encodeFailed }
        writer.startSession(atSourceTime: .zero)

        return try await withCheckedThrowingContinuation { cont in
            let state = PipelineFinishState()
            func finishOnce(_ result: Result<Output, Error>) {
                guard state.markFinished() else { return }
                switch result {
                case .success(let output): cont.resume(returning: output)
                case .failure(let error): cont.resume(throwing: error)
                }
            }
            let mediaQueue = DispatchQueue(label: "duck.export.media")

            func handleWriterDone() {
                if writer.status == .completed {
                    let size = FileManager.default.fileSize(at: outURL)
                    // 0 帧 = 空壳视频：文件有容器头所以 size > 0，但一帧画面都没有，
                    // 存进相册会得到打不开的坏文件——按失败处理
                    if size > 0 && keptFrames > 0 {
                        finishOnce(.success(Output(url: outURL, bytes: size)))
                    } else {
                        try? FileManager.default.removeItem(at: outURL)
                        finishOnce(.failure(CompressionError.encodeFailed))
                    }
                } else if writer.status == .cancelled {
                    finishOnce(.failure(CancellationError()))
                } else {
                    try? FileManager.default.removeItem(at: outURL)
                    finishOnce(.failure(writer.error ?? CompressionError.encodeFailed))
                }
            }


            var videoSourceDrained = false
            var audioSourceDrained = false
            func maybeFinishWriting() {
                let videoDone = videoSourceDrained
                let audioDone = audioWriterInput == nil || audioSourceDrained
                if state.markWritingIfReady(videoDone: videoDone, audioDone: audioDone) {
                    writer.finishWriting { handleWriterDone() }
                }
            }
            var lastKept = -1.0
            var keptFrames = 0
            videoWriterInput.requestMediaDataWhenReady(on: mediaQueue) {
                while videoWriterInput.isReadyForMoreMediaData {
                    if shouldCancel() {
                        reader.cancelReading()
                        writer.cancelWriting()
                        try? FileManager.default.removeItem(at: outURL)
                        finishOnce(.failure(CancellationError()))
                        return
                    }
                    guard let sb = videoReaderOutput.copyNextSampleBuffer() else {
                        videoWriterInput.markAsFinished()
                        videoSourceDrained = true
                        break
                    }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                    var keep = true
                    if let fpsCap, fpsCap > 0 {
                        if lastKept >= 0, pts - lastKept < 1.0 / Double(fpsCap) - 0.001 {
                            keep = false
                        }
                    }
                    if keep {
                        lastKept = pts
                        keptFrames += 1
                        if !videoWriterInput.append(sb) {
                            reader.cancelReading()
                            let appendError = writer.error ?? CompressionError.encodeFailed
                            writer.cancelWriting()
                            finishOnce(.failure(appendError))
                            return
                        }

                        if durationSeconds > 0 {
                            onProgress(min(1, max(0, pts / durationSeconds)))
                        }
                    }
                }
                maybeFinishWriting()
            }

            if let rOut = audioReaderOutput, let wIn = audioWriterInput {
                wIn.requestMediaDataWhenReady(on: mediaQueue) {
                    while wIn.isReadyForMoreMediaData {
                        if shouldCancel() {
                            reader.cancelReading()
                            writer.cancelWriting()
                            try? FileManager.default.removeItem(at: outURL)
                            finishOnce(.failure(CancellationError()))
                            return
                        }
                        guard let sb = rOut.copyNextSampleBuffer() else {
                            wIn.markAsFinished()
                            audioSourceDrained = true
                            break
                        }
                        if !wIn.append(sb) {
                            reader.cancelReading()
                            audioSourceDrained = true
                            maybeFinishWriting()
                            break
                        }

                    }
                    maybeFinishWriting()
                }
            }
        }
    }


    /// finishWriting / continuation 只能触发一次的状态守卫
    private final class PipelineFinishState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var writingMarked = false

        func markWritingIfReady(videoDone: Bool, audioDone: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !writingMarked, videoDone, audioDone else { return false }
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
