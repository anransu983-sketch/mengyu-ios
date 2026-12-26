import SwiftUI
import NetworkExtension

struct ContentView: View {
    @StateObject private var tunnel = TunnelManager()
    @StateObject private var store = ConfigStore()
    @State private var loopback = SharedState.loopbackEnabled
    @State private var showingImport = false
    @State private var showingLog = false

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
                            set: { value in Task { await tunnel.setEnabled(value) } }
                        ))
                        .labelsHidden()
                        .disabled(!store.hasConfig && !tunnel.isOn)
                    }
                    if let error = tunnel.lastError {
                        Text(error).font(.footnote).foregroundStyle(.red)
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
                        Label("隧道日志", systemImage: "doc.text")
                    }
                }
            }
            .navigationTitle("梦屿")
            .sheet(isPresented: $showingImport) {
                ImportView(store: store)
            }
            .sheet(isPresented: $showingLog) {
                LogView()
            }
            .onAppear { store.refresh() }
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
    @ObservedObject var store: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlString = ""
    @State private var pasted = ""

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
                    }
                }
            }
            .navigationTitle("导入配置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct LogView: View {
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "暂无日志" : text)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
            .navigationTitle("隧道日志")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { text = SharedState.readLog() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button("清空") {
                        SharedState.clearLog()
                        text = ""
                    }
                }
            }
            .onAppear { text = SharedState.readLog() }
        }
    }
}
