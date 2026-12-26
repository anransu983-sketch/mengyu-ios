import SwiftUI
import UIKit
import NetworkExtension
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var tunnel = TunnelManager()
    @StateObject private var store = ConfigStore()
    @State private var loopback = SharedState.loopbackEnabled
    @State private var showingImport = false
    @State private var showingLog = false
    @State private var showingNoConfigAlert = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(statusText).font(.headline)
                            Text(store.hasConfig
                                 ? "配置：\(store.configName.isEmpty ? "未命名" : store.configName)"
                                 : "还没有配置，先导入订阅或节点")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if !SharedState.coreVersion.isEmpty {
                                Text("内核：\(SharedState.coreVersion)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { tunnel.isOn },
                            set: { value in
                                if value && !store.hasConfig {
                                    // 无配置不吞点击：弹提示并直达导入页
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

                Section("配置") {
                    Button {
                        showingImport = true
                    } label: {
                        Label(store.hasConfig ? "重新导入配置" : "导入订阅 / 节点 / YAML",
                              systemImage: "square.and.arrow.down")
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

                Section {
                    Button {
                        showingLog = true
                    } label: {
                        Label("日志", systemImage: "doc.text")
                    }
                }
            }
            .navigationTitle("梦屿")
            .alert("先导入订阅/节点", isPresented: $showingNoConfigAlert) {
                Button("去导入") { showingImport = true }
                Button("取消", role: .cancel) {}
            } message: {
                Text("还没有配置。导入订阅 URL、配置文件或粘贴节点后，再打开连接。")
            }
            .fullScreenCover(isPresented: $showingImport) {
                ImportView(store: store)
            }
            .sheet(isPresented: $showingLog) {
                LogView(tunnel: tunnel)
            }
            .alert("连接不了", isPresented: Binding(
                get: { tunnel.alertMessage != nil },
                set: { if !$0 { tunnel.alertMessage = nil } }
            )) {
                Button("去重新导入") {
                    tunnel.alertMessage = nil
                    showingImport = true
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
                }
            }
        }
    }

    private var statusText: String {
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
    @State private var pasted = ""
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
                    Button(store.busy ? "下载中…" : "下载并导入") {
                        Task { await store.importSubscription(urlString: urlString) }
                    }
                    .disabled(store.busy || urlString.isEmpty)
                }
                Section("从文件导入") {
                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("选择配置文件", systemImage: "doc.badge.plus")
                    }
                    Text("支持 Clash YAML、节点链接列表、base64 订阅文件（.yaml / .yml / .txt / .conf / .json，上限 10MB）。配置名取文件名。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("粘贴节点链接或 Clash YAML") {
                    TextEditor(text: $pasted)
                        .frame(minHeight: 140)
                        .font(.system(.footnote, design: .monospaced))
                    Button("导入粘贴内容") {
                        store.importPasted(pasted)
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
                // 导入成功自动关闭导入页，主页横幅显示结果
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
