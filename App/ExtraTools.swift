import Network
import SwiftUI

/// 0.7.0 三家合并补充（Reka/Egern 有真实数据的部分）：
/// 泄漏检测 / 性能记录 / 网络场景 / 实用探测（端口扫描、WHOIS）/ 帮助与参数表。

struct LeakCheckView: View {
    @ObservedObject var stats: LiveStatsStore = .shared
    @ObservedObject var tunnel: TunnelManager
    @State private var checking = false
    @State private var stunBlocked: Bool?
    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    EasingRing(fraction: tunnel.status == .connected ? 1 : 0,
                               centerText: tunnel.status == .connected ? "已连" : "未连", size: 66)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("出口与泄漏概览").font(.headline)
                        HStack(spacing: 6) {
                            MengyuCapsule(text: tunnel.status == .connected ? "隧道已连接" : "隧道未连接",
                                          color: tunnel.status == .connected ? .green : .orange)
                            if let stunBlocked {
                                MengyuCapsule(text: stunBlocked ? "STUN 已拦截" : "STUN 未拦截",
                                              color: stunBlocked ? .green : .red)
                            }
                        }
                        Text(stats.externalIP.region.isEmpty ? "地区待检测" : stats.externalIP.region)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)
                .mengyuEntrance()
            }
            Section("出口检测") {
                LabeledContent("隧道", value: tunnel.status == .connected ? "已连接" : "未连接")
                MaskedIPRow(label: "外部 IPv4", value: stats.externalIP.ipv4)
                if !stats.externalIP.ipv6.isEmpty {
                    MaskedIPRow(label: "外部 IPv6", value: stats.externalIP.ipv6,
                                font: .caption.monospacedDigit())
                }
                if !stats.externalIP.region.isEmpty {
                    LabeledContent("地区", value: stats.externalIP.region)
                }
                MaskedIPRow(label: "本地 IP", value: stats.localIP)
                if let stunBlocked {
                    LabeledContent("配置 STUN/WebRTC 拦截规则",
                                   value: stunBlocked ? "已配置" : "未发现")
                }
                Button(checking ? "检测中…" : "重新检测") {
                    Task { await check() }
                }
                .disabled(checking)
            }
            Section {
                Text("判定：连接后外部 IP 应为节点出口而非本地宽带 IP。WebRTC 泄漏发生在浏览器/App 内部，梦屿只能靠配置里的 STUN 端口拦截规则降低风险，上方为当前配置真实检查结果。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("泄漏检测")
        .mengyuEntrance().mengyuTint()
        .task { await check() }
    }

    private func check() async {
        checking = true
        defer { checking = false }
        await stats.refreshExternalIP()
        let yaml = ConfigStore.currentYAML() ?? ""
        stunBlocked = yaml.lowercased().contains("stun")
            || yaml.contains("3478") || yaml.contains("19302")
    }
}

struct PerformanceRecord: Codable, Identifiable {
    var id: String
    var date: Date
    var memoryBytes: Int64
    var peakDown: Int64
    var peakUp: Int64
    var connections: Int
    var requests: Int
}

@MainActor
final class PerformanceStore: ObservableObject {
    static let shared = PerformanceStore()
    @Published var records: [PerformanceRecord] = []
    private let key = "mengyu.performanceRecords.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([PerformanceRecord].self, from: data) {
            records = decoded
        }
    }
    func record(stats: LiveStatsStore) {
        records.insert(PerformanceRecord(
            id: UUID().uuidString, date: Date(),
            memoryBytes: Int64(stats.memory?.displayBytes ?? 0),
            peakDown: stats.peakDown, peakUp: stats.peakUp,
            connections: stats.connections.count, requests: stats.requestTotal), at: 0)
        if records.count > 100 { records.removeLast(records.count - 100) }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    func clear() { records = []; UserDefaults.standard.removeObject(forKey: key) }
}

struct PerformanceView: View {
    @ObservedObject var stats: LiveStatsStore = .shared
    @ObservedObject var store: PerformanceStore = .shared
    var body: some View {
        List {
            Section("性能概览") {
                HStack(alignment: .top, spacing: 12) {
                    MengyuOverviewMetric(icon: "waveform.path.ecg", title: "当前连接",
                                         value: stats.connections.count)
                    MengyuOverviewMetric(icon: "list.bullet.rectangle.fill", title: "累计请求",
                                         value: stats.requestTotal)
                    MengyuOverviewMetric(icon: "clock.arrow.circlepath", title: "历史快照",
                                         value: store.records.count)
                }
                if store.records.count >= 2 {
                    VStack(alignment: .leading, spacing: 4) {
                        WaveformBars(samples: store.records.reversed().map(\.peakDown))
                            .frame(height: 54)
                        Text("历史峰值下载波形（旧 → 新）").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            Section("当前") {
                LabeledContent("内核内存",
                               value: ClashAPIClient.formatBytes(Int64(stats.memory?.displayBytes ?? 0)))
                LabeledContent("峰值下载", value: ClashAPIClient.formatSpeed(stats.peakDown))
                LabeledContent("峰值上传", value: ClashAPIClient.formatSpeed(stats.peakUp))
                LabeledContent("连接 / 请求", value: "\(stats.connections.count) / \(stats.requestTotal)")
                Button("记录当前性能快照") { store.record(stats: stats) }
            }
            Section("历史记录（\(store.records.count)）") {
                if store.records.isEmpty {
                    MengyuEmptyState(title: "暂无性能记录", systemImage: "gauge.with.dots.needle.67percent",
                                     description: "点上方「记录当前性能快照」保存第一条。")
                }
                ForEach(store.records) { record in
                    MengyuGlassRow(icon: "gauge.with.dots.needle.67percent") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline.weight(.medium))
                            HStack(spacing: 6) {
                                MengyuCapsule(text: "连接 \(record.connections)")
                                MengyuCapsule(text: "请求 \(record.requests)", color: .teal)
                                MengyuCapsule(text: "内存 \(ClashAPIClient.formatBytes(record.memoryBytes))", color: .purple)
                            }
                            Text("↓峰值 \(ClashAPIClient.formatSpeed(record.peakDown)) · ↑峰值 \(ClashAPIClient.formatSpeed(record.peakUp))")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                if !store.records.isEmpty {
                    Button(role: .destructive) { store.clear() } label: {
                        Label("清空记录", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("性能记录")
        .mengyuEntrance().mengyuTint()
    }
}

struct NetworkScene: Codable, Identifiable {
    var id: String
    var name: String
    var profileID: String
    var profileName: String
    var mode: String
}

struct NetworkScenesView: View {
    @ObservedObject var tunnel: TunnelManager
    @State private var scenes: [NetworkScene] = []
    @State private var newName = ""
    @State private var message: String?
    private let key = "mengyu.networkScenes.v1"
    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    MengyuOverviewMetric(icon: "rectangle.stack.fill", title: "已保存场景",
                                         value: scenes.count)
                    MengyuOverviewMetric(icon: "network", title: "当前模式",
                                         textValue: LiveStatsStore.shared.mode.title)
                    MengyuOverviewMetric(icon: "bolt.fill", title: "隧道",
                                         textValue: tunnel.status == .connected ? "已连接" : "未连接",
                                         active: tunnel.status == .connected)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 2, trailing: 4))
            }
            Section("新建场景（当前配置 + 当前出站模式）") {
                HStack {
                    TextField("场景名，如 家里 Wi-Fi", text: $newName)
                    Button("保存") { saveScene() }
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("已保存场景") {
                if scenes.isEmpty {
                    MengyuEmptyState(title: "暂无网络场景", systemImage: "rectangle.stack",
                                     description: "把当前配置与出站模式存成场景，之后一键切换。")
                }
                ForEach(scenes) { scene in
                    HStack(spacing: 12) {
                        LiquidGlassIcon(systemName: "rectangle.stack.fill", size: 38)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(scene.name).font(.subheadline.weight(.medium))
                            HStack(spacing: 6) {
                                MengyuCapsule(text: scene.profileName)
                                MengyuCapsule(text: ProxyMode(apiValue: scene.mode).title, color: .cyan)
                            }
                        }
                        Spacer()
                        Button("应用") { apply(scene) }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.13), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                            .buttonStyle(PressBounceStyle())
                    }
                    .padding(.vertical, 3)
                    .mengyuEntrance()
                    .swipeActions {
                        Button(role: .destructive) {
                            scenes.removeAll { $0.id == scene.id }
                            persist()
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
            }
            Section {
                Text("应用场景会切换到该配置并设置出站模式；已连接时需断开重连让新配置生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("网络场景")
        .mengyuEntrance().mengyuTint()
        .onAppear {
            if let data = UserDefaults.standard.data(forKey: key),
               let decoded = try? JSONDecoder().decode([NetworkScene].self, from: data) {
                scenes = decoded
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(scenes) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func saveScene() {
        let store = ConfigStore()
        store.refresh()
        guard let active = store.activeProfile else {
            message = "还没有配置，先导入"
            return
        }
        scenes.insert(NetworkScene(
            id: UUID().uuidString,
            name: newName.trimmingCharacters(in: .whitespaces),
            profileID: active.id, profileName: active.name,
            mode: LiveStatsStore.shared.mode.rawValue), at: 0)
        persist()
        newName = ""
        message = "场景已保存"
    }

    private func apply(_ scene: NetworkScene) {
        let store = ConfigStore()
        store.refresh()
        if let profile = store.profiles.first(where: { $0.id == scene.profileID }) {
            store.selectProfile(profile)
        }
        if let endpoint = tunnel.controllerEndpoint {
            Task {
                try? await ClashAPIClient.setMode(
                    ProxyMode(apiValue: scene.mode), endpoint: endpoint)
            }
        }
        message = "已应用场景「\(scene.name)」，重连后配置生效"
        AppLog.log("[场景] 应用网络场景")
    }
}

struct ProbeToolsView: View {
    @State private var host = ""
    @State private var portsText = "80,443,22,53,8080"
    @State private var results: [String] = []
    @State private var busy = false
    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    MengyuOverviewMetric(icon: "dot.radiowaves.left.and.right", title: "结果行数",
                                         value: results.count)
                    MengyuOverviewMetric(icon: "checkmark.circle.fill", title: "开放端口",
                                         value: results.filter { $0.contains("开放") }.count,
                                         active: results.contains { $0.contains("开放") })
                    MengyuOverviewMetric(icon: "magnifyingglass", title: "状态",
                                         textValue: busy ? "探测中" : "待命", active: busy)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 2, trailing: 4))
            }
            Section("目标") {
                TextField("主机名或 IP", text: $host)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("端口（逗号分隔）", text: $portsText)
                    .keyboardType(.numbersAndPunctuation)
                HStack(spacing: 16) {
                    Button(busy ? "探测中…" : "端口扫描") {
                        Task { await scanPorts() }
                    }
                    Button("WHOIS 查询") {
                        Task { await whois() }
                    }
                }
                .disabled(busy || host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if results.isEmpty && !busy {
                Section {
                    MengyuEmptyState(title: "还没有探测结果", systemImage: "dot.radiowaves.left.and.right",
                                     description: "填主机后跑端口扫描或 WHOIS，结果会列在这里。")
                }
            }
            if !results.isEmpty {
                Section("结果") {
                    ForEach(Array(results.enumerated()), id: \.offset) { _, line in
                        let isOpen = line.contains("开放")
                        let isClosed = line.contains("关闭")
                        MengyuGlassRow(icon: isOpen ? "checkmark.circle.fill"
                                       : (isClosed ? "xmark.circle.fill" : "doc.text"),
                                       active: isOpen) {
                            Text(line).font(.caption.monospacedDigit())
                                .textSelection(.enabled)
                            Spacer()
                            if isOpen { MengyuCapsule(text: "开放", color: .green) }
                            if isClosed { MengyuCapsule(text: "关闭/超时", color: .orange) }
                        }
                    }
                }
            }
            Section {
                Text("Traceroute、局域网扫描、证书检查在 iOS 沙盒内无可靠数据源，未提供假入口。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("实用探测")
        .mengyuEntrance().mengyuTint()
    }

    private func scanPorts() async {
        busy = true
        defer { busy = false }
        results = []
        let target = host.trimmingCharacters(in: .whitespaces)
        let ports = portsText.split(separator: ",")
            .compactMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        for port in ports.prefix(20) {
            let open = await Self.tcpConnect(host: target, port: port)
            results.append("\(target):\(port) \(open ? "开放" : "关闭/超时")")
        }
    }

    static func tcpConnect(host: String, port: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(host: NWEndpoint.Host(host),
                                    port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            var finished = false
            let finish: (Bool) -> Void = { ok in
                if !finished { finished = true; conn.cancel(); continuation.resume(returning: ok) }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(false) }
        }
    }

    private func whois() async {
        busy = true
        defer { busy = false }
        results = []
        let target = host.trimmingCharacters(in: .whitespaces)
        let text = await Self.whoisQuery(domain: target)
        results = text.isEmpty ? ["WHOIS 无响应"] : text.components(separatedBy: "\n").prefix(40).map { $0 }
    }

    static func whoisQuery(domain: String) async -> String {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(host: "whois.iana.org", port: 43, using: .tcp)
            var finished = false
            var buffer = Data()
            let finish: (String) -> Void = { text in
                if !finished { finished = true; conn.cancel(); continuation.resume(returning: text) }
            }
            func receiveLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                    if let data { buffer.append(data) }
                    if isComplete || buffer.count > 200_000 {
                        finish(String(data: buffer, encoding: .utf8) ?? "")
                    } else {
                        receiveLoop()
                    }
                }
            }
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: Data((domain + "\r\n").utf8),
                              completion: .contentProcessed { _ in receiveLoop() })
                } else if case .failed = state {
                    finish("")
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                finish(String(data: buffer, encoding: .utf8) ?? "")
            }
        }
    }
}

struct HelpView: View {
    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    LiquidGlassIcon(systemName: "questionmark.circle.fill", size: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("梦屿帮助").font(.headline)
                        Text("常见问题、端口速查与版本信息。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MengyuCapsule(text: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                }
                .padding(.vertical, 2)
                .mengyuEntrance()
            }
            Section("常见问题") {
                DisclosureGroup("连接后没流量？") {
                    Text("先看首页活动卡速率与连接数，再到工具页网络诊断跑完整诊断；策略组当前节点延迟超时就换节点。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("模块改包不生效？") {
                    Text("确认 CA 已安装并完全信任、模块已启用、改包开关开着，然后断开重连；模块页会显示未生效原因。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("临时规则何时生效？") {
                    Text("下次连接时注入配置 rules 头部优先匹配，改完断开重连。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("配置参数速查") {
                helpRow(icon: "arrow.triangle.branch", title: "出站模式", value: "规则 / 全局 / 直连")
                helpRow(icon: "arrow.left.arrow.right", title: "本地回环", value: "HTTP 3080 · SOCKS5 3090")
                helpRow(icon: "lock.open.fill", title: "MITM 改包端口", value: "3099")
                helpRow(icon: "network.badge.shield.half.filled", title: "MCP 服务", value: "3095（工具页开关）")
                helpRow(icon: "gauge.with.dots.needle.67percent", title: "延迟分档", value: "<180 绿 · <450 橙 · ≥450 红")
            }
            Section("关于") {
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                Text("梦屿：mihomo 内核 iOS 代理，含模块改包、AI 助手与 MCP 联动。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("帮助与关于")
        .mengyuEntrance().mengyuTint()
    }

    private func helpRow(icon: String, title: String, value: String) -> some View {
        MengyuGlassRow(icon: icon) {
            Text(title).font(.subheadline.weight(.medium))
            Spacer()
            MengyuCapsule(text: value)
        }
    }
}
