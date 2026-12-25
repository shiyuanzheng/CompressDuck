import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CompressDuckWidgetBundle: WidgetBundle {
    var body: some Widget {
        CompressionLiveActivity()
    }
}

struct CompressionLiveActivity: Widget {
    private static let duckYellow = Color(red: 1.0, green: 0.773, blue: 0.239)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CompressionActivityAttributes.self) { context in
            lockScreenView(context: context)
                .activityBackgroundTint(Color(red: 0.11, green: 0.10, blue: 0.08).opacity(0.92))
                .activitySystemActionForegroundColor(Self.duckYellow)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.isFinished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                            .foregroundStyle(Self.duckYellow)
                        Text(context.state.isFinished ? "压缩完成" : "压缩中")
                            .font(.caption.weight(.semibold))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(context.state.progress * 100))%")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(Self.duckYellow)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: context.state.progress)
                            .tint(Self.duckYellow)
                        HStack {
                            Text(context.state.isFinished
                                 ? "已完成 \(context.state.completedCount)/\(context.state.totalCount)"
                                 : context.state.currentFilename)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            if context.state.freedBytes > 0 {
                                Text("已腾出 \(formatBytes(context.state.freedBytes))")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Self.duckYellow)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: context.state.isFinished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(Self.duckYellow)
            } compactTrailing: {
                Text("\(Int(context.state.progress * 100))%")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(Self.duckYellow)
            } minimal: {
                Image(systemName: context.state.isFinished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(Self.duckYellow)
            }
        }
    }

    private func lockScreenView(context: ActivityViewContext<CompressionActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: context.state.isFinished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(Self.duckYellow)
                Text(context.state.isFinished ? "压缩鸭 · 已完成" : "压缩鸭 · \(context.attributes.batchLabel)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(context.state.isFinished
                     ? "腾出 \(formatBytes(context.state.freedBytes))"
                     : "\(Int(context.state.progress * 100))%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(Self.duckYellow)
            }
            ProgressView(value: context.state.progress)
                .tint(Self.duckYellow)
            HStack {
                Text(context.state.isFinished
                     ? "共处理 \(context.state.completedCount)/\(context.state.totalCount) 项"
                     : "\(context.state.completedCount)/\(context.state.totalCount) · \(context.state.currentFilename)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer()
                if !context.state.isFinished && context.state.freedBytes > 0 {
                    Text("已腾出 \(formatBytes(context.state.freedBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .padding(14)
    }

    private func formatBytes(_ n: Int64) -> String {
        if n <= 0 { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}
