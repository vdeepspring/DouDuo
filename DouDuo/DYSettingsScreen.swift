import SwiftUI

/// 设置。只放不常改、又没有唯一正确答案的偏好；跟当前视频有关的操作在长按视频的菜单里，不在这里重复。
/// 相关的几项收进子页，一屏半能看完。
struct DYSettingsScreen: View {
    /// 清缓存后让宿主把当前视频重新挂回播放器
    var onCacheCleared: () -> Void = {}
    var offlineCandidateSource: ((Int) async throws -> [DYAweme])?
    var offlineInteractionBridge: DouyinBridge?

    @Environment(\.dismiss) private var dismiss
    @AppStorage(DYVideoQuality.wifiKey) private var wifiQuality = DYVideoQuality.auto.rawValue
    @AppStorage(DYVideoQuality.cellularKey) private var cellularQuality = DYVideoQuality.auto.rawValue
    @AppStorage(DYLaunchMute.key) private var launchMuted = false
    @AppStorage(DYAutoPiP.storageKey) private var autoPiP = false
    @AppStorage("douyin_danmaku_v1") private var danmakuEnabled = true
    @AppStorage(DYFeedExtras.shortOnlyKey) private var shortOnly = 0
    @AppStorage(DYFeedExtras.portraitOnlyKey) private var portraitOnly = false
    @AppStorage(DYDMNotificationSettings.notifyKey) private var dmNotifications = true
    @State private var cacheBytes: Int64?
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Wi-Fi 清晰度", selection: $wifiQuality) {
                        ForEach(DYVideoQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .accessibilityIdentifier("settings.quality.wifi")
                    Picker("蜂窝数据清晰度", selection: $cellularQuality) {
                        ForEach(DYVideoQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .accessibilityIdentifier("settings.quality.cellular")
                    Toggle("打开时静音", isOn: $launchMuted)
                        .accessibilityIdentifier("settings.launch.muted")
                    Toggle("离开时自动画中画", isOn: $autoPiP)
                        .accessibilityIdentifier("settings.autoPip")
                    NavigationLink { DYDanmakuSettingsScreen() } label: {
                        LabeledContent("弹幕", value: danmakuEnabled ? "开" : "关")
                    }
                    .accessibilityIdentifier("settings.danmaku")
                } header: { Text("播放") }

                Section {
                    Picker("只刷短视频", selection: $shortOnly) {
                        ForEach(DYFeedExtras.shortOnlyChoices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .accessibilityIdentifier("settings.feed.shortOnly")
                    Toggle("竖屏时只放竖屏视频", isOn: $portraitOnly)
                        .accessibilityIdentifier("settings.portrait.only")
                    NavigationLink("内容过滤") { DYFeedFilterScreen() }
                        .accessibilityIdentifier("settings.feed.filter")
                    NavigationLink("实验功能") { DYExperimentSettingsScreen() }
                        .accessibilityIdentifier("settings.experiments")
                } header: { Text("推荐") } footer: {
                    Text("只跳过不符合的视频，图文和直播照常显示。选了短视频时长后，横着看也只放横屏视频。")
                }

                Section {
                    Toggle("新私信横幅", isOn: $dmNotifications)
                        .accessibilityIdentifier("settings.dm.notify")
                } header: { Text("私信") }

                Section {
                    NavigationLink("离线视频") {
                        DYOfflineDownloadScreen(candidateSource: offlineCandidateSource, interactionBridge: offlineInteractionBridge)
                    }
                    .accessibilityIdentifier("settings.cache.offline")
                    NavigationLink { DYStorageScreen(onCleared: onCacheCleared) } label: {
                        LabeledContent("储存空间") {
                            if let cacheBytes {
                                Text(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)).monospacedDigit()
                            } else {
                                ProgressView()
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.storage")
                } header: { Text("储存") }

                Section {
                    Button { openURL(DDUpdateChecker.issuesURL) } label: {
                        LabeledContent {
                            Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        } label: { Text("问题反馈").foregroundStyle(Color.primary) }
                    }
                    .accessibilityIdentifier("settings.feedback")
                    NavigationLink { DDAboutScreen() } label: {
                        LabeledContent("关于抖多多", value: DDUpdateChecker.currentVersion)
                    }
                    .accessibilityIdentifier("douyin.about.entry")
                } header: { Text("帮助") }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("settings.done")
                }
            }
            .task { await loadCacheSize() }
        }
    }

    /// 只算缓存（视频 + 离线 + 图片 + 网页数据），不含 App 本体
    private func loadCacheSize() async {
        guard let u = try? await DYStorageFiles.shared.scan() else { return }
        cacheBytes = [.video, .offline, .images, .web].reduce(Int64(0)) { $0 + (u.categories[$1] ?? 0) }
    }
}

/// 设置 › 弹幕
struct DYDanmakuSettingsScreen: View {
    @AppStorage("douyin_danmaku_v1") private var enabled = true
    @AppStorage(DYDanmakuPolicy.densityKey) private var density = DYDanmakuPolicy.Density.standard.rawValue
    @AppStorage(DYDanmakuStyle.fontSizeKey) private var fontSize = DYDanmakuStyle.defaultFontSize
    @AppStorage(DYDanmakuStyle.opacityKey) private var opacity = DYDanmakuStyle.defaultOpacity

    var body: some View {
        Form {
            Section {
                Toggle("显示弹幕", isOn: $enabled)
                    .accessibilityIdentifier("douyin.danmaku.enabled")
            } footer: {
                Text("长按视频，在菜单里选「发弹幕」。")
            }
            if enabled {
                Section {
                    Picker("弹幕密度", selection: $density) {
                        ForEach(DYDanmakuPolicy.Density.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .accessibilityIdentifier("douyin.danmaku.density")
                    LabeledContent("字号") {
                        Slider(value: $fontSize, in: DYDanmakuStyle.fontSizeRange, step: 1) { Text("字号") }
                            .accessibilityValue("\(Int(fontSize.rounded())) 点")
                            .accessibilityIdentifier("douyin.danmaku.fontSize")
                    }
                    LabeledContent("不透明度") {
                        Slider(value: $opacity, in: DYDanmakuStyle.opacityRange, step: 0.05) { Text("不透明度") }
                            .accessibilityValue("\(Int((opacity * 100).rounded()))%")
                            .accessibilityIdentifier("douyin.danmaku.opacity")
                    }
                }
            }
        }
        .navigationTitle("弹幕")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 设置 › 实验功能
struct DYExperimentSettingsScreen: View {
    @AppStorage(DYOpenDy.preferenceKey) private var appFeed = DYOpenDy.defaultOn
    @AppStorage(DYSmoothMotion.key) private var smoothMotion = false
    @AppStorage(DYVideoUpscale.key) private var upscale = false
    @AppStorage(DYVideoUpscale.fastKey) private var upscaleFast = false
    @AppStorage(DYSmoothMotion.hudKey) private var smoothHUD = false

    var body: some View {
        Form {
            Section {
                Toggle("App 推荐（OpenDy）", isOn: $appFeed)
                    .accessibilityIdentifier("settings.feed.opendy")
                if appFeed { DYOpenDyLoginRow() }
            } header: { Text("推荐") } footer: {
                Text("默认关闭，用网页推荐。打开后可能让抖音登录失效，需要重新登录。OpenDy 会向抖音注册匿名设备，并使用你的抖音登录按账号推荐。没登录时推荐不带账号，取不到时切回网页推荐。")
            }

            Section {
                Toggle("视频补帧", isOn: $smoothMotion)
                    .disabled(!DYFrameMixer.supported)
                    .accessibilityIdentifier("settings.smooth")
                Toggle("视频超分", isOn: $upscale)
                    .disabled(!DYFrameUpscaler.supported)
                    .accessibilityIdentifier("settings.upscale")
                if upscale, DYFrameUpscaler.supported {
                    Toggle("50、60 帧视频也超分", isOn: $upscaleFast)
                        .accessibilityIdentifier("settings.upscale.fast")
                }
                if smoothMotion && DYFrameMixer.supported || upscale && DYFrameUpscaler.supported {
                    Toggle("显示处理状态", isOn: $smoothHUD)
                        .accessibilityIdentifier("settings.smooth.hud")
                }
            } header: { Text("画面") } footer: {
                Text(DYFrameMixer.supported || DYFrameUpscaler.supported
                     ? "补帧把 30 帧的视频补到 60 帧；超分把画面放大到 1.5 倍，边缘和文字更清楚。可以同时开，会更费电。2K、4K 视频不处理，低电量模式、手机发热或算不过来时放原画。"
                     : "这台设备不支持补帧和超分。")
            }
        }
        .navigationTitle("实验功能")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 设置 › 内容过滤
struct DYFeedFilterScreen: View {
    @AppStorage(DYHashtagFilter.storageKey) private var blockedHashtags = ""
    @AppStorage(DYFeedExtras.liveKey) private var live = true
    @AppStorage(DYFeedExtras.adKey) private var ads = true
    @AppStorage(DYFeedExtras.productKey) private var product = true

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    DYHashtagFilterScreen(currentTags: [], embedded: true)
                } label: {
                    let n = DYHashtagFilter(rawValue: blockedHashtags).tags.count
                    LabeledContent("屏蔽关键词", value: n == 0 ? "未设置" : "\(n) 个")
                }
                .accessibilityIdentifier("douyin.hashtags.manage")
            }
            Section {
                Toggle("直播间", isOn: $live)
                    .accessibilityIdentifier("settings.feed.live")
                Toggle("广告", isOn: $ads)
                    .accessibilityIdentifier("settings.feed.ads")
                Toggle("视频里的商品链接", isOn: $product)
                    .accessibilityIdentifier("settings.feed.product")
            } header: { Text("在推荐中显示") }
        }
        .navigationTitle("内容过滤")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 设置图标块只用这 5 个系统色（苹果设置同款），按分组定色，不一行一个色
enum DDSettingTint {
    static let gray = Color(uiColor: .systemGray)
    static let blue = Color(uiColor: .systemBlue)
    static let orange = Color(uiColor: .systemOrange)
    static let green = Color(uiColor: .systemGreen)
    static let red = Color(uiColor: .systemRed)
}

/// 设置行：苹果「设置」同款 29pt 渐变圆角图标块（白图标）+ 标题 / 小字说明 + 右侧控件（与 GuoDuo 同款）。
/// `tint` 只传 DDSettingTint 这 5 个色，同一分组用同一色。
struct DDSettingRow<Trailing: View>: View {
    let icon: String
    let tint: Color
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.subheadline.weight(.medium)).dynamicTypeSize(...DynamicTypeSize.xLarge)
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).foregroundStyle(.primary).layoutPriority(1)
                if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.vertical, 2)
    }
}

/// 关于：版本、本版更新内容、开源仓库
struct DDAboutScreen: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var showNotes = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image("FamilyDouDuo").resizable().scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    Text("抖多多").font(.title2.weight(.bold))
                    Text("版本 \(DDAppVersion.display)")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("douyin.about.version")
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            Section {
                Button { showNotes = true } label: {
                    DDSettingRow(icon: "sparkles", tint: DDSettingTint.blue, title: "本版更新内容") { link }
                }
                .accessibilityIdentifier("douyin.about.notes")
                Button { openURL(DDUpdateChecker.repoURL) } label: {
                    DDSettingRow(icon: "chevron.left.forwardslash.chevron.right", tint: DDSettingTint.gray, title: "抖多多开源仓库",
                                 subtitle: DDUpdateChecker.repo) { link }
                }
                .accessibilityIdentifier("douyin.about")
            } header: { Text("版本") }
            Section {
                Button { openURL(DDUpdateChecker.upstreamURL) } label: {
                    DDSettingRow(icon: "person.fill", tint: DDSettingTint.gray, title: "原作者 81199000",
                                 subtitle: "抖多 DouDuo") { link }
                }
                .accessibilityIdentifier("douyin.about.upstream")
                Button { openURL(DDUpdateChecker.licenseURL) } label: {
                    DDSettingRow(icon: "doc.text.fill", tint: DDSettingTint.gray, title: "开源许可", subtitle: "GPL-3.0") { link }
                }
                .accessibilityIdentifier("douyin.about.license")
            } header: { Text("出处") } footer: {
                Text("抖多多是在抖多 DouDuo \(DDUpdateChecker.upstreamVersion) 基础上修改的版本，不是原作者发布的，也与抖音官方无关。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showNotes) {
            DDReleaseNotesSheet(mode: .whatsNew(DDUpdateChecker.currentVersion))
        }
    }

    private var link: some View {
        Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
    }
}

extension EnvironmentValues {
    @Entry var dyOpenSettings: DYOpenSettingsAction? = nil
}

/// 「打开设置」。裸闭包放进环境，首页每次重算都算「变了」，所有视频页跟着重算；
/// 包一层并永远相等，就只在有 / 没有之间变化时才通知。动作只改宿主的 @State，用旧的那份也一样。
struct DYOpenSettingsAction: Equatable {
    let open: () -> Void
    static func == (a: Self, b: Self) -> Bool { true }
}
