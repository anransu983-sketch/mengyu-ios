import SwiftUI
import UIKit

// MARK: - 聊天消息模型

struct AIChatBubble: Identifiable, Equatable {
    enum Kind: Equatable {
        case user(String)
        case assistant(String)
        case toolCall(name: String, argsSummary: String, outcome: String, isError: Bool, outputPreview: String)
        case error(String)
    }

    let id = UUID()
    let timestamp = Date()
    let kind: Kind
}

// MARK: - App 内 AI 助手聊天页（共用 AgentToolRegistry，跑在主 App，不进隧道扩展）

struct AIAssistantView: View {
    @ObservedObject var hub: AppToolHub
    @ObservedObject var providerStore: AIProviderStore

    @State private var bubbles: [AIChatBubble] = []
    @State private var history: [OpenAIChatMessage] = []
    @State private var inputText = ""
    @State private var busy = false
    @State private var runningTask: Task<Void, Never>?
    @State private var showingProviderSheet = false

    private let quickPrompts: [String] = [
        "检查当前连接状态、出站模式和扩展内存占用",
        "查看策略组与节点延迟，帮我分析当前出口情况",
        "看看最近命中最高的规则和活跃连接流量分布",
        "诊断 www.google.com 的规则匹配与 DNS 上游解析",
    ]

    private static let systemPrompt = """
    你是「梦屿」iOS 代理软件的内置网络诊断与配置助手，运行在主 App 内。
    你可以调用提供的只读工具实时查询 VPN 连接状态、配置摘要、流量与扩展内存、活跃连接、策略组与单节点延迟、规则列表与命中排行、规则匹配诊断、DNS 解析追踪以及脱敏后的运行日志。
    规则：
    1. 回答基于工具返回的真实数据，不要臆造节点、延迟或日志；如果 VPN 未连接，明确告知用户。
    2. 当前阶段仅开放只读诊断工具；若用户要求修改配置/切节点/加规则，可以给出清晰建议步骤，并说明受控写工具将在下一版支持预览确认后生效。
    3. 严禁要求或回显明文密码、API Key、订阅 token 或节点凭据。
    4. 使用简洁、清晰的中文回答。
    """

    private var activeProvider: AIProviderProfile? {
        providerStore.activeProfile
    }

    private var isProviderReady: Bool {
        guard let p = activeProvider else { return false }
        return !p.baseURL.isEmpty && !p.model.isEmpty && providerStore.hasAPIKey(for: p.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶部档案条
            providerHeaderBar

            Divider()

            // 对话列表
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if bubbles.isEmpty {
                            emptyWelcomeCard
                        }
                        ForEach(bubbles) { bubble in
                            bubbleRow(bubble)
                                .id(bubble.id)
                        }
                        if busy {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在思考并调用工具…")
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
                    if let last = bubbles.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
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
                    showingProviderSheet = true
                } label: {
                    Label("接口档案", systemImage: "cpu")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    clearChat()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(bubbles.isEmpty && !busy)
            }
        }
        .sheet(isPresented: $showingProviderSheet) {
            AIProviderListSheet(store: providerStore)
        }
    }

    private var providerHeaderBar: some View {
        Button {
            showingProviderSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isProviderReady ? "sparkles" : "exclamationmark.circle")
                    .foregroundStyle(isProviderReady ? Color.accentColor : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    if let p = activeProvider {
                        Text("\(p.name) · \(p.model.isEmpty ? "未选模型" : p.model)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(
                            providerStore.hasAPIKey(for: p.id)
                                ? "已绑定 Keychain 密钥 · 开放 \(hub.enabledToolCount) 个共用只读工具"
                                : "缺少 API Key，点此配置"
                        )
                        .font(.caption2)
                        .foregroundStyle(providerStore.hasAPIKey(for: p.id) ? Color.secondary : Color.orange)
                    } else {
                        Text("尚未配置 OpenAI 兼容接口档案")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("点此选择服务商预置、填写 Keychain 密钥并拉取模型列表")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("切换")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .buttonStyle(.plain)
    }

    private var emptyWelcomeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("梦屿 AI 诊断助手")
                .font(.headline)
            Text("助手运行在主 App 内（不占隧道扩展内存），与 MCP 服务端共用同一套只读工具、权限开关与敏感数据脱敏策略。")
                .font(.footnote)
                .foregroundStyle(.secondary)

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
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func bubbleRow(_ bubble: AIChatBubble) -> some View {
        switch bubble.kind {
        case .user(let text):
            HStack {
                Spacer(minLength: 44)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                    .textSelection(.enabled)
            }

        case .assistant(let text):
            HStack {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    .textSelection(.enabled)
                Spacer(minLength: 28)
            }

        case .toolCall(let name, let args, let outcome, let isError, let preview):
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
                        .foregroundStyle(isError ? .orange : .teal)
                    Text(name)
                        .font(.caption.monospaced().weight(.semibold))
                    Spacer()
                    Text(outcome)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(isError ? .orange : .green)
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

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("向梦屿 AI 助手提问…", text: $inputText, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

            if busy {
                Button {
                    runningTask?.cancel()
                    runningTask = nil
                    busy = false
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
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var canSend: Bool {
        !busy && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func clearChat() {
        runningTask?.cancel()
        runningTask = nil
        busy = false
        bubbles = []
        history = []
    }

    private func sendCurrentMessage() {
        let prompt = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        guard let provider = activeProvider, isProviderReady else {
            showingProviderSheet = true
            return
        }
        guard let registry = hub.registry else {
            bubbles.append(AIChatBubble(kind: .error("工具注册表尚未初始化")))
            return
        }

        inputText = ""
        bubbles.append(AIChatBubble(kind: .user(prompt)))
        if history.isEmpty {
            history.append(OpenAIChatMessage(role: .system, content: Self.systemPrompt))
        }
        history.append(OpenAIChatMessage(role: .user, content: prompt))

        let apiKey = providerStore.apiKey(for: provider.id)
        let baseURL = provider.baseURL
        let model = provider.model
        busy = true

        runningTask = Task {
            defer {
                busy = false
                runningTask = nil
            }
            let maxRounds = 6
            for _ in 0..<maxRounds {
                if Task.isCancelled { return }
                let toolDefs = registry.availableDefinitions().map { $0.openAIDescriptor() }
                do {
                    let reply = try await OpenAIClient.chatCompletion(
                        baseURL: baseURL,
                        apiKey: apiKey,
                        model: model,
                        messages: history,
                        tools: toolDefs
                    )
                    if Task.isCancelled { return }

                    history.append(OpenAIChatMessage(
                        role: .assistant,
                        content: reply.content.isEmpty ? nil : reply.content,
                        toolCalls: reply.toolCalls
                    ))

                    if !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        bubbles.append(AIChatBubble(kind: .assistant(reply.content)))
                    }

                    if reply.toolCalls.isEmpty {
                        return
                    }

                    for call in reply.toolCalls {
                        if Task.isCancelled { return }
                        let parsedArgs = call.parsedArguments()
                        let result = await registry.callTool(
                            name: call.name,
                            arguments: parsedArgs,
                            caller: .aiAssistant
                        )
                        let outcome = result.permissionDenied ? "权限拒绝" : (result.isError ? "失败" : "已返回")
                        let preview = String(result.text.prefix(1200))
                        bubbles.append(AIChatBubble(kind: .toolCall(
                            name: call.name,
                            argsSummary: SensitiveMasker.maskText(call.argumentsJSON),
                            outcome: outcome,
                            isError: result.isError,
                            outputPreview: preview
                        )))
                        history.append(OpenAIChatMessage(
                            role: .tool,
                            content: result.text,
                            toolCallID: call.id,
                            toolName: call.name
                        ))
                    }
                } catch {
                    if Task.isCancelled { return }
                    bubbles.append(AIChatBubble(kind: .error(error.localizedDescription)))
                    return
                }
            }
            bubbles.append(AIChatBubble(kind: .error("已达到单轮最大工具调用次数（6 轮），请继续提问。")))
        }
    }
}

// MARK: - OpenAI 兼容接口档案管理页

struct AIProviderListSheet: View {
    @ObservedObject var store: AIProviderStore
    @Environment(\.dismiss) private var dismiss

    @State private var editingProfile: AIProviderProfile?
    @State private var showingNewEditor = false

    var body: some View {
        NavigationStack {
            List {
                if store.profiles.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("暂无接口档案", systemImage: "cpu")
                        } description: {
                            Text("添加任意 OpenAI 兼容服务商（如 OpenAI、DeepSeek、OpenRouter、硅基流动或自建代理）。API Key 仅存于 Keychain。")
                        } actions: {
                            Button("新建接口档案") { showingNewEditor = true }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    Section("已保存档案（点击启用）") {
                        ForEach(store.profiles) { profile in
                            let isActive = store.activeProfile?.id == profile.id
                            HStack(spacing: 10) {
                                Button {
                                    store.selectProfile(id: profile.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(profile.name)
                                                .font(.body.weight(isActive ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                            Text("\(profile.model.isEmpty ? "未设模型" : profile.model) · Key: \(store.maskedAPIKey(for: profile.id))")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Text(profile.baseURL)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button("编辑") {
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
                    }
                }

                Section {
                    Button {
                        showingNewEditor = true
                    } label: {
                        Label("添加 OpenAI 兼容接口档案", systemImage: "plus.circle")
                    }
                } footer: {
                    Text("API Key 仅保存在系统 Keychain 本机区，不进入应用日志与配置备份。")
                }
            }
            .navigationTitle("AI 接口档案")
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
}

struct AIProviderEditorView: View {
    @ObservedObject var store: AIProviderStore
    let existing: AIProviderProfile?
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var baseURL = "https://api.openai.com/v1"
    @State private var apiKeyInput = ""
    @State private var clearKey = false
    @State private var model = ""
    @State private var fetchedModels: [String] = []
    @State private var modelFilter = ""
    @State private var fetchingModels = false
    @State private var fetchStatus: String?
    @State private var fetchIsError = false

    private var filteredModels: [String] {
        let q = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return fetchedModels }
        return fetchedModels.filter { $0.lowercased().contains(q) }
    }

    private var effectiveKeyForFetch: String {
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
                Section("服务商预置") {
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

                Section("接口信息") {
                    TextField("档案名称（如 DeepSeek）", text: $name)
                    TextField("Base URL（如 https://api.openai.com/v1）", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section {
                    SecureField(
                        existing != nil && store.hasAPIKey(for: existing!.id) && !clearKey
                            ? "已保存（\(store.maskedAPIKey(for: existing!.id))），留空保持不变"
                            : "输入 API Key（sk-...）",
                        text: $apiKeyInput
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    if let existing, store.hasAPIKey(for: existing.id), !clearKey {
                        Button(role: .destructive) {
                            clearKey = true
                            apiKeyInput = ""
                        } label: {
                            Text("清除已保存的 Keychain 密钥")
                        }
                    }
                } header: {
                    Text("API Key（Keychain 存储）")
                } footer: {
                    Text("密钥只写入系统 Keychain 本机区，不进日志、不进备份。")
                }

                Section("模型设置（支持拉取列表或手动填写）") {
                    TextField("模型名称（手动填写，如 gpt-4o-mini）", text: $model)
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
                            Text(fetchingModels ? "正在拉取模型列表…" : "从接口拉取模型列表 (/models)")
                        }
                    }
                    .disabled(fetchingModels || effectiveKeyForFetch.isEmpty)

                    if let fetchStatus {
                        Text(fetchStatus)
                            .font(.caption)
                            .foregroundStyle(fetchIsError ? .red : .green)
                    }

                    if !fetchedModels.isEmpty {
                        if fetchedModels.count > 8 {
                            TextField("筛选模型名称", text: $modelFilter)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        ForEach(filteredModels.prefix(40), id: \.self) { item in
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
                }
            }
            .navigationTitle(existing == nil ? "新建接口档案" : "编辑接口档案")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        _ = store.saveProfile(
                            id: existing?.id,
                            name: name,
                            baseURL: baseURL,
                            model: model,
                            newAPIKey: apiKeyInput.isEmpty ? nil : apiKeyInput,
                            clearAPIKey: clearKey,
                            cachedModels: fetchedModels,
                            activate: true
                        )
                        dismiss()
                    }
                    .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    baseURL = existing.baseURL
                    model = existing.model
                    fetchedModels = existing.cachedModels
                }
            }
        }
    }

    private func loadModels() async {
        fetchingModels = true
        defer { fetchingModels = false }
        do {
            let models = try await OpenAIClient.fetchModels(baseURL: baseURL, apiKey: effectiveKeyForFetch)
            fetchedModels = models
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
}
