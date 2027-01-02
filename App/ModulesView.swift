import SwiftUI
import UIKit
import NetworkExtension

// MARK: - 模块与 MITM 改包页
//
// 一次性人工步骤只有证书信任：生成 CA -> 导出安装描述文件 -> 系统设置信任。
// 之后抓包、AI 写模块、启用、验证迭代都可由 AI 助手自动化（模块页可随时停用/删除）。

struct ModulesView: View {
    @ObservedObject var store: ModuleStore = .shared
    @State private var editingModule: MengYuModule?
    @State private var showingNewModule = false
    @State private var showingImporter = false
    @State private var notice: String?
    @State private var confirmRegenerateCA = false
    @State private var importURLText = ""
    @State private var importing = false
    @State private var search = ""
    @State private var detailModule: MengYuModule?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section {
                Toggle("MITM 改包", isOn: $store.mitmEnabled)
                LabeledContent("CA 证书", value: store.caExists ? "已生成" : "未生成")
                if store.caExists {
                    if let at = store.caGeneratedAt {
                        LabeledContent("CA 生成时间", value: at.formatted(date: .abbreviated, time: .standard))
                            .font(.footnote)
                    }
                    if let fp = store.caFingerprint {
                        LabeledContent("CA 指纹", value: fp)
                            .font(.footnote.monospaced())
                    }
                }
                LabeledContent("已启用模块", value: "\(store.enabledModules.count) 个")
                if !store.enabledModules.isEmpty {
                    LabeledContent("载荷含模块", value: store.enabledModules.map { $0.name }.joined(separator: "、"))
                        .font(.footnote)
                }
                if let breaker = store.circuitBreakerNotice {
                    Text(breaker)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
                if let info = store.extensionPayloadInfo() {
                    LabeledContent(
                        "模块载荷",
                        value: "原始 \(info.rawBytes) B · 压缩后 \(info.encodedBytes) B")
                }
                if let tooLarge = store.payloadTooLargeNotice {
                    Text(tooLarge)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
                LabeledContent("改包状态", value: store.mitmStatusText)
                    .foregroundStyle(store.mitmStatusText == "当前连接已生效"
                        ? Color.green
                        : (store.payloadMissingReason == nil ? Color.orange : Color.red))
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
                if let remoteNotice = store.remoteNotice {
                    HStack(alignment: .top, spacing: 8) {
                        Text(remoteNotice)
                            .font(.caption)
                            .foregroundStyle(Color.orange)
                        Spacer()
                        Button("清除") { store.clearRemoteNotice() }
                            .font(.caption)
                    }
                    Text("远程模块更新后断开重连生效，重连成功后此提示自动清除。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("改包开关")
            } footer: {
                Text("开启后系统代理指向梦屿改包代理，只解密已启用模块 [MITM] 清单里的域名，其余流量原样透传。开关或模块变更后需断开重连生效。证书绑定的 App 改不了，握手失败会记日志，把域名移出清单即可。")
            }

            Section {
                if !store.caExists {
                    Button {
                        notice = store.generateCA()
                            ? "CA 已生成，点「导出 CA 证书」安装。"
                            : "CA 生成失败，请重试。"
                    } label: {
                        Label("生成 MITM CA 证书", systemImage: "lock.shield")
                    }
                } else {
                    ShareLink(item: ModuleStore.caCertificateURL) {
                        Label("导出 CA 证书（.cer）", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        confirmRegenerateCA = true
                    } label: {
                        Label("重新生成 CA", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            } header: {
                Text("第一步：安装并信任证书（只需一次）")
            } footer: {
                Text("1. 导出 .cer 并打开安装描述文件（设置顶部会出现「已下载描述文件」）。\n2. 设置 → 通用 → VPN 与设备管理，安装该描述文件。\n3. 设置 → 通用 → 关于本机 → 证书信任设置，打开「MengYu MITM CA」的完全信任。\n这一步 iOS 要求你亲手完成，之后抓包与写模块可交给 AI 助手自动化。")
            }

            Section {
                if store.modules.isEmpty {
                    Text("暂无模块。让 AI 助手抓包后写一个，或点下方新建/导入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(store.modules.filter {
                    search.isEmpty || $0.name.lowercased().contains(search.lowercased())
                        || $0.desc.lowercased().contains(search.lowercased())
                }) { module in
                    HStack(spacing: 12) {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.title3)
                            .foregroundStyle(store.enabledIDs.contains(module.id) ? Color.accentColor : Color.secondary)
                            .frame(width: 42, height: 42)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(module.name)
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                            if !module.desc.isEmpty {
                                Text(module.desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            HStack(spacing: 5) {
                                if !module.scripts.isEmpty { moduleChip("脚本 \(module.scripts.count)") }
                                if !module.rules.isEmpty { moduleChip("规则 \(module.rules.count)") }
                                if !module.urlRewrites.isEmpty || !module.bodyRewrites.isEmpty {
                                    moduleChip("重写 \(module.urlRewrites.count + module.bodyRewrites.count)")
                                }
                                if !module.mitmHostnames.isEmpty { moduleChip("MITM \(module.mitmHostnames.count)") }
                                if store.remoteMeta[module.id] != nil { moduleChip("远程") }
                                if !module.parseErrors.isEmpty {
                                    Text("有解析问题").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                                }
                            }
                            if let meta = store.remoteMeta[module.id] {
                                Text("上次更新 \(meta.updatedAt.formatted(date: .abbreviated, time: .shortened))\(meta.lastError.map { " · 更新失败：\($0)" } ?? "")")
                                    .font(.caption2)
                                    .foregroundStyle(meta.lastError == nil ? Color.secondary : Color.orange)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { store.enabledIDs.contains(module.id) },
                            set: { store.setEnabled(module.id, enabled: $0) }))
                            .labelsHidden()
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .mengyuEntrance()
                    .onTapGesture { detailModule = module }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.deleteModule(module.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                Button {
                    showingNewModule = true
                } label: {
                    Label("新建模块", systemImage: "plus.circle")
                }
                Button {
                    showingImporter = true
                } label: {
                    Label("导入模块文件", systemImage: "doc.badge.plus")
                }
                Button {
                    let module = store.saveModule(
                        id: "example-adblock", text: ModuleStore.exampleModule)
                    notice = "示例模块已保存（未启用）：\(module.name)，改成真实域名后再启用。"
                } label: {
                    Label("添加示例去广告模块", systemImage: "wand.and.stars")
                }
                Button {
                    let module = store.saveModule(
                        id: "youtube-adblock", text: ModuleStore.youtubeModule)
                    store.setEnabled(module.id, enabled: true)
                    if !store.mitmEnabled { store.mitmEnabled = true }
                    notice = "YouTube 模块已启用并打开改包开关。确认 CA 已信任后断开重连，再打开 YouTube 播放视频，然后让 AI 助手读抓包继续写改写脚本。"
                } label: {
                    Label("一键启用 YouTube 去广告（抓包拦截）", systemImage: "play.rectangle")
                }
                HStack {
                    TextField("粘贴 Surge/Loon/Egern 模块链接导入（远程）", text: $importURLText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    Button(importing ? "导入中" : "导入") {
                        importing = true
                        Task {
                            notice = await store.importFromURL(importURLText)
                            importing = false
                        }
                    }
                    .disabled(importing || importURLText.isEmpty)
                }
            } header: {
                Text("模块")
            } footer: {
                Text("点模块查看/编辑全文。AI 助手写的模块先以未启用草稿保存，你确认或明确要求自动化后才启用；停用开关即时标记，断开重连后生效。链接导入的是远程模块，启动时自动检查更新，也可手动点更新，更新后断开重连生效。")
            }
        }
        .mengyuAnimated(store.modules.count)
        .navigationTitle("模块与改包")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.reload() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .NEVPNStatusDidChange)) { _ in
            store.reload()
        }
        .searchable(text: $search, prompt: "搜索模块")
        .sheet(item: $detailModule) { module in
            ModuleDetailView(store: store, moduleID: module.id) { notice = $0 }
        }
        .sheet(item: $editingModule) { module in
            ModuleEditorView(store: store, existing: module)
        }
        .sheet(isPresented: $showingNewModule) {
            ModuleEditorView(store: store, existing: nil)
        }
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .confirmationDialog("重新生成 CA？", isPresented: $confirmRegenerateCA,
                            titleVisibility: .visible) {
            Button("重新生成（需重新安装信任）", role: .destructive) {
                notice = store.generateCA()
                    ? "新 CA 已生成，请重新导出安装并信任，旧证书可删除。"
                    : "CA 生成失败，请重试。"
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func moduleChip(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .foregroundStyle(.secondary)
    }

    private func moduleSummary(_ module: MengYuModule) -> String {
        var parts: [String] = []
        if !module.desc.isEmpty { parts.append(module.desc) }
        parts.append("URL重写 \(module.urlRewrites.count) · Body改写 \(module.bodyRewrites.count) · 脚本 \(module.scripts.count)")
        if !module.mitmHostnames.isEmpty {
            parts.append("MITM: \(module.mitmHostnames.joined(separator: ", "))")
        }
        return parts.joined(separator: "\n")
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let module = store.saveModule(
                    id: url.deletingPathExtension().lastPathComponent, text: text)
                notice = "模块已导入（未启用）：\(module.name)"
            } catch {
                notice = "导入失败：\(error.localizedDescription)"
            }
        case .failure(let error):
            notice = "导入失败：\(error.localizedDescription)"
        }
    }
}

struct ModuleEditorView: View {
    @ObservedObject var store: ModuleStore
    let existing: MengYuModule?
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .padding(8)
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
            }
            .navigationTitle(existing?.name ?? "新建模块")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let id = existing?.id
                            ?? "module-\(Int(Date().timeIntervalSince1970))"
                        let saved = store.saveModule(id: id, text: text)
                        if saved.parseErrors.isEmpty {
                            dismiss()
                        } else {
                            notice = "已保存，但有解析问题：\(saved.parseErrors.joined(separator: "；"))"
                        }
                    }
                }
            }
            .onAppear {
                if text.isEmpty {
                    text = existing?.rawText ?? ModuleStore.exampleModule
                }
            }
        }
    }
}


/// Egern 式模块详情：头部、开关、参数、内容分段、远程更新、编辑删除。
struct ModuleDetailView: View {
    @ObservedObject var store: ModuleStore
    let moduleID: String
    var onNotice: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var confirmDelete = false

    private var module: MengYuModule? { store.modules.first { $0.id == moduleID } }
    private var parameters: [(String, String)] {
        guard let module else { return [] }
        var seen = Set<String>()
        var out: [(String, String)] = []
        for script in module.scripts {
            guard let arg = script.argument else { continue }
            for pair in arg.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2, seen.insert(kv[0]).inserted else { continue }
                out.append((kv[0], kv[1]))
            }
        }
        return out
    }
    var body: some View {
        NavigationStack {
            Group {
                if let module {
                    List {
                        Section {
                            VStack(spacing: 6) {
                                Image(systemName: "puzzlepiece.extension.fill")
                                    .font(.largeTitle)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 64, height: 64)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16))
                                Text(module.name).font(.headline).multilineTextAlignment(.center)
                                if !module.desc.isEmpty {
                                    Text(module.desc).font(.caption).foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            Toggle("启用模块", isOn: Binding(
                                get: { store.enabledIDs.contains(module.id) },
                                set: { store.setEnabled(module.id, enabled: $0) }))
                            if !module.parseErrors.isEmpty {
                                Text(module.parseErrors.joined(separator: "；"))
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        if let meta = store.remoteMeta[module.id] {
                            Section("远程来源") {
                                Text(meta.sourceURL).font(.caption).lineLimit(2)
                                LabeledContent("上次更新",
                                               value: meta.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                if let err = meta.lastError {
                                    Text("更新失败：\(err)").font(.caption).foregroundStyle(.orange)
                                }
                                Button(store.updatingIDs.contains(module.id) ? "更新中…" : "更新远程模块") {
                                    Task { onNotice(await store.updateRemoteModule(module.id)) }
                                }
                                .disabled(store.updatingIDs.contains(module.id))
                            }
                        }
                        if !parameters.isEmpty {
                            Section("模块参数") {
                                ForEach(parameters, id: \.0) { key, value in
                                    LabeledContent(key, value: value)
                                        .font(.subheadline.monospacedDigit())
                                }
                            }
                        }
                        Section("模块内容") {
                            if !module.scripts.isEmpty {
                                NavigationLink {
                                    List(module.scripts, id: \.name) { script in
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack {
                                                Text(script.name).font(.subheadline.weight(.medium))
                                                Spacer()
                                                Text(script.type).font(.caption2)
                                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                            }
                                            Text(script.pattern).font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary).lineLimit(2)
                                            Text("代码 \(script.code.utf8.count) B\(script.binaryBody ? " · 二进制" : "")\(script.requiresBody ? " · 需 body" : "")")
                                                .font(.caption2).foregroundStyle(.tertiary)
                                        }
                                    }
                                    .navigationTitle("脚本")
                                } label: {
                                    Label("脚本", systemImage: "curlybraces")
                                    Spacer()
                                    Text("\(module.scripts.count)").foregroundStyle(.secondary)
                                }
                            }
                            if !module.rules.isEmpty {
                                NavigationLink {
                                    List(module.rules, id: \.self) { Text($0).font(.caption.monospacedDigit()) }
                                        .navigationTitle("规则")
                                } label: {
                                    Label("规则", systemImage: "list.bullet")
                                    Spacer()
                                    Text("\(module.rules.count)").foregroundStyle(.secondary)
                                }
                            }
                            if !module.urlRewrites.isEmpty || !module.bodyRewrites.isEmpty {
                                NavigationLink {
                                    List {
                                        ForEach(module.urlRewrites, id: \.pattern) { rw in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(rw.pattern).font(.caption.monospacedDigit()).lineLimit(2)
                                                Text(rw.action).font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                        ForEach(module.bodyRewrites, id: \.pattern) { rw in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(rw.pattern).font(.caption.monospacedDigit()).lineLimit(2)
                                                Text(rw.operation).font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .navigationTitle("重写")
                                } label: {
                                    Label("重写", systemImage: "arrow.triangle.swap")
                                    Spacer()
                                    Text("\(module.urlRewrites.count + module.bodyRewrites.count)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if !module.mitmHostnames.isEmpty {
                                NavigationLink {
                                    List(module.mitmHostnames, id: \.self) {
                                        Text($0).font(.subheadline.monospacedDigit())
                                    }
                                    .navigationTitle("MITM 主机名")
                                } label: {
                                    Label("MITM 主机名", systemImage: "lock.open")
                                    Spacer()
                                    Text("\(module.mitmHostnames.count)").foregroundStyle(.secondary)
                                }
                            }
                        }
                        Section {
                            Button { editing = true } label: {
                                Label("编辑全文", systemImage: "pencil")
                            }
                            Button {
                                UIPasteboard.general.string = module.rawText
                                onNotice("模块全文已复制。")
                            } label: {
                                Label("复制全文", systemImage: "doc.on.doc")
                            }
                            Button(role: .destructive) { confirmDelete = true } label: {
                                Label("删除模块", systemImage: "trash")
                            }
                        }
                    }
                } else {
                    Text("模块已删除").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("模块详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $editing) {
                if let module { ModuleEditorView(store: store, existing: module) }
            }
            .confirmationDialog("删除这个模块？", isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.deleteModule(moduleID)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}
