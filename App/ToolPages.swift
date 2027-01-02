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

/// Surge 式请求详情：概览 + 增加规则（写临时规则，重连生效）。无请求/响应头数据源，不做假页签。
struct RequestDetailSheet: View {
    let req: RecentRequest
    @Environment(\.dismiss) private var dismiss
    @State private var showingAddRule = false
    @State private var copied = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 6) {
                        Image(systemName: "globe").font(.title)
                            .frame(width: 56, height: 56)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                        Text(req.host).font(.headline).multilineTextAlignment(.center)
                        HStack(spacing: 6) {
                            Text(req.network.uppercased())
                            Text(req.isActive ? "活跃" : "已关闭")
                                .foregroundStyle(req.isActive ? .green : .secondary)
                        }.font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                Section {
                    HStack(spacing: 12) {
                        Button { showingAddRule = true } label: {
                            Label("增加规则", systemImage: "plus.circle")
                        }
                        Spacer()
                        Button {
                            UIPasteboard.general.string = req.host
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制主机", systemImage: "link")
                        }
                    }
                }
                Section("流量") {
                    LabeledContent("下载", value: ClashAPIClient.formatBytes(req.download))
                    LabeledContent("上传", value: ClashAPIClient.formatBytes(req.upload))
                    if !req.start.isEmpty { LabeledContent("开始时间", value: req.start) }
                }
                Section("路由") {
                    LabeledContent("策略", value: req.policy)
                    LabeledContent("规则", value: req.rule)
                }
            }
            .navigationTitle("请求详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingAddRule) { AddRuleFromRequestSheet(req: req) }
        }
    }
}

struct AddRuleFromRequestSheet: View {
    let req: RecentRequest
    @Environment(\.dismiss) private var dismiss
    @State private var policy = "REJECT"
    @State private var customPolicy = ""
    private var hostOnly: String {
        req.host.split(separator: ":").first.map(String.init) ?? req.host
    }
    private var isIP: Bool {
        hostOnly.allSatisfy { $0.isNumber || $0 == "." } && hostOnly.contains(".")
    }
    private var ruleType: String { isIP ? "IP-CIDR" : "DOMAIN-SUFFIX" }
    private var ruleContent: String { isIP ? "\(hostOnly)/32" : hostOnly }
    private var finalPolicy: String {
        policy == "自定义" ? customPolicy.trimmingCharacters(in: .whitespaces) : policy
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("规则预览") {
                    Text("\(ruleType),\(ruleContent),\(finalPolicy.isEmpty ? "策略" : finalPolicy)\(isIP ? ",no-resolve" : "")")
                        .font(.subheadline.monospacedDigit())
                    Text(isIP ? "仅此 IP 地址" : "此域名及其子域名")
                        .font(.caption).foregroundStyle(.secondary)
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
                            id: UUID().uuidString, type: ruleType, content: ruleContent,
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
    @ObservedObject var stats: LiveStatsStore = .shared
    @State private var groupBy = 0  // 0 主机 1 策略
    @State private var ascending = false
    var body: some View {
        var entries = groupBy == 0 ? stats.hostRanking() : stats.policyRanking()
        if ascending { entries.reverse() }
        let total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        return List {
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
                    Button(role: .destructive) { stats.clearSessionStats() } label: {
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
        .onAppear {
            let events = StatsLogic.parseEvents(logText: AppLog.read(), limit: 300)
            var map: [String: [StatsLogic.LogEvent]] = [:]
            for e in events {
                let day = String(e.stamp.prefix(10))
                map[day.isEmpty ? "未知日期" : day, default: []].append(e)
            }
            groups = map.sorted { $0.key > $1.key }.map { (day: $0.key, events: $0.value) }
        }
    }
}
