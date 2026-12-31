import SwiftUI
import UIKit
import NetworkExtension
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var tunnel = TunnelManager()
    @StateObject private var store = ConfigStore()
    @State private var selectedTab = 0
    @State private var loopback = SharedState.loopbackEnabled
    @State private var showingImport = false
    @State private var showingNoConfigAlert = false
    @State private var editingActiveProfile: ConfigProfile?

    var body: some View {
        TabView(selection: $selectedTab) {
            homeTab
                .tabItem {
                    Label("首页", systemImage: "house.fill")
                }
                .tag(0)

            ProfilesView(store: store, showingImport: $showingImport)
                .tabItem {
                    Label("配置", systemImage: "slider.horizontal.3")
                }
                .tag(1)

            LogView(tunnel: tunnel)
                .tabItem {
                    Label("日志", systemImage: "doc.text")
                }
                .tag(2)
        }
        .alert("先导入或新建配置", isPresented: $showingNoConfigAlert) {
            Button("去导入") { showingImport = true }
            Button("去配置页") { selectedTab = 1 }
            Button("取消", role: .cancel) {}
        } message: {
            Text("还没有配置。导入订阅 URL、配置文件，或在「配置」页新建保存后，再打开连接。")
        }
        .fullScreenCover(isPresented: $showingImport) {
            ImportView(store: store)
        }
        .fullScreenCover(item: $editingActiveProfile) { profile in
            ProfileEditorView(store: store, profile: profile)
        }
        .alert("连接不了", isPresented: Binding(
            get: { tunnel.alertMessage != nil },
            set: { if !$0 { tunnel.alertMessage = nil } }
        )) {
            Button("去配置页") {
                tunnel.alertMessage = nil
                selectedTab = 1
            }
            Button("好", role: .cancel) { tunnel.alertMessage = nil }
        } message: {
            Text(tunnel.alertMessage ?? "")
        }
        .onAppear { store.refresh() }
        .onOpenURL { url in
            // 从「文件」App / 其他 App 分享打开的配置文件
            if url.isFileURL {
                AppLog.log("[导入] 分享打开文件 ext=\(url.pathExtension)")
                store.importFile(at: url)
                selectedTab = 1
            }
        }
    }

    private var homeTab: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(statusText)
                                    .font(.headline)
                                if tunnel.status == .connected, let connectedDate = tunnel.connectedDate {
                                    TimelineView(.periodic(from: .now, by: 1)) { context in
                                        Text(Self.formatDuration(from: connectedDate, to: context.date))
                                            .font(.subheadline.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Text(activeProfileSubtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if !tunnel.coreVersion.isEmpty {
                                Text("内核：\(tunnel.coreVersion)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { tunnel.isOn },
                            set: { value in
                                if value && !store.hasConfig {
                                    showingNoConfigAlert = true
                                } else {
                                    Task {
                                        await tunnel.setEnabled(
                                            value,
                                            configYAML: ConfigStore.currentYAML(),
                                            configName: store.configName,
                                            loopback: loopback)
                                    }
                                }
                            }
                        ))
                        .labelsHidden()
                    }
                    .padding(.vertical, 4)

                    if let error = tunnel.lastError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    if let message = store.message {
                        Label(message, systemImage: store.messageIsError
                              ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(store.messageIsError ? .red : .green)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background((store.messageIsError ? Color.red : Color.green)
                                .opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                Section("当前配置") {
                    if let active = store.activeProfile {
                        Button {
                            selectedTab = 1
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(active.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("\(active.nodeCount) 节点 · \(active.groupCount) 策略组 · \(ProfilesView.formatBytes(active.byteCount))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("共 \(store.profiles.count) 份")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Button {
                            editingActiveProfile = active
                        } label: {
                            Label("修改编辑当前配置", systemImage: "pencil")
                        }
                    } else {
                        Button {
                            showingImport = true
                        } label: {
                            Label("导入订阅 / 节点 / YAML", systemImage: "square.and.arrow.down")
                        }
                    }
                }

                Section("本地回环") {
                    Toggle("启用本地回环", isOn: $loopback)
                        .onChange(of: loopback) { _, value in
                            SharedState.loopbackEnabled = value
                        }
                    LabeledContent("HTTP 代理", value: "127.0.0.1:\(SharedState.httpPort)")
                    LabeledContent("SOCKS5 代理", value: "127.0.0.1:\(SharedState.socksPort)")
                    LabeledContent("回流地址", value: SharedState.loopbackAddress)
                    Text("回环开关在下次连接 VPN 时生效。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("梦屿")
        }
    }

    private var activeProfileSubtitle: String {
        if let active = store.activeProfile {
            return "配置：\(active.name)"
        }
        return store.hasConfig
            ? "配置：\(store.configName.isEmpty ? "未命名" : store.configName)"
            : "还没有配置，先在配置页导入或新建"
    }

    private var statusDotColor: Color {
        if tunnel.isRetryingStaleSession { return .orange }
        switch tunnel.status {
        case .connected: return .green
        case .connecting, .reasserting, .disconnecting: return .orange
        default: return .secondary.opacity(0.5)
        }
    }

    private var statusText: String {
        if tunnel.isRetryingStaleSession { return "自动重试连接中…" }
        switch tunnel.status {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .disconnecting: return "断开中…"
        case .reasserting: return "重连中…"
        case .disconnected: return "未连接"
        case .invalid: return "未连接"
        @unknown default: return "未知状态"
        }
    }

    private static func formatDuration(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
}

struct ImportView: View {
    /// 配置文件类型：扩展名优先，public.text / public.data 兜底放宽。
    static let configTypes: [UTType] = {
        var types: [UTType] = [.json, .plainText, .text, .data]
        for ext in ["yaml", "yml", "conf", "txt"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    @ObservedObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlString = ""
    @State private var urlCustomName = ""
    @State private var pasted = ""
    @State private var pastedCustomName = ""
    @State private var showingFileImporter = false
    @State private var showingErrorAlert = false

    var body: some View {
        NavigationStack {
            Form {
                Section("订阅 URL") {
                    TextField("https://example.com/subscribe", text: $urlString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("配置名称（可选，留空取域名）", text: $urlCustomName)
                    Button(store.busy ? "下载中…" : "下载并保存配置") {
                        Task {
                            await store.importSubscription(
                                urlString: urlString,
                                customName: urlCustomName
                            )
                        }
                    }
                    .disabled(store.busy || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("从文件导入") {
                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("选择配置文件", systemImage: "doc.badge.plus")
                    }
                    Text("支持 Clash YAML、节点链接列表、base64 订阅文件（.yaml / .yml / .txt / .conf / .json，上限 10MB）。配置名取文件名并独立保存。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("粘贴节点链接或 Clash YAML") {
                    TextField("配置名称（可选，默认「粘贴导入」）", text: $pastedCustomName)
                    TextEditor(text: $pasted)
                        .frame(minHeight: 140)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("导入并保存配置") {
                        store.importPasted(pasted, customName: pastedCustomName)
                    }
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let message = store.message {
                    Section {
                        Text(message).font(.footnote)
                            .foregroundStyle(store.messageIsError ? .red : .primary)
                        if store.messageIsError, let diagnostic = store.lastDiagnostic {
                            Button {
                                UIPasteboard.general.string = diagnostic
                            } label: {
                                Label("复制诊断", systemImage: "doc.on.doc")
                            }
                            Text("诊断只含错误类型、内容长度与首行类型，不含订阅地址和节点凭据，可放心发给开发者。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("导入配置")
            .onChange(of: store.importSuccessCount) { _, _ in
                // 导入成功自动关闭导入页，配置页与主页显示结果
                dismiss()
            }
            .onChange(of: store.feedbackCount) { _, _ in
                // 失败必须弹窗，不靠 Form 底部小字
                if store.messageIsError { showingErrorAlert = true }
            }
            .alert("导入失败", isPresented: $showingErrorAlert) {
                if let diagnostic = store.lastDiagnostic {
                    Button("复制诊断") { UIPasteboard.general.string = diagnostic }
                }
                Button("好", role: .cancel) {}
            } message: {
                Text(store.message ?? "未知错误")
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: Self.configTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    AppLog.log("[导入] fileImporter 回调，选中 \(urls.count) 个文件")
                    if let url = urls.first { store.importFile(at: url) }
                case .failure(let error):
                    AppLog.log("[导入] fileImporter 失败：\(error.localizedDescription)")
                    store.message = "导入失败：\(ConfigStore.friendlyErrorText(error))"
                    store.messageIsError = true
                    store.feedbackCount += 1
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct LogView: View {
    @ObservedObject var tunnel: TunnelManager
    @State private var segment = 0
    @State private var appText = ""
    @State private var tunnelText = ""

    private var currentText: String { segment == 0 ? appText : tunnelText }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("日志类型", selection: $segment) {
                    Text("App 日志").tag(0)
                    Text("隧道日志").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()
                ScrollView {
                    Text(currentText.isEmpty ? "暂无日志" : currentText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
            }
            .navigationTitle("日志")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { reload() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("拉隧道日志") {
                        Task {
                            await tunnel.fetchExtensionLog(reason: "手动")
                            reload()
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("复制") { UIPasteboard.general.string = currentText }
                        .disabled(currentText.isEmpty)
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: currentText) {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    .disabled(currentText.isEmpty)
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button("清空") {
                        if segment == 0 { AppLog.clear() } else { SharedState.clearLog() }
                        reload()
                    }
                }
            }
            .onAppear { reload() }
        }
    }

    private func reload() {
        appText = AppLog.read()
        tunnelText = SharedState.readLog()
    }
}
