import Network
import SwiftUI
import UIKit

/// 0.7.0 工具页新页面：最近请求 / DNS 缓存 / 网络诊断 / 临时规则 / 流量统计 / 日志簿。
/// 数据全部来自 LiveStatsStore 真实采样与 App 日志。

struct RecentRequestsView: View {
    @ObservedObject var stats: LiveStatsStore = .shared
    @State private var search = ""
    @State private var protoFilter: String?
    @State private var policyFilter: String?
    @State private var hostFilter: String?
    @State private var statusFilter: String?
    @State private var inverted: Set<String> = []
    @State private var selected: RecentRequest?

    private func passes(_ value: String, _ filter: String?, _ key: String) -> Bool {
        guard let filter else { return true }
        let hit = value == filter
        return inverted.contains(key) ? !hit : hit
    }
    private var shown: [RecentRequest] {
        stats.recentRequests.filter { req in
            passes(req.network.uppercased(), protoFilter, "proto")
            && passes(req.policy, policyFilter, "policy")
            && passes(req.host, hostFilter, "host")
            && passes(req.isActive ? "活跃" : "已关闭", statusFilter, "status")
            && (search.isEmpty || req.host.lowercased().contains(search.lowercased())
                || req.policy.lowercased().contains(search.lowercased())
                || req.rule.lowercased().contains(search.lowercased()))
        }
    }
    private func chip(_ title: String, _ value: String?, _ key: String,
                      _ options: [String], _ set: @escaping (String?) -> Void) -> some View {
        Menu {
            Button("全部") { set(nil); inverted.remove(key) }
            ForEach(options, id: \.self) { opt in
                Button { set(opt) } label: {
                    if value == opt { Label(opt, systemImage: "checkmark") } else { Text(opt) }
                }
            }
            if value != nil {
                Divider()
                Button(inverted.contains(key) ? "取消反转" : "反转（排除）") {
                    if inverted.contains(key) { inverted.remove(key) } else { inverted.insert(key) }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(value.map { "\(inverted.contains(key) ? "≠" : "")\($0)" } ?? title)
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(value == nil ? Color(.tertiarySystemFill) : Color.accentColor.opacity(0.18),
                        in: Capsule())
        }
    }
    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("协议", protoFilter, "proto",
                             Array(Set(stats.recentRequests.map { $0.network.uppercased() })).sorted()) { protoFilter = $0 }
                        chip("策略", policyFilter, "policy",
                             Array(Set(stats.recentRequests.map { $0.policy })).sorted()) { policyFilter = $0 }
                        chip("主机名", hostFilter, "host",
                             Array(Set(stats.recentRequests.map { $0.host })).sorted()) { hostFilter = $0 }
                        chip("状态", statusFilter, "status", ["活跃", "已关闭"]) { statusFilter = $0 }
                        if protoFilter != nil || policyFilter != nil || hostFilter != nil || statusFilter != nil {
                            Button("清除") {
                                protoFilter = nil; policyFilter = nil
                                hostFilter = nil; statusFilter = nil; inverted = []
                            }.font(.caption)
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            }
            if shown.isEmpty {
                MengyuEmptyState(title: "暂无请求记录", systemImage: "list.bullet.rectangle",
                                 description: "连接后内核连接会自动记录到这里")
            }
            ForEach(shown) { req in
                Button { selected = req } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle().fill(req.isActive ? .green : .secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            Text(req.host).font(.subheadline.weight(.medium)).lineLimit(1)
                            Spacer()
                            Text(req.network.uppercased()).font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 8) {
                            Text(req.isActive ? "活跃" : "已关闭")
                            Text("↓ \(ClashAPIClient.formatBytes(req.download))")
                            Text("↑ \(ClashAPIClient.formatBytes(req.upload))")
                            Text(req.policy).lineLimit(1)
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .searchable(text: $search, prompt: "过滤主机、策略或规则")
        .navigationTitle("最近请求")
        .sheet(item: $selected) { req in RequestDetailSheet(req: req) }
        .mengyuEntrance().mengyuTint()
    }
}

/// Egern/Surge 式连接详情：地址 / 状态 / 策略 / 网络，增加规则变体与开启 MITM。
struct RequestDetailSheet: View {
    let req: RecentRequest
    @ObservedObject var stats: LiveStatsStore = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var ruleChoice: RuleChoice?
    @State private var mitmMessage: String?
    @State private var rateSamples: [Int64] = []
    @State private var lastBytes: Int64?

    struct RuleChoice: Identifiable {
        var id: String { type + content }
        var label: String
        var type: String
        var content: String
    }
    private var hostOnly: String {
        req.host.split(separator: ":").first.map(String.init) ?? req.host
    }
    private var isIP: Bool {
        hostOnly.allSatisfy { $0.isNumber || $0 == "." } && hostOnly.contains(".")
    }
    private var ruleChoices: [RuleChoice] {
        if isIP {
            return [RuleChoice(label: "IP 地址", type: "IP-CIDR", content: "\(hostOnly)/32")]
        }
        let parts = hostOnly.split(separator: ".").map(String.init)
        var out = [RuleChoice(label: "域名", type: "DOMAIN", content: hostOnly)]
        if parts.count >= 2 {
            for i in 1..<(parts.count - 1) {
                out.append(RuleChoice(label: "域名后缀", type: "DOMAIN-SUFFIX",
                                      content: parts[i...].joined(separator: ".")))
            }
            out.append(RuleChoice(label: "域名后缀", type: "DOMAIN-SUFFIX",
                                  content: parts.suffix(2).joined(separator: ".")))
        }
        for part in parts.dropLast(2) where part.count >= 3 {
            out.append(RuleChoice(label: "域名关键词", type: "DOMAIN-KEYWORD", content: part))
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.type + $0.content).inserted }
    }
    private var live: RecentRequest {
        stats.recentRequests.first { $0.id == req.id } ?? req
    }
    var body: some View {
        NavigationStack {
            List {
                Section("地址") {
                    LabeledContent("地址", value: req.host)
                    if !req.sourcePort.isEmpty { LabeledContent("本地端口", value: req.sourcePort) }
                    if !isIP { LabeledContent("SNI / 主机", value: hostOnly) }
                    LabeledContent("协议", value: req.network.uppercased())
                    if !req.destIP.isEmpty {
                        LabeledContent("解析 IP", value: req.destPort.isEmpty ? req.destIP : "\(req.destIP):\(req.destPort)")
                    }
                }
                Section("状态") {
                    if !req.start.isEmpty { LabeledContent("开始时间", value: req.start) }
                    LabeledContent("状态", value: live.isActive ? "活跃" : "已关闭")
                    if !req.inboundType.isEmpty { LabeledContent("类型", value: req.inboundType) }
                }
                Section("策略") {
                    LabeledContent("策略", value: req.policy)
                    LabeledContent("规则", value: req.rule)
                }
                Section("网络") {
                    if rateSamples.count >= 2 {
                        WaveformBars(samples: rateSamples)
                            .frame(height: 72)
                    }
                    LabeledContent("总上传", value: ClashAPIClient.formatBytes(live.upload))
                    LabeledContent("总下载", value: ClashAPIClient.formatBytes(live.download))
                }
                if let mitmMessage {
                    Section { Text(mitmMessage).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(hostOnly)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = req.host
                        } label: { Label("复制地址", systemImage: "doc.on.doc") }
                        Menu {
                            ForEach(ruleChoices) { choice in
                                Button { ruleChoice = choice } label: {
                                    VStack(alignment: .leading) {
                                        Text(choice.label)
                                        Text(choice.content).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } label: { Label("添加规则…", systemImage: "plus") }
                        if !isIP {
                            Button { enableMITM() } label: {
                                Label("开启 MITM", systemImage: "lock.open")
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(item: $ruleChoice) { choice in
                AddRuleFromRequestSheet(req: req, ruleType: choice.type, ruleContent: choice.content)
            }
            .task {
                while !Task.isCancelled {
                    let total = live.upload + live.download
                    if let last = lastBytes {
                        rateSamples.append(max(0, total - last))
                        if rateSamples.count > 60 { rateSamples.removeFirst() }
                    }
                    lastBytes = total
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }
    @MainActor private func enableMITM() {
        let store = ModuleStore.shared
        var hosts = store.modules.first { $0.id == "manual-mitm" }?.mitmHostnames ?? []
        if !hosts.contains(hostOnly) { hosts.append(hostOnly) }
        let text = """
        #!name=手动 MITM
        #!desc=由连接详情开启 MITM 的域名
        [MITM]
        hostname = %APPEND% \(hosts.joined(separator: ", "))
        """
        store.saveModule(id: "manual-mitm", text: text)
        store.setEnabled("manual-mitm", enabled: true)
        store.mitmEnabled = true
        mitmMessage = "已把 \(hostOnly) 加入手动 MITM 模块并启用，断开重连后生效（CA 需已生成并完全信任）。"
        AppLog.log("[MITM] 连接详情开启 MITM 域名已加入手动模块")
    }
}

struct ConnRateChart: View {
    let samples: [Int64]
    var body: some View {
        GeometryReader { geo in
            let peak = max(samples.max() ?? 1, 1)
            Path { path in
                let w = geo.size.width, h = geo.size.height
                path.move(to: CGPoint(x: 0, y: h))
                for (i, v) in samples.enumerated() {
                    let x = w * CGFloat(i) / CGFloat(max(samples.count - 1, 1))
                    let y = h - h * CGFloat(v) / CGFloat(peak)
                    path.addLine(to: CGPoint(x: x, y: y))
                }
                path.addLine(to: CGPoint(x: w, y: h))
                path.closeSubpath()
            }
            .fill(Color.green.opacity(0.55))
        }
    }
}

struct AddRuleFromRequestSheet: View {
    let req: RecentRequest
    var ruleType: String = "DOMAIN-SUFFIX"
    var ruleContent: String = ""
    @Environment(\.dismiss) private var dismiss
    @State private var policy = "REJECT"
    @State private var customPolicy = ""
    private var content: String {
        ruleContent.isEmpty
            ? (req.host.split(separator: ":").first.map(String.init) ?? req.host)
            : ruleContent
    }
    private var finalPolicy: String {
        policy == "自定义" ? customPolicy.trimmingCharacters(in: .whitespaces) : policy
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("规则预览") {
                    Text("\(ruleType),\(content),\(finalPolicy.isEmpty ? "策略" : finalPolicy)\(ruleType == "IP-CIDR" ? ",no-resolve" : "")")
                        .font(.subheadline.monospacedDigit())
                }
                Section("策略") {
                    Picker("策略", selection: $policy) {
                        Text("REJECT 阻止请求").tag("REJECT")
                        Text("DIRECT 不使用代理").tag("DIRECT")
                        Text("自定义策略组").tag("自定义")
                    }
                    if policy == "自定义" {
                        TextField("策略组名", text: $customPolicy)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
                Section {
                    Text("写入临时规则，断开重连后注入配置头部优先匹配。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("新建规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        TempRuleStore.shared.add(StatsLogic.TempRule(
                            id: UUID().uuidString, type: ruleType, content: content,
                            policy: finalPolicy, comment: "Added for: \(req.host)", enabled: true))
                        AppLog.log("[临时规则] 由请求新增 \(ruleType) 规则")
                        dismiss()
                    }
                    .disabled(finalPolicy.isEmpty)
                }
            }
        }
    }
}

struct DNSCacheView: View {
    @ObservedObject var stats: LiveStatsStore = .shared
    @ObservedObject var tunnel: TunnelManager
    @State private var domain = ""
    @State private var busy = false
    @State private var message: String?
    var body: some View {
        List {
            Section("查询并缓存") {
                HStack {
                    TextField("域名，如 www.apple.com", text: $domain)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(busy ? "查询中…" : "查询") {
                        Task { await query() }
                    }
                    .disabled(busy || domain.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("缓存条目（\(stats.dnsCache.count)）") {
                if stats.dnsCache.isEmpty {
                    Text("暂无缓存，先查询一个域名").font(.caption).foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    ForEach(stats.dnsCache) { entry in
                        let remain = StatsLogic.dnsRemainingSeconds(
                            expiresAt: entry.expiresAt, now: context.date)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(entry.domain).font(.subheadline.weight(.medium))
                                Text(entry.type).font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                Spacer()
                                Text(remain > 0 ? "剩余 \(remain)s" : "已过期")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(remain > 0 ? .green : .red)
                            }
                            Text(entry.answers.joined(separator: ", "))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text("TTL \(entry.ttl)s").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            if !stats.dnsCache.isEmpty {
                Section {
                    Button(role: .destructive) { stats.clearDNSCache() } label: {
                        Label("清空缓存记录", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("DNS 缓存")
        .mengyuEntrance().mengyuTint()
    }

    private func query() async {
        guard let endpoint = tunnel.controllerEndpoint else {
            message = "未连接，无法经内核查询"
            return
        }
        busy = true
        defer { busy = false }
        let name = domain.trimmingCharacters(in: .whitespaces)
        do {
            let result = try await ClashAPIClient.queryDNS(
                domain: name, type: "A", endpoint: endpoint)
            stats.recordDNSCache(domain: name, type: "A", result: result)
            message = result.answers.isEmpty ? "无 A 记录返回" : "已缓存 \(result.answers.count) 条记录"
        } catch {
            message = "查询失败：\(error.localizedDescription)"
        }
    }
}

struct NetworkDiagnosticsView: View {
    @ObservedObject var stats: LiveStatsStore = .shared
    @ObservedObject var tunnel: TunnelManager
    @State private var lines: [String] = []
    @State private var running = false
    @State private var showThroughput = false
    var body: some View {
        List {
            Section("当前网络") {
                LabeledContent("接口", value: stats.networkKind)
                MaskedIPRow(label: "本地 IP", value: stats.localIP)
                LabeledContent("隧道", value: tunnel.status == .connected ? "已连接" : "未连接")
                LabeledContent("出站模式", value: stats.mode.title)
            }
            Section {
                Button {
                    Task { await runDiagnostics() }
                } label: {
                    Label(running ? "诊断中…" : "运行完整诊断",
                          systemImage: "stethoscope")
                }
                .disabled(running)
                Button {
                    showThroughput = true
                } label: {
                    Label("吞吐量测试（下载/上传）", systemImage: "speedometer")
                }
            }
            if !lines.isEmpty {
                Section("诊断结果") {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospacedDigit())
                    }
                }
            }
        }
        .navigationTitle("网络诊断")
        .mengyuEntrance().mengyuTint()
        .sheet(isPresented: $showThroughput) { ThroughputSheet() }
    }

    private func runDiagnostics() async {
        running = true
        defer { running = false }
        lines = []
        lines.append("接口：\(stats.networkKind)，本地 IP \(stats.localIP.isEmpty ? "—" : StatsLogic.maskedIP(stats.localIP))（完整值在上方点眼睛查看）")
        // DNS 测试（经内核）
        if let endpoint = tunnel.controllerEndpoint {
            let start = Date()
            if let result = try? await ClashAPIClient.queryDNS(
                domain: "www.apple.com", type: "A", endpoint: endpoint) {
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                lines.append("DNS 测试：\(ms) ms，返回 \(result.answers.count) 条记录")
                stats.recordDNSCache(domain: "www.apple.com", type: "A", result: result)
            } else {
                lines.append("DNS 测试：失败（内核无响应）")
            }
            // 策略延迟测试（当前组当前节点）
            if let proxies = try? await ClashAPIClient.fetchProxies(endpoint: endpoint),
               let group = proxies.groups.first(where: { $0.name != "GLOBAL" }) ?? proxies.groups.first {
                if let delay = try? await ClashAPIClient.testNodeDelay(
                    name: group.now, endpoint: endpoint), delay > 0 {
                    lines.append("代理策略测试：\(group.name) → \(group.now) \(delay) ms")
                } else {
                    lines.append("代理策略测试：\(group.name) → \(group.now) 超时")
                }
            }
            if let delay = try? await ClashAPIClient.testNodeDelay(
                name: "DIRECT", endpoint: endpoint), delay > 0 {
                lines.append("直连测试：DIRECT \(delay) ms")
            } else {
                lines.append("直连测试：无结果（内核未提供 DIRECT 延迟）")
            }
        } else {
            lines.append("隧道未连接，跳过内核 DNS/策略测试")
        }
        // UDP 转发：向公共 DNS 发真实查询包
        let udpOK = await Self.udpDNSTest()
        lines.append(udpOK ? "UDP 转发：公共 DNS 有响应" : "UDP 转发：无响应（可能被网络拦截）")
        // 外部 IP
        await stats.refreshExternalIP()
        lines.append("外部 IP：\(stats.externalIP.ipv4.isEmpty ? "查询失败" : StatsLogic.maskedIP(stats.externalIP.ipv4))"
                     + (stats.externalIP.region.isEmpty ? "" : "（\(stats.externalIP.region)）"))
        AppLog.log("[诊断] 网络诊断完成 \(lines.count) 项")
    }

    static func udpDNSTest() async -> Bool {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(host: "8.8.8.8", port: 53, using: .udp)
            var finished = false
            let finish: (Bool) -> Void = { ok in
                if !finished { finished = true; conn.cancel(); continuation.resume(returning: ok) }
            }
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    // 最小 DNS 查询：example.com A
                    let query: [UInt8] = [
                        0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                        0x07, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65,
                        0x03, 0x63, 0x6f, 0x6d, 0x00, 0x00, 0x01, 0x00, 0x01]
                    conn.send(content: Data(query), completion: .contentProcessed { _ in
                        conn.receiveMessage { data, _, _, _ in
                            finish(data != nil && !(data?.isEmpty ?? true))
                        }
                    })
                } else if case .failed = state {
                    finish(false)
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(false) }
        }
    }
}

struct ThroughputSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var log: [String] = []
    @State private var running = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(running ? "测试中…" : "开始下载+上传测试") {
                        Task { await run() }
                    }
                    .disabled(running)
                    Text("经当前出站向 Cloudflare 测速端点传真实数据，逐秒记录。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospacedDigit())
                }
            }
            .navigationTitle("吞吐量测试")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func run() async {
        running = true
        defer { running = false }
        log = []
        // 下载 10MB
        do {
            let start = Date()
            let (data, _) = try await URLSession.shared.data(
                from: URL(string: "https://speed.cloudflare.com/__down?bytes=10000000")!)
            let secs = max(Date().timeIntervalSince(start), 0.01)
            let mbps = Double(data.count) * 8 / secs / 1_000_000
            log.append(String(format: "下载 %.1f MB，用时 %.1fs，约 %.1f Mbps",
                              Double(data.count) / 1_000_000, secs, mbps))
        } catch {
            log.append("下载测试失败：\(error.localizedDescription)")
        }
        // 上传 2MB
        do {
            var request = URLRequest(url: URL(string: "https://speed.cloudflare.com/__up")!)
            request.httpMethod = "POST"
            request.httpBody = Data(repeating: 0x61, count: 2_000_000)
            let start = Date()
            _ = try await URLSession.shared.data(for: request)
            let secs = max(Date().timeIntervalSince(start), 0.01)
            let mbps = 2_000_000.0 * 8 / secs / 1_000_000
            log.append(String(format: "上传 2.0 MB，用时 %.1fs，约 %.1f Mbps", secs, mbps))
        } catch {
            log.append("上传测试失败：\(error.localizedDescription)")
        }
    }
}

struct TempRulesView: View {
    @ObservedObject var store: TempRuleStore = .shared
    @State private var showingAdd = false
    var body: some View {
        List {
            Section {
                Text("临时规则在下次连接时注入配置 rules 头部优先匹配，断开重连生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.rules.isEmpty {
                MengyuEmptyState(title: "暂无临时规则", systemImage: "list.bullet.rectangle",
                                 description: "点右上角新增一条")
            }
            ForEach(store.rules) { rule in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.ruleLine).font(.subheadline.monospacedDigit())
                        if !rule.comment.isEmpty {
                            Text(rule.comment).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { rule.enabled },
                        set: { on in
                            if let idx = store.rules.firstIndex(where: { $0.id == rule.id }) {
                                store.rules[idx].enabled = on
                                store.save()
                            }
                        }))
                    .labelsHidden()
                }
                .swipeActions {
                    Button(role: .destructive) { store.remove(id: rule.id) } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("临时规则")
        .mengyuEntrance().mengyuTint()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingAdd = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showingAdd) { AddTempRuleSheet(store: store) }
    }
}

struct AddTempRuleSheet: View {
    @ObservedObject var store: TempRuleStore
    @Environment(\.dismiss) private var dismiss
    @State private var type = "DOMAIN-SUFFIX"
    @State private var content = ""
    @State private var policy = "DIRECT"
    @State private var comment = ""
    private let types = ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "IP-CIDR", "GEOIP"]
    var body: some View {
        NavigationStack {
            Form {
                Picker("类型", selection: $type) {
                    ForEach(types, id: \.self) { Text($0).tag($0) }
                }
                TextField("内容，如 example.com", text: $content)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("策略（DIRECT / REJECT / 策略组名）", text: $policy)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("注释（可选）", text: $comment)
            }
            .navigationTitle("新增临时规则")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.add(StatsLogic.TempRule(
                            id: UUID().uuidString, type: type,
                            content: content.trimmingCharacters(in: .whitespaces),
                            policy: policy.trimmingCharacters(in: .whitespaces),
                            comment: comment, enabled: true))
                        AppLog.log("[临时规则] 新增 \(type) 规则")
                        dismiss()
                    }
                    .disabled(content.trimmingCharacters(in: .whitespaces).isEmpty
                              || policy.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct TrafficStatsView: View {
    // 快照刷新：不直接观察 LiveStatsStore，否则每轮轮询整页重排；
    // 进入取一次，之后每 2 秒节流更新快照
    private struct Snapshot {
        var requestTotal = 0
        var activeCount = 0
        var hostEntries: [StatsLogic.RankEntry] = []
        var policyEntries: [StatsLogic.RankEntry] = []
        var ruleCounts: [(name: String, count: Int)] = []
        var requestCount = 0
    }
    @State private var snapshot = Snapshot()
    @State private var groupBy = 0  // 0 主机 1 策略
    @State private var ascending = false

    @MainActor private func refreshSnapshot() {
        let stats = LiveStatsStore.shared
        snapshot = Snapshot(
            requestTotal: stats.requestTotal,
            activeCount: stats.recentRequests.filter { $0.isActive }.count,
            hostEntries: stats.hostRanking(),
            policyEntries: stats.policyRanking(),
            ruleCounts: Dictionary(grouping: stats.recentRequests, by: { $0.rule })
                .map { (name: $0.key, count: $0.value.count) }
                .sorted { $0.count > $1.count },
            requestCount: stats.recentRequests.count)
    }

    var body: some View {
        var entries = groupBy == 0 ? snapshot.hostEntries : snapshot.policyEntries
        if ascending { entries.reverse() }
        let total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        return List {
            Section("分析") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading) {
                        Text("全部连接").font(.caption).foregroundStyle(.secondary)
                        NumberFlowText(value: snapshot.requestTotal)
                    }
                    Spacer()
                    VStack(alignment: .leading) {
                        Text("活跃连接").font(.caption).foregroundStyle(.secondary)
                        NumberFlowText(value: snapshot.activeCount)
                    }
                    Spacer()
                }
                let policies = snapshot.policyEntries
                let pTotal = max(policies.reduce(Int64(0)) { $0 + $1.bytes }, 1)
                if !policies.isEmpty {
                    // 比例条不用 GeometryReader：HStack 按 flex 权重分配
                    HStack(spacing: 1) {
                        ForEach(Array(policies.enumerated()), id: \.offset) { idx, entry in
                            Rectangle()
                                .fill([Color.orange, .green, .blue, .purple, .pink, .teal][idx % 6])
                                .frame(maxWidth: .infinity)
                                .layoutPriority(Double(entry.bytes) / Double(pTotal))
                        }
                    }
                    .frame(height: 10)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    ForEach(policies.prefix(6)) { entry in
                        HStack {
                            Text(entry.name).lineLimit(1)
                            Spacer()
                            Text(ClashAPIClient.formatBytes(entry.bytes))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }.font(.caption)
                    }
                }
                if !snapshot.ruleCounts.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(snapshot.ruleCounts.prefix(8), id: \.name) { r in
                                VStack(spacing: 2) {
                                    EasingRing(fraction: Double(r.count) / Double(max(snapshot.requestCount, 1)),
                                               centerText: "\(r.count)", size: 64)
                                    Text(r.name).font(.caption2).lineLimit(1).frame(width: 72)
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Picker("分组", selection: $groupBy) {
                    Text("主机").tag(0); Text("策略").tag(1)
                }
                .pickerStyle(.segmented)
                HStack {
                    Button(ascending ? "升序" : "降序") { ascending.toggle() }
                        .font(.caption)
                    Spacer()
                    if !entries.isEmpty {
                        ShareLink(item: exportText(entries)) {
                            Label("导出", systemImage: "square.and.arrow.up").font(.caption)
                        }
                    }
                    Button(role: .destructive) {
                        LiveStatsStore.shared.clearSessionStats()
                        refreshSnapshot()
                    } label: {
                        Label("清空会话统计", systemImage: "trash").font(.caption)
                    }
                }
            }
            if entries.isEmpty {
                MengyuEmptyState(title: "暂无统计", systemImage: "chart.bar",
                                 description: "连接后按主机/策略自动汇总")
            }
            ForEach(entries) { entry in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name).font(.subheadline).lineLimit(1)
                        Text("\(entry.count) 条连接").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ClashAPIClient.formatBytes(entry.bytes))
                            .font(.subheadline.monospacedDigit())
                        Text("\(Int(StatsLogic.share(part: entry.bytes, total: total) * 100))%")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("流量统计")
        .mengyuEntrance().mengyuTint()
        .task {
            refreshSnapshot()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { break }
                refreshSnapshot()
            }
        }
    }

    private func exportText(_ entries: [StatsLogic.RankEntry]) -> String {
        entries.map { "\($0.name)\t\(ClashAPIClient.formatBytes($0.bytes))\t\($0.count) 条" }
            .joined(separator: "\n")
    }
}

struct LogBookView: View {
    @State private var filter = 0  // 0 全部 1 警告
    @State private var category = "全部"
    @State private var groups: [(day: String, events: [StatsLogic.LogEvent])] = []
    var body: some View {
        List {
            Section {
                Picker("过滤", selection: $filter) {
                    Text("全部").tag(0); Text("警告").tag(1)
                }
                .pickerStyle(.segmented)
                Picker("分类", selection: $category) {
                    ForEach(["全部", "策略组", "脚本", "资源", "网络", "其他"], id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .pickerStyle(.segmented)
            }
            ForEach(groups, id: \.day) { group in
                let shown = group.events.filter {
                    (filter == 0 || $0.isWarning)
                        && (category == "全部" || StatsLogic.eventCategory($0.text) == category)
                }
                if !shown.isEmpty {
                    Section(group.day) {
                        ForEach(shown) { event in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: event.isWarning
                                      ? "exclamationmark.triangle.fill" : "info.circle")
                                    .font(.caption)
                                    .foregroundStyle(event.isWarning ? .orange : .secondary)
                                Text(event.text).font(.caption)
                            }
                        }
                    }
                }
            }
            if groups.isEmpty {
                MengyuEmptyState(title: "暂无日志事件", systemImage: "book")
            }
        }
        .navigationTitle("日志簿")
        .mengyuEntrance().mengyuTint()
        .task {
            // 后台读日志+解析，不在主线程同步读 512KB
            let loaded = await Task.detached(priority: .utility) {
                let events = StatsLogic.parseEvents(logText: AppLog.read(), limit: 300)
                var map: [String: [StatsLogic.LogEvent]] = [:]
                for e in events {
                    let day = String(e.stamp.prefix(10))
                    map[day.isEmpty ? "未知日期" : day, default: []].append(e)
                }
                return map.sorted { $0.key > $1.key }
                    .map { (day: $0.key, events: $0.value) }
            }.value
            groups = loaded
        }
    }
}
