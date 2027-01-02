import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - 聊天消息模型

struct AIChatBubble: Identifiable, Equatable {
    enum Kind: Equatable {
        case user(String)
        case assistant(text: String, reasoning: String, usage: OpenAITokenUsage?)
        case toolCall(
            name: String,
            argsSummary: String,
            outcome: String,
            isError: Bool,
            outputPreview: String,
            proposalID: String?
        )
        case error(String)
    }

    let id: UUID
    let timestamp: Date
    let kind: Kind
    var attachment: AIAttachmentMeta?

    init(id: UUID = UUID(), timestamp: Date = Date(), kind: Kind, attachment: AIAttachmentMeta? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.attachment = attachment
    }
}

// MARK: - 轻量原生 Markdown 渲染器（支持标题、加粗/行内代码、列表、代码块、表格）

struct MarkdownMessageView: View {
    let text: String

    private enum Block: Identifiable {
        case heading(Int, String)
        case codeBlock(String, String)
        case table([String], [[String]])
        case bullet(String)
        case paragraph(String)

        var id: String {
            switch self {
            case .heading(let l, let s): return "h\(l)-\(s)"
            case .codeBlock(let lang, let c): return "code-\(lang)-\(c.hashValue)"
            case .table(let h, let r): return "tbl-\(h.joined())-\(r.count)"
            case .bullet(let s): return "li-\(s.hashValue)"
            case .paragraph(let s): return "p-\(s.hashValue)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parseBlocks(text).enumerated()), id: \.offset) { _, block in
                renderBlock(block)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func renderBlock(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let content):
            inlineMarkdown(content)
                .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.top, 2)

        case .codeBlock(let lang, let code):
            VStack(alignment: .leading, spacing: 4) {
                if !lang.isEmpty {
                    Text(lang)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))

        case .table(let headers, let rows):
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                            inlineMarkdown(h)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(0..<headers.count, id: \.self) { col in
                                let cell = col < row.count ? row[col] : ""
                                inlineMarkdown(cell)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
                .padding(8)
            }
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))

        case .bullet(let content):
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                inlineMarkdown(content)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }

        case .paragraph(let content):
            inlineMarkdown(content)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }

    private func inlineMarkdown(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private func parseBlocks(_ raw: String) -> [Block] {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
        var i = 0
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(joined))
            }
            paragraphBuffer.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 代码块 ```
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.codeBlock(lang, codeLines.joined(separator: "\n")))
                continue
            }

            // 空行分隔段落
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 标题 # / ## / ###
            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(3, String(trimmed.dropFirst(4))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(2, String(trimmed.dropFirst(3))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(1, String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Markdown 表格（当前行含 | 且下一行是分隔线 |---|）
            if trimmed.contains("|"),
               i + 1 < lines.count,
               isTableSeparator(lines[i + 1]) {
                flushParagraph()
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                    rows.append(splitTableRow(rowTrim))
                    i += 1
                }
                blocks.append(.table(headers, rows))
                continue
            }

            // 无序列表 - / *
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                blocks.append(.bullet(String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            paragraphBuffer.append(line)
            i += 1
        }
        flushParagraph()
        return blocks
    }

    private func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - App 内 AI 助手聊天页（共用 AgentToolRegistry，跑在主 App，不进隧道扩展）

struct AIAssistantView: View {
    @ObservedObject var hub: AppToolHub
    @ObservedObject var providerStore: AIProviderStore

    @State private var bubbles: [AIChatBubble] = []
    @State private var memoryState = AIMemoryState()
    @State private var memoryLoaded = false
    @State private var knownProposalStatuses: [String: String] = [:]
    @State private var sessionUsage: OpenAITokenUsage = .zero
    @State private var inputText = ""
    @State private var busy = false
    @State private var runningTask: Task<Void, Never>?
    @State private var showingProviderSheet = false
    @State private var showingMemorySheet = false
    @State private var confirmClearChat = false
    @State private var consolidatingMemory = false
    @State private var refreshingBalance = false
    @State private var pendingAttachment: AIPreparedAttachment?
    @State private var photoPickerItem: PhotosPickerItem?
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var preparingAttachment = false
    @State private var agentProgress = ""
    @State private var activeSkillName: String?
    @State private var showingSkillSheet = false
    @State private var showingPersonaSheet = false
    @State private var personaID = AgentPersonaStore.selectedID

    private let quickPrompts: [String] = [
        "检查当前连接状态、出站模式和扩展内存占用",
        "查看策略组与节点延迟，帮我分析当前出口情况",
        "抓包分析当前连接，找出广告和追踪域名并提议拦截",
        "自动化去广告：看 MITM 抓包，写模块并启用",
    ]

    private static let systemPrompt = """
    你是「梦屿」iOS 代理软件的内置网络诊断与配置助手，运行在主 App 内。
    你与对外 MCP 服务端共用同一套工具注册表：
    - 只读诊断工具：查 VPN 连接状态、配置摘要、流量与扩展内存、活跃连接、策略组与单节点延迟、规则列表与命中排行、规则匹配诊断、DNS 上游追踪、运行日志、配置回滚快照。
    - 受控写提案工具（propose_set_mode / propose_select_proxy / propose_add_rules / propose_update_config / propose_rollback_config）：这些工具会先走全量配置预检校验并生成变更预览，绝不会静默直接生效，必须由用户在梦屿 App 弹窗里点击「确认生效」后才真正写入并自动保存回滚快照。
    规则：
    1. 回答严格基于工具返回的真实数据，不要臆造节点、延迟或日志；如果 VPN 未连接，明确告知用户。
    2. 当用户明确希望切节点、切模式、加分流规则、改配置或回滚时，先用只读工具核对现状，再调用对应的 propose_* 工具提交预览；返回 pending_confirmation 后，清晰告诉用户「已在 App 弹出变更预览，请确认后生效」，不要宣称已经生效。
    3. 严禁要求或回显明文密码、API Key、订阅 token 或节点凭据。
    4. 使用简洁、清晰的中文和结构化 Markdown 回答。
    5. 你有长期记忆与工作台账（见下方注入内容）：先查记忆再动手，不要重复刚做过的检查，不要重复提出用户已拒绝的变更；实时状态类问题必须重新调用工具。
    6. 去广告两条路：域名级用 analyze_ad_traffic + propose_add_rules 提交 REJECT 规则；改包级用 MITM 模块。不要凭空编域名和字段。
    7. 所有写操作（含写模块/启停/开关/VPN/订阅/skill/台账作废）全部走提案预览+用户手动确认，确认后回读状态核对并提示重连验证；不得宣称未确认的变更已生效。
    """

    private var activeProvider: AIProviderProfile? {
        providerStore.activeProfile
    }

    private var isProviderReady: Bool {
        guard let p = activeProvider else { return false }
        return !p.baseURL.isEmpty && !p.model.isEmpty && providerStore.hasAPIKey(for: p.id)
    }

    private var activeAlerts: [String] {
        activeProvider?.activeAlerts() ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部档案与额度条
            providerHeaderBar

            Divider()

            // 对话列表
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if bubbles.isEmpty {
                            emptyWelcomeCard
                        }
                        ForEach(displayGroups) { group in
                            groupRow(group)
                                .mengyuEntrance()
                                .id(group.id)
                        }
                        if busy {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(agentProgress.isEmpty ? "正在思考并调用工具…" : agentProgress)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                            .id("loading-indicator")
                        }
                    }
                    .padding()
                }
                .onChange(of: bubbles.count) { _, _ in
                    if let last = displayGroups.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            if let task = memoryState.agentTask {
                agentTaskCard(task)
            }

            Divider()

            // 底部输入栏
            composerBar
        }
        .navigationTitle("AI 助手")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    confirmClearChat = true
                } label: {
                    Label("新对话", systemImage: "square.and.pencil")
                }
                .disabled(bubbles.isEmpty && !busy)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { showingProviderSheet = true } label: {
                        Label("接口档案与额度", systemImage: "cpu")
                    }
                    Button { showingPersonaSheet = true } label: {
                        Label(personaID == AgentPersonaEngine.plainID ? "人格·关" : "人格·夭夭",
                              systemImage: "person.crop.circle")
                    }
                    Button { showingSkillSheet = true } label: {
                        Label("Skill 手册", systemImage: "wand.and.stars")
                    }
                    Button {
                        memoryState = AIMemoryStore.load()
                        showingMemorySheet = true
                    } label: {
                        Label("记忆与台账", systemImage: "brain.head.profile")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingProviderSheet) {
            AIProviderListSheet(store: providerStore)
        }
        .sheet(isPresented: $showingPersonaSheet) {
            AgentPersonaSheet(selectedID: $personaID)
        }
        .sheet(isPresented: $showingSkillSheet) {
            AgentSkillSheet()
        }
        .sheet(isPresented: $showingMemorySheet) {
            AIMemorySheet(
                state: $memoryState,
                consolidating: consolidatingMemory,
                onPersist: { persistMemory() },
                onConsolidate: { Task { await consolidateMemory(manual: true) } },
                onClearAll: { clearAllMemory() }
            )
        }
        .confirmationDialog("开始新对话？", isPresented: $confirmClearChat, titleVisibility: .visible) {
            Button("新对话（保留长期记忆）") { clearChat() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前聊天记录会清空，长期记忆、工作台账与未完成任务保留。")
        }
        .onAppear { loadMemoryIfNeeded() }
        .onChange(of: hub.proposals) { _, proposals in
            learnProposalDecisions(proposals)
        }
    }

    private var providerHeaderBar: some View {
        Button {
            showingProviderSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isProviderReady ? "sparkles" : "exclamationmark.circle")
                    .foregroundStyle(isProviderReady ? Color.accentColor : Color.orange)
                VStack(alignment: .leading, spacing: 2) {
                    if let p = activeProvider {
                        HStack(spacing: 6) {
                            Text("\(p.name) · \(p.model.isEmpty ? "未选模型" : p.model)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if p.lastQuota?.remainingBalance == nil {
                                Text(p.lastQuota == nil ? "额度未查询" : "余额未知")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.orange)
                            }
                            if let quota = p.lastQuota, let rem = quota.remainingBalance {
                                Text(String(format: "余额 %.2f %@", rem, quota.currency))
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(
                                        (p.thresholds.lowBalanceAlertEnabled && rem <= p.thresholds.lowBalanceThreshold
                                         ? Color.red : Color.green).opacity(0.14),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(
                                        p.thresholds.lowBalanceAlertEnabled && rem <= p.thresholds.lowBalanceThreshold
                                            ? Color.red : Color.green
                                    )
                            }
                        }
                        if !providerStore.hasAPIKey(for: p.id) {
                            Text("缺少 API Key，点此配置")
                                .font(.caption2)
                                .foregroundStyle(Color.orange)
                        }
                    } else {
                        Text("尚未配置 OpenAI 兼容接口档案")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("点此选择服务商预置、填写 Keychain 密钥并拉取模型列表")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .buttonStyle(PressBounceStyle())
    }

    private var thresholdWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(activeAlerts, id: \.self) { msg in
                    Text(msg)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                }
            }
            Spacer()
            Button {
                Task { await quickRefreshQuota() }
            } label: {
                if refreshingBalance {
                    ProgressView().controlSize(.mini)
                } else {
                    Text("刷新余额")
                        .font(.caption2.weight(.semibold))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.14))
    }

    private var emptyWelcomeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("有什么要查的？")
                .font(.headline)

            if !isProviderReady {
                Button {
                    showingProviderSheet = true
                } label: {
                    Label("先配置接口档案与 API Key", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("快捷提问")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(quickPrompts, id: \.self) { prompt in
                    Button {
                        inputText = prompt
                        if isProviderReady { sendCurrentMessage() }
                    } label: {
                        HStack {
                            Text(prompt)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "arrow.up.circle")
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(10)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(PressBounceStyle())
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func agentTaskCard(_ task: AgentTaskState) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet.clipboard")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("任务 · \(task.status)\(task.skillName.map { " · \($0)" } ?? "")")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(task.goal)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !busy && task.status != "已完成" {
                Button("继续") {
                    inputText = "继续任务"
                    sendCurrentMessage()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            Button {
                memoryState.agentTask = nil
                persistMemory()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .accessibilityLabel("清除任务")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground))
    }

    // MARK: - 工具调用折叠分组（连续工具气泡合成一行，点开看明细）

    private struct BubbleGroup: Identifiable {
        let id: UUID
        var bubbles: [AIChatBubble]
        var isToolGroup: Bool
    }

    private var displayGroups: [BubbleGroup] {
        var groups: [BubbleGroup] = []
        for bubble in bubbles {
            let isTool: Bool
            if case .toolCall = bubble.kind { isTool = true } else { isTool = false }
            if isTool, var last = groups.last, last.isToolGroup {
                last.bubbles.append(bubble)
                groups[groups.count - 1] = last
            } else {
                groups.append(BubbleGroup(id: bubble.id, bubbles: [bubble], isToolGroup: isTool))
            }
        }
        return groups
    }

    @ViewBuilder
    private func groupRow(_ group: BubbleGroup) -> some View {
        if group.isToolGroup && group.bubbles.count > 1 {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(group.bubbles) { bubbleRow($0) }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.caption)
                        .foregroundStyle(Color.teal)
                    Text(toolGroupSummary(group.bubbles))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        } else if let bubble = group.bubbles.first {
            bubbleRow(bubble)
        }
    }

    private func toolGroupSummary(_ toolBubbles: [AIChatBubble]) -> String {
        var counts: [(name: String, count: Int)] = []
        var errors = 0
        for bubble in toolBubbles {
            if case .toolCall(let name, _, _, let isError, _, _) = bubble.kind {
                if isError { errors += 1 }
                if let idx = counts.firstIndex(where: { $0.name == name }) {
                    counts[idx].count += 1
                } else {
                    counts.append((name, 1))
                }
            }
        }
        let names = counts.map { $0.count > 1 ? "\($0.name) ×\($0.count)" : $0.name }
            .joined(separator: "、")
        return errors > 0
            ? "工具调用 \(toolBubbles.count) 次（\(errors) 次失败）：\(names)"
            : "工具调用 \(toolBubbles.count) 次：\(names)"
    }

    @ViewBuilder
    private func bubbleRow(_ bubble: AIChatBubble) -> some View {
        switch bubble.kind {
        case .user(let text):
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    if let attachment = bubble.attachment {
                        attachmentCard(attachment)
                    }
                    if !text.isEmpty {
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                            .textSelection(.enabled)
                    }
                }
            }

        case .assistant(let text, let reasoning, let usage):
            VStack(alignment: .leading, spacing: 6) {
                if !reasoning.isEmpty {
                    DisclosureGroup {
                        Text(reasoning)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                            .textSelection(.enabled)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "brain.head.profile")
                                .font(.caption)
                                .foregroundStyle(.purple)
                            Text("思考过程（\(reasoning.count) 字）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }

                if !text.isEmpty {
                    MarkdownMessageView(text: text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .toolCall(let name, let args, let outcome, let isError, let preview, let proposalID):
            VStack(alignment: .leading, spacing: 6) {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        if !args.isEmpty && args != "{}" {
                            Text("参数：\(args)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Text(preview)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isError ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver.fill")
                            .font(.caption)
                            .foregroundStyle(isError ? Color.orange : Color.teal)
                        Text(name)
                            .font(.caption.monospaced().weight(.semibold))
                        Spacer()
                        Text(outcome)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(isError ? Color.orange : Color.green)
                    }
                }

                if let proposalID, let proposal = hub.proposals.first(where: { $0.id == proposalID }) {
                    HStack(spacing: 8) {
                        Text("变更状态：\(proposal.status.displayTitle)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(proposal.status == .pending ? Color.orange : Color.secondary)
                        Spacer()
                        if proposal.status == .pending {
                            Button("预览并确认") {
                                hub.presentingProposal = proposal
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        } else if let snapID = proposal.snapshotIDBeforeApply {
                            Button("一键回滚") {
                                Task { await hub.startRollbackPreview(snapshotID: snapID) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

        case .error(let text):
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private func attachmentCard(_ meta: AIAttachmentMeta) -> some View {
        HStack(spacing: 8) {
            if let thumb = AIAttachmentProcessor.loadThumbnail(fileName: meta.thumbFile) {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: meta.kind == "video" ? "film" : "doc.text")
                    .font(.title3)
                    .frame(width: 40, height: 40)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(meta.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(meta.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var composerBar: some View {
        VStack(spacing: 8) {
            if let pending = pendingAttachment {
                HStack(spacing: 8) {
                    attachmentCard(pending.meta)
                    Button {
                        pendingAttachment = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !pending.imageDataURLs.isEmpty {
                        Text("需视觉模型")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.orange)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button {
                        showingPhotoPicker = true
                    } label: {
                        Label("图片 / 视频", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("文件（文本/PDF/配置/日志）", systemImage: "doc")
                    }
                } label: {
                    if preparingAttachment {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .disabled(busy || preparingAttachment)
            TextField("向梦屿 AI 助手提问或提议改规则…", text: $inputText, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

            if busy {
                Button {
                    runningTask?.cancel()
                    runningTask = nil
                    busy = false
                    agentProgress = ""
                    if var task = memoryState.agentTask {
                        task.status = "已中断"
                        task.setPending(["用户已停止；说「继续」可按任务状态续做"])
                        memoryState.agentTask = task
                        persistMemory()
                    }
                    appendBubble(AIChatBubble(kind: .error("已停止 agent 循环，后续请求与工具已取消。任务状态已保留，说「继续」可续做。")))
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                }
            } else {
                Button {
                    sendCurrentMessage()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                }
                .disabled(!canSend)
            }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .photosPicker(isPresented: $showingPhotoPicker, selection: $photoPickerItem,
                      matching: .any(of: [.images, .videos]))
        .fileImporter(isPresented: $showingFileImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            handleFileImport(result)
        }
        .onChange(of: photoPickerItem) { _, item in
            guard let item else { return }
            Task { await handlePhotoPick(item) }
        }
    }

    private var canSend: Bool {
        !busy && (!inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || pendingAttachment != nil)
    }

    private func handlePhotoPick(_ item: PhotosPickerItem) async {
        preparingAttachment = true
        defer {
            preparingAttachment = false
            photoPickerItem = nil
        }
        do {
            let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            if isVideo {
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                    throw AIAttachmentError.unreadable("视频读取失败。")
                }
                pendingAttachment = try await AIAttachmentProcessor.prepareVideo(
                    url: movie.url, name: movie.url.lastPathComponent)
            } else {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw AIAttachmentError.unreadable("图片读取失败。")
                }
                pendingAttachment = try AIAttachmentProcessor.prepareImage(
                    data: data, name: "图片.jpg")
            }
        } catch {
            appendBubble(AIChatBubble(kind: .error("附件处理失败：\(error.localizedDescription)")))
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            preparingAttachment = true
            Task {
                defer { preparingAttachment = false }
                do {
                    pendingAttachment = try AIAttachmentProcessor.prepareFile(url: url)
                } catch {
                    appendBubble(AIChatBubble(kind: .error("附件处理失败：\(error.localizedDescription)")))
                }
            }
        case .failure(let error):
            appendBubble(AIChatBubble(kind: .error("文件选择失败：\(error.localizedDescription)")))
        }
    }

    private func clearChat() {
        loadMemoryIfNeeded()
        runningTask?.cancel()
        runningTask = nil
        busy = false
        bubbles = []
        sessionUsage = .zero
        // 只清对话，长期记忆与工作台账保留。
        memoryState.bubbles = []
        memoryState.turns = []
        memoryState.consolidatedThroughTurn = memoryState.totalTurnsEver
        persistMemory()
    }

    private func clearAllMemory() {
        clearChat()
        memoryState.memories = []
        memoryState.ledger = []
        memoryState.agentTask = nil
        memoryState.summary = ""
        memoryState.lastConsolidatedAt = nil
        persistMemory()
    }

    // MARK: - 记忆保留与学习

    private func loadMemoryIfNeeded() {
        guard !memoryLoaded else { return }
        memoryLoaded = true
        memoryState = AIMemoryStore.load()
        knownProposalStatuses = Dictionary(
            uniqueKeysWithValues: hub.proposals.map { ($0.id, $0.status.rawName) })
        guard memoryState.retainEnabled, bubbles.isEmpty else { return }
        bubbles = memoryState.bubbles.map { saved in
            let kind: AIChatBubble.Kind
            switch saved.kind {
            case "user": kind = .user(saved.text)
            case "assistant": kind = .assistant(text: saved.text, reasoning: saved.reasoning, usage: nil)
            case "tool":
                kind = .toolCall(
                    name: saved.toolName, argsSummary: saved.argsSummary,
                    outcome: saved.outcome, isError: saved.isError,
                    outputPreview: saved.outputPreview, proposalID: saved.proposalID)
            default: kind = .error(saved.text)
            }
            let meta = saved.attachmentName.map {
                AIAttachmentMeta(kind: saved.attachmentKind ?? "file", name: $0,
                                 detail: saved.attachmentDetail ?? "", thumbFile: saved.thumbFile)
            }
            return AIChatBubble(id: saved.id, timestamp: saved.timestamp, kind: kind, attachment: meta)
        }
    }

    private func persistMemory() {
        AIMemoryEngine.prune(&memoryState)
        AIMemoryStore.save(memoryState)
    }

    private func appendBubble(_ bubble: AIChatBubble) {
        loadMemoryIfNeeded()
        bubbles.append(bubble)
        guard memoryState.retainEnabled else { return }
        var saved = AIPersistedBubble(id: bubble.id, timestamp: bubble.timestamp, kind: "error")
        switch bubble.kind {
        case .user(let text):
            saved.kind = "user"
            saved.text = AIMemoryEngine.cleaned(text)
        case .assistant(let text, let reasoning, _):
            saved.kind = "assistant"
            saved.text = AIMemoryEngine.cleaned(text)
            saved.reasoning = AIMemoryEngine.cleaned(reasoning, limit: 4000)
        case .toolCall(let name, let args, let outcome, let isError, let preview, let proposalID):
            saved.kind = "tool"
            saved.toolName = name
            saved.argsSummary = AIMemoryEngine.cleaned(args, limit: 500)
            saved.outcome = outcome
            saved.isError = isError
            saved.outputPreview = AIMemoryEngine.cleaned(preview, limit: 1200)
            saved.proposalID = proposalID
        case .error(let text):
            saved.kind = "error"
            saved.text = AIMemoryEngine.cleaned(text, limit: 1000)
        }
        if let attachment = bubble.attachment {
            saved.attachmentName = attachment.name
            saved.attachmentKind = attachment.kind
            saved.attachmentDetail = attachment.detail
            saved.thumbFile = attachment.thumbFile
        }
        memoryState.bubbles.append(saved)
        persistMemory()
    }

    private func appendTurn(role: String, content: String) {
        guard memoryState.retainEnabled else { return }
        memoryState.turns.append(AIPersistedTurn(
            role: role, content: AIMemoryEngine.cleaned(content)))
        memoryState.totalTurnsEver += 1
        persistMemory()
    }

    private func learnProposalDecisions(_ proposals: [WriteProposal]) {
        guard memoryLoaded, memoryState.retainEnabled, memoryState.autoLearnEnabled else {
            knownProposalStatuses = Dictionary(
                uniqueKeysWithValues: proposals.map { ($0.id, $0.status.rawName) })
            return
        }
        var changed = false
        for proposal in proposals {
            let raw = proposal.status.rawName
            if knownProposalStatuses[proposal.id] != raw, raw != "pending" {
                AIMemoryEngine.recordProposalDecision(
                    into: &memoryState, title: proposal.title, statusRawName: raw)
                changed = true
            }
            knownProposalStatuses[proposal.id] = raw
        }
        if changed { persistMemory() }
    }

    /// 用当前模型整理长期记忆：抽取偏好/决定/诊断结论去重合并。
    /// 自动触发阈值 60 条轮次，手动触发不限；失败只记日志、不打扰对话。
    private func consolidateMemory(manual: Bool) async {
        guard !consolidatingMemory, memoryState.retainEnabled else { return }
        guard manual || AIMemoryEngine.shouldConsolidate(state: memoryState) else { return }
        guard let provider = activeProvider, isProviderReady else { return }
        consolidatingMemory = true
        defer { consolidatingMemory = false }
        let prompt = AIMemoryEngine.consolidationPrompt(state: memoryState)
        do {
            let reply = try await OpenAIClient.chatCompletion(
                baseURL: provider.baseURL,
                apiKey: providerStore.apiKey(for: provider.id),
                model: provider.model,
                messages: [OpenAIChatMessage(role: .user, content: prompt)],
                tools: [],
                temperature: 0.2
            )
            providerStore.recordUsage(profileID: provider.id, usage: reply.usage)
            let parsed = AIMemoryEngine.parseConsolidationResponse(reply.content)
            if !parsed.summary.isEmpty {
                memoryState.summary = parsed.summary
            }
            _ = AIMemoryEngine.mergeMemories(
                into: &memoryState,
                newTexts: parsed.memories.map {
                    (text: $0.text, category: $0.category, source: "自动整理")
                })
            memoryState.consolidatedThroughTurn = memoryState.totalTurnsEver
            memoryState.lastConsolidatedAt = Date()
            persistMemory()
            AppLog.log("[AI记忆] 整理完成，长期记忆 \(memoryState.memories.count) 条")
        } catch {
            AppLog.log("[AI记忆] 整理失败：\(error.localizedDescription)")
        }
    }

    private func quickRefreshQuota() async {
        guard let provider = activeProvider else {
            appendBubble(AIChatBubble(kind: .error("余额刷新失败：尚未配置接口档案。")))
            return
        }
        let key = providerStore.apiKey(for: provider.id)
        guard !key.isEmpty else {
            appendBubble(AIChatBubble(kind: .error("余额刷新失败：接口档案缺少 API Key。")))
            return
        }
        refreshingBalance = true
        defer { refreshingBalance = false }
        do {
            let quota = try await OpenAIClient.fetchServerQuota(baseURL: provider.baseURL, apiKey: key)
            providerStore.updateQuota(profileID: provider.id, quota: quota)
        } catch {
            // 快速刷新失败必须让用户看见，不要静默吞掉让人以为余额没变。
            appendBubble(AIChatBubble(kind: .error(
                "余额刷新失败：\(Self.friendlyNetworkError(error))")))
        }
    }

    /// 工具去重键规范化：参数 JSON 解析后按键排序再序列化，
    /// 键序/空白不同视为同一调用；解析失败回退原字符串。
    static func normalizedArgumentsKey(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.allowFragments]),
              JSONSerialization.isValidJSONObject(obj),
              let normalized = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: normalized, encoding: .utf8) else {
            return json
        }
        return text
    }

    /// 工具结果回喂模型时封顶：日志/抓包整份塞历史是 token 爆炸主因。
    /// 保留头尾（最新状态多在尾部），中间省略并明说省略了多少。
    static func cappedToolResult(_ text: String, limit: Int = 30000) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit / 3))
        let tail = String(text.suffix(limit * 2 / 3))
        return head + "\n…（工具结果过长，中间省略 \(text.count - limit) 字；需要细节时带更窄的参数重查，如指定 source/关键词/条数）…\n" + tail
    }

    static func friendlyNetworkError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "请求超时（已自动重试）：多为接口出站路由慢或节点波动，可查日志 [AI请求] 的 host 与耗时。"
            case .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet:
                return "网络连接中断（已自动重试）：多为 VPN 切换或节点波动。"
            default: break
            }
        }
        if let apiError = error as? OpenAIClientError,
           case .httpError(let code, let detail) = apiError {
            switch code {
            case 402: return "接口余额不足（HTTP 402）：先充值或换接口档案，任务进度已保存，充值后点「继续」续跑，不用重来。"
            case 401, 403: return "接口鉴权失败（HTTP \(code)）：检查接口档案的 API Key 是否填对、是否过期。"
            case 429: return "接口限流（HTTP 429）：等一会儿再点「继续」，或换模型/接口档案。"
            case 400:
                let lowered = detail.lowercased()
                if lowered.contains("context") || lowered.contains("length")
                    || detail.contains("上下文") {
                    return "上下文超限（HTTP 400）：对话历史或本次输入超过模型上下文上限。建议新开对话（长期记忆会保留），或缩短输入、减少附件后再发。"
                }
                return "接口拒绝请求（HTTP 400）：多为模型名或参数不兼容，检查模型名是否填对。"
            default: break
            }
        }
        return "请求失败：\(error.localizedDescription)。"
    }

    private func sendCurrentMessage() {
        let typedPrompt = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachment = pendingAttachment
        guard !typedPrompt.isEmpty || attachment != nil else { return }
        let prompt = typedPrompt.isEmpty ? "分析这个附件" : typedPrompt
        guard let provider = activeProvider, isProviderReady else {
            showingProviderSheet = true
            return
        }
        guard let registry = hub.registry else {
            appendBubble(AIChatBubble(kind: .error("工具注册表尚未初始化")))
            return
        }

        inputText = ""
        pendingAttachment = nil
        loadMemoryIfNeeded()
        if memoryState.retainEnabled {
            let disk = AIMemoryStore.load()
            if disk.totalTurnsEver >= memoryState.totalTurnsEver {
                memoryState = disk
            }
        }
        appendBubble(AIChatBubble(kind: .user(prompt), attachment: attachment?.meta))
        // 轮次只存附件说明与文件文本，图片不进历史重复发送；本轮请求单独带图。
        let turnContent = attachment.map { "\(prompt)\n\($0.promptText)" } ?? prompt
        appendTurn(role: "user", content: turnContent)
        if memoryState.retainEnabled, memoryState.autoLearnEnabled {
            let learned = AIMemoryEngine.extractExplicitMemories(from: prompt)
            if !learned.isEmpty {
                _ = AIMemoryEngine.mergeMemories(
                    into: &memoryState,
                    newTexts: learned.map { (text: $0, category: "偏好", source: "用户明说") })
                persistMemory()
            }
        }
        let allSkills = AgentSkillStore.allSkills()
        let matchedSkill = AgentSkillEngine.match(query: prompt, skills: allSkills)
        activeSkillName = matchedSkill?.name
        // 长任务状态落盘：新目标覆盖旧任务；说「继续」则保留已做步骤续做
        if prompt.contains("继续"), var existing = memoryState.agentTask {
            existing.status = "进行中"
            if let matchedSkill { existing.skillName = matchedSkill.name }
            memoryState.agentTask = existing
        } else {
            memoryState.agentTask = AgentTaskState(
                goal: prompt, skillName: matchedSkill?.name)
        }
        persistMemory()
        var systemContent = (AgentPersonaEngine.resolve(selectedID: personaID)?.contextBlock ?? "")
            + Self.systemPrompt + "\n" + AgentPrompt.hardRules
            + AgentSkillEngine.contextIndex(skills: allSkills)
            + AIMemoryEngine.contextBlock(state: memoryState)
        if let task = memoryState.agentTask {
            systemContent += task.contextBlock
        }
        var initialHistory: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: .system, content: systemContent)
        ]
        if let matchedSkill {
            initialHistory.append(OpenAIChatMessage(
                role: .system,
                content: "已按任务自动选用 skill「\(matchedSkill.name)」，手册正文如下，按手册多步推进：\n\(matchedSkill.body)"))
        }
        if memoryState.retainEnabled {
            for turn in AIMemoryEngine.recentTurnsForContext(memoryState.turns) {
                initialHistory.append(OpenAIChatMessage(
                    role: turn.role == "user" ? .user : .assistant,
                    content: turn.content))
            }
        } else {
            initialHistory.append(OpenAIChatMessage(role: .user, content: turnContent))
        }
        if let attachment, !attachment.imageDataURLs.isEmpty,
           let lastUserIndex = initialHistory.lastIndex(where: { $0.role == .user }) {
            initialHistory[lastUserIndex].imageDataURLs = attachment.imageDataURLs
        }

        let profileID = provider.id
        let apiKey = providerStore.apiKey(for: profileID)
        let baseURL = provider.baseURL
        let model = provider.model
        let temperature = provider.temperature
        busy = true

        runningTask = Task {
            defer {
                busy = false
                runningTask = nil
                agentProgress = ""
            }
            var history = initialHistory
            let maxRounds = AgentLoopPolicy.maxSteps
            var stepCount = 0
            var turnUsage = OpenAITokenUsage.zero
            var turnHasUsage = false
            var collectedReasoning: [String] = []
            // 同一工具+同一参数在本轮只真执行一次：重复调用直接回短提示，
            // 不再把整份日志/抓包结果反复塞进历史烧 token（曾一轮 get_logs 连调 4 次）。
            var executedCallKeys: Set<String> = []
            var skippedToolCalls = 0

            for _ in 0..<maxRounds {
                if Task.isCancelled { return }
                if stepCount >= AgentLoopPolicy.maxSteps { break }
                agentProgress = AgentLoopPolicy.progressText(
                    step: stepCount + 1, action: "思考并规划下一步",
                    skillName: activeSkillName)
                let localToolDefs = registry.availableDefinitions(caller: .aiAssistant)
                    .map { $0.openAIDescriptor() }
                let toolDefs = localToolDefs + hub.externalMCPOpenAITools()
                do {
                    let reply = try await OpenAIClient.chatCompletion(
                        baseURL: baseURL,
                        apiKey: apiKey,
                        model: model,
                        messages: history,
                        tools: toolDefs,
                        temperature: temperature
                    )
                    if Task.isCancelled { return }

                    providerStore.recordUsage(profileID: profileID, usage: reply.usage)
                    if let u = reply.usage {
                        turnUsage.accumulate(u)
                        sessionUsage.accumulate(u)
                        turnHasUsage = true
                    }
                    if !reply.reasoning.isEmpty {
                        collectedReasoning.append(reply.reasoning)
                    }

                    history.append(OpenAIChatMessage(
                        role: .assistant,
                        content: reply.content.isEmpty ? nil : reply.content,
                        toolCalls: reply.toolCalls,
                        reasoningContent: reply.reasoning.isEmpty ? nil : reply.reasoning
                    ))

                    if reply.toolCalls.isEmpty {
                        if var task = memoryState.agentTask {
                            let waiting = task.pendingItems.contains { $0.contains("确认") }
                            task.status = waiting ? "等待用户确认" : "已完成"
                            memoryState.agentTask = task
                            persistMemory()
                        }
                        let mergedReasoning = collectedReasoning.joined(separator: "\n\n")
                        appendBubble(AIChatBubble(kind: .assistant(
                            text: reply.content,
                            reasoning: mergedReasoning,
                            usage: turnHasUsage ? turnUsage : nil
                        )))
                        appendTurn(role: "assistant", content: reply.content)
                        await consolidateMemory(manual: false)
                        return
                    }

                    // 工具调用轮里若模型同时输出了思考/文字，先展示
                    if !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        appendBubble(AIChatBubble(kind: .assistant(
                            text: reply.content,
                            reasoning: reply.reasoning,
                            usage: nil
                        )))
                        collectedReasoning.removeAll()
                    }

                    for (callIndex, call) in reply.toolCalls.enumerated() {
                        if Task.isCancelled { return }
                        // 步数上限轮内也查：一轮多个 tool call 时逐个检查，
                        // 超限立即停执行剩余（外层轮首检查随即结束并提示），不等下一轮。
                        if stepCount >= AgentLoopPolicy.maxSteps {
                            skippedToolCalls = reply.toolCalls.count - callIndex
                            break
                        }
                        stepCount += 1
                        if call.name == "load_skill" {
                            let key = (call.parsedArguments()["id"] as? String) ?? ""
                            if let loaded = AgentSkillEngine.find(
                                idOrName: key, skills: AgentSkillStore.allSkills()) {
                                activeSkillName = loaded.name
                            }
                        }
                        agentProgress = AgentLoopPolicy.progressText(
                            step: stepCount, action: "调用 \(call.name)",
                            skillName: activeSkillName)
                        let parsedArgs = call.parsedArguments()
                        let callKey = call.name + "|" + Self.normalizedArgumentsKey(call.argumentsJSON)
                        let result: AgentToolCallResult
                        if executedCallKeys.contains(callKey) {
                            result = AgentToolCallResult(
                                isError: false,
                                text: "（重复调用已拦截：\(call.name) 同参数本轮已执行过，结果就在上文，不要再查。用已有证据继续下一步或下结论；若状态刚被写操作改变，先做写操作再查。）",
                                permissionDenied: false)
                        } else if let extResult = await hub.callExternalMCPTool(
                            qualifiedName: call.name,
                            arguments: parsedArgs
                        ) {
                            executedCallKeys.insert(callKey)
                            result = extResult
                        } else {
                            executedCallKeys.insert(callKey)
                            result = await registry.callTool(
                                name: call.name,
                                arguments: parsedArgs,
                                caller: .aiAssistant
                            )
                            // 写操作可能改变状态，之后允许重新查只读工具核对
                            if result.proposalID != nil {
                                executedCallKeys = executedCallKeys.filter {
                                    $0.hasPrefix(call.name + "|")
                                }
                            }
                        }
                        let outcome: String
                        if result.proposalID != nil {
                            outcome = "待确认"
                        } else if result.permissionDenied {
                            outcome = "权限拒绝"
                        } else if result.isError {
                            outcome = "失败"
                        } else {
                            outcome = "已返回"
                        }
                        let preview = String(result.text.prefix(1200))
                        if memoryState.retainEnabled {
                            AIMemoryEngine.recordToolWork(
                                into: &memoryState,
                                toolName: call.name,
                                argsSummary: SensitiveMasker.maskText(call.argumentsJSON),
                                outcome: outcome,
                                summary: String(result.text.prefix(300)))
                            persistMemory()
                        }
                        if var task = memoryState.agentTask {
                            task.recordStep("\(call.name) → \(outcome)")
                            if result.proposalID != nil {
                                task.status = "等待用户确认"
                                task.setPending(["确认提案 \(result.proposalID!) 后回读状态并断开重连验证"])
                            }
                            memoryState.agentTask = task
                            persistMemory()
                        }
                        appendBubble(AIChatBubble(kind: .toolCall(
                            name: call.name,
                            argsSummary: SensitiveMasker.maskText(call.argumentsJSON),
                            outcome: outcome,
                            isError: result.isError,
                            outputPreview: preview,
                            proposalID: result.proposalID
                        )))
                        history.append(OpenAIChatMessage(
                            role: .tool,
                            content: Self.cappedToolResult(result.text),
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    }
                } catch {
                    if Task.isCancelled { return }
                    // 断线自愈已在客户端内自动重试；仍失败则保存任务进度，
                    // 中文说明 + 任务卡「继续」按钮一键续跑，不只甩英文错误。
                    if var task = memoryState.agentTask {
                        task.status = "已暂停（断线）"
                        task.setPending(["网络中断已自动重试仍失败；点任务卡「继续」按已保存进度续跑，不重复已完成步骤"])
                        memoryState.agentTask = task
                        persistMemory()
                    }
                    let hint = attachment?.imageDataURLs.isEmpty == false
                        ? "\n（当前模型可能不支持图片/视频帧分析，换视觉模型再试；文件文本不受影响。）" : ""
                    appendBubble(AIChatBubble(kind: .error(
                        Self.friendlyNetworkError(error) + "任务进度已保存，点上方任务卡「继续」即可续跑。" + hint)))
                    return
                }
            }
            if var task = memoryState.agentTask {
                task.status = "进行中"
                task.setPending(["已达单轮 \(AgentLoopPolicy.maxSteps) 步上限；说「继续」按任务状态续做，不重复已完成步骤"])
                memoryState.agentTask = task
                persistMemory()
            }
            appendBubble(AIChatBubble(kind: .error("已达到单轮最大步数（\(AgentLoopPolicy.maxSteps) 步）\(skippedToolCalls > 0 ? "，本轮剩余 \(skippedToolCalls) 个工具调用未执行" : "")。任务状态已落盘，说「继续」接着做，不会重复已完成步骤。")))
        }
    }
}


// MARK: - AI 记忆管理页

struct AIMemorySheet: View {
    @Binding var state: AIMemoryState
    let consolidating: Bool
    let onPersist: () -> Void
    let onConsolidate: () -> Void
    let onClearAll: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClearAll = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("保留对话与记忆", isOn: $state.retainEnabled)
                        .onChange(of: state.retainEnabled) { _, enabled in
                            if enabled {
                                onPersist()
                            } else {
                                AIMemoryStore.deleteFile()
                            }
                        }
                    Toggle("自动学习", isOn: $state.autoLearnEnabled)
                        .onChange(of: state.autoLearnEnabled) { _, _ in onPersist() }
                    LabeledContent("已保留对话", value: "\(state.bubbles.count) 条")
                    LabeledContent("长期记忆", value: "\(state.memories.count) 条")
                    LabeledContent("工作台账", value: "\(state.ledger.count) 项（已作废 \(state.ledger.filter { $0.isInvalidated }.count)）")
                    LabeledContent(
                        "上次整理",
                        value: state.lastConsolidatedAt.map {
                            $0.formatted(date: .abbreviated, time: .shortened)
                        } ?? "尚未整理")
                    Button {
                        onConsolidate()
                    } label: {
                        if consolidating {
                            MengyuLoadingRow(text: "正在整理记忆…")
                        } else {
                            Label("立即整理记忆", systemImage: "brain.head.profile")
                        }
                    }
                    .disabled(consolidating || !state.retainEnabled || state.turns.isEmpty)
                } header: {
                    Text("记忆保留与学习")
                } footer: {
                    Text("对话、长期记忆与工作台账只存本机沙盒，落盘前脱敏，不含 API Key。说「记住…」「以后…」会即时学习；写提案的确认/拒绝决定也会记下，避免重复提议。每新增 60 条对话自动整理一次。")
                }

                if !state.memories.isEmpty {
                    Section("长期记忆") {
                        ForEach(state.memories.sorted { $0.updatedAt > $1.updatedAt }) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.text).font(.subheadline)
                                    .strikethrough(entry.isInvalidated)
                                    .foregroundStyle(entry.isInvalidated ? Color.secondary : Color.primary)
                                if let reason = entry.invalidatedReason {
                                    Text("已作废：\(reason)")
                                        .font(.caption2).foregroundStyle(Color.orange)
                                }
                                Text("\(entry.category) · \(entry.source) · \(entry.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    state.memories.removeAll { $0.id == entry.id }
                                    onPersist()
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if !state.ledger.isEmpty {
                    Section("最近工作台账（防重复）") {
                        ForEach(state.ledger.sorted { $0.updatedAt > $1.updatedAt }.prefix(20)) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(entry.toolName) → \(entry.outcome)\(entry.repeatCount > 1 ? "（重复 \(entry.repeatCount) 次）" : "")\(entry.isInvalidated ? "（已作废）" : "")")
                                    .font(.caption.monospaced())
                                    .strikethrough(entry.isInvalidated)
                                if let reason = entry.invalidatedReason {
                                    Text("作废证据：\(reason)")
                                        .font(.caption2).foregroundStyle(Color.orange)
                                }
                                Text(entry.summary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        Label("清空全部记忆", systemImage: "trash")
                    }
                }
            }
            .mengyuAnimated(state.memories.count)
            .navigationTitle("AI 记忆")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("清空全部记忆？", isPresented: $confirmClearAll, titleVisibility: .visible) {
                Button("清空对话、长期记忆与台账", role: .destructive) {
                    onClearAll()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清空后助手将忘记你的偏好与已做决定，可能重复之前的工作。")
            }
        }
    }
}

// MARK: - OpenAI 兼容接口档案管理页

struct AIProviderListSheet: View {
    @ObservedObject var store: AIProviderStore
    @Environment(\.dismiss) private var dismiss

    @State private var editingProfile: AIProviderProfile?
    @State private var showingNewEditor = false
    @State private var queryingQuota = false
    @State private var quotaStatus: String?
    @State private var quotaIsError = false

    var body: some View {
        NavigationStack {
            List {
                if store.profiles.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("暂无 API 档案", systemImage: "cpu")
                        } description: {
                            Text("添加任意 OpenAI 兼容服务商（如 DeepSeek、OpenAI、OpenRouter、硅基流动或自建接口）。API Key 仅存于 Keychain，用量与额度按档案分开记。")
                        } actions: {
                            Button("新增 API 档案") { showingNewEditor = true }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    if let active = store.activeProfile {
                        quotaDashboard(active)
                    }

                    Section {
                        ForEach(store.profiles) { profile in
                            let isActive = store.activeProfile?.id == profile.id
                            let alerts = profile.activeAlerts()
                            HStack(spacing: 10) {
                                Button {
                                    store.selectProfile(id: profile.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(profile.name)
                                                    .font(.body.weight(isActive ? .semibold : .regular))
                                                    .foregroundStyle(.primary)
                                                if !alerts.isEmpty {
                                                    Image(systemName: "exclamationmark.triangle.fill")
                                                        .font(.caption2)
                                                        .foregroundStyle(.orange)
                                                }
                                            }
                                            Text("\(profile.model.isEmpty ? "未设模型" : profile.model) · 今日 \(profile.usage.todayTokens.formatted()) · 本月 \(profile.usage.monthTokens.formatted()) tokens")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            if let quota = profile.lastQuota, let rem = quota.remainingBalance {
                                                Text(String(format: "剩余额度 %.2f %@", rem, quota.currency))
                                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                                    .foregroundStyle(
                                                        profile.thresholds.lowBalanceAlertEnabled
                                                            && rem <= profile.thresholds.lowBalanceThreshold
                                                            ? Color.red : Color.green)
                                            } else {
                                                Text(profile.lastQuota == nil ? "剩余额度未查询" : "剩余额度未知")
                                                    .font(.caption2)
                                                    .foregroundStyle(Color.orange)
                                            }
                                            if !alerts.isEmpty {
                                                Text(alerts.joined(separator: "；"))
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(Color.orange)
                                                    .lineLimit(2)
                                            }
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressBounceStyle())

                                Spacer()

                                Button("配置") {
                                    editingProfile = profile
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.deleteProfile(id: profile.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        Text("API 档案")
                    } footer: {
                        Text("每份档案独立保存 Base URL、Key、模型、温度、用量与剩余额度提醒阈值，切换立即生效。")
                    }
                }

                Section {
                    Toggle("AI 请求绕过系统代理", isOn: Binding(
                        get: { OpenAIClient.bypassSystemProxy },
                        set: { OpenAIClient.bypassSystemProxy = $0 }))
                } header: {
                    Text("连接稳定性")
                } footer: {
                    Text("默认开：AI 接口请求不走梦屿系统代理那一跳（避免绕行自家改包端口导致慢/断），仍经 TUN 按你的分流规则出站，不改分流规则。若接口域名被分流进慢节点仍断，可让 AI 助手提议给该域名加 DIRECT 规则（预览确认后生效）。")
                }

                Section {
                    Button {
                        showingNewEditor = true
                    } label: {
                        Label("新增 API 档案", systemImage: "plus.circle")
                    }
                } footer: {
                    Text("API Key 仅保存在本机 Keychain，默认打码显示，不进日志、不进备份导出。")
                }
            }
            .mengyuAnimated(store.profiles.count)
            .navigationTitle("AI 助手档案")
            .mengyuEntrance()
            .mengyuTint()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingNewEditor) {
                AIProviderEditorView(store: store, existing: nil)
            }
            .sheet(item: $editingProfile) { profile in
                AIProviderEditorView(store: store, existing: profile)
            }
        }
    }

    @ViewBuilder
    private func quotaDashboard(_ profile: AIProviderProfile) -> some View {
        let alerts = profile.activeAlerts()
        let quota = profile.lastQuota
        let lowBalance = profile.thresholds.lowBalanceAlertEnabled
            && (quota?.remainingBalance ?? .infinity) <= profile.thresholds.lowBalanceThreshold
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("剩余额度")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let quota, let rem = quota.remainingBalance {
                            Text(String(format: "%.2f %@", rem, quota.currency))
                                .font(.title2.weight(.bold).monospacedDigit())
                                .foregroundStyle(lowBalance ? Color.red : Color.green)
                        } else {
                            Text(quota == nil ? "未查询" : "未知")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(Color.orange)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await refreshQuota(profile) }
                    } label: {
                        if queryingQuota {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("查询额度", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(queryingQuota || !store.hasAPIKey(for: profile.id))
                }

                HStack(spacing: 12) {
                    usageCell(title: "今日消耗", tokens: profile.usage.todayTokens, requests: profile.usage.todayRequests)
                    usageCell(title: "本月消耗", tokens: profile.usage.monthTokens, requests: profile.usage.monthRequests)
                }

                if profile.thresholds.monthlyTokenAlertEnabled,
                   profile.thresholds.monthlyTokenThreshold > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(
                            value: Double(min(profile.usage.monthTokens, profile.thresholds.monthlyTokenThreshold)),
                            total: Double(profile.thresholds.monthlyTokenThreshold))
                            .tint(profile.usage.monthTokens >= profile.thresholds.monthlyTokenThreshold ? .red : .accentColor)
                        Text("本月用量 \(profile.usage.monthTokens.formatted()) / 阈值 \(profile.thresholds.monthlyTokenThreshold.formatted()) tokens")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        profile.thresholds.lowBalanceAlertEnabled
                            ? String(format: "余额低于 %.2f 时提醒", profile.thresholds.lowBalanceThreshold)
                            : "余额阈值提醒已关闭",
                        systemImage: profile.thresholds.lowBalanceAlertEnabled ? "bell.fill" : "bell.slash")
                    Label(
                        profile.thresholds.monthlyTokenAlertEnabled
                            ? "本月用量超 \(profile.thresholds.monthlyTokenThreshold.formatted()) tokens 时提醒"
                            : "本月用量阈值提醒已关闭",
                        systemImage: profile.thresholds.monthlyTokenAlertEnabled ? "bell.fill" : "bell.slash")
                    if let quota {
                        Text("上次查询 \(quota.checkedAt.formatted(date: .abbreviated, time: .shortened)) · \(quota.summaryText)")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)

                if !alerts.isEmpty {
                    Label(alerts.joined(separator: "\n"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                }
                if let quotaStatus {
                    Text(quotaStatus)
                        .font(.caption)
                        .foregroundStyle(quotaIsError ? Color.orange : Color.green)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("额度与消耗 · \(profile.name)")
        } footer: {
            Text("消耗按接口返回的 usage 本地累计；剩余额度点「查询额度」向服务商实时查询。阈值在档案「配置」里修改。")
        }
    }

    private func usageCell(title: String, tokens: Int, requests: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("\(tokens.formatted()) tokens")
                .font(.subheadline.weight(.bold).monospacedDigit())
            Text("\(requests) 次请求")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private func refreshQuota(_ profile: AIProviderProfile) async {
        let key = store.apiKey(for: profile.id)
        guard !key.isEmpty else {
            quotaStatus = "缺少 API Key，先在档案配置里填写。"
            quotaIsError = true
            return
        }
        queryingQuota = true
        defer { queryingQuota = false }
        do {
            let info = try await OpenAIClient.fetchServerQuota(baseURL: profile.baseURL, apiKey: key)
            store.updateQuota(profileID: profile.id, quota: info)
            quotaStatus = "查询成功：\(info.summaryText)"
            quotaIsError = false
        } catch {
            quotaStatus = "查询失败：\(error.localizedDescription)"
            quotaIsError = true
        }
    }
}

struct AIProviderEditorView: View {
    @ObservedObject var store: AIProviderStore
    let existing: AIProviderProfile?
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var baseURL = "https://api.deepseek.com/v1"
    @State private var apiKeyInput = ""
    @State private var revealSavedKey = false
    @State private var clearKey = false
    @State private var model = ""
    @State private var temperature: Double = 0.3
    @State private var fetchedModels: [String] = []
    @State private var modelsFetchedAt: Date?
    @State private var modelFilter = ""
    @State private var fetchingModels = false
    @State private var fetchStatus: String?
    @State private var fetchIsError = false

    @State private var testingConn = false
    @State private var connTestStatus: String?
    @State private var connTestIsError = false

    @State private var queryingQuota = false
    @State private var quotaStatus: String?
    @State private var quotaIsError = false

    @State private var lowBalanceAlertEnabled = true
    @State private var lowBalanceThresholdText = "5.0"
    @State private var monthlyTokenAlertEnabled = false
    @State private var monthlyTokenThresholdText = "1000000"

    private var currentProfile: AIProviderProfile? {
        guard let existing else { return nil }
        return store.profiles.first(where: { $0.id == existing.id }) ?? existing
    }

    private var filteredModels: [String] {
        let q = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return fetchedModels }
        return fetchedModels.filter { $0.lowercased().contains(q) }
    }

    private var effectiveKey: String {
        let typed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if !clearKey, let existing {
            return store.apiKey(for: existing.id)
        }
        return ""
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("常用服务商") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AIProviderPreset.all) { preset in
                                Button(preset.name) {
                                    name = preset.name
                                    baseURL = preset.baseURL
                                    if !preset.defaultModel.isEmpty {
                                        model = preset.defaultModel
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section {
                    TextField("档案名称（如 DeepSeek）", text: $name)
                    TextField("Base URL（如 https://api.deepseek.com/v1）", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    HStack {
                        if revealSavedKey && apiKeyInput.isEmpty, let existing, !clearKey, store.hasAPIKey(for: existing.id) {
                            Text(store.apiKey(for: existing.id))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        } else {
                            SecureField(
                                existing != nil && store.hasAPIKey(for: existing!.id) && !clearKey
                                    ? "API Key（已保存 \(store.maskedAPIKey(for: existing!.id))，留空不改）"
                                    : "输入 API Key（sk-...）",
                                text: $apiKeyInput
                            )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        }
                        if let existing, store.hasAPIKey(for: existing.id), !clearKey, apiKeyInput.isEmpty {
                            Button {
                                revealSavedKey.toggle()
                            } label: {
                                Image(systemName: revealSavedKey ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    if let existing, store.hasAPIKey(for: existing.id), !clearKey {
                        Button(role: .destructive) {
                            clearKey = true
                            revealSavedKey = false
                            apiKeyInput = ""
                        } label: {
                            Text("清除已保存的 API Key")
                        }
                    }

                    TextField("模型名称（可手动填写）", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task { await loadModels() }
                    } label: {
                        HStack {
                            if fetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.circle")
                            }
                            Text(fetchingModels ? "正在拉取模型列表…" : "刷新接口模型列表 (/models)")
                        }
                    }
                    .disabled(fetchingModels || effectiveKey.isEmpty)

                    if let fetchStatus {
                        Text(fetchStatus)
                            .font(.caption)
                            .foregroundStyle(fetchIsError ? Color.red : Color.green)
                    } else if !fetchedModels.isEmpty {
                        let stamp = modelsFetchedAt.map {
                            DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short)
                        } ?? "已缓存"
                        Text("接口模型 \(fetchedModels.count) 个（\(stamp)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !fetchedModels.isEmpty {
                        if fetchedModels.count > 6 {
                            TextField("搜索挑选模型", text: $modelFilter)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        ForEach(filteredModels.prefix(30), id: \.self) { item in
                            Button {
                                model = item
                            } label: {
                                HStack {
                                    Text(item)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if model == item {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "温度 %.1f", temperature))
                            .font(.subheadline)
                        Slider(value: $temperature, in: 0.0...1.5, step: 0.1)
                    }
                } header: {
                    Text("OpenAI 兼容接口")
                } footer: {
                    Text("API Key 只存本机 Keychain，默认打码、点眼睛才临时显示，离开页面自动隐藏；不进日志、不进备份导出。")
                }

                Section {
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            if testingConn { ProgressView().controlSize(.small) }
                            Text(testingConn ? "正在测试连接…" : "测试连接")
                        }
                    }
                    .disabled(testingConn || effectiveKey.isEmpty)

                    if let connTestStatus {
                        Text(connTestStatus)
                            .font(.caption)
                            .foregroundStyle(connTestIsError ? Color.red : Color.green)
                    }
                }

                Section {
                    if let cur = currentProfile {
                        LabeledContent("今日用量", value: "\(cur.usage.todayTokens) tokens / \(cur.usage.todayRequests) 次")
                        LabeledContent("本月用量", value: "\(cur.usage.monthTokens) tokens / \(cur.usage.monthRequests) 次")
                        if let quota = cur.lastQuota {
                            LabeledContent("服务端额度", value: quota.summaryText)
                        }
                    } else {
                        LabeledContent("今日用量", value: "0 tokens / 0 次")
                        LabeledContent("本月用量", value: "0 tokens / 0 次")
                    }

                    Button {
                        Task { await queryServerQuota() }
                    } label: {
                        HStack {
                            if queryingQuota { ProgressView().controlSize(.small) }
                            Text(queryingQuota ? "正在查询服务端额度…" : "查询服务端额度")
                        }
                    }
                    .disabled(queryingQuota || effectiveKey.isEmpty)

                    if let quotaStatus {
                        Text(quotaStatus)
                            .font(.caption)
                            .foregroundStyle(quotaIsError ? Color.orange : Color.green)
                    }

                    if let cur = currentProfile {
                        Button(role: .destructive) {
                            store.resetUsage(profileID: cur.id)
                        } label: {
                            Text("本地统计清零")
                        }
                    }
                } header: {
                    Text("额度与消耗")
                } footer: {
                    Text("本地统计按接口真实返回的 usage 累计；服务端额度按服务商适配（DeepSeek / OpenRouter / 硅基流动 / 兼容计费接口），不支持的端点会如实说明。")
                }

                Section("额度提醒") {
                    Toggle("余额低于阈值提醒", isOn: $lowBalanceAlertEnabled)
                    if lowBalanceAlertEnabled {
                        HStack {
                            Text("余额阈值")
                            Spacer()
                            TextField("5.0", text: $lowBalanceThresholdText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 100)
                        }
                    }

                    Toggle("本月用量超阈值提醒", isOn: $monthlyTokenAlertEnabled)
                    if monthlyTokenAlertEnabled {
                        HStack {
                            Text("用量阈值（tokens）")
                            Spacer()
                            TextField("1000000", text: $monthlyTokenThresholdText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 120)
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增 API 档案" : "编辑 API 档案")
            .mengyuEntrance()
            .mengyuTint()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存配置") {
                        saveAndClose()
                    }
                    .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let cur = currentProfile {
                    name = cur.name
                    baseURL = cur.baseURL
                    model = cur.model
                    temperature = cur.temperature
                    fetchedModels = cur.cachedModels
                    modelsFetchedAt = cur.modelsFetchedAt
                    lowBalanceAlertEnabled = cur.thresholds.lowBalanceAlertEnabled
                    lowBalanceThresholdText = String(format: "%.1f", cur.thresholds.lowBalanceThreshold)
                    monthlyTokenAlertEnabled = cur.thresholds.monthlyTokenAlertEnabled
                    monthlyTokenThresholdText = String(cur.thresholds.monthlyTokenThreshold)
                }
            }
            .onDisappear {
                revealSavedKey = false
            }
        }
    }

    private func buildThresholdSettings() -> AIQuotaThresholdSettings {
        let lowBal = Double(lowBalanceThresholdText.trimmingCharacters(in: .whitespaces)) ?? 5.0
        let monthTok = Int(monthlyTokenThresholdText.trimmingCharacters(in: .whitespaces)) ?? 1_000_000
        return AIQuotaThresholdSettings(
            lowBalanceAlertEnabled: lowBalanceAlertEnabled,
            lowBalanceThreshold: max(0, lowBal),
            monthlyTokenAlertEnabled: monthlyTokenAlertEnabled,
            monthlyTokenThreshold: max(0, monthTok)
        )
    }

    private func saveAndClose() {
        _ = store.saveProfile(
            id: existing?.id,
            name: name,
            baseURL: baseURL,
            model: model,
            temperature: temperature,
            newAPIKey: apiKeyInput.isEmpty ? nil : apiKeyInput,
            clearAPIKey: clearKey,
            cachedModels: fetchedModels,
            modelsFetchedAt: modelsFetchedAt,
            thresholds: buildThresholdSettings(),
            activate: true
        )
        dismiss()
    }

    private func loadModels() async {
        fetchingModels = true
        defer { fetchingModels = false }
        do {
            let models = try await OpenAIClient.fetchModels(baseURL: baseURL, apiKey: effectiveKey)
            fetchedModels = models
            modelsFetchedAt = Date()
            fetchIsError = false
            fetchStatus = "拉取成功：共 \(models.count) 个模型"
            if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = models.first {
                model = first
            }
        } catch {
            fetchIsError = true
            fetchStatus = error.localizedDescription
        }
    }

    private func testConnection() async {
        testingConn = true
        defer { testingConn = false }
        let start = Date()
        do {
            let models = try await OpenAIClient.fetchModels(baseURL: baseURL, apiKey: effectiveKey)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            connTestIsError = false
            connTestStatus = "连接正常（\(ms) ms，识别到 \(models.count) 个可用模型）"
        } catch {
            connTestIsError = true
            connTestStatus = "连接失败：\(error.localizedDescription)"
        }
    }

    private func queryServerQuota() async {
        queryingQuota = true
        defer { queryingQuota = false }
        do {
            let info = try await OpenAIClient.fetchServerQuota(baseURL: baseURL, apiKey: effectiveKey)
            quotaIsError = false
            quotaStatus = "查询成功：\(info.summaryText)"
            if let existing {
                store.updateQuota(profileID: existing.id, quota: info)
                store.updateThresholds(profileID: existing.id, thresholds: buildThresholdSettings())
            }
        } catch {
            quotaIsError = true
            quotaStatus = error.localizedDescription
        }
    }
}
