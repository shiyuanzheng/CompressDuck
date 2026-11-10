import SwiftUI
import Photos

/// 压缩设置：模式（画质/体积优先）+ 档位卡片 + 高级选项 + 开始按钮
struct CompressionSetupView: View {
    var items: [PickedItem]
    var onStart: ([PickedItem], CompressionOptions) -> Void

    @Environment(\.dismiss) private var dismiss

    private enum CompressMode: String, CaseIterable, Identifiable {
        case quality
        case targetSize
        var id: String { rawValue }
        var title: String {
            if self == .quality { return "画质优先" }
            return "体积优先（视频压到目标大小）"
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
    @State private var targetBytes: Int64 = 25 * 1024 * 1024
    @State private var photoQualityOverride: Double?

    private var hasVideos: Bool {
        items.contains { $0.kind == .video }
    }

    private var hasPhotos: Bool {
        items.contains { $0.kind == .photo }
    }

    private var hasLivePhotos: Bool {
        items.contains { $0.isLivePhoto }
    }

    private static func initialTier() -> QualityTier {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultTier) ?? ""
        return QualityTier(rawValue: raw) ?? .medium
    }
    private static func initialCap() -> ResolutionCap {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultCap) ?? ""
        return ResolutionCap(rawValue: raw) ?? .original
    }
    private static func initialFormat() -> OutputFormat {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultFormat) ?? ""
        return OutputFormat(rawValue: raw) ?? .hevc
    }
    private static func initialAudio() -> AudioOption {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultAudio) ?? ""
        return AudioOption(rawValue: raw) ?? .keep
    }
    private static func initialFps() -> FpsCap {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultFps) ?? ""
        return FpsCap(rawValue: raw) ?? .original
    }

    private var totalInput: Int64 {
        items.reduce(Int64(0)) { acc, p in acc + p.size }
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
            photoQualityOverride: photoQualityOverride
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
                    modeSection
                    if hasPhotos {
                        qualitySlider
                    }
                    advancedSection
                    if hasLivePhotos {
                        livePhotoNote
                    }
                    Label("全部在本机压缩，不上传、不联网", systemImage: "lock.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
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
        VStack(alignment: .leading, spacing: 4) {
            if hasUnknownSizes {
                Text("已选 \(items.count) 项 · 大小统计中…")
                    .font(.headline)
            } else {
                Text("已选 \(items.count) 项 · 原始共 \(Fmt.bytes(totalInput))")
                    .font(.headline)
            }
            Text("预计输出 ≈ \(Fmt.bytes(estimate))，可省 \(Fmt.percent(savingRatio))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.accentColor.opacity(0.18))
        )
    }

    private var modeSection: some View {
        VStack(spacing: 0) {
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
                                targetBytes = opt.bytes
                            } label: {
                                Text(opt.label)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(
                                            targetBytes == opt.bytes
                                                ? Color.accentColor
                                                : Color(.tertiarySystemFill)
                                        )
                                    )
                                    .foregroundStyle(targetBytes == opt.bytes ? Color.black : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 10)
                    Text("视频将尽量压到目标体积；照片仍按下方档位压缩")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } else {
                    Text("本次选择里没有视频，体积优先只对视频生效")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(mode == .targetSize ? Duck.yellow.opacity(0.16) : Color(.secondarySystemGroupedBackground))
        )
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("照片质量细调")
                Spacer()
                Text("\(Int((photoQualityOverride ?? tier.photoQuality) * 100))%")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { photoQualityOverride ?? tier.photoQuality },
                    set: { photoQualityOverride = $0 }
                ),
                in: 0.35...0.95
            )
            .tint(Color.accentColor)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var tierCards: some View {
        VStack(spacing: 10) {
            ForEach(QualityTier.allCases) { t in
                Button {
                    tier = t
                    photoQualityOverride = nil
                } label: {
                    tierCard(t)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tierCard(_ t: QualityTier) -> some View {
        HStack(spacing: 12) {
            Image(systemName: tier == t ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(tier == t ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                Text(t.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("省 ~\(Fmt.percent(estimateRatio(t)))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.green)
                Text("≈ \(Fmt.bytes(estimateFor(t)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemGroupedBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.accentColor, lineWidth: 2)
                        .opacity(tier == t ? 1 : 0)
                )
        )
    }

    private var livePhotoNote: some View {
        Label("实况照片将被压缩为静态图片（Live Photo 动态部分不保留）", systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.1)))
    }

    private var advancedSection: some View {
        DisclosureGroup {
            VStack(spacing: 0) {
                capRow
                Divider()
                formatRow
                Divider()
                audioRow
                Divider()
                fpsRow
            }
            .padding(.top, 10)
        } label: {
            Text("高级选项")
                .font(.subheadline.weight(.semibold))
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemGroupedBackground))
        )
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

    @State private var isStarting = false

    private var startBar: some View {
        Button {
            guard !isStarting else { return }
            isStarting = true
            persistDefaults()
            onStart(items, effectiveOptions)
        } label: {
            HStack(spacing: 8) {
                if isStarting {
                    ProgressView()
                        .tint(Duck.ink)
                }
                Text(isStarting ? "正在添加任务…" : "开始压缩（\(items.count) 项 · 预计输出 ≈ \(Fmt.bytes(estimate))）")
                    .fixedSize()
            }
        }
        .buttonStyle(DuckPrimaryButtonStyle())
        .disabled(isStarting)
        .opacity(isStarting ? 0.7 : 1)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func estimateFor(_ t: QualityTier) -> Int64 {
        var opts = effectiveOptions
        opts.tier = t
        opts.photoQualityOverride = nil
        return CompressionOptions.estimate(items: items, options: opts)
    }

    private func estimateRatio(_ t: QualityTier) -> Double {
        guard totalInput > 0 else { return 0 }
        return max(0, 1 - Double(estimateFor(t)) / Double(totalInput))
    }

    private func persistDefaults() {
        let d = UserDefaults.standard
        d.set(tier.rawValue, forKey: SettingsKeys.defaultTier)
        d.set(cap.rawValue, forKey: SettingsKeys.defaultCap)
        d.set(format.rawValue, forKey: SettingsKeys.defaultFormat)
        d.set(audio.rawValue, forKey: SettingsKeys.defaultAudio)
        d.set(fps.rawValue, forKey: SettingsKeys.defaultFps)
    }
}
