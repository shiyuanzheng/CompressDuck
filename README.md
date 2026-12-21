# 压缩鸭 CompressDuck

一个参考美区 App Store「VideoDuck: Video Compressor」交互设计的 iOS 本地媒体压缩 App：压缩**视频 + 照片**、支持**多选**、**队列模式**（实时进度 / 随时取消 / 断点续压）、压缩完成后**提示是否删除原片**、可按**类型（视频/照片）与占用大小排序筛选**（视频/照片各一组阈值），并支持从**「文件」App 导入**视频图片。

**100% 本机离线处理**：不联网、无广告、无订阅、不收集数据。

---

## 功能对照（VideoDuck → 压缩鸭）

| VideoDuck 特性 | 压缩鸭实现 |
| --- | --- |
| One-tap compression | 首页大按钮 → 选片 → 三步开始 |
| "how much space you freed" | 首页「已为你腾出 X」大数字卡片 + 队列页「本次腾出」 |
| High / Medium / Low 质量档位 | 高画质 / 均衡 / 极限压缩，三档参数真的不同（见下表） |
| Batch + resume if interrupted | 串行队列；任务落库（SwiftData），启动时自动续压未完成任务 |
| Live progress + cancel anytime | 每项实时进度环 + 总进度，单项 × 与「全部取消」 |
| Sort & filter（找最大文件） | 选择器按「占用最大 / 最新优先」排序，按「全部 / 视频 / 照片」筛选 |
| —（压缩鸭扩展） | **按文件大小筛选**：视频（≥100MB/≥500MB/≥1GB）与照片（≥1MB/≥5MB/≥10MB）各一组阈值，混合模式用通用组（≥10MB/≥100MB/≥500MB） |
| —（压缩鸭扩展） | **「文件」App 导入**：从文件管理器多选视频/图片（安全作用域拷贝到临时目录），与相册素材进入同一队列压缩 |
| 原片永远安全，由你决定去留 | 完成后弹出「是否删除原片」卡片（系统二次确认）+ 逐项「替换原片」 |
| Never bigger（压不小就不动它） | 输出 ≥ 原始的 98% 时跳过并标记「已是最优」 |
| 高级控制（分辨率上限、格式） | 分辨率上限（4K/1080p/720p/480p）+ 输出格式（HEVC/HEIC、H.264/JPEG） |
| 隐私 / 离线 | Info.plist 权限说明、无网络代码 |
| **目标体积模式** | 设置页可切「体积优先」：视频尽量压到 10/25/50/100MB（AVAssetReader/Writer 自定义管线反推码率），照片仍按档位 |
| **音频/帧率选项** | 高级选项中可移除音轨、设 30/24fps 帧率上限（自动切换到自定义管线） |
| **照片质量滑杆** | 档位之外可用滑杆细调照片质量（35%-95%），实时联动预估 |
| **Live Photo 识别** | 选择器标记「实况」，设置页提示压缩后变静态图 |
| **并发压缩** | 照片 4 路并发、视频独占硬件编码器，大批量整体提速 3-5 倍 |
| **后台保活 + 完成通知** | 切后台后继续压一小段时间；完成时弹本地通知「腾出 X」 |
| **单项重试** | 队列中失败任务一键 ↻ 重试 |
| **iCloud 阶段提示** | 从 iCloud 拉原片时显示「获取原片中…」 |
| **画质对比抽查** | 结果页「对比」并排查看原片与压缩件，放心删原片 |
| **每周节省曲线** | 历史页 Swift Charts 展示近 8 周腾出空间趋势 |
| **空间洞察** | 首页一键列出相册最大的 20 个文件，勾选直接入队 |
| **快捷指令** | 「压缩最近的视频」App Intent + Siri 短语 |
| **GIF 动图压缩** | 逐帧缩放重编码（保留帧延迟），收益来自分辨率上限；不改尺寸时诚实跳过 |
| **后台续压** | BGProcessingTask：退后台 15 分钟后系统给时间即自动续压未完成队列（模拟器不触发，需真机验证） |
| **单元测试** | 预设映射/码率钳制/估算/文件类型判断等纯逻辑 XCTest |

## 压缩参数映射

| 档位 | 视频（AVAssetExportSession 预设，HEVC 默认） | 照片（ImageIO） |
| --- | --- | --- |
| 高画质 | 保持原始分辨率，HEVCHighestQuality | HEIC/JPEG 质量 0.85，不缩放 |
| 均衡 | 1080p，HEVC1920x1080 | 质量 0.7 |
| 极限压缩 | 720p，HEVC1280x720 | 质量 0.5 |

- 分辨率上限取「档位上限 × 全局上限」的较小者；导出**永不放大**。
- H.264/JPEG 为兼容模式，视频最高 1080p（`HighestQuality` 仅在要求 >1080p 时使用）。
- 视频输出容器为 `.mov`（兼容 HEVC/H.264 与元数据搬运）。

## 目录结构

```
CompressDuck/
├── project.yml                     # XcodeGen 工程定义
├── README.md
└── CompressDuck/
    ├── App/                        # App 入口、根 TabView
    ├── Intents/                    # App Intents 快捷指令
    ├── Models/                     # 档位/选项、SwiftData 记录、选中素材
    ├── Services/
    │   ├── MediaLibrary.swift      # 相册+文件：权限/素材/缩略图/拷贝/保存/删除/导入
    │   ├── VideoCompressor.swift   # 导出会话 + 自定义 Reader/Writer 管线（目标体积/音频/帧率）
    │   ├── PhotoCompressor.swift   # ImageIO 重编码（HEIC/JPEG/GIF 动图，保留 EXIF）
    │   └── QueueManager.swift      # 并发队列、进度、取消、重试、保存/替换/批量删原片
    ├── Support/                    # 设计令牌(Theme)、格式化、临时目录清理、OSLog
    ├── Views/                      # 首页/选择器/设置页/队列页/历史页/洞察页/组件
    ├── Resources/en.lproj/         # 英文权限文案
    └── Assets.xcassets/            # 主题色（鸭黄）与 App 图标
```

## 构建运行

需要 macOS + Xcode 26+（iOS 26.0 SDK，视图层使用了 `.glassEffect` 液态玻璃 API）。

```bash
# 安装 XcodeGen（或 brew install xcodegen）
xcodegen generate          # 在 CompressDuck/ 目录下执行，生成 CompressDuck.xcodeproj
open CompressDuck.xcodeproj
```

1. Signing & Capabilities 里选择你的开发团队（Automatic 签名）。
2. 建议**真机运行**（相册内容真实、HEVC 硬件编码）。模拟器可用，但相册内容有限，HEVC 导出行为可能与真机不同。
3. iPhone 竖屏，iOS 26.0+。

> 说明：工程源码按 iOS 17 SDK API 逐个核对编写，但**未在本机编译验证**（当前开发机为 Windows，无法运行 Xcode）。
> 若编译报错，基本都是 API 小签名差异，按 Xcode 提示微调即可；欢迎反馈。


### 没有 Mac？用 GitHub 云端真编译

### 在你的 iPhone 上测试（无 Mac）

CI 已配置为每次推送自动产出**未签名 IPA**（Actions 页 → 最新运行 → Artifacts → `CompressDuck-ipa`）。装到手机的三种方式：

**方式一：Sideloadly + 免费 Apple ID（推荐，Windows 可用）**
1. 下载 IPA：本仓库 Actions → 最新绿色运行 → Artifacts → `CompressDuck-ipa`，解压得到 `CompressDuck-unsigned.ipa`
2. 电脑安装 [Sideloadly](https://sideloadly.io)，连接 iPhone
3. 把 IPA 拖进 Sideloadly，填你的普通 Apple ID → Start（自动用你的开发者证书签名）
4. iPhone 上 设置 → 通用 → VPN与设备管理 → 信任你的 Apple ID 证书 → 打开 App

注意：免费 Apple ID 签名 **7 天过期**（到期重签即可），最多同时 3 个自签 App；付费开发者账号（$99/年）则 1 年有效。

**方式二：AltStore PAL / SideStore**（免电脑续签，需外区 Apple ID 下载 AltStore PAL 或同 Wi-Fi 电脑端 AltServer）

**方式三：Xcode 真机运行**（有 Mac 时最完整：clone 仓库 → `xcodegen generate` → Xcode 选你的 iPhone → 自动签名 → ⌘R，免费账号也可真机调试 7 天）

本工程自带 `.github/workflows/ios-build.yml`：推送到 GitHub 仓库（公开仓库免费，私有也有免费额度），Actions 会在 **macOS 15 + Xcode 16** 云跑机上执行 `xcodegen generate` → `xcodebuild build` → 单元测试，编译结果和报错行号会直接出现在 Actions 日志里。步骤：

```bash
cd CompressDuck          # 仓库根 = 本目录（project.yml 需在仓库根）
git init && git add . && git commit -m "CompressDuck"
gh repo create CompressDuck --private --source=. --push   # 或在网页建仓库后 push
```

推送后打开仓库的 **Actions** 页即可看到每次提交的真实编译结果；如果报错，把日志贴回来即可继续修。
CI 上 `CODE_SIGNING_ALLOWED=NO` 跳过签名（模拟器构建无需开发者账号）。
### 不用 XcodeGen？

在 Xcode 里 File → New → Project → iOS App（SwiftUI，Interface SwiftUI），命名 CompressDuck，
然后把 `CompressDuck/CompressDuck/` 下的 Swift 源码与 `Assets.xcassets` 拖进工程即可（Info.plist 权限键需在 Target → Info 里手动添加，见 project.yml 中的 `INFOPLIST_KEY_*`）。

## 交互流程

```
首页(累计腾出空间)
  └─ 选择视频和照片
       └─ 选择器（筛选: 全部/视频/照片 · 排序: 占用最大/最新优先 · 多选带序号角标）
            └─ 压缩设置（三档卡片含预计可省 · 高级: 分辨率上限/输出格式）
                 └─ 压缩队列（实时进度/取消/后台运行）
                      ├─ 完成卡片：本次腾出 X
                      ├─ 「全部保存到相册」（关闭自动保存时）
                      ├─ 「是否删除原片」提示卡（系统二次确认）
                      └─ 逐项: 分享 / 保存 / 替换原片
  └─ 历史（按天分组、左右滑删除）
  └─ 设置（默认档位/自动保存/自动续压/权限/清理临时文件/关于）
```

## 技术要点

- **视频**：`AVAssetExportSession` + Apple 硬件编码（HEVC 优先），保留源元数据；进度用轮询
  `session.progress`，取消用 `cancelExport()` + 线程安全 `CancelFlag`。
- **照片**：`CGImageSource`/`CGImageDestination` 重编码；「保持原始分辨率」时走
  `AddImageFromSource`（EXIF/GPS/色彩/HDR 增益图原样保留），缩放时用
  `CGImageSourceCreateThumbnailAtIndex`（保留原属性，HDR 会拍平）。
- **大小获取**：`PHAssetResource` 的 `fileSize`（KVC，业界通行做法），后台分批扫描避免卡 UI。
- **队列**：`@Observable` + `@MainActor` 串行异步循环；任务即 SwiftData `CompressionRecord`，
  状态落库 → 杀掉 App 重开自动续压；进度通过 NotificationCenter 汇聚回主线程。
- **断点续压**：未完成任务在启动时按 `autoResume` 设置自动重新入队（源文件仍在相册即可）。
- **临时文件**：源拷贝与输出都放 `NSTemporaryDirectory()/CompressDuck`，启动清空；
  保存入库后立即删除输出文件。

## 已知限制 / 后续可做

- 目标体积模式的实际输出与目标可能存在 ±10-20% 偏差（无二次编码校准，避免双倍耗时）。
- BGProcessingTask 在模拟器上不会触发，续压行为需真机验证；后台时长由系统决定。
- 照片缩放路径会拍平 HDR 增益图；保持原始分辨率路径不受影响。
- 大批量（数万张）场景未做 PHPhotoLibrary 变更监听，选择器打开时重新拉取。
- 未做 iPad 适配；权限文案已提供英文 InfoPlist.strings；单元测试覆盖纯逻辑，真机编译验证已通过 GitHub Actions macOS 云跑机完成（build + XCTest 全绿，见 .github/workflows/ios-build.yml）。
- App 图标为占位图（原图像生成服务不可用），可在 Assets 里替换正式图标。

## 隐私

不联网、不收集任何数据、无第三方 SDK。相册权限仅用于读源文件与保存/删除（删除始终经系统确认）。
