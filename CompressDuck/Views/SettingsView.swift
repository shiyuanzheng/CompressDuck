import SwiftUI
import SwiftData
import Photos
import PhotosUI

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @AppStorage(SettingsKeys.defaultTier) private var defaultTier: String = QualityTier.medium.rawValue
    @AppStorage(SettingsKeys.defaultCap) private var defaultCap: String = ResolutionCap.original.rawValue
    @AppStorage(SettingsKeys.defaultFormat) private var defaultFormat: String = OutputFormat.hevc.rawValue
    @AppStorage(SettingsKeys.autoSave) private var autoSave: Bool = true
    @AppStorage(SettingsKeys.autoResume) private var autoResume: Bool = true
    @AppStorage(SettingsKeys.skipLivePhoto) private var skipLivePhoto: Bool = true
    @AppStorage(SettingsKeys.preserveHDR) private var preserveHDR: Bool = true

    @State private var authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var showCleanedAlert = false

    var body: some View {
        NavigationStack {
            Form {
                Section("默认压缩参数") {
                    Picker("画质档位", selection: $defaultTier) {
                        ForEach(QualityTier.allCases) { t in
                            Text(t.title).tag(t.rawValue)
                        }
                    }
                    Picker("分辨率上限", selection: $defaultCap) {
                        ForEach(ResolutionCap.allCases) { c in
                            Text(c.title).tag(c.rawValue)
                        }
                    }
                    Picker("输出格式", selection: $defaultFormat) {
                        ForEach(OutputFormat.allCases) { f in
                            Text(f.title).tag(f.rawValue)
                        }
                    }
                }
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)

                Section {
                    Toggle("压缩后自动保存到相册", isOn: $autoSave)
                    Toggle("启动时继续未完成任务", isOn: $autoResume)
                    Toggle("跳过实况照片", isOn: $skipLivePhoto)
                    Toggle("视频保留 10-bit HDR 色彩", isOn: $preserveHDR)
                } footer: {
                    Text("关闭自动保存时，压缩结果会留在任务页。开启跳过实况照片可避免动态视频片段丢失；HEVC 高效格式支持保留 HDR 广色域。")
                        .foregroundStyle(Duck.muted)
                }
                .tint(Duck.primary)
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)

                Section("相册权限") {
                    HStack {
                        Text("状态")
                        Spacer()
                        Text(authText)
                            .foregroundStyle(Duck.muted)
                    }
                    if authStatus == .limited {
                        Button("添加更多可访问照片") {
                            presentLimitedPicker()
                        }
                        .foregroundStyle(Duck.accent)
                        Button("去系统设置修改权限") {
                            AppActions.openSystemSettings()
                        }
                        .foregroundStyle(Duck.accent)
                    } else if authStatus == .denied || authStatus == .restricted {
                        Button("去系统设置授权") {
                            AppActions.openSystemSettings()
                        }
                        .foregroundStyle(Duck.accent)
                    }
                }
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)

                Section("存储维护") {
                    Button("清理临时文件") {
                        CleanupService.cleanLeftovers(in: modelContext)
                        DuckFeedback.light()
                        showCleanedAlert = true
                    }
                    .foregroundStyle(Duck.accent)
                }
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)

                Section {
                    LabeledContent("版本") {
                        Text(versionText)
                            .monospacedDigit()
                            .foregroundStyle(Duck.muted)
                    }
                    LabeledContent("处理方式", value: "100% 本机离线")
                    LabeledContent("数据收集", value: "无")
                } header: {
                    Text("关于")
                } footer: {
                    Text("全程本机处理，不上传、不联网。高效格式体积更小，通用格式兼容性更好。")
                        .foregroundStyle(Duck.muted)
                }
                .listRowBackground(Duck.surface)
                .listRowSeparatorTint(Duck.hairline)
            }
            .scrollContentBackground(.hidden)
            .background(Duck.paper.ignoresSafeArea())
            .navigationTitle("设置")
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            }
            .alert("已清理临时文件", isPresented: $showCleanedAlert) {
                Button("好的", role: .cancel) {}
            }
        }
    }

    private var authText: String {
        switch authStatus {
        case .authorized: return "完全访问"
        case .limited: return "仅限所选照片"
        case .notDetermined: return "未授权"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        @unknown default: return "未知"
        }
    }

    private func presentLimitedPicker() {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard let root = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
    }

    private var versionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }
}
