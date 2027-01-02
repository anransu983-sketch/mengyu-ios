import NetworkExtension
import SwiftUI
import UIKit

// MARK: - 工具注册与首屏快捷固定（只放真实已实现的工具，不做假入口）

enum MengYuToolCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case current = "当前状态"
    case saved = "已保存数据"
    case aiLink = "AI 与联动"

    var id: String { rawValue }
}

enum MengYuTool: String, CaseIterable, Identifiable, Hashable {
    case aiAssistant
    case modules
    case mcp
    case analytics
    case rules
    case ruleMatch
    case dns
    case logs
    case recentRequests
    case dnsCache
    case diagnostics
    case tempRules
    case trafficStats
    case logBook
    case leakCheck
    case performance
    case scenes
    case probe
    case help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aiAssistant: return "AI 助手"
        case .modules: return "模块与改包"
        case .mcp: return "MCP 服务"
        case .analytics: return "流量与连接分析"
        case .rules: return "规则与命中"
        case .ruleMatch: return "规则诊断"
        case .dns: return "DNS 查询与追踪"
        case .logs: return "运行日志"
        case .recentRequests: return "最近请求"
        case .dnsCache: return "DNS 缓存"
        case .diagnostics: return "网络诊断"
        case .tempRules: return "临时规则"
        case .trafficStats: return "流量统计"
        case .logBook: return "日志簿"
        case .leakCheck: return "泄漏检测"
        case .performance: return "性能记录"
        case .scenes: return "网络场景"
        case .probe: return "实用探测"
        case .help: return "帮助与关于"
        }
    }

    var subtitle: String {
        switch self {
        case .aiAssistant: return "OpenAI 兼容接口对话与实时网络诊断"
        case .modules: return "MITM 抓包改包、AI 写模块去广告"
        case .mcp: return "向 Claude Code / Codex / Antigravity 暴露只读工具"
        case .analytics: return "实时速率、活跃连接、出口与域名统计"
        case .rules: return "已加载分流规则与实时命中排行"
        case .ruleMatch: return "测试域名/IP 会命中哪条规则与出口"
        case .dns: return "实时 DNS 查询、命中上游与缓存状态"
        case .logs: return "查看与导出 App 日志和隧道内核日志"
        case .recentRequests: return "内核连接记录，带状态/流量/策略/协议过滤"
        case .dnsCache: return "查询记录与 TTL 过期倒计时"
        case .diagnostics: return "接口、DNS、直连/代理、UDP 与吞吐量测试"
        case .tempRules: return "连接时优先匹配的临时分流规则"
        case .trafficStats: return "按主机/策略汇总，排序导出清空"
        case .logBook: return "按日分组的事件与警告"
        case .leakCheck: return "出口 IP 与 STUN 拦截真实检查"
        case .performance: return "内存/峰值速率快照记录"
        case .scenes: return "配置+出站模式一键切换"
        case .probe: return "端口扫描与 WHOIS 查询"
        case .help: return "常见问题与配置参数速查"
        }
    }

    var icon: String {
        switch self {
        case .aiAssistant: return "sparkles"
        case .modules: return "puzzlepiece.extension"
        case .mcp: return "network.badge.shield.half.filled"
        case .analytics: return "chart.bar.xaxis"
        case .rules: return "list.bullet.rectangle"
        case .ruleMatch: return "point.3.connected.trianglepath.dotted"
        case .dns: return "magnifyingglass.circle"
        case .logs: return "doc.text"
        case .recentRequests: return "list.bullet.rectangle.portrait"
        case .dnsCache: return "tray.full"
        case .diagnostics: return "stethoscope"
        case .tempRules: return "list.bullet.rectangle"
        case .trafficStats: return "chart.pie"
        case .logBook: return "book"
        case .leakCheck: return "shield.lefthalf.filled"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .scenes: return "rectangle.stack"
        case .probe: return "dot.radiowaves.left.and.right"
        case .help: return "questionmark.circle"
        }
    }

    var category: MengYuToolCategory {
        switch self {
        case .aiAssistant, .modules, .mcp: return .aiLink
        case .analytics, .rules, .ruleMatch, .dns, .recentRequests, .dnsCache,
             .diagnostics, .tempRules: return .current
        case .logs, .trafficStats, .logBook, .performance: return .saved
        case .leakCheck, .scenes, .probe, .help: return .current
        }
    }

    var accentColor: Color {
        switch self {
        case .aiAssistant: return .purple
        case .modules: return .pink
        case .mcp: return .mint
        case .analytics: return .blue
        case .rules: return .indigo
        case .ruleMatch: return .teal
        case .dns: return .orange
        case .logs: return .gray
        case .recentRequests: return .blue
        case .dnsCache: return .teal
        case .diagnostics: return .red
        case .tempRules: return .orange
        case .trafficStats: return .indigo
        case .logBook: return .brown
        case .leakCheck: return .green
        case .performance: return .purple
        case .scenes: return .cyan
        case .probe: return .pink
        case .help: return .gray
        }
    }
}

@MainActor
final class PinnedToolsStore: ObservableObject {
    private static let key = "mengyu.pinnedTools.v1"
    private static let defaultTools: [MengYuTool] = [.aiAssistant, .mcp, .analytics, .ruleMatch, .dns, .logs]

    @Published var pinned: [MengYuTool]

    init() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.key) {
            let decoded = saved.compactMap(MengYuTool.init(rawValue:))
            pinned = decoded
        } else {
            pinned = Self.defaultTools
        }
    }

    func isPinned(_ tool: MengYuTool) -> Bool {
        pinned.contains(tool)
    }

    func restoreDefault() {
        pinned = Self.defaultTools
        UserDefaults.standard.set(pinned.map(\.rawValue), forKey: Self.key)
    }

    func toggle(_ tool: MengYuTool) {
        if let idx = pinned.firstIndex(of: tool) {
            pinned.remove(at: idx)
        } else {
            pinned.append(tool)
        }
        UserDefaults.standard.set(pinned.map(\.rawValue), forKey: Self.key)
    }
}

/// 统一的工具目标路由视图（首页快捷入口与工具页共用）。
struct ToolDestinationView: View {
    let tool: MengYuTool
    @ObservedObject var tunnel: TunnelManager
    @ObservedObject var hub: AppToolHub
    @ObservedObject var aiStore: AIProviderStore

    var body: some View {
        switch tool {
        case .aiAssistant:
            AIAssistantView(hub: hub, providerStore: aiStore)
        case .modules:
            ModulesView()
        case .mcp:
            MCPView(hub: hub)
        case .analytics:
            ConnectionsAnalyticsView(tunnel: tunnel)
        case .rules:
            RulesView(tunnel: tunnel)
        case .ruleMatch:
            RuleMatchToolView(tunnel: tunnel)
        case .dns:
            DNSToolView(tunnel: tunnel)
        case .logs:
            LogView(tunnel: tunnel)
        case .recentRequests:
            RecentRequestsView()
        case .dnsCache:
            DNSCacheView(tunnel: tunnel)
        case .diagnostics:
            NetworkDiagnosticsView(tunnel: tunnel)
        case .tempRules:
            TempRulesView()
        case .trafficStats:
            TrafficStatsView()
        case .logBook:
            LogBookView()
        case .leakCheck:
            LeakCheckView(tunnel: tunnel)
        case .performance:
            PerformanceView()
        case .scenes:
            NetworkScenesView(tunnel: tunnel)
        case .probe:
            ProbeToolsView()
        case .help:
            HelpView()
        }
    }
}


// MARK: - 工具页融合组件（梦屿自己的玻璃/胶囊语言，借结构不搬页面）

struct MengyuCapsule: View {
    let text: String
    var color: Color = .accentColor
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule())
            .foregroundStyle(color)
    }
}

struct MengyuOverviewMetric: View {
    let icon: String
    let title: String
    var value: Int? = nil
    var textValue: String? = nil
    var active: Bool = true
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LiquidGlassIcon(systemName: icon, size: 34, active: active)
            if let value {
                NumberFlowText(value: value, font: .title2.weight(.bold))
            } else if let textValue {
                Text(textValue)
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText())
            }
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}

struct MengyuGlassRow<Content: View>: View {
    let icon: String
    var active: Bool = true
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 12) {
            LiquidGlassIcon(systemName: icon, size: 38, active: active)
            content
        }
        .padding(.vertical, 3)
        .mengyuEntrance()
    }
}

// MARK: - 「工具」总览页

struct ToolsView: View {
    @ObservedObject var tunnel: TunnelManager
    @ObservedObject var pinnedStore: PinnedToolsStore
    @ObservedObject var hub: AppToolHub
    @ObservedObject var aiStore: AIProviderStore

    @ObservedObject private var liveStats = LiveStatsStore.shared
    @ObservedObject private var moduleStore = ModuleStore.shared
    @State private var searchText = ""
    @State private var selectedCategory: MengYuToolCategory = .all
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(MotionPrefs.enabledKey) private var motionEnabled = true
    @AppStorage(MotionPrefs.themeKey) private var themeID = MengYuTheme.ocean.rawValue
    @Namespace private var chipIndicator
    private var theme: MengYuTheme { MengYuTheme(rawValue: themeID) ?? .ocean }
    private var motion: MotionEnv { MotionEnv(enabled: motionEnabled, reduceMotion: reduceMotion) }

    private var visibleTools: [MengYuTool] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return MengYuTool.allCases.filter { tool in
            let catOK = selectedCategory == .all || tool.category == selectedCategory
            let queryOK = q.isEmpty
                || tool.title.lowercased().contains(q)
                || tool.subtitle.lowercased().contains(q)
            return catOK && queryOK
        }
    }

    private func toolBadge(_ tool: MengYuTool) -> String? {
        switch tool {
        case .analytics:
            guard let proxies = liveStats.proxies else { return nil }
            return "\(proxies.groups.count) 组 \(proxies.nodesByName.count) 节点"
        case .modules:
            return moduleStore.modules.isEmpty ? nil
                : "\(moduleStore.enabledModules.count)/\(moduleStore.modules.count)"
        case .recentRequests:
            return liveStats.requestTotal > 0 ? "\(liveStats.requestTotal)" : nil
        case .dnsCache:
            return liveStats.dnsCache.isEmpty ? nil : "\(liveStats.dnsCache.count)"
        case .tempRules:
            let n = TempRuleStore.shared.rules.filter(\.enabled).count
            return n > 0 ? "\(n) 条" : nil
        default:
            return nil
        }
    }

    private var groupedCategories: [MengYuToolCategory] {
        let order: [MengYuToolCategory] = [.current, .saved, .aiLink]
        return order.filter { cat in visibleTools.contains { $0.category == cat } }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        MengyuOverviewMetric(icon: "wrench.and.screwdriver.fill",
                                             title: "可用工具", value: visibleTools.count)
                        MengyuOverviewMetric(icon: "pin.fill",
                                             title: "已放首屏", value: pinnedStore.pinned.count)
                        MengyuOverviewMetric(icon: "waveform.path.ecg",
                                             title: "活跃连接", value: liveStats.connections.count,
                                             active: tunnel.status == .connected)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 2, trailing: 4))
                }
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(MengYuToolCategory.allCases) { category in
                                Button {
                                    withAnimation(motion.anim(MotionToken.snappy)) {
                                        selectedCategory = category
                                    }
                                } label: {
                                    Text(category.rawValue)
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 6)
                                        .background {
                                            if selectedCategory == category {
                                                Capsule().fill(theme.primary)
                                                    .matchedGeometryEffect(
                                                        id: "chipIndicator", in: chipIndicator)
                                            } else {
                                                Capsule().fill(Color(.secondarySystemGroupedBackground))
                                            }
                                        }
                                        .foregroundStyle(
                                            selectedCategory == category ? .white : .primary
                                        )
                                }
                                .buttonStyle(SpringPressStyle(motion: motion))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                if visibleTools.isEmpty {
                    Section {
                        MengyuEmptyState(title: "没有匹配的工具", systemImage: "magnifyingglass",
                                         description: "换个关键词，或切回「全部」分类看看。")
                    }
                }
                ForEach(groupedCategories) { category in
                    Section(category.rawValue) {
                        ForEach(visibleTools.filter { $0.category == category }) { tool in
                            HStack(spacing: 12) {
                                NavigationLink {
                                    ToolDestinationView(
                                        tool: tool, tunnel: tunnel, hub: hub, aiStore: aiStore)
                                } label: {
                                    HStack(spacing: 12) {
                                        LiquidGlassIcon(systemName: tool.icon, size: 38)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(tool.title)
                                                    .font(.body.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                if let badge = toolBadge(tool) {
                                                    MengyuCapsule(text: badge)
                                                }
                                                if tool == .mcp && hub.isServerRunning {
                                                    MengyuCapsule(text: "运行中", color: .green)
                                                }
                                            }
                                            Text(tool.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                }

                                Button {
                                    pinnedStore.toggle(tool)
                                } label: {
                                    Text(pinnedStore.isPinned(tool) ? "已放首屏" : "+ 首屏")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            pinnedStore.isPinned(tool)
                                                ? Color.accentColor.opacity(0.14)
                                                : Color(.tertiarySystemFill),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(
                                            pinnedStore.isPinned(tool) ? Color.accentColor : .secondary
                                        )
                                }
                                .buttonStyle(PressBounceStyle())
                            }
                            .padding(.vertical, 2)
                            .mengyuEntrance()
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("恢复默认快捷入口") { pinnedStore.restoreDefault() }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .searchable(text: $searchText, prompt: "搜索工具")
            .navigationTitle("工具")
        }
    }
}

// MARK: - 1. 流量与实时连接分析

struct ConnectionsAnalyticsView: View {
    @ObservedObject var tunnel: TunnelManager

    @State private var segment = 0
    @ObservedObject private var liveStats = LiveStatsStore.shared
    @ObservedObject private var moduleStore = ModuleStore.shared
    @State private var searchText = ""
    @State private var traffic: TrafficSnapshot?
    @State private var memory: MemorySnapshot?
    @State private var snapshot = ConnectionsSnapshot(downloadTotal: 0, uploadTotal: 0, connections: [])
    @State private var errorMessage: String?
    @State private var isVisible = false
    @State private var confirmingCloseAll = false
    @State private var selectedConn: RecentRequest?

    private var filteredConnections: [ActiveConnection] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return snapshot.connections }
        return snapshot.connections.filter { conn in
            conn.endpointText.lowercased().contains(q)
                || conn.rule.lowercased().contains(q)
                || conn.rulePayload.lowercased().contains(q)
                || conn.chainText.lowercased().contains(q)
        }
    }

    private struct GroupStat: Identifiable {
        var id: String { name }
        var name: String
        var count: Int
        var bytes: Int64
    }

    private var outboundStats: [GroupStat] {
        var map: [String: (Int, Int64)] = [:]
        for c in snapshot.connections {
            let key = c.primaryOutbound
            let cur = map[key] ?? (0, 0)
            map[key] = (cur.0 + 1, cur.1 + c.upload + c.download)
        }
        return map.map { GroupStat(name: $0.key, count: $0.value.0, bytes: $0.value.1) }
            .sorted { $0.bytes > $1.bytes }
    }

    private var hostStats: [GroupStat] {
        var map: [String: (Int, Int64)] = [:]
        for c in snapshot.connections {
            let key = c.displayHost
            let cur = map[key] ?? (0, 0)
            map[key] = (cur.0 + 1, cur.1 + c.upload + c.download)
        }
        return map.map { GroupStat(name: $0.key, count: $0.value.0, bytes: $0.value.1) }
            .sorted { $0.bytes > $1.bytes }
            .prefix(25)
            .map { $0 }
    }

    var body: some View {
        Group {
            if tunnel.status != .connected {
                MengyuEmptyState(title: "隧道未连接", systemImage: "chart.bar.xaxis",
                                 description: "连接 VPN 后可查看实时速率、活跃连接与出口流量分布。")
            } else {
                List {
                    Section("实时概览") {
                        HStack(alignment: .top, spacing: 12) {
                            MengyuOverviewMetric(icon: "arrow.down.circle.fill", title: "下载速率",
                                                 textValue: ClashAPIClient.formatSpeed(traffic?.down ?? 0))
                            MengyuOverviewMetric(icon: "arrow.up.circle.fill", title: "上传速率",
                                                 textValue: ClashAPIClient.formatSpeed(traffic?.up ?? 0))
                            MengyuOverviewMetric(icon: "waveform.path.ecg", title: "活跃连接",
                                                 value: snapshot.connections.count)
                        }
                        if liveStats.rateHistory.count >= 2 {
                            VStack(alignment: .leading, spacing: 4) {
                                WaveformBars(samples: liveStats.rateHistory.map(\.down))
                                    .frame(height: 54)
                                Text("近期下载速率波形").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        HStack(spacing: 16) {
                            let direct = snapshot.connections.filter {
                                $0.chains.contains("DIRECT") || $0.primaryOutbound == "DIRECT"
                            }.count
                            EasingRing(fraction: snapshot.connections.isEmpty ? 0
                                       : Double(direct) / Double(snapshot.connections.count),
                                       centerText: "\(direct)", size: 62)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("直连连接占比").font(.subheadline.weight(.medium))
                                HStack(spacing: 6) {
                                    MengyuCapsule(text: "直连 \(direct)", color: .green)
                                    MengyuCapsule(text: "代理 \(snapshot.connections.count - direct)")
                                }
                                Text("累计 ↓\(ClashAPIClient.formatBytes(traffic?.downTotal ?? snapshot.downloadTotal)) · ↑\(ClashAPIClient.formatBytes(traffic?.upTotal ?? snapshot.uploadTotal))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                if let mem = memory {
                                    Text("扩展内存 \(ClashAPIClient.formatBytes(Int64(mem.displayBytes)))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                    }

                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .mengyuFeedback(isError: true)
                        }
                    }

                    Section {
                        Picker("视图", selection: $segment) {
                            Text("活跃连接 (\(filteredConnections.count))").tag(0)
                            Text("分流统计").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }

                    if segment == 0 {
                        if filteredConnections.isEmpty {
                            Section {
                                MengyuEmptyState(title: searchText.isEmpty ? "当前暂无活跃连接" : "没有匹配的活跃连接",
                                                 systemImage: "waveform.path.ecg")
                            }
                        } else {
                            Section("连接列表（左滑可单条断开）") {
                                ForEach(filteredConnections) { conn in
                                  Button {
                                    selectedConn = RecentRequest(
                                        id: conn.id, host: conn.endpointText, network: conn.network,
                                        rule: conn.rulePayload.isEmpty ? conn.rule : "\(conn.rule)(\(conn.rulePayload))",
                                        policy: conn.chainText, upload: conn.upload, download: conn.download,
                                        start: conn.start, destIP: conn.destinationIP, destPort: conn.destinationPort,
                                        sourcePort: conn.sourcePort, inboundType: conn.inboundType, chains: conn.chains)
                                  } label: {
                                    MengyuGlassRow(icon: conn.network.uppercased() == "UDP"
                                                   ? "dot.radiowaves.left.and.right" : "arrow.left.arrow.right") {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text(conn.endpointText)
                                                    .font(.subheadline.weight(.medium))
                                                    .lineLimit(1)
                                                Spacer()
                                                MengyuCapsule(text: conn.network.isEmpty ? "TCP" : conn.network)
                                            }
                                            Text(conn.chainText)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                let ruleDesc = conn.rulePayload.isEmpty
                                                    ? conn.rule
                                                    : "\(conn.rule)(\(conn.rulePayload))"
                                                if !ruleDesc.isEmpty {
                                                    MengyuCapsule(text: ruleDesc, color: .indigo)
                                                }
                                                Spacer()
                                                Text("↓\(ClashAPIClient.formatBytes(conn.download)) ↑\(ClashAPIClient.formatBytes(conn.upload))")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                  }
                                  .buttonStyle(.plain)
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            Task { await closeOne(conn.id) }
                                        } label: {
                                            Label("断开", systemImage: "xmark.circle")
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Section("按最终出口聚合") {
                            if outboundStats.isEmpty {
                                MengyuEmptyState(title: "暂无活跃连接数据", systemImage: "chart.pie")
                            } else {
                                let outboundTotal = max(outboundStats.reduce(Int64(0)) { $0 + $1.bytes }, 1)
                                ForEach(outboundStats) { item in
                                    HStack(spacing: 12) {
                                        EasingRing(fraction: Double(item.bytes) / Double(outboundTotal),
                                                   centerText: "\(item.count)", size: 52)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                            MengyuCapsule(text: "\(item.count) 条连接")
                                        }
                                        Spacer()
                                        Text(ClashAPIClient.formatBytes(item.bytes))
                                            .font(.subheadline.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        Section("活跃域名流量 Top 25") {
                            if hostStats.isEmpty {
                                MengyuEmptyState(title: "暂无活跃连接数据", systemImage: "chart.pie")
                            } else {
                                let hostTotal = max(hostStats.reduce(Int64(0)) { $0 + $1.bytes }, 1)
                                ForEach(hostStats) { item in
                                    HStack(spacing: 12) {
                                        EasingRing(fraction: Double(item.bytes) / Double(hostTotal),
                                                   centerText: "\(item.count)", size: 52)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(item.name)
                                                .font(.subheadline)
                                                .lineLimit(1)
                                            MengyuCapsule(text: "\(item.count) 连接", color: .teal)
                                        }
                                        Spacer()
                                        Text(ClashAPIClient.formatBytes(item.bytes))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "筛选域名、规则或出口")
                .refreshable { await pollOnce() }
            }
        }
        .mengyuAnimated(segment)
        .mengyuAnimated(snapshot.connections.count)
        .navigationTitle("流量与连接分析")
        .sheet(item: $selectedConn) { req in RequestDetailSheet(req: req) }
        .mengyuEntrance()
        .mengyuTint()
        .toolbar {
            if tunnel.status == .connected {
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        confirmingCloseAll = true
                    } label: {
                        Text("断开全部")
                    }
                    .disabled(snapshot.connections.isEmpty)
                }
            }
        }
        .confirmationDialog("断开全部活跃连接？", isPresented: $confirmingCloseAll, titleVisibility: .visible) {
            Button("断开全部连接", role: .destructive) {
                Task { await closeAll() }
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: "\(tunnel.status.rawValue)-\(isVisible)") {
            guard tunnel.status == .connected, isVisible else { return }
            while !Task.isCancelled && isVisible && tunnel.status == .connected {
                await pollOnce()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }


    private func pollOnce() async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        do {
            async let t = ClashAPIClient.fetchTraffic(endpoint: endpoint)
            async let m = ClashAPIClient.fetchMemory(endpoint: endpoint)
            async let c = ClashAPIClient.fetchConnections(endpoint: endpoint)
            let (tv, mv, cv) = try await (t, m, c)
            traffic = tv
            memory = mv
            snapshot = cv
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func closeOne(_ id: String) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        do {
            try await ClashAPIClient.closeConnection(id: id, endpoint: endpoint)
            await pollOnce()
        } catch {
            errorMessage = "断开连接失败：\(error.localizedDescription)"
        }
    }

    private func closeAll() async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        do {
            try await ClashAPIClient.closeAllConnections(endpoint: endpoint)
            await pollOnce()
        } catch {
            errorMessage = "断开全部连接失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 2. 规则列表与实时命中排行

struct RulesView: View {
    @ObservedObject var tunnel: TunnelManager

    @State private var segment = 0
    @ObservedObject private var liveStats = LiveStatsStore.shared
    @ObservedObject private var moduleStore = ModuleStore.shared
    @State private var searchText = ""
    @State private var hitRules: [RuleItem] = []
    @State private var totalRulesCount = 0
    @State private var allRules: [RuleItem] = []
    @State private var loading = false
    @State private var errorMessage: String?

    private var totalHitCount: Int { Int(hitRules.reduce(UInt64(0)) { $0 + $1.hitCount }) }
    private var hitFraction: Double {
        allRules.isEmpty ? 0 : Double(hitRules.count) / Double(max(allRules.count, 1))
    }
    private var currentRules: [RuleItem] {
        let source = segment == 0 ? hitRules : allRules
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return source }
        return source.filter {
            $0.type.lowercased().contains(q)
                || $0.payload.lowercased().contains(q)
                || $0.proxy.lowercased().contains(q)
        }
    }

    var body: some View {
        Group {
            if tunnel.status != .connected {
                MengyuEmptyState(title: "隧道未连接", systemImage: "list.bullet.rectangle",
                                 description: "连接 VPN 后可查看当前内核生效的分流规则与真实命中次数。")
            } else {
                List {
                    Section("规则概览") {
                        HStack(alignment: .top, spacing: 12) {
                            MengyuOverviewMetric(icon: "list.bullet.rectangle.fill", title: "全部规则",
                                                 value: max(totalRulesCount, allRules.count))
                            MengyuOverviewMetric(icon: "target", title: "已命中规则",
                                                 value: hitRules.count)
                            MengyuOverviewMetric(icon: "bolt.fill", title: "总命中次数",
                                                 value: totalHitCount)
                        }
                        HStack(spacing: 16) {
                            EasingRing(fraction: hitFraction,
                                       centerText: "\(hitRules.count)", size: 62)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("规则命中覆盖").font(.subheadline.weight(.medium))
                                Text("已命中规则占全部加载规则的比例，浏览后下拉刷新更新。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    Section {
                        Picker("视图", selection: $segment) {
                            Text("命中排行 (\(hitRules.count))").tag(0)
                            Text("全部规则 (\(max(totalRulesCount, allRules.count)))").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }

                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .mengyuFeedback(isError: true)
                        }
                    }

                    if currentRules.isEmpty {
                        Section {
                            if loading {
                                HStack(spacing: 10) {
                                    MengyuLoadingRow(text: "正在读取规则…")
                                }
                            } else {
                                MengyuEmptyState(title: segment == 0 ? "还没有规则命中记录" : "没有匹配的规则", systemImage: "list.bullet.rectangle", description: segment == 0 ? "浏览网页后刷新即可看到命中排行。" : nil)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Section {
                            ForEach(currentRules.prefix(500)) { rule in
                                MengyuGlassRow(icon: "arrow.triangle.branch",
                                               active: rule.hitCount > 0) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            MengyuCapsule(text: rule.type, color: .indigo)
                                            Text(rule.proxy)
                                                .font(.caption.weight(.medium))
                                                .lineLimit(1)
                                            Spacer()
                                            if rule.hitCount > 0 {
                                                MengyuCapsule(text: "命中 \(rule.hitCount)", color: .green)
                                            }
                                            Text("#\(rule.index + 1)")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.tertiary)
                                        }
                                        if !rule.payload.isEmpty {
                                            Text(rule.payload)
                                                .font(.footnote.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                }
                            }
                        } footer: {
                            if currentRules.count > 500 {
                                Text("为保证流畅仅展示前 500 条，可使用搜索框精准筛选（共 \(currentRules.count) 条）。")
                            }
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "筛选规则类型、域名或出口")
                .refreshable { await reload() }
            }
        }
        .mengyuAnimated(segment)
        .mengyuAnimated(hitRules.count)
        .navigationTitle("规则与命中")
        .mengyuEntrance()
        .mengyuTint()
        .toolbar {
            if tunnel.status == .connected {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await reload() }
                    } label: {
                        if loading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(loading)
                }
            }
        }
        .task(id: tunnel.status) {
            if tunnel.status == .connected {
                await reload()
            }
        }
    }

    private func reload() async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        loading = true
        defer { loading = false }
        do {
            async let hits = ClashAPIClient.fetchRuleHits(offset: 0, limit: 200, endpoint: endpoint)
            async let all = ClashAPIClient.fetchRules(endpoint: endpoint)
            let (h, a) = try await (hits, all)
            totalRulesCount = max(h.total, a.count)
            hitRules = h.rules.sorted { $0.hitCount > $1.hitCount }
            allRules = a
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 3. 规则诊断（测试域名/IP 命中的规则与出站链路）

struct RuleMatchToolView: View {
    @ObservedObject var tunnel: TunnelManager

    @State private var hostInput = "www.google.com"
    @State private var portInput = "443"
    @State private var busy = false
    @State private var result: RuleMatchResult?
    @State private var errorMessage: String?

    private let presets = ["www.google.com", "github.com", "www.apple.com", "www.baidu.com"]

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    LiquidGlassIcon(systemName: "point.3.connected.trianglepath.dotted", size: 44,
                                    active: tunnel.status == .connected)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("规则诊断").font(.headline)
                        Text("输入域名或 IP，看它会命中哪条规则、走哪个出口。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MengyuCapsule(text: tunnel.status == .connected ? "已连接" : "未连接",
                                  color: tunnel.status == .connected ? .green : .orange)
                }
                .padding(.vertical, 2)
            }
            if tunnel.status != .connected {
                Section {
                    Label("需要先连接 VPN 才能向内核发起规则诊断。", systemImage: "bolt.slash")
                        .foregroundStyle(.secondary)
                }
            }

            Section("测试目标") {
                TextField("域名或 IP（如 google.com）", text: $hostInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("端口（默认 443）", text: $portInput)
                    .keyboardType(.numberPad)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.self) { sample in
                            Button(sample) {
                                hostInput = sample
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                Button {
                    Task { await runMatch() }
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        Text(busy ? "诊断中…" : "测试规则匹配")
                    }
                }
                .disabled(
                    busy
                    || tunnel.status != .connected
                    || hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                                .mengyuFeedback(isError: true)
                }
            }

            if let result {
                Section("诊断结果") {
                    if !result.mode.isEmpty {
                        LabeledContent("当前模式", value: result.mode)
                    }
                    if let rule = result.rule {
                        LabeledContent("命中规则", value: "#\(rule.index + 1) \(rule.type)")
                        if !rule.payload.isEmpty {
                            LabeledContent("规则内容", value: rule.payload)
                        }
                    }
                    if !result.proxy.isEmpty {
                        LabeledContent("目标策略", value: result.proxy)
                    }
                    if !result.chain.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("出站链路").font(.caption).foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(result.chain.enumerated()), id: \.offset) { idx, hop in
                                        if idx > 0 {
                                            Image(systemName: "arrow.right")
                                                .font(.caption2).foregroundStyle(.tertiary)
                                        }
                                        MengyuCapsule(text: hop)
                                    }
                                }
                            }
                        }
                    }
                    if !result.resolvedIP.isEmpty {
                        LabeledContent("解析 IP", value: result.resolvedIP + (result.fakeIP ? " (FakeIP)" : ""))
                    }
                    if !result.notes.isEmpty {
                        ForEach(result.notes, id: \.self) { note in
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .mengyuAnimated(busy)
        .mengyuAnimated(result != nil)
        .navigationTitle("规则诊断")
        .mengyuEntrance()
        .mengyuTint()
    }

    private func runMatch() async {
        guard let endpoint = tunnel.controllerEndpoint else {
            errorMessage = "未拿到控制器会话令牌"
            return
        }
        let host = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 443
        busy = true
        defer { busy = false }
        do {
            let res = try await ClashAPIClient.matchRule(host: host, port: port, endpoint: endpoint)
            result = res
            errorMessage = res.error?.isEmpty == false ? res.error : nil
        } catch {
            result = nil
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 4. DNS 查询与解析追踪

struct DNSToolView: View {
    @ObservedObject var tunnel: TunnelManager

    @State private var domainInput = "www.apple.com"
    @State private var recordType = "A"
    @State private var busy = false
    @State private var explain: DNSExplainResult?
    @State private var rawQuery: DNSQueryResult?
    @State private var errorMessage: String?

    private let recordTypes = ["A", "AAAA", "HTTPS", "CNAME", "TXT"]
    private let presets = ["www.apple.com", "www.google.com", "github.com", "www.baidu.com"]

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    LiquidGlassIcon(systemName: "magnifyingglass.circle.fill", size: 44,
                                    active: tunnel.status == .connected)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("DNS 查询与追踪").font(.headline)
                        Text("看域名由哪个上游应答、是否命中缓存。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MengyuCapsule(text: recordType, color: .orange)
                }
                .padding(.vertical, 2)
                if explain != nil || rawQuery != nil {
                    HStack(alignment: .top, spacing: 12) {
                        MengyuOverviewMetric(icon: "list.bullet.rectangle.fill", title: "应答记录",
                                             value: rawQuery?.answers.count ?? explain?.answer.count ?? 0)
                        MengyuOverviewMetric(icon: "tray.full.fill", title: "候选上游",
                                             value: explain?.candidates.count ?? 0)
                        if let hit = explain?.cacheHit {
                            VStack(alignment: .leading, spacing: 6) {
                                EasingRing(fraction: hit ? 1 : 0,
                                           centerText: hit ? "命中" : "未中", size: 52)
                                Text("缓存").font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            if tunnel.status != .connected {
                Section {
                    Label("需要先连接 VPN 才能查询内核 DNS 解析器。", systemImage: "bolt.slash")
                        .foregroundStyle(.secondary)
                }
            }

            Section("查询参数") {
                TextField("域名（如 www.apple.com）", text: $domainInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Picker("记录类型", selection: $recordType) {
                    ForEach(recordTypes, id: \.self) { t in
                        Text(t).tag(t)
                    }
                }
                .pickerStyle(.segmented)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.self) { sample in
                            Button(sample) { domainInput = sample }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                }

                Button {
                    Task { await runLookup() }
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        Text(busy ? "查询中…" : "查询并追踪上游")
                    }
                }
                .disabled(
                    busy
                    || tunnel.status != .connected
                    || domainInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                                .mengyuFeedback(isError: true)
                }
            }

            if let explain {
                Section("解析追踪") {
                    LabeledContent("来源", value: explain.source.isEmpty ? "—" : explain.source)
                    if !explain.matchedRule.isEmpty {
                        LabeledContent("匹配策略", value: explain.matchedRule)
                    }
                    if !explain.answeredBy.isEmpty {
                        LabeledContent("实际应答上游", value: explain.answeredBy)
                    }
                    if let hit = explain.cacheHit {
                        LabeledContent("缓存命中", value: hit ? "是" : "否")
                    }
                    if !explain.candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("候选上游 DNS")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(explain.candidates.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                if !explain.answer.isEmpty {
                    Section("解析应答") {
                        ForEach(explain.answer, id: \.self) { ans in
                            MengyuGlassRow(icon: "network") {
                                Text(ans)
                                    .font(.subheadline.monospaced())
                                    .textSelection(.enabled)
                                Spacer()
                                MengyuCapsule(text: recordType, color: .orange)
                            }
                        }
                    }
                }
            }

            if let rawQuery, !rawQuery.answers.isEmpty {
                Section("DNS 记录详情（Status=\(rawQuery.status)）") {
                    ForEach(rawQuery.answers) { rec in
                        MengyuGlassRow(icon: "doc.text.magnifyingglass") {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rec.data)
                                    .font(.subheadline.monospaced())
                                    .textSelection(.enabled)
                                Text(rec.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            MengyuCapsule(text: "TTL \(rec.ttl)s", color: .teal)
                        }
                    }
                }
            }
        }
        .mengyuAnimated(busy)
        .mengyuAnimated(explain != nil)
        .navigationTitle("DNS 查询与追踪")
        .mengyuEntrance()
        .mengyuTint()
    }

    private func runLookup() async {
        guard let endpoint = tunnel.controllerEndpoint else {
            errorMessage = "未拿到控制器会话令牌"
            return
        }
        let domain = domainInput.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        defer { busy = false }
        errorMessage = nil
        async let exp = ClashAPIClient.explainDNS(
            domain: domain, type: recordType, probe: true, endpoint: endpoint)
        async let qry = ClashAPIClient.queryDNS(
            domain: domain, type: recordType, endpoint: endpoint)
        let expResult = try? await exp
        let qryResult = try? await qry
        explain = expResult
        rawQuery = qryResult
        if expResult == nil && qryResult == nil {
            errorMessage = "DNS 查询失败：内核未返回解析结果，请确认当前配置已启用 DNS"
        }
    }
}
