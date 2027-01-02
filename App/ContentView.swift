import SwiftUI
import UIKit
import NetworkExtension
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var tunnel = TunnelManager()
    @StateObject private var store = ConfigStore()
    @StateObject private var pinnedTools = PinnedToolsStore()
    @StateObject private var toolHub = AppToolHub()
    @StateObject private var aiStore = AIProviderStore()
    @StateObject private var liveStats = LiveStatsStore.shared
    @StateObject private var homePrefs = HomeCardPrefs.shared
    @State private var showingCustomizeHome = false
    @AppStorage("mengyu.floatingMonitor") private var floatingMonitor = false
    @AppStorage("mengyu.cellularCapGB") private var cellularCapGB = 0.0
    @State private var selectedTab = 0
    @State private var loopback = SharedState.loopbackEnabled
    @State private var showingImport = false
    @State private var showingNoConfigAlert = false
    @State private var editingActiveProfile: ConfigProfile?
    @State private var activeShortcutTool: MengYuTool?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(MotionPrefs.enabledKey) private var motionEnabled = true
    @AppStorage(MotionPrefs.themeKey) private var themeID = MengYuTheme.ocean.rawValue
    @Namespace private var tabIndicator

    private var theme: MengYuTheme { MengYuTheme(rawValue: themeID) ?? .ocean }
    private var motion: MotionEnv { MotionEnv(enabled: motionEnabled, reduceMotion: reduceMotion) }

    @State private var homeMode: ProxyMode = .rule
    @State private var homeTraffic: TrafficSnapshot?
    @State private var homeMemory: MemorySnapshot?
    @State private var homeConnectionCount: Int = 0
    @State private var isHomeVisible = false
    @State private var homePage = 0
    @State private var showConnectErrorDetail = false

    var body: some View {
        TabView(selection: $selectedTab) {
            homeTab
                .tabItem {
                    Label("首页", systemImage: "house.fill")
                }
                .tag(0)

            ProxiesView(tunnel: tunnel, store: store, onGoHome: { selectedTab = 0 })
                .tabItem {
                    Label("代理", systemImage: "square.grid.2x2")
                }
                .tag(1)

            ToolsView(tunnel: tunnel, pinnedStore: pinnedTools, hub: toolHub, aiStore: aiStore)
                .tabItem {
                    Label("工具", systemImage: "briefcase.fill")
                }
                .tag(2)

            ProfilesView(store: store, showingImport: $showingImport, tunnel: tunnel, hub: toolHub, aiStore: aiStore)
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(3)
        }
        .tint(theme.primary)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom) { customTabBar }
        .overlay(alignment: .bottom) {
            if floatingMonitor && tunnel.status == .connected {
                HStack(spacing: 12) {
                    Text("↓ \(ClashAPIClient.formatSpeed(liveStats.traffic?.down ?? 0))")
                    Text("↑ \(ClashAPIClient.formatSpeed(liveStats.traffic?.up ?? 0))")
                    Text("连接 \(liveStats.connections.count)")
                }
                .font(.caption.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 64)
            }
        }
        .overlay(alignment: .top) {
            if let notice = toolHub.latestNotice {
                ChangeNoticeBanner(
                    notice: notice,
                    onRollback: { snapID in
                        toolHub.latestNotice = nil
                        Task { await toolHub.startRollbackPreview(snapshotID: snapID) }
                    },
                    onDismiss: { toolHub.latestNotice = nil }
                )
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toolHub.latestNotice?.id)
        .sheet(item: $toolHub.presentingProposal) { proposal in
            WriteProposalConfirmSheet(proposal: proposal, hub: toolHub)
        }
        .alert("先导入或新建配置", isPresented: $showingNoConfigAlert) {
            Button("去导入") { showingImport = true }
            Button("去配置页") { selectedTab = 3 }
            Button("取消", role: .cancel) {}
        } message: {
            Text("还没有配置。导入订阅 URL、配置文件，或在「配置」页新建保存后，再打开连接。")
        }
        .fullScreenCover(isPresented: $showingImport) {
            ImportView(store: store)
        }
        .fullScreenCover(item: $editingActiveProfile) { profile in
            ProfileEditorView(store: store, profile: profile)
        }
        .alert("连接不了", isPresented: Binding(
            get: { tunnel.alertMessage != nil },
            set: { if !$0 { tunnel.alertMessage = nil } }
        )) {
            Button("去配置页") {
                tunnel.alertMessage = nil
                selectedTab = 3
            }
            Button("好", role: .cancel) { tunnel.alertMessage = nil }
        } message: {
            Text(tunnel.alertMessage ?? "")
        }
        .onAppear {
            store.refresh()
            toolHub.attach(tunnel: tunnel, store: store)
            liveStats.start(tunnel: tunnel)
        }
        .sheet(isPresented: $showingCustomizeHome) {
            CustomizeHomeSheet(prefs: homePrefs)
        }
        .task {
            // 冷启动自动拉起 MCP（开关开着时），不依赖进 MCP 页或连 VPN
            toolHub.attach(tunnel: tunnel, store: store)
            toolHub.ensureServerRunning(reason: "App 冷启动")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                toolHub.ensureServerRunning(reason: "App 回前台")
                ModuleStore.shared.reload()
            }
        }
        .onOpenURL { url in
            // 从「文件」App / 其他 App 分享打开的配置文件
            if url.isFileURL {
                AppLog.log("[导入] 分享打开文件 ext=\(url.pathExtension)")
                store.importFile(at: url)
                selectedTab = 3
            }
        }
    }

    private var customTabBar: some View {
        let items: [(Int, String, String)] = [
            (0, "首页", "house.fill"), (1, "代理", "square.grid.2x2"),
            (2, "工具", "briefcase.fill"), (3, "配置", "slider.horizontal.3")
        ]
        return HStack(spacing: 4) {
            ForEach(items, id: \.0) { item in
                Button {
                    withAnimation(motion.anim(MotionToken.snappy)) { selectedTab = item.0 }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: item.2)
                            .font(.system(size: 19, weight: .semibold))
                            .symbolEffect(.bounce, value: selectedTab == item.0)
                        Text(item.1).font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(selectedTab == item.0 ? theme.primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background {
                        if selectedTab == item.0 {
                            Capsule()
                                .fill(theme.primary.opacity(0.14))
                                .matchedGeometryEffect(id: "tabIndicator", in: tabIndicator)
                        }
                    }
                }
                .buttonStyle(SpringPressStyle(motion: motion))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .background(.ultraThinMaterial)
    }

    private var homeTab: some View {
        NavigationStack {
            VStack(spacing: 10) {
                connectionHeader
                if let error = tunnel.lastError {
                    Button { showConnectErrorDetail = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text("连接失败，点按查看原因").font(.footnote.bold())
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2)
                        }
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    .sheet(isPresented: $showConnectErrorDetail) {
                        ConnectErrorDetailSheet(detail: error)
                    }
                }
                if let message = store.message {
                    HStack(spacing: 8) {
                        Image(systemName: store.messageIsError
                              ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        Text(message)
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(store.messageIsError ? .red : .green)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((store.messageIsError ? Color.red : Color.green).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10))
                }
                // 分页只靠左右滑动 + 底部小圆点，不占首页版面（无分段条）
                TabView(selection: $homePage) {
                    homeCardsPage(0).tag(0)
                    homeCardsPage(1).tag(1)
                    homeToolsPage.tag(2)
                    homeSettingsPage.tag(3)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                HStack(spacing: 6) {
                    ForEach(0..<4, id: \.self) { i in
                        Circle()
                            .fill(i == homePage ? Color.accentColor : Color.secondary.opacity(0.35))
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 2)
                .accessibilityLabel("第 \(homePage + 1) 页，共 4 页，左右滑动切换")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("梦屿")
            .navigationDestination(item: $activeShortcutTool) { tool in
                ToolDestinationView(tool: tool, tunnel: tunnel, hub: toolHub, aiStore: aiStore)
            }
            .onAppear { isHomeVisible = true }
            .onDisappear { isHomeVisible = false }
            .task(id: "\(tunnel.status.rawValue)-\(isHomeVisible)-\(selectedTab)") {
                guard tunnel.status == .connected, isHomeVisible, selectedTab == 0 else {
                    if tunnel.status != .connected {
                        homeTraffic = nil
                        homeMemory = nil
                        homeConnectionCount = 0
                    }
                    return
                }
                await pollHomeLiveStats(includeMode: true)
                while !Task.isCancelled && isHomeVisible && selectedTab == 0 && tunnel.status == .connected {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, isHomeVisible, selectedTab == 0, tunnel.status == .connected else { break }
                    await pollHomeLiveStats(includeMode: false)
                }
            }
        }
    }

    /// 顶部连接状态常驻：状态/计时/开关/出站模式，分页切换不跟着滚走。
    private var connectionHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                MorphingStatusIcon(
                    state: tunnel.status == .connected ? .on
                        : (tunnel.isOn ? .connecting : .off),
                    theme: theme, motion: motion)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(statusText).font(.headline)
                        if tunnel.status == .connected, let connectedDate = tunnel.connectedDate {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(Self.formatDuration(from: connectedDate, to: context.date))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(activeProfileSubtitle)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    if !tunnel.coreVersion.isEmpty {
                        Text("内核：\(tunnel.coreVersion)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if tunnel.isOn && tunnel.status != .connected {
                        DotWaveLoader(theme: theme, motion: motion)
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { tunnel.isOn },
                    set: { value in
                        if value && !store.hasConfig {
                            showingNoConfigAlert = true
                        } else {
                            Task {
                                await tunnel.setEnabled(
                                    value,
                                    configYAML: ConfigStore.currentYAML(),
                                    configName: store.configName,
                                    loopback: loopback)
                            }
                        }
                    }
                ))
                .labelsHidden()
            }
            if tunnel.status == .connected {
                Picker("出站模式", selection: Binding(
                    get: { homeMode },
                    set: { newMode in
                        guard newMode != homeMode else { return }
                        Task { await setHomeMode(newMode) }
                    }
                )) {
                    ForEach(ProxyMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(theme.primary.opacity(0.35), lineWidth: 1))
        .compositingGroup()
    }

    /// 状态/流量页：只放本页归属卡片，一屏左右，不再超长滚动。
    private func homeCardsPage(_ page: Int) -> some View {
        let cards = homePrefs.visible.filter { $0.page == page }
        return ScrollView {
            VStack(spacing: 12) {
                if page == 0 && !toolHub.pendingProposals.isEmpty {
                    pendingProposalsCard
                }
                if cards.isEmpty {
                    MengyuEmptyState(title: "本页卡片已隐藏，可在设置页自定义首页恢复",
                                     systemImage: "rectangle.stack.badge.minus")
                        .padding(.top, 40)
                }
                ForEach(cards) { card in
                    homeCardView(card)
                        .compositingGroup()
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .padding(14)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                        .onTapGesture { openCardDetail(card) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("点按打开\(card.title)详情")
                }
                if page == 0 {
                    ConnectionListCard(stats: liveStats)
                        .compositingGroup()
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                        .onTapGesture { activeShortcutTool = .analytics }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }

    /// 每张卡点进去互动（0.7.2）：进对应详情/工具页，策略延迟去代理页测速。
    private func openCardDetail(_ card: HomeCardID) {
        switch card {
        case .activity: activeShortcutTool = .analytics
        case .network: activeShortcutTool = .diagnostics
        case .externalIP: activeShortcutTool = .leakCheck
        case .bandwidthDNS: break // 带宽/DNS 两张子卡各自处理点按
        case .usage, .ranking: activeShortcutTool = .trafficStats
        case .policyDelay: selectedTab = 1
        case .events: activeShortcutTool = .logBook
        }
    }

    private var pendingProposalsCard: some View {
        HomeCardShell(title: "待你确认的变更（\(toolHub.pendingProposals.count)）",
                      icon: "exclamationmark.shield.fill") {
            ForEach(toolHub.pendingProposals) { item in
                Button {
                    toolHub.presentingProposal = item
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.caller.rawValue)：\(item.title)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(item.summary)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text("去确认")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var homeToolsPage: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Text("快捷工具").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("管理") { selectedTab = 2 }.font(.caption)
                }
                if pinnedTools.pinned.isEmpty {
                    MengyuEmptyState(title: "还没有快捷工具，去工具页添加",
                                     systemImage: "wrench.and.screwdriver")
                        .padding(.top, 40)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10),
                                  GridItem(.flexible(), spacing: 10)],
                        spacing: 10
                    ) {
                        ForEach(pinnedTools.pinned) { tool in
                            Button {
                                activeShortcutTool = tool
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: tool.icon)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(tool.accentColor)
                                        .frame(width: 24)
                                    Text(tool.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 12)
                                .background(Color(.secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(SpringPressStyle(motion: motion))
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }

    private var homeSettingsPage: some View {
        ScrollView {
            VStack(spacing: 12) {
                HomeCardShell(title: "当前配置", icon: "slider.horizontal.3") {
                    if let active = store.activeProfile {
                        Button { selectedTab = 3 } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(active.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("\(active.nodeCount) 节点 · \(active.groupCount) 策略组 · \(ProfilesView.formatBytes(active.byteCount))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("共 \(store.profiles.count) 份")
                                    .font(.caption).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        Button { editingActiveProfile = active } label: {
                            Label("修改编辑当前配置", systemImage: "pencil")
                        }
                    } else {
                        Button { showingImport = true } label: {
                            Label("导入订阅 / 节点 / YAML", systemImage: "square.and.arrow.down")
                        }
                    }
                    Button { showingCustomizeHome = true } label: {
                        Label("自定义首页卡片", systemImage: "rectangle.stack")
                    }
                }
                HomeCardShell(title: "本地回环", icon: "arrow.triangle.2.circlepath") {
                    Toggle("启用本地回环", isOn: $loopback)
                        .onChange(of: loopback) { _, value in
                            SharedState.loopbackEnabled = value
                        }
                    LabeledContent("HTTP 代理", value: "127.0.0.1:\(SharedState.httpPort)")
                    LabeledContent("SOCKS5 代理", value: "127.0.0.1:\(SharedState.socksPort)")
                    LabeledContent("本地控制器", value: "127.0.0.1:\(SharedState.controllerPort)")
                    LabeledContent("回流地址", value: SharedState.loopbackAddress)
                    Text("回环开关在下次连接 VPN 时生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HomeCardShell(title: "界面", icon: "paintpalette") {
                    Toggle("界面动效", isOn: $motionEnabled)
                    Toggle("实时浮窗（应用内速率条）", isOn: $floatingMonitor)
                    HStack {
                        Text("本月流量上限提醒")
                        Spacer()
                        TextField("GB，0 为关", value: $cellularCapGB, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                        Text("GB").foregroundStyle(.secondary)
                    }
                    if cellularCapGB > 0 {
                        let usedGB = Double(liveStats.usage(period: 1).total) / 1_000_000_000
                        Text(usedGB >= cellularCapGB
                             ? "已超上限：本月已用 \(String(format: "%.2f", usedGB)) GB"
                             : "本月已用 \(String(format: "%.2f", usedGB)) / \(cellularCapGB) GB")
                            .font(.caption)
                            .foregroundStyle(usedGB >= cellularCapGB ? .red : .secondary)
                    }
                    Picker("主题色", selection: $themeID) {
                        ForEach(MengYuTheme.allCases) { item in
                            HStack(spacing: 8) {
                                Circle().fill(item.primary).frame(width: 14, height: 14)
                                Text(item.title)
                            }
                            .tag(item.rawValue)
                        }
                    }
                    Text("动效遵循系统「减弱动态效果」设置，开启时自动降级为淡入淡出。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func homeCardView(_ card: HomeCardID) -> some View {
        switch card {
        case .activity:
            ActivityCard(stats: liveStats, theme: theme)
        case .network:
            NetworkCard(stats: liveStats, connected: tunnel.status == .connected) { newMode in
                Task { await setHomeMode(newMode); liveStats.mode = homeMode }
            }
        case .externalIP:
            ExternalIPCard(stats: liveStats)
        case .bandwidthDNS:
            BandwidthDNSCard(stats: liveStats, theme: theme, onMeasureDNS: {
                if let endpoint = tunnel.controllerEndpoint {
                    Task { await liveStats.measureDNSLatency(endpoint: endpoint) }
                }
            }, onTapBandwidth: {
                activeShortcutTool = .trafficStats
            }, onTapDNS: {
                activeShortcutTool = .dnsCache
            })
        case .usage:
            UsageCard(stats: liveStats, theme: theme)
        case .ranking:
            RankingCard(stats: liveStats, theme: theme)
        case .policyDelay:
            PolicyDelayCard(stats: liveStats)
        case .events:
            EventsCard()
        }
    }

    private func pollHomeLiveStats(includeMode: Bool) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        if includeMode, let mode = try? await ClashAPIClient.fetchMode(endpoint: endpoint) {
            homeMode = mode
        }
        async let t = try? ClashAPIClient.fetchTraffic(endpoint: endpoint)
        async let m = try? ClashAPIClient.fetchMemory(endpoint: endpoint)
        async let c = try? ClashAPIClient.fetchConnections(endpoint: endpoint)
        let (tv, mv, cv) = await (t, m, c)
        if let tv { homeTraffic = tv }
        if let mv { homeMemory = mv }
        if let cv { homeConnectionCount = cv.connections.count }
    }

    private func setHomeMode(_ newMode: ProxyMode) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        let old = homeMode
        homeMode = newMode
        do {
            try await ClashAPIClient.setMode(newMode, endpoint: endpoint)
            AppLog.log("[首页] 出站模式切换为 \(newMode.rawValue)")
        } catch {
            homeMode = old
            AppLog.log("[首页] 切换模式失败：\(error.localizedDescription)")
        }
    }

    private var activeProfileSubtitle: String {
        if let active = store.activeProfile {
            return "配置：\(active.name)"
        }
        return store.hasConfig
            ? "配置：\(store.configName.isEmpty ? "未命名" : store.configName)"
            : "还没有配置，先在配置页导入或新建"
    }

    private var statusDotColor: Color {
        if tunnel.isRetryingStaleSession { return .orange }
        switch tunnel.status {
        case .connected: return .green
        case .connecting, .reasserting, .disconnecting: return .orange
        default: return .secondary.opacity(0.5)
        }
    }

    private var statusText: String {
        if tunnel.isRetryingStaleSession { return "自动重试连接中…" }
        switch tunnel.status {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .disconnecting: return "断开中…"
        case .reasserting: return "重连中…"
        case .disconnected: return "未连接"
        case .invalid: return "未连接"
        @unknown default: return "未知状态"
        }
    }

    private static func formatDuration(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
}

struct ImportView: View {
    /// 配置文件类型：扩展名优先，public.text / public.data 兜底放宽。
    static let configTypes: [UTType] = {
        var types: [UTType] = [.json, .plainText, .text, .data]
        for ext in ["yaml", "yml", "conf", "txt"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    @ObservedObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlString = ""
    @State private var urlCustomName = ""
    @State private var pasted = ""
    @State private var pastedCustomName = ""
    @State private var showingFileImporter = false
    @State private var showingErrorAlert = false

    var body: some View {
        NavigationStack {
            Form {
                Section("订阅 URL") {
                    TextField("https://example.com/subscribe", text: $urlString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("配置名称（可选，留空取域名）", text: $urlCustomName)
                    Button(store.busy ? "下载中…" : "下载并保存配置") {
                        Task {
                            await store.importSubscription(
                                urlString: urlString,
                                customName: urlCustomName
                            )
                        }
                    }
                    .disabled(store.busy || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("从文件导入") {
                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("选择配置文件", systemImage: "doc.badge.plus")
                    }
                    Text("支持 Clash YAML、节点链接列表（含 ss / vless / vmess / trojan / hy2 / tuic / anytls / tsubasa://）、base64 订阅文件（.yaml / .yml / .txt / .conf / .json，上限 10MB）。配置名取文件名并独立保存。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("粘贴节点链接或 Clash YAML") {
                    TextField("配置名称（可选，默认「粘贴导入」）", text: $pastedCustomName)
                    TextEditor(text: $pasted)
                        .frame(minHeight: 140)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("导入并保存配置") {
                        store.importPasted(pasted, customName: pastedCustomName)
                    }
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let message = store.message {
                    Section {
                        Text(message).font(.footnote)
                            .foregroundStyle(store.messageIsError ? .red : .primary)
                        if store.messageIsError, let diagnostic = store.lastDiagnostic {
                            Button {
                                UIPasteboard.general.string = diagnostic
                            } label: {
                                Label("复制诊断", systemImage: "doc.on.doc")
                            }
                            Text("诊断只含错误类型、内容长度与首行类型，不含订阅地址和节点凭据，可放心发给开发者。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("导入配置")
            .mengyuEntrance()
            .mengyuTint()
            .onChange(of: store.importSuccessCount) { _, _ in
                // 导入成功自动关闭导入页，配置页与主页显示结果
                dismiss()
            }
            .onChange(of: store.feedbackCount) { _, _ in
                // 失败必须弹窗，不靠 Form 底部小字
                if store.messageIsError { showingErrorAlert = true }
            }
            .alert("导入失败", isPresented: $showingErrorAlert) {
                if let diagnostic = store.lastDiagnostic {
                    Button("复制诊断") { UIPasteboard.general.string = diagnostic }
                }
                Button("好", role: .cancel) {}
            } message: {
                Text(store.message ?? "未知错误")
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: Self.configTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    AppLog.log("[导入] fileImporter 回调，选中 \(urls.count) 个文件")
                    if let url = urls.first { store.importFile(at: url) }
                case .failure(let error):
                    AppLog.log("[导入] fileImporter 失败：\(error.localizedDescription)")
                    store.message = "导入失败：\(ConfigStore.friendlyErrorText(error))"
                    store.messageIsError = true
                    store.feedbackCount += 1
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct LogView: View {
    @ObservedObject var tunnel: TunnelManager
    @State private var segment = 0
    @State private var appText = ""
    @State private var tunnelText = ""

    private var currentText: String { segment == 0 ? appText : tunnelText }

    var body: some View {
        VStack(spacing: 0) {
            Picker("日志类型", selection: $segment) {
                Text("App 日志").tag(0)
                Text("隧道日志").tag(1)
            }
            .pickerStyle(.segmented)
            .padding()
            ScrollView {
                if currentText.isEmpty {
                    MengyuEmptyState(title: "暂无日志", systemImage: "doc.text")
                        .padding()
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(currentText.split(separator: "\n").suffix(400).enumerated()), id: \.offset) { _, line in
                            Text(String(line))
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .padding()
                }
            }
        }
        .navigationTitle("运行日志")
        .mengyuEntrance()
        .mengyuTint()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("拉隧道日志") {
                    Task {
                        await tunnel.fetchExtensionLog(reason: "手动")
                        reload()
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        reload()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    Button {
                        UIPasteboard.general.string = currentText
                    } label: {
                        Label("复制当前日志", systemImage: "doc.on.doc")
                    }
                    .disabled(currentText.isEmpty)
                    if !currentText.isEmpty {
                        ShareLink(item: currentText) {
                            Label("导出日志", systemImage: "square.and.arrow.up")
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        if segment == 0 { AppLog.clear() } else { SharedState.clearLog() }
                        reload()
                    } label: {
                        Label("清空当前日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear { reload() }
    }

    private func reload() {
        appText = AppLog.read()
        tunnelText = SharedState.readLog()
    }
}


/// 连接失败详情：完整原始报错只在这里与日志出现，首页只显示简短中文状态。
struct ConnectErrorDetailSheet: View {
    let detail: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("完整报错").font(.headline)
                    Text(detail).font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("若是配置解析问题，先到「配置」页检查当前配置，或重新导入订阅；原始报错已记入日志。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("连接失败原因")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
