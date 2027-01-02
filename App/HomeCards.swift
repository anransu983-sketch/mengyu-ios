import SwiftUI

/// 0.7.0 首页卡片流（借鉴录屏卡片组织，数据全部真实采样）。
enum HomeCardID: String, CaseIterable, Identifiable {
    case activity, network, externalIP, bandwidthDNS, usage, ranking, policyDelay, events
    var id: String { rawValue }
    var title: String {
        switch self {
        case .activity: return "活动"
        case .network: return "网络"
        case .externalIP: return "外部 IP"
        case .bandwidthDNS: return "带宽与 DNS"
        case .usage: return "流量用量"
        case .ranking: return "流量排行"
        case .policyDelay: return "策略延迟"
        case .events: return "事件"
        }
    }
    /// 0.7.2 首页分页归属：0 状态 / 1 流量（工具、设置页为固定内容）。
    var page: Int {
        switch self {
        case .activity, .network, .externalIP, .bandwidthDNS: return 0
        case .usage, .ranking, .policyDelay, .events: return 1
        }
    }
    var pageTitle: String { page == 0 ? "状态页" : "流量页" }
    var icon: String {
        switch self {
        case .activity: return "waveform.path.ecg"
        case .network: return "antenna.radiowaves.left.and.right"
        case .externalIP: return "globe.asia.australia"
        case .bandwidthDNS: return "speedometer"
        case .usage: return "chart.bar.fill"
        case .ranking: return "list.number"
        case .policyDelay: return "bolt.horizontal"
        case .events: return "bell.badge"
        }
    }
}

/// IP 隐私行（0.7.1）：默认打码，点眼睛/整行临时显示，再点隐藏；
/// 离开页面或切后台自动重新隐藏。地区/运营商/ASN 不在此行内，照常显示。
struct MaskedIPRow: View {
    let label: String
    let value: String
    var font: Font = .subheadline.monospacedDigit()
    @State private var revealed = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        HStack(spacing: 8) {
            Text(label)
            Spacer()
            Text(value.isEmpty ? "未查询" : (revealed ? value : StatsLogic.maskedIP(value)))
                .foregroundStyle(.secondary)
            if !value.isEmpty {
                Image(systemName: revealed ? "eye.slash" : "eye")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .font(font)
        .contentShape(Rectangle())
        .onTapGesture { if !value.isEmpty { revealed.toggle() } }
        .onDisappear { revealed = false }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { revealed = false }
        }
        .accessibilityLabel("\(label) \(revealed ? value : "已隐藏，点按显示")")
    }
}

@MainActor
final class HomeCardPrefs: ObservableObject {
    static let shared = HomeCardPrefs()
    @Published var order: [HomeCardID] = HomeCardID.allCases
    @Published var hidden: Set<HomeCardID> = []
    /// 0.7.1：默认只展开核心卡（活动/网络/外部 IP），其余折叠成一行摘要，避免一滑到底。
    @Published var collapsed: Set<HomeCardID> = []
    static let coreCards: Set<HomeCardID> = [.activity, .network, .externalIP]
    private let orderKey = "mengyu.homeCardOrder.v1"
    private let hiddenKey = "mengyu.homeCardHidden.v1"
    private let collapsedKey = "mengyu.homeCardCollapsed.v1"

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        order = StatsLogic.mergedCardOrder(
            saved: saved, all: HomeCardID.allCases.map(\.rawValue))
            .compactMap(HomeCardID.init(rawValue:))
        hidden = Set((UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
            .compactMap(HomeCardID.init(rawValue:)))
        if let savedCollapsed = UserDefaults.standard.stringArray(forKey: collapsedKey) {
            collapsed = Set(savedCollapsed.compactMap(HomeCardID.init(rawValue:)))
        } else {
            collapsed = Set(HomeCardID.allCases).subtracting(Self.coreCards)
        }
    }

    func isCollapsed(_ card: HomeCardID) -> Bool { collapsed.contains(card) }

    func toggleCollapsed(_ card: HomeCardID) {
        if collapsed.contains(card) { collapsed.remove(card) } else { collapsed.insert(card) }
        save()
    }

    func expand(_ card: HomeCardID) {
        guard collapsed.contains(card) else { return }
        collapsed.remove(card)
        save()
    }

    func collapseAllNonCore() {
        collapsed = Set(visible).subtracting(Self.coreCards)
        save()
    }

    var visible: [HomeCardID] { order.filter { !hidden.contains($0) } }

    func save() {
        UserDefaults.standard.set(order.map(\.rawValue), forKey: orderKey)
        UserDefaults.standard.set(hidden.map(\.rawValue), forKey: hiddenKey)
        UserDefaults.standard.set(collapsed.map(\.rawValue), forKey: collapsedKey)
    }
}

struct HomeCardShell<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                LiquidGlassIcon(systemName: icon, size: 26)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [Color(.secondarySystemGroupedBackground),
                                    Color(.secondarySystemGroupedBackground).opacity(0.72)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.05), radius: 10, y: 4)
        .compositingGroup()
        .mengyuEntrance()
    }
}

/// 60 秒点阵速率图：每列一秒，高度按峰值归一。
struct DotRateChart: View {
    let samples: [RateSample]
    let theme: MengYuTheme
    var body: some View {
        Canvas { ctx, size in
            let peak = max(samples.map { max($0.down, $0.up) }.max() ?? 1, 1)
            let cols = 60
            let colW = size.width / CGFloat(cols)
            let rows = 10
            let rowH = size.height / CGFloat(rows)
            for i in 0..<cols {
                let sample = i < samples.count ? samples[samples.count - 1 - i] : nil
                let x = size.width - CGFloat(i + 1) * colW
                for (value, color) in [(sample?.down ?? 0, theme.derived(0)),
                                       (sample?.up ?? 0, theme.derived(2))] {
                    let lit = Int((Double(value) / Double(peak) * Double(rows)).rounded())
                    for r in 0..<max(lit, value > 0 ? 1 : 0) {
                        let rect = CGRect(x: x + 1, y: size.height - CGFloat(r + 1) * rowH + 1,
                                          width: max(colW - 2, 2), height: max(rowH - 2, 2))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(color.opacity(0.85)))
                    }
                }
            }
        }
        .frame(height: 64)
    }
}

/// 速率面积图（借鉴 Egern 分析页）：下载/上传双面积，秒/分钟/小时窗口真实采样聚合。
struct RateAreaChart: View {
    let samples: [RateSample]
    let theme: MengYuTheme
    var body: some View {
        Canvas { ctx, size in
            let peak = max(samples.map { max($0.down, $0.up) }.max() ?? 1, 1)
            func path(_ key: KeyPath<RateSample, Int64>) -> Path {
                var p = Path()
                guard samples.count > 1 else { return p }
                for (i, s) in samples.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(samples.count - 1)
                    let y = size.height - size.height * CGFloat(s[keyPath: key]) / CGFloat(peak)
                    if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                    else { p.addLine(to: CGPoint(x: x, y: y)) }
                }
                return p
            }
            for (key, color) in [(\RateSample.down, theme.derived(0)),
                                 (\RateSample.up, theme.derived(2))] {
                var area = path(key)
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: 0, y: size.height))
                area.closeSubpath()
                ctx.fill(area, with: .color(color.opacity(0.22)))
                ctx.stroke(path(key), with: .color(color.opacity(0.9)), lineWidth: 1.5)
            }
        }
        .frame(height: 110)
    }
}

struct ActivityCard: View {
    @ObservedObject var stats: LiveStatsStore
    let theme: MengYuTheme
    @State private var window = 0   // 0 秒 1 分钟 2 小时
    private var windowSamples: [RateSample] {
        let (count, bucket) = [(60, 1), (600, 10), (3600, 60)][window]
        let slice = Array(stats.rateHistory.suffix(count))
        guard bucket > 1 else { return slice }
        return stride(from: 0, to: slice.count, by: bucket).map { i in
            let chunk = slice[i..<min(i + bucket, slice.count)]
            return RateSample(id: i, down: chunk.map(\.down).max() ?? 0,
                              up: chunk.map(\.up).max() ?? 0)
        }
    }
    var body: some View {
        HomeCardShell(title: "活动", icon: "waveform.path.ecg") {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("下载", systemImage: "arrow.down")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(ClashAPIClient.formatSpeed(stats.traffic?.down ?? 0))
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(theme.derived(0))
                        .contentTransition(.numericText())
                        .animation(.spring(response: 0.5, dampingFraction: 0.85),
                                   value: stats.traffic?.down ?? 0)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Label("上传", systemImage: "arrow.up")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(ClashAPIClient.formatSpeed(stats.traffic?.up ?? 0))
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(theme.derived(2))
                        .contentTransition(.numericText())
                        .animation(.spring(response: 0.5, dampingFraction: 0.85),
                                   value: stats.traffic?.up ?? 0)
                }
                Spacer()
                HStack(spacing: 2) {
                    ForEach([(0, "秒"), (1, "分钟"), (2, "小时")], id: \.0) { item in
                        Button(item.1) { window = item.0 }
                            .font(.caption2.weight(window == item.0 ? .semibold : .regular))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(window == item.0
                                        ? Color(.tertiarySystemFill) : Color.clear,
                                        in: Capsule())
                            .foregroundStyle(window == item.0 ? .primary : .secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            RateAreaChart(samples: windowSamples, theme: theme)
            HStack(spacing: 12) {
                Text("峰值 ↓\(ClashAPIClient.formatSpeed(stats.peakDown)) ↑\(ClashAPIClient.formatSpeed(stats.peakUp))")
                Spacer()
                HStack(spacing: 3) {
                    Text("请求")
                    NumberFlowText(value: stats.requestTotal, font: .caption2)
                }
                HStack(spacing: 3) {
                    Text("连接")
                    NumberFlowText(value: stats.connections.count, font: .caption2)
                }
                Text(ClashAPIClient.formatBytes((stats.traffic?.downTotal ?? 0) + (stats.traffic?.upTotal ?? 0)))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// 连接列表（借鉴 Egern 分析页）：状态点/主机/策略/流量/时间，真实连接跟踪。
struct ConnectionListCard: View {
    @ObservedObject var stats: LiveStatsStore
    var body: some View {
        HomeCardShell(title: "连接", icon: "list.bullet.rectangle") {
            if stats.recentRequests.isEmpty {
                Text("暂无连接，连接后这里显示实时请求")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(stats.recentRequests.prefix(8))) { req in
                    HStack(spacing: 8) {
                        if req.isActive {
                            PulseDot(color: .green)
                        } else {
                            Circle().fill(Color.secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(req.host).font(.caption.weight(.medium)).lineLimit(1)
                            Text(req.policy.isEmpty ? req.rule : req.policy)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("↓\(ClashAPIClient.formatBytes(req.download)) ↑\(ClashAPIClient.formatBytes(req.upload))")
                                .font(.caption2.monospacedDigit())
                            Text(req.isActive ? "进行中" : "已关闭")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

struct NetworkCard: View {
    @ObservedObject var stats: LiveStatsStore
    let connected: Bool
    let onModeChange: (ProxyMode) -> Void
    var body: some View {
        HomeCardShell(title: "网络", icon: "antenna.radiowaves.left.and.right") {
            HStack {
                Label(stats.networkKind,
                      systemImage: stats.networkKind == "Wi-Fi" ? "wifi" : "antenna.radiowaves.left.and.right")
                    .font(.body.weight(.medium))
                Spacer()
                Menu {
                    ForEach(ProxyMode.allCases) { m in
                        Button {
                            onModeChange(m)
                        } label: {
                            if m == stats.mode {
                                Label(m.title, systemImage: "checkmark")
                            } else { Text(m.title) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("出站：\(stats.mode.title)").font(.subheadline)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .disabled(!connected)
            }
            HStack(spacing: 8) {
                Image(systemName: "iphone").foregroundStyle(.secondary)
                Rectangle().fill(Color.secondary.opacity(0.4)).frame(height: 2)
                Image(systemName: connected ? "shield.lefthalf.filled" : "shield.slash")
                    .foregroundStyle(connected ? .green : .secondary)
                Rectangle().fill(Color.secondary.opacity(0.4)).frame(height: 2)
                Image(systemName: "globe").foregroundStyle(.secondary)
            }
            .font(.footnote)
            HStack(spacing: 8) {
                MaskedIPRow(label: "本地 IP", value: stats.localIP,
                            font: .caption.monospacedDigit())
                Text(connected ? "经梦屿隧道" : "直连")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct ExternalIPCard: View {
    @ObservedObject var stats: LiveStatsStore
    var body: some View {
        HomeCardShell(title: "外部 IP", icon: "globe.asia.australia") {
            if stats.externalIP.error != nil {
                Text("出口 IP 查询失败").font(.caption).foregroundStyle(.red)
            }
            MaskedIPRow(label: "IPv4", value: stats.externalIP.ipv4)
            if !stats.externalIP.ipv6.isEmpty {
                MaskedIPRow(label: "IPv6", value: stats.externalIP.ipv6,
                            font: .caption.monospacedDigit())
            }
            if !stats.externalIP.region.isEmpty {
                LabeledContent("地区", value: stats.externalIP.region).font(.subheadline)
            }
            if !stats.externalIP.isp.isEmpty {
                LabeledContent("运营商", value: stats.externalIP.isp).font(.subheadline)
            }
            if !stats.externalIP.asn.isEmpty {
                LabeledContent("ASN", value: stats.externalIP.asn).font(.subheadline)
            }
            Button {
                Task { await stats.refreshExternalIP() }
            } label: {
                Label("刷新出口 IP", systemImage: "arrow.clockwise").font(.caption)
            }
        }
        .task {
            if stats.externalIP.fetchedAt == nil { await stats.refreshExternalIP() }
        }
    }
}

struct BandwidthDNSCard: View {
    @ObservedObject var stats: LiveStatsStore
    let theme: MengYuTheme
    let onMeasureDNS: () -> Void
    var onTapBandwidth: () -> Void = {}
    var onTapDNS: () -> Void = {}
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            HomeCardShell(title: "带宽", icon: "speedometer") {
                Text("↓ \(ClashAPIClient.formatSpeed(stats.peakDown))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .contentTransition(.numericText())
                    .animation(.spring(response: 0.5, dampingFraction: 0.85), value: stats.peakDown)
                Text("↑ \(ClashAPIClient.formatSpeed(stats.peakUp))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .contentTransition(.numericText())
                    .animation(.spring(response: 0.5, dampingFraction: 0.85), value: stats.peakUp)
                if stats.rateHistory.count >= 2 {
                    WaveformBars(samples: stats.rateHistory.suffix(48).map { $0.down + $0.up })
                        .frame(height: 28)
                }
                Text("本会话峰值速率").font(.caption2).foregroundStyle(.tertiary)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .onTapGesture { onTapBandwidth() }
            HomeCardShell(title: "DNS", icon: "magnifyingglass.circle") {
                if let avg = stats.dnsAverageLatency {
                    HStack(spacing: 3) {
                        Text("平均").font(.subheadline)
                        NumberFlowText(value: avg, font: .subheadline.weight(.semibold))
                        Text("ms").font(.subheadline)
                    }
                    HStack(alignment: .bottom, spacing: 2) {
                        let peak = max(stats.dnsLatencySamples.max() ?? 1, 1)
                        ForEach(Array(stats.dnsLatencySamples.enumerated()), id: \.offset) { _, v in
                            RoundedRectangle(cornerRadius: 1)
                                .fill(theme.derived(1))
                                .frame(width: 5, height: max(3, 28 * CGFloat(v) / CGFloat(peak)))
                        }
                    }
                    .frame(height: 28, alignment: .bottom)
                } else {
                    Text("尚未测速").font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Button("测速") { onMeasureDNS() }.font(.caption)
                    Button("清空") { stats.clearDNSCache() }.font(.caption)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .onTapGesture { onTapDNS() }
        }
    }
}

struct UsageCard: View {
    @ObservedObject var stats: LiveStatsStore
    let theme: MengYuTheme
    @State private var period = 0
    var body: some View {
        let usage = stats.usage(period: period)
        HomeCardShell(title: "流量用量", icon: "chart.bar.fill") {
            Picker("周期", selection: $period) {
                Text("今天").tag(0); Text("本月").tag(1); Text("上月").tag(2)
            }
            .pickerStyle(.segmented)
            totalsRow(usage)
            splitBar(usage)
            if period == 0 { hourlyChart(usage) }
        }
    }

    private func totalsRow(_ usage: UsageDay) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("下载").font(.caption2).foregroundStyle(.secondary)
                Text(ClashAPIClient.formatBytes(usage.download))
                    .font(.headline.monospacedDigit())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("上传").font(.caption2).foregroundStyle(.secondary)
                Text(ClashAPIClient.formatBytes(usage.upload))
                    .font(.headline.monospacedDigit())
            }
            Spacer()
            Text("合计 \(ClashAPIClient.formatBytes(usage.total))")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func splitBar(_ usage: UsageDay) -> some View {
        let splitTotal = usage.proxyBytes + usage.directBytes
        if splitTotal > 0 {
            let proxyShare = StatsLogic.share(part: usage.proxyBytes, total: splitTotal)
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Rectangle().fill(theme.primary)
                        .frame(width: geo.size.width * proxyShare)
                    Rectangle().fill(Color.secondary.opacity(0.35))
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())
            HStack {
                Text("代理 \(Int(proxyShare * 100))%")
                Spacer()
                Text("直连 \(Int((1 - proxyShare) * 100))%")
            }
            .font(.caption2).foregroundStyle(.secondary)
        } else {
            Text("连接后开始统计代理/直连占比").font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private func hourlyChart(_ usage: UsageDay) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 2) {
                let peak: Int64 = max(usage.hourly.max() ?? 1, 1)
                ForEach(0..<24, id: \.self) { (h: Int) in
                    hourBar(value: usage.hourly[h], peak: peak)
                }
            }
            .frame(height: 36, alignment: .bottom)
            Text("24 小时用量点阵柱图").font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private func hourBar(value: Int64, peak: Int64) -> some View {
        let ratio: CGFloat = CGFloat(value) / CGFloat(peak)
        let height: CGFloat = max(3, 36 * ratio)
        return RoundedRectangle(cornerRadius: 1)
            .fill(theme.derived(0).opacity(value > 0 ? 0.9 : 0.15))
            .frame(height: height)
            .frame(maxWidth: .infinity)
    }
}

struct RankingCard: View {
    @ObservedObject var stats: LiveStatsStore
    let theme: MengYuTheme
    @State private var segment = 0
    var body: some View {
        let entries = segment == 0 ? stats.hostRanking() : stats.policyRanking()
        let total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        HomeCardShell(title: "流量排行", icon: "list.number") {
            Picker("排行", selection: $segment) {
                Text("域名").tag(0); Text("策略").tag(1)
            }
            .pickerStyle(.segmented)
            if entries.isEmpty {
                Text("暂无连接数据，连接后自动统计").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(entries.prefix(5)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: segment == 0 ? "globe" : "arrow.triangle.branch")
                                .font(.caption).foregroundStyle(theme.primary)
                            Text(entry.name).font(.caption).lineLimit(1)
                            Spacer()
                            Text(ClashAPIClient.formatBytes(entry.bytes))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text("\(Int(StatsLogic.share(part: entry.bytes, total: total) * 100))%")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        GeometryReader { geo in
                            Capsule().fill(LinearGradient(
                                colors: [theme.primary.opacity(0.55), theme.primary],
                                startPoint: .leading, endPoint: .trailing))
                                .frame(width: max(4, geo.size.width * StatsLogic.share(part: entry.bytes, total: total)))
                                .animation(.spring(response: 0.6, dampingFraction: 0.85), value: entry.bytes)
                        }
                        .frame(height: 5)
                    }
                }
            }
        }
    }
}

struct PolicyDelayCard: View {
    @ObservedObject var stats: LiveStatsStore
    var body: some View {
        HomeCardShell(title: "策略延迟", icon: "bolt.horizontal") {
            if let groups = stats.proxies?.groups, !groups.isEmpty {
                ForEach(groups.prefix(6)) { group in
                    HStack(spacing: 8) {
                        Text(group.name).font(.subheadline).lineLimit(1)
                        Text(group.now).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        if let delay = stats.proxies?.nodesByName[group.now]?.latestDelay {
                            Text("\(delay) ms")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(DelayTier.color(delay).opacity(0.15), in: Capsule())
                                .foregroundStyle(DelayTier.color(delay))
                        } else {
                            Text("未测速").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
            } else {
                Text("连接后显示各策略组当前节点延迟").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct EventsCard: View {
    @State private var segment = 0
    @State private var events: [StatsLogic.LogEvent] = []
    var body: some View {
        let shown = segment == 0 ? events : events.filter(\.isWarning)
        HomeCardShell(title: "事件", icon: "bell.badge") {
            Picker("事件", selection: $segment) {
                Text("全部").tag(0); Text("警告").tag(1)
            }
            .pickerStyle(.segmented)
            if shown.isEmpty {
                Text("暂无事件").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(shown.prefix(6)) { event in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: event.isWarning
                              ? "exclamationmark.triangle.fill" : "info.circle")
                            .font(.caption)
                            .foregroundStyle(event.isWarning ? .orange : .secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(event.text).font(.caption).lineLimit(2)
                            if !event.stamp.isEmpty {
                                Text(event.stamp).font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { events = StatsLogic.parseEvents(logText: AppLog.read()) }
    }
}

struct CustomizeHomeSheet: View {
    @ObservedObject var prefs: HomeCardPrefs
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                ForEach(prefs.order) { card in
                    HStack(spacing: 10) {
                        LiquidGlassIcon(systemName: card.icon, size: 30,
                                        active: !prefs.hidden.contains(card))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.title)
                            Text(card.pageTitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { !prefs.hidden.contains(card) },
                            set: { on in
                                if on { prefs.hidden.remove(card) } else { prefs.hidden.insert(card) }
                                prefs.save()
                            }))
                        .labelsHidden()
                    }
                }
                .onMove { from, to in
                    prefs.order.move(fromOffsets: from, toOffset: to)
                    prefs.save()
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("自定义首页")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
