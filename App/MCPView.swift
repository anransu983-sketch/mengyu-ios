import SwiftUI
import UIKit

/// MCP 服务端管理页：服务启停、绑定范围（本机 / Tailscale 局域网）、待确认写提案队列、
/// 配置回滚快照、Keychain 鉴权令牌、细粒度读写权限开关、敏感数据脱敏、本地自检与活动审计日志。
struct MCPView: View {
    @ObservedObject var hub: AppToolHub

    @State private var portText = ""
    @State private var revealToken = false
    @State private var copyFeedback: String?
    @State private var selfCheckStatus: String?
    @State private var selfCheckIsError = false
    @State private var runningSelfCheck = false
    @State private var confirmingRotate = false
    @State private var selectedPreset: MCPClientPreset = .antigravity
    @State private var showingExternalMCPEditor = false
    @State private var editingExternalServer: ExternalMCPServerConfig?
    @State private var refreshingExternalID: String?

    private var readScopes: [ToolPermissionScope] {
        ToolPermissionScope.allCases.filter { !$0.isWriteScope }
    }

    private var writeScopes: [ToolPermissionScope] {
        ToolPermissionScope.allCases.filter { $0.isWriteScope }
    }

    var body: some View {
        List {
            if !hub.pendingProposals.isEmpty {
                Section("待你确认的变更请求（\(hub.pendingProposals.count)）") {
                    ForEach(hub.pendingProposals) { item in
                        Button {
                            hub.presentingProposal = item
                        } label: {
                            HStack(spacing: 10) {
                                LiquidGlassIcon(systemName: "exclamationmark.shield.fill",
                                                size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(item.caller.rawValue)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.orange)
                                        Text(item.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    Text(item.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                Text("预览")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .buttonStyle(PressBounceStyle())
                    }
                }
            }

            Section {
                HStack(spacing: 12) {
                    LiquidGlassIcon(systemName: "server.rack", size: 44,
                                    active: hub.isServerRunning)
                    if hub.isServerRunning {
                        PulseDot(color: .green)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(hub.isServerRunning ? "MCP 服务运行中" : "MCP 服务未启动")
                            .font(.headline)
                        if hub.isServerRunning {
                            HStack(spacing: 4) {
                                Text("监听 \(hub.bindScope.bindAddress):\(hub.activePort) · 只读")
                                NumberFlowText(value: hub.enabledReadToolCount, font: .caption)
                                Text("/ 受控写")
                                NumberFlowText(value: hub.enabledWriteToolCount, font: .caption)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else {
                            Text("运行在主 App 内，不占隧道扩展内存")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { hub.serverEnabledDesired },
                        set: { hub.setServerEnabled($0) }
                    ))
                    .labelsHidden()
                }
                .padding(.vertical, 2)

                LabeledContent("自动恢复", value: hub.serverEnabledDesired
                    ? "开（断开 VPN/重启后自动拉起，已恢复 \(hub.autoRecoveries) 次）"
                    : "关")
                    .font(.footnote)
                if let started = hub.lastStartedAt {
                    LabeledContent("上次启动", value: started.formatted(
                        date: .abbreviated, time: .standard))
                        .font(.footnote)
                }
                if let err = hub.lastServerError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                Picker("监听范围", selection: $hub.bindScope) {
                    ForEach(MCPBindScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                if hub.bindScope == .lanAndTailscale {
                    Label("风险：监听 0.0.0.0 后，局域网/Tailnet 内设备都能连到 MCP 端口（仍须令牌，除非开启下方免令牌）。只在自己的网络里开启，用完切回仅本机。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.orange)
                }
                Toggle("Tailnet 免令牌", isOn: $hub.tailnetTokenlessEnabled)
                if hub.tailnetTokenlessEnabled {
                    Label("已开启：tailnet 地址段（100.64.0.0/10）连接可不带 Bearer 令牌，靠你的 tailnet 私有网络与 ACL 兜底。仅在自己 tailnet 内开启；局域网其他地址与本机仍须令牌。云端经 tailnet 连手机时用此项（手机 MCP 是 HTTP，令牌无法经 HTTPS 凭据注入送达）。",
                          systemImage: "lock.open.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.orange)
                }
                LabeledContent("当前监听", value: hub.isServerRunning
                    ? "\(hub.bindScope.bindAddress):\(hub.activePort)"
                    : "未启动（\(hub.bindScope.bindAddress):\(hub.port)）")
                    .font(.footnote.monospaced())
                if let at = hub.lastRemoteConnectionAt {
                    LabeledContent("最近远程连接",
                                   value: "\(at.formatted(date: .abbreviated, time: .standard)) · \(hub.lastRemoteSource ?? "?")")
                        .font(.footnote)
                } else {
                    LabeledContent("最近远程连接", value: "暂无")
                        .font(.footnote)
                }

                HStack {
                    Text("监听端口")
                    Spacer()
                    TextField("3095", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 84)
                        .onSubmit { applyPort() }
                    Button("应用") { applyPort() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Button {
                    Task { await performSelfCheck() }
                } label: {
                    HStack {
                        if runningSelfCheck {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield")
                        }
                        Text(runningSelfCheck ? "正在执行本地自检…" : "执行本地自检（initialize + tools/list）")
                    }
                }
                .disabled(!hub.isServerRunning || runningSelfCheck)

                if let status = selfCheckStatus {
                    Label(status, systemImage: selfCheckIsError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(selfCheckIsError ? Color.red : Color.green)
                }
            } header: {
                Text("MCP 服务端")
            } footer: {
                Text("MCP 服务运行在梦屿主 App 内（不消耗 PacketTunnel 内存）；iOS 切后台后系统会挂起主 App，远程调试时请保持梦屿在前台。")
            }

            Section("连接地址与多客户端配置") {
                LabeledContent("Streamable HTTP", value: hub.primaryEndpointURL())
                    .font(.caption.monospaced())
                LabeledContent("兼容 SSE 端点", value: hub.primarySSEEndpointURL())
                    .font(.caption.monospaced())

                Picker("目标客户端", selection: $selectedPreset) {
                    ForEach(MCPClientPreset.allCases) { preset in
                        Text(preset.shortTitle).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Text(selectedPreset.configPathHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if hub.bindScope == .lanAndTailscale {
                    if hub.detectedAddresses.isEmpty {
                        Text("暂未探测到 Tailscale 或 Wi-Fi 局域网 IPv4 地址，点击刷新重试。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(hub.detectedAddresses) { addr in
                            let url = "http://\(addr.ip):\(hub.activePort > 0 ? hub.activePort : hub.port)/mcp"
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(addr.label)
                                        .font(.caption.weight(.medium))
                                    Text(url)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("复制") {
                                    UIPasteboard.general.string = url
                                    showCopyToast("已复制端点 URL")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                    Button {
                        hub.refreshDetectedAddresses()
                    } label: {
                        Label("刷新本机 / Tailscale 地址", systemImage: "arrow.clockwise")
                    }
                }

                Button {
                    UIPasteboard.general.string = hub.clientConfigSnippet(preset: selectedPreset, includeSecret: true)
                    showCopyToast("已复制「\(selectedPreset.title)」含令牌配置（勿外泄）")
                } label: {
                    Label("复制 \(selectedPreset.title) 配置（含令牌）", systemImage: "doc.on.doc")
                }

                Button {
                    UIPasteboard.general.string = hub.clientConfigSnippet(preset: selectedPreset, includeSecret: false)
                    showCopyToast("已复制「\(selectedPreset.title)」脱敏模板")
                } label: {
                    Label("复制 \(selectedPreset.title) 脱敏模板", systemImage: "doc.on.doc.fill")
                }

                if let cliCmd = hub.clientCLICommand(preset: selectedPreset, includeSecret: true) {
                    Button {
                        UIPasteboard.general.string = cliCmd
                        showCopyToast("已复制 \(selectedPreset.shortTitle) 终端接入命令")
                    } label: {
                        Label("复制 \(selectedPreset.shortTitle) CLI 接入命令", systemImage: "terminal")
                    }
                }

                if let copyFeedback {
                    Text(copyFeedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            Section {
                if hub.externalMCPServers.isEmpty {
                    Text("未挂载外部 MCP 服务（梦屿内置 AI 助手默认已拥有本地代理诊断与受控写工具；也可在此挂载外部 Streamable HTTP / SSE MCP 服务扩展能力）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hub.externalMCPServers) { srv in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                LiquidGlassIcon(systemName: "puzzlepiece.extension.fill",
                                                size: 34, active: srv.enabled)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(srv.name)
                                        .font(.subheadline.weight(.semibold))
                                    Text(SensitiveMasker.maskURL(srv.url))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { srv.enabled },
                                    set: { hub.setExternalMCPServerEnabled(id: srv.id, enabled: $0) }
                                ))
                                .labelsHidden()
                            }
                            HStack(spacing: 8) {
                                HStack(spacing: 3) {
                                    Text("\(srv.transport.title) ·")
                                    NumberFlowText(value: srv.cachedTools.count, font: .caption2)
                                    Text("工具")
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    Task {
                                        refreshingExternalID = srv.id
                                        await hub.refreshExternalMCPServer(id: srv.id)
                                        refreshingExternalID = nil
                                    }
                                } label: {
                                    if refreshingExternalID == srv.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text("同步工具")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                Button("编辑") {
                                    editingExternalServer = srv
                                    showingExternalMCPEditor = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                Button(role: .destructive) {
                                    hub.deleteExternalMCPServer(id: srv.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.mini)
                            }
                            if let err = srv.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                Button {
                    editingExternalServer = nil
                    showingExternalMCPEditor = true
                } label: {
                    Label("添加外部 MCP 服务（供内置 AI 助手调用）", systemImage: "plus.circle")
                }
            } header: {
                Text("内置 AI 助手外部 MCP（客户端）")
            } footer: {
                Text("支持标准 Streamable HTTP 与兼容 SSE 服务端；令牌存系统 Keychain，工具同步后自动注入内置 AI 助手。")
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Bearer 访问令牌")
                            .font(.subheadline)
                        Text(revealToken ? hub.rawTokenForAuthorizedCopy : hub.tokenMaskDisplay)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        revealToken.toggle()
                    } label: {
                        Image(systemName: revealToken ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                }

                Button {
                    UIPasteboard.general.string = hub.rawTokenForAuthorizedCopy
                    showCopyToast("已复制 Bearer 令牌")
                } label: {
                    Label("复制访问令牌", systemImage: "key")
                }

                Button(role: .destructive) {
                    confirmingRotate = true
                } label: {
                    Label("重置访问令牌（旧客户端需更新）", systemImage: "arrow.triangle.2.circlepath")
                }
            } header: {
                Text("令牌鉴权（Keychain 存储）")
            } footer: {
                Text("令牌仅保存在系统 Keychain 本机区，不写入日志与备份，所有 MCP 请求必须携带 Authorization: Bearer 令牌。")
            }

            Section {
                Toggle("敏感数据默认脱敏", isOn: $hub.policy.maskSensitiveData)
                ForEach(readScopes) { scope in
                    scopeToggleRow(scope)
                }
            } header: {
                Text("只读权限与脱敏（与 AI 助手共用）")
            }

            Section {
                ForEach(writeScopes) { scope in
                    scopeToggleRow(scope)
                }
            } header: {
                Text("受控写权限（必须预览并手动确认才生效）")
            } footer: {
                Text("开启写权限也绝不静默直写：所有写操作强制预览+手动确认，涉配置的确认前自动保存回滚快照，失败原因可见并记活动日志。0.5.8 新增的配置/模块/开关/连接/skill 受控写对 MCP 默认关，在此逐项开；App 内 AI 助手默认可用但同样必须预览确认。")
            }

            Section {
                if hub.snapshots.isEmpty {
                    Text("尚无回滚快照（每次确认修改配置前会自动保存）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hub.snapshots.prefix(15)) { snap in
                        HStack(spacing: 10) {
                            LiquidGlassIcon(systemName: "clock.arrow.circlepath", size: 34)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snap.profileName)
                                    .font(.subheadline.weight(.medium))
                                Text(snap.reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                HStack(spacing: 8) {
                                    Text("\(snap.nodeCount) 节点 · \(snap.groupCount) 组")
                                    Text(snap.createdAt, style: .date)
                                    Text(snap.createdAt, style: .time)
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("回滚") {
                                Task { await hub.startRollbackPreview(snapshotID: snap.id) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("配置回滚快照（最近 \(min(15, hub.snapshots.count)) / \(hub.snapshots.count) 份）")
            }

            Section {
                if hub.activityEntries.isEmpty {
                    Text("暂无工具调用记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hub.activityEntries.prefix(30)) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(item.caller.rawValue)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                Text(item.toolName)
                                    .font(.caption.monospaced().weight(.semibold))
                                Spacer()
                                outcomeBadge(item.outcome)
                                Text("\(item.durationMs)ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            if item.argumentSummary != "{}" {
                                Text(item.argumentSummary)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            HStack {
                                Text(item.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text(item.timestamp, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                HStack {
                    Text("活动日志（最近 \(min(30, hub.activityEntries.count)) / \(hub.activityEntries.count) 条）")
                    Spacer()
                    if !hub.activityEntries.isEmpty {
                        Button("清空") { hub.clearActivityLog() }
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            }
        }
        .mengyuAnimated(hub.pendingProposals.count)
        .navigationTitle("MCP 服务")
        .mengyuEntrance()
        .mengyuTint()
        .onAppear {
            portText = String(hub.port)
            hub.refreshDetectedAddresses()
            hub.refreshSnapshots()
        }
        .onDisappear {
            revealToken = false
        }
        .sheet(isPresented: $showingExternalMCPEditor) {
            ExternalMCPServerEditorSheet(hub: hub, editing: editingExternalServer)
        }
        .confirmationDialog("重置 MCP 访问令牌？", isPresented: $confirmingRotate, titleVisibility: .visible) {
            Button("生成新令牌", role: .destructive) {
                hub.rotateToken()
                revealToken = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧令牌会立即失效，已配置的反重力 / GPT / Claude / Muse 客户端需要更新令牌。")
        }
    }

    @ViewBuilder
    private func scopeToggleRow(_ scope: ToolPermissionScope) -> some View {
        Toggle(isOn: Binding(
            get: { hub.policy.allows(scope) },
            set: { allowed in
                if allowed {
                    hub.policy.enabledScopes.insert(scope)
                } else {
                    hub.policy.enabledScopes.remove(scope)
                }
            }
        )) {
            HStack(spacing: 10) {
                LiquidGlassIcon(systemName: scope.isWriteScope ? "pencil.and.list.clipboard" : "eye",
                                size: 30, active: hub.policy.allows(scope))
                VStack(alignment: .leading, spacing: 2) {
                    Text(scope.title)
                        .font(.subheadline)
                    Text(scope.description)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func applyPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), (1024...65535).contains(value) else {
            portText = String(hub.port)
            return
        }
        let newPort = UInt16(value)
        guard newPort != hub.port else { return }
        hub.port = newPort
        if hub.isServerRunning {
            hub.restartServer()
        }
    }

    private func performSelfCheck() async {
        runningSelfCheck = true
        defer { runningSelfCheck = false }
        let p = hub.activePort > 0 ? hub.activePort : hub.port
        do {
            let count = try await MCPServer.runLocalSelfCheck(port: p, token: hub.rawTokenForAuthorizedCopy)
            selfCheckIsError = false
            selfCheckStatus = "自检通过：127.0.0.1:\(p)/mcp 正常响应 initialize 与 tools/list（共 \(count) 个工具）"
        } catch {
            selfCheckIsError = true
            selfCheckStatus = "自检失败：\(error.localizedDescription)"
        }
    }

    private func showCopyToast(_ text: String) {
        copyFeedback = text
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if copyFeedback == text { copyFeedback = nil }
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func outcomeBadge(_ outcome: ToolActivityOutcome) -> some View {
        switch outcome {
        case .ok:
            badge("成功", .green)
        case .pending:
            badge("待确认", .orange)
        case .denied:
            badge("拒绝", .orange)
        case .error:
            badge("报错", .red)
        }
    }
}

private struct ExternalMCPServerEditorSheet: View {
    @ObservedObject var hub: AppToolHub
    let editing: ExternalMCPServerConfig?

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var transport: ExternalMCPTransport = .auto
    @State private var bearerToken = ""
    @State private var clearToken = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("服务端信息") {
                    TextField("名称（如 家庭工具 / GitHub MCP）", text: $name)
                    TextField("https://example.com/mcp 或 /sse", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Picker("传输协议", selection: $transport) {
                        ForEach(ExternalMCPTransport.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                }
                Section {
                    SecureField(
                        editing.map { hub.hasExternalMCPToken(for: $0.id) ? "已存 Keychain（留空保持不变）" : "可选 Bearer 令牌" } ?? "可选 Bearer 令牌",
                        text: $bearerToken
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    if let editing, hub.hasExternalMCPToken(for: editing.id) {
                        Toggle("清除已保存的令牌", isOn: $clearToken)
                    }
                } header: {
                    Text("鉴权（Keychain 存储）")
                } footer: {
                    Text("保存后会自动发起一次 initialize + tools/list 发现工具并注入梦屿内置 AI 助手。")
                }
            }
            .navigationTitle(editing == nil ? "添加外部 MCP" : "编辑外部 MCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "同步中…" : "保存并同步") {
                        Task { await saveAndSync() }
                    }
                    .disabled(saving || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let editing {
                    name = editing.name
                    url = editing.url
                    transport = editing.transport
                }
            }
        }
    }

    private func saveAndSync() async {
        saving = true
        let saved = hub.saveExternalMCPServer(
            id: editing?.id,
            name: name,
            url: url,
            transport: transport,
            bearerToken: bearerToken.isEmpty ? nil : bearerToken,
            clearToken: clearToken,
            enabled: editing?.enabled ?? true
        )
        await hub.refreshExternalMCPServer(id: saved.id)
        saving = false
        dismiss()
    }
}

