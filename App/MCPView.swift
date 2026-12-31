import SwiftUI
import UIKit

/// MCP 服务端管理页：服务启停、绑定范围（本机 / Tailscale 局域网）、Keychain 鉴权令牌、
/// 细粒度只读权限开关、敏感数据脱敏、客户端配置复制、一键本地自检与活动审计日志。
struct MCPView: View {
    @ObservedObject var hub: AppToolHub

    @State private var portText = ""
    @State private var revealToken = false
    @State private var copyFeedback: String?
    @State private var selfCheckStatus: String?
    @State private var selfCheckIsError = false
    @State private var runningSelfCheck = false
    @State private var confirmingRotate = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Circle()
                        .fill(hub.isServerRunning ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(hub.isServerRunning ? "MCP 服务运行中" : "MCP 服务未启动")
                            .font(.headline)
                        Text(
                            hub.isServerRunning
                                ? "监听 \(hub.bindScope.bindAddress):\(hub.activePort) · 开放 \(hub.enabledToolCount) 个只读工具"
                                : "运行在主 App 内，不占隧道扩展内存"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { hub.isServerRunning },
                        set: { hub.setServerEnabled($0) }
                    ))
                    .labelsHidden()
                }
                .padding(.vertical, 2)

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
                        .foregroundStyle(selfCheckIsError ? .red : .green)
                }
            } header: {
                Text("MCP 服务端")
            } footer: {
                Text("MCP 服务运行在梦屿主 App 内（不消耗 PacketTunnel 内存）；iOS 切后台后系统会挂起主 App，远程调试时请保持梦屿在前台。")
            }

            Section("连接地址与客户端配置") {
                LabeledContent("推荐端点", value: hub.primaryEndpointURL())
                    .font(.caption.monospaced())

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
                    UIPasteboard.general.string = hub.clientConfigSnippet(includeSecret: true)
                    showCopyToast("已复制含令牌的 MCP 配置 JSON（勿外泄）")
                } label: {
                    Label("复制 Claude Code / Codex / Antigravity 配置（含令牌）", systemImage: "doc.on.doc")
                }

                Button {
                    UIPasteboard.general.string = hub.clientConfigSnippet(includeSecret: false)
                    showCopyToast("已复制脱敏模板 JSON")
                } label: {
                    Label("复制脱敏配置模板", systemImage: "doc.on.doc.fill")
                }

                if let copyFeedback {
                    Text(copyFeedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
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
                ForEach(ToolPermissionScope.allCases) { scope in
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
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scope.title)
                                .font(.subheadline)
                            Text(scope.description)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("细粒度权限与脱敏（与 AI 助手共用）")
            } footer: {
                Text("当前阶段仅开放 \(AgentToolRegistry.allDefinitions.count) 个只读工具（连接、流量、策略组/测速、规则/诊断、DNS、日志）。写工具将在下一版引入，并强制预览确认、同套校验与回滚。")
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
        .navigationTitle("MCP 服务")
        .onAppear {
            portText = String(hub.port)
            hub.refreshDetectedAddresses()
        }
        .confirmationDialog("重置 MCP 访问令牌？", isPresented: $confirmingRotate, titleVisibility: .visible) {
            Button("生成新令牌", role: .destructive) {
                hub.rotateToken()
                revealToken = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧令牌会立即失效，已配置的 Claude Code / Codex / Antigravity 客户端需要更新令牌。")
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
            selfCheckStatus = "自检通过：127.0.0.1:\(p)/mcp 正常响应 initialize 与 tools/list（\(count) 个只读工具）"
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

    @ViewBuilder
    private func outcomeBadge(_ outcome: ToolActivityOutcome) -> some View {
        switch outcome {
        case .ok:
            Text("成功").font(.caption2.weight(.semibold)).foregroundStyle(.green)
        case .denied:
            Text("拒绝").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
        case .error:
            Text("报错").font(.caption2.weight(.semibold)).foregroundStyle(.red)
        }
    }
}
