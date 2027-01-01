import SwiftUI
import UIKit

/// 受控写操作确认弹窗：展示来源（AI 助手 / MCP）、影响摘要、ConfigInspect 校验结论、
/// 脱敏行级 Diff 预览与「自动重连生效」开关；用户必须手动点击「确认生效」才会执行。
struct WriteProposalConfirmSheet: View {
    let proposal: WriteProposal
    @ObservedObject var hub: AppToolHub
    @Environment(\.dismiss) private var dismiss

    @State private var reconnectIfConnected = true
    @State private var executing = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("变更请求") {
                    HStack {
                        Text(proposal.caller.rawValue)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        Text(proposal.toolName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(proposal.status.displayTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(proposal.status == .pending ? Color.orange : Color.secondary)
                    }
                    Text(proposal.title)
                        .font(.headline)
                    Text(proposal.summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Section("预检校验结果") {
                    Label(proposal.validationSummary, systemImage: "checkmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }

                Section("变更预览（敏感凭据已脱敏）") {
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(proposal.diffPreview.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, rawLine in
                                let line = String(rawLine)
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(diffLineColor(line))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 1)
                                    .padding(.horizontal, 4)
                                    .background(diffLineBackground(line))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .textSelection(.enabled)
                }

                if proposal.action.affectsConfigFile && hub.isTunnelConnected {
                    Section {
                        Toggle("生效后自动重连 VPN 使新配置立即生效", isOn: $reconnectIfConnected)
                    } footer: {
                        Text("关闭此开关时仅保存配置，下次手动重连 VPN 后生效。保存前会自动生成一份历史快照，随时可一键回滚。")
                    }
                } else if proposal.action.affectsConfigFile {
                    Section {
                        Text("保存前会自动生成一份历史快照，随时可在「MCP 服务 / 回滚快照」中一键回滚。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if proposal.status == .pending {
                    Section {
                        Button {
                            Task { await confirm() }
                        } label: {
                            HStack {
                                Spacer()
                                if executing {
                                    ProgressView().controlSize(.small)
                                }
                                Text(executing ? "正在应用变更…" : "确认生效")
                                    .font(.headline)
                                Spacer()
                            }
                        }
                        .disabled(executing)

                        Button(role: .destructive) {
                            hub.rejectProposal(id: proposal.id)
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("拒绝此变更")
                                Spacer()
                            }
                        }
                        .disabled(executing)
                    }
                }
            }
            .navigationTitle("确认受控变更")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") {
                        hub.presentingProposal = nil
                        dismiss()
                    }
                    .disabled(executing)
                }
            }
        }
    }

    private func confirm() async {
        executing = true
        defer { executing = false }
        do {
            try await hub.confirmProposal(
                id: proposal.id,
                reconnectIfConnected: reconnectIfConnected
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .primary
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") { return Color.green.opacity(0.10) }
        if line.hasPrefix("-") { return Color.red.opacity(0.10) }
        return .clear
    }
}

/// 变更生效后的顶部通知横幅（带一键回滚按钮）。
struct ChangeNoticeBanner: View {
    let notice: ChangeNotice
    var onRollback: ((String) -> Void)?
    var onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(notice.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if notice.isRollbackAvailable, let snapID = notice.snapshotID, let onRollback {
                Button("回滚") {
                    onRollback(snapID)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(PressBounceStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.green.opacity(0.3), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .padding(.horizontal, 12)
    }
}
