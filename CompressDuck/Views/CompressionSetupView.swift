import SwiftUI
import Photos

/// 压缩设置：3 个场景化极简预设 + 折叠高级选项 + 实时预计可省
struct CompressionSetupView: View {
    var items: [PickedItem]
    var onStart: ([PickedItem], CompressionOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SettingsKeys.skipLivePhoto) private var skipLivePhoto: Bool = true

    private enum CompressMode: String, CaseIterable, Identifiable {
        case quality
        case targetSize
        var id: String { rawValue }
        var title: String {
            self == .quality ? "画质优先" : "体积优先"
        }
    }

    private enum ScenarioPreset: String, CaseIterable, Identifiable {
        case balanced1080
        case keep4K
        case maxSpace720

        var id: String { rawValue }

        var title: String {
            switch self {
            case .balanced1080: return "省心瘦身 · 1080p HEVC"
            case .keep4K: return "保留 4K · 仅降码率"
            case .maxSpace720: return "极致腾空间 · 720p"
            }
        }

        var badge: String? {
            self == .balanced1080 ? "推荐" : nil
        }

        var subtitle: String {
            switch self {
            case .balanced1080: return "画质与体积平衡，适合日常急救清理"
            case .keep4K: return "尽量保住原始清晰度，适合珍贵画面"
            case .maxSpace720: return "最大化释放空间，适合录屏与旧视频"
            }
        }

        var tier: QualityTier {
            switch self {
            case .balanced1080: return .medium
            case .keep4K: return .high
            case .maxSpace720: return .low
            }
        }

        var cap: ResolutionCap {
            switch self {
            case .balanced1080: return .f1080
            case .keep4K: return .uhd
            case .maxSpace720: return .f720
            }
        }

        var format: OutputFormat { .hevc }

        /// medium 档位本身上限即 1080p，因此 (medium, original) 与 (medium, f1080) 等效
        func matches(tier: QualityTier, cap: ResolutionCap, format: OutputFormat) -> Bool {
            guard self.tier == tier && self.format == format else { return false }
            if self == .balanced1080 {
                return cap == .f1080 || cap == .original
            }
            if self == .maxSpace720 {
                return cap == .f720 || cap == .original
            }
            return self.cap == cap
        }
    }

    private struct TargetOption: Identifiable {
        let id: Int
        let label: String
        let bytes: Int64
    }

    @State private var mode: CompressMode = .quality
    @State private var tier: QualityTier = CompressionSetupView.initialTier()
    @State private var cap: ResolutionCap = CompressionSetupView.initialCap()
    @State private var format: OutputFormat = CompressionSetupView.initialFormat()
    @State private var audio: AudioOption = CompressionSetupView.initialAudio()
    @State private var fps: FpsCap = CompressionSetupView.initialFps()
    @State private var preserveHDR: Bool = CompressionSetupView.initialPreserveHDR()
    @State private var targetBytes: Int64 = 25 * 1024 * 1024
    @State private var photoQualityOverride: Double?
    @State private var advancedExpanded = false
    @State private var saveAsDefault = false
    @State private var isStarting = false

    private var hasVideos: Bool { items.contains { $0.kind == .video } }
    private var hasPhotos: Bool { items.contains { $0.kind == .photo } }
    private var livePhotoCount: Int { items.filter(\.isLivePhoto).count }

    private var activePreset: ScenarioPreset? {
        guard mode == .quality, photoQualityOverride == nil, audio == .keep, fps == .original else {
            return nil
        }
        return ScenarioPreset.allCases.first { $0.matches(tier: tier, cap: cap, format: format) }
    }

    private static func initialTier() -> QualityTier {
        QualityTier(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.defaultTier) ?? "") ?? .medium
    }
    private static func initialCap() -> ResolutionCap {
        ResolutionCap(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.defaultCap) ?? "") ?? .original
    }
    private static func initialFormat() -> OutputFormat {
        OutputFormat(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.defaultFormat) ?? "") ?? .hevc
    }
    private static func initialAudio() -> AudioOption {
        AudioOption(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.defaultAudio) ?? "") ?? .keep
    }
    private static func initialFps() -> FpsCap {
        FpsCap(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.defaultFps) ?? "") ?? .original
    }
    private static func initialPreserveHDR() -> Bool {
        UserDefaults.standard.object(forKey: SettingsKeys.preserveHDR) == nil
            ? true
            : UserDefaults.standard.bool(forKey: SettingsKeys.preserveHDR)
    }

    private var totalInput: Int64 {
        items.reduce(Int64(0)) { $0 + $1.size }
    }

    private var hasUnknownSizes: Bool {
        items.allSatisfy { $0.size == 0 } && !items.isEmpty
    }

    private var effectiveOptions: CompressionOptions {
        CompressionOptions(
            tier: tier,
            cap: cap,
            format: format,
            audio: audio,
            fps: fps,
            targetVideoBytes: mode == .targetSize ? targetBytes : nil,
            photoQualityOverride: photoQualityOverride,
            preserveHDR: preserveHDR
        )
    }

    private var estimate: Int64 {
        CompressionOptions.estimate(items: items, options: effectiveOptions)
    }

    private var savingRatio: Double {
        guard totalInput > 0 else { return 0 }
        return max(0, 1 - Double(estimate) / Double(totalInput))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    summaryHeader
                    presetCards
                    if livePhotoCount > 0 {
                        livePhotoNote
                    }
                    advancedSection
                    Label("全程本机处理，不上传、不联网", systemImage: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                        .padding(.top, 4)
                }
                .padding(16)
            }
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("压缩设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { startBar }
        }
    }

    private var summaryHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if hasUnknownSizes {
                    Text("已选 \(items.count) 项 · 大小统计中")
                        .font(.headline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Duck.ink)
                } else {
                    Text("\(Fmt.bytes(totalInput)) → 约 \(Fmt.bytes(estimate))")
                        .font(.headline.weight(.bold).monospacedDigit())
                        .foregroundStyle(Duck.ink)
                        .contentTransition(.numericText())
                    Text("共 \(items.count) 项 · 预计释放 \(Fmt.bytes(max(0, totalInput - estimate)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Duck.muted)
                }
            }
            Spacer(minLength: 0)
            if !hasUnknownSizes && savingRatio > 0 {
                TagBadge("约省 \(Fmt.percent(savingRatio))", Duck.green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .duckCard()
    }

    private var presetCards: some View {
        VStack(spacing: 10) {
            ForEach(ScenarioPreset.allCases) { preset in
                Button {
                    DuckFeedback.selection()
                    withAnimation(reduceMotion ? nil : DuckMotion.snap) {
                        applyPreset(preset)
                    }
                } label: {
                    presetCard(preset)
                }
                .buttonStyle(SquishButtonStyle())
            }
        }
    }

    private func applyPreset(_ preset: ScenarioPreset) {
        mode = .quality
        tier = preset.tier
        cap = preset.cap
        format = preset.format
        audio = .keep
        fps = .original
        photoQualityOverride = nil
    }

    private func presetCard(_ preset: ScenarioPreset) -> some View {
        let isSelected = activePreset == preset
        return HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? Duck.primary : Duck.muted.opacity(0.55))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(preset.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Duck.ink)
                    if let badge = preset.badge {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Duck.duckYellow.opacity(0.35)))
                            .foregroundStyle(Duck.ink)
                    }
                }
                Text(preset.subtitle)
                    .font(.caption)
                    .foregroundStyle(Duck.muted)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text("约省 \(Fmt.percent(estimateRatio(for: preset)))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.green)
                Text("约 \(Fmt.bytes(estimateBytes(for: preset)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Duck.muted)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isSelected ? Duck.primary.opacity(0.05) : Duck.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isSelected ? Duck.primary : Duck.hairline, lineWidth: isSelected ? 1.5 : 0.5)
                )
        )
    }

    private var livePhotoNote: some View {
        Toggle(isOn: $skipLivePhoto) {
            VStack(alignment: .leading, spacing: 4) {
                Text("跳过 \(livePhotoCount) 张实况照片")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.ink)
                Text(skipLivePhoto ? "已默认保护，避免动态片段丢失变为静态图" : "关闭后实况照片会被压成静态图")
                    .font(.caption)
                    .foregroundStyle(Duck.muted)
            }
        }
        .tint(Duck.primary)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Duck.orange.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Duck.orange.opacity(0.24), lineWidth: 0.5)
                )
        )
    }

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $advancedExpanded) {
            VStack(spacing: 12) {
                modeSection
                duckHairline()
                capRow
                duckHairline()
                formatRow
                duckHairline()
                audioRow
                duckHairline()
                fpsRow
                if hasVideos && format == .hevc {
                    duckHairline()
                    Toggle(isOn: $preserveHDR) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("保留 10-bit HDR 色彩")
                                .font(.subheadline)
                                .foregroundStyle(Duck.ink)
                            Text("HEVC 编码时保留 HLG / 杜比视界广色域")
                                .font(.caption)
                                .foregroundStyle(Duck.muted)
                        }
                    }
                    .tint(Duck.primary)
                }
                if hasPhotos {
                    duckHairline()
                    qualitySlider
                }
                duckHairline()
                Toggle("同时设为默认设置", isOn: $saveAsDefault)
                    .font(.subheadline)
                    .tint(Duck.primary)
            }
            .padding(.top, 12)
        } label: {
            HStack {
                Text("高级选项")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Duck.ink)
                Spacer()
                if activePreset == nil {
                    Text("已自定义")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Duck.accent)
                } else {
                    Text("目标体积 / 音轨 / 帧率")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                }
            }
        }
        .tint(Duck.muted)
        .padding(16)
        .duckCard()
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("压缩模式")
                .font(.subheadline)
                .foregroundStyle(Duck.ink)
            Picker("压缩模式", selection: $mode) {
                ForEach(CompressMode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .pickerStyle(.segmented)
            if mode == .targetSize {
                if hasVideos {
                    HStack(spacing: 8) {
                        ForEach(targetOptions()) { opt in
                            Button {
                                DuckFeedback.selection()
                                targetBytes = opt.bytes
                            } label: {
                                Text(opt.label)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        Capsule().fill(
                                            targetBytes == opt.bytes
                                                ? Duck.primary
                                                : Duck.surfaceRaised
                                        )
                                    )
                                    .foregroundStyle(targetBytes == opt.bytes ? .white : Duck.ink)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text("单个视频将尽量压到目标上限；照片仍按当前档位压缩")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("本次选择里没有视频，体积优先只对视频生效")
                        .font(.caption)
                        .foregroundStyle(Duck.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func targetOptions() -> [TargetOption] {
        let mb: Int64 = 1024 * 1024
        return [
            TargetOption(id: 0, label: "10MB", bytes: 10 * mb),
            TargetOption(id: 1, label: "25MB", bytes: 25 * mb),
            TargetOption(id: 2, label: "50MB", bytes: 50 * mb),
            TargetOption(id: 3, label: "100MB", bytes: 100 * mb)
        ]
    }

    private var qualitySlider: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("照片质量细调")
                    .foregroundStyle(Duck.ink)
                Spacer()
                Text("\(Int((photoQualityOverride ?? tier.photoQuality) * 100))%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Duck.muted)
            }
            Slider(
                value: Binding(
                    get: { photoQualityOverride ?? tier.photoQuality },
                    set: { photoQualityOverride = $0 }
                ),
                in: 0.35...0.95
            )
            .tint(Duck.accent)
            .accessibilityLabel("照片质量")
        }
    }

    private var capRow: some View {
        HStack {
            Text("分辨率上限")
            Spacer()
            Picker("分辨率上限", selection: $cap) {
                ForEach(ResolutionCap.allCases) { c in
                    Text(c.title).tag(c)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var formatRow: some View {
        HStack {
            Text("输出格式")
            Spacer()
            Picker("输出格式", selection: $format) {
                ForEach(OutputFormat.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var audioRow: some View {
        HStack {
            Text("音频")
            Spacer()
            Picker("音频", selection: $audio) {
                ForEach(AudioOption.allCases) { a in
                    Text(a.title).tag(a)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var fpsRow: some View {
        HStack {
            Text("帧率上限")
            Spacer()
            Picker("帧率上限", selection: $fps) {
                ForEach(FpsCap.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var startBar: some View {
        Button {
            guard !isStarting else { return }
            DuckFeedback.medium()
            isStarting = true
            if saveAsDefault {
                persistDefaults()
            }
            onStart(items, effectiveOptions)
        } label: {
            HStack(spacing: 8) {
                if isStarting {
                    ProgressView()
                        .tint(.white)
                }
                Text(isStarting ? "正在添加任务" : "开始压缩（\(items.count) 项）")
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .buttonStyle(DuckPrimaryButtonStyle())
        .disabled(isStarting)
        .opacity(isStarting ? 0.7 : 1)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Duck.paper.overlay(alignment: .top) { duckHairline() })
    }

    private func estimateBytes(for preset: ScenarioPreset) -> Int64 {
        let opts = CompressionOptions(tier: preset.tier, cap: preset.cap, format: preset.format)
        return CompressionOptions.estimate(items: items, options: opts)
    }

    private func estimateRatio(for preset: ScenarioPreset) -> Double {
        guard totalInput > 0 else { return 0 }
        return max(0, 1 - Double(estimateBytes(for: preset)) / Double(totalInput))
    }

    private func persistDefaults() {
        let d = UserDefaults.standard
        d.set(tier.rawValue, forKey: SettingsKeys.defaultTier)
        d.set(cap.rawValue, forKey: SettingsKeys.defaultCap)
        d.set(format.rawValue, forKey: SettingsKeys.defaultFormat)
        d.set(audio.rawValue, forKey: SettingsKeys.defaultAudio)
        d.set(fps.rawValue, forKey: SettingsKeys.defaultFps)
        d.set(preserveHDR, forKey: SettingsKeys.preserveHDR)
    }
}
