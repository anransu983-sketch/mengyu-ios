import SwiftUI
import UIKit

/// 专为编辑 Clash YAML 设计的等宽文本视图：关闭 iOS 智能引号、智能破折号与自动纠错，
/// 避免系统把单双引号或 `--` 替换成弯引号/长破折号导致 YAML 语法破坏。
struct YAMLTextEditor: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        view.backgroundColor = .secondarySystemGroupedBackground
        view.textColor = .label
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardDismissMode = .interactive
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 16, right: 8)
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text ?? ""
        }
    }
}

/// 配置页：多份配置保存与切换、导入配置、新建配置、修改编辑配置、更新订阅与导出/删除。
struct ProfilesView: View {
    @ObservedObject var store: ConfigStore
    @Binding var showingImport: Bool
    @ObservedObject var tunnel: TunnelManager
    @ObservedObject var hub: AppToolHub
    @ObservedObject var aiStore: AIProviderStore
    @State private var segment = 0  // 0 通用 1 捕获 2 修改

    @State private var editingTarget: EditorTarget?
    @State private var pendingDelete: ConfigProfile?
    @State private var copiedToast: String?
    @State private var searchText = ""

    enum EditorTarget: Identifiable {
        case create
        case edit(ConfigProfile)

        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let profile): return "edit-\(profile.id)"
            }
        }
    }


    private var filteredProfiles: [ConfigProfile] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.profiles }
        return store.profiles.filter {
            $0.name.lowercased().contains(q)
                || ($0.sourceHost?.lowercased().contains(q) ?? false)
        }
    }

    private func countChip(_ text: String, tint: Color = .secondary) -> some View {
        Text(text)
            .font(.caption2.weight(.medium).monospacedDigit())
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .foregroundStyle(tint)
            .fixedSize()
    }

    /// 子页入口行：玻璃图标 + 标题 + 副信息，融合借鉴不硬搬。
    private func entryRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            LiquidGlassIcon(systemName: icon, size: 38, active: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 2)
        }
        .padding(.vertical, 2)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("配置段", selection: $segment) {
                        Text("通用").tag(0); Text("捕获").tag(1); Text("修改").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                }
                if segment == 1 {
                    Section("捕获") {
                        NavigationLink {
                            ModulesView()
                        } label: {
                            entryRow(icon: "puzzlepiece.extension.fill", title: "MitM 与模块改包",
                                     subtitle: "模块开关、证书与改包状态")
                        }
                        NavigationLink {
                            RecentRequestsView()
                        } label: {
                            entryRow(icon: "list.bullet.rectangle.portrait.fill", title: "HTTP 捕获会话",
                                     subtitle: "最近请求、过滤与连接详情")
                        }
                        NavigationLink {
                            LogView(tunnel: tunnel)
                        } label: {
                            entryRow(icon: "doc.text.fill", title: "捕获与隧道日志",
                                     subtitle: "运行日志与抓包样本")
                        }
                        Text("数据包 pcap 捕获无数据源，未提供入口。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if segment == 2 {
                    Section("修改") {
                        NavigationLink {
                            ModulesView()
                        } label: {
                            entryRow(icon: "wand.and.stars", title: "HTTP 重写 / 脚本 / 模块",
                                     subtitle: "改包模块与脚本")
                        }
                        NavigationLink {
                            TempRulesView()
                        } label: {
                            entryRow(icon: "list.bullet.rectangle.fill", title: "临时规则",
                                     subtitle: "重连注入的优先规则")
                        }
                        NavigationLink {
                            RulesView(tunnel: tunnel)
                        } label: {
                            entryRow(icon: "arrow.triangle.branch", title: "分流规则与命中",
                                     subtitle: "规则列表与命中统计")
                        }
                    }
                }
                if segment == 0 {
                Section {
                    HStack(spacing: 12) {
                        LiquidGlassIcon(systemName: "doc.on.doc.fill", size: 40, active: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已保存配置").font(.caption).foregroundStyle(.secondary)
                            NumberFlowText(value: store.profiles.count, font: .title3.weight(.semibold))
                        }
                        Spacer()
                        if let active = store.profiles.first(where: { $0.id == store.activeProfileID }) {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("当前").font(.caption).foregroundStyle(.secondary)
                                Text(active.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Section("通用") {
                    NavigationLink {
                        DNSToolView(tunnel: tunnel)
                    } label: {
                        entryRow(icon: "magnifyingglass.circle.fill", title: "DNS 服务器与查询追踪",
                                 subtitle: "上游与解析路径")
                    }
                    NavigationLink {
                        DNSCacheView(tunnel: tunnel)
                    } label: {
                        entryRow(icon: "tray.full.fill", title: "DNS 缓存",
                                 subtitle: "已缓存域名与剩余 TTL")
                    }
                    LabeledContent("出站模式", value: "在首页网络卡或代理页切换")
                        .font(.subheadline)
                }
                if let message = store.message {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: store.messageIsError
                                  ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(store.messageIsError ? .red : .green)
                                .padding(.top, 2)
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(store.messageIsError ? .red : .primary)
                            Spacer(minLength: 4)
                            Button {
                                store.message = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(PressBounceStyle())
                        }
                    }
                }

                if let copiedToast {
                    Section {
                        Label(copiedToast, systemImage: "doc.on.doc.fill")
                            .font(.footnote)
                            .foregroundStyle(.blue)
                    }
                }

                Section {
                    Button {
                        showingImport = true
                    } label: {
                        entryRow(icon: "square.and.arrow.down.fill", title: "导入配置",
                                 subtitle: "订阅 URL / 文件 / 粘贴")
                    }
                    Button {
                        editingTarget = .create
                    } label: {
                        entryRow(icon: "doc.badge.plus.fill", title: "新建配置",
                                 subtitle: "手动编写 YAML 并保存")
                    }
                }

                Section("已保存的配置（\(filteredProfiles.count)）") {
                    if store.profiles.isEmpty {
                        MengyuEmptyState(title: "还没有已保存的配置", systemImage: "doc.on.doc",
                                         description: "点上方「导入配置」或「新建配置」，每份配置独立保存，可随时切换和编辑。")
                    } else if filteredProfiles.isEmpty {
                        MengyuEmptyState(title: "没有匹配的配置", systemImage: "magnifyingglass",
                                         description: "换个关键词，或清空搜索看全部配置。")
                    } else {
                        ForEach(filteredProfiles) { profile in
                            profileRow(profile).mengyuEntrance()
                        }
                    }
                }
                }
            }
            .mengyuAnimated(store.profiles.count)
            .searchable(text: $searchText, prompt: "搜索配置或订阅域名")
            .navigationTitle("配置")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            showingImport = true
                        } label: {
                            Label("导入配置", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            editingTarget = .create
                        } label: {
                            Label("新建配置", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .fullScreenCover(item: $editingTarget) { target in
                switch target {
                case .create:
                    ProfileEditorView(store: store, profile: nil)
                case .edit(let profile):
                    ProfileEditorView(store: store, profile: profile)
                }
            }
            .alert(
                "删除配置？",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                presenting: pendingDelete
            ) { profile in
                Button("删除", role: .destructive) {
                    store.deleteProfile(profile)
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) {
                    pendingDelete = nil
                }
            } message: { profile in
                Text("将从本机沙盒永久删除「\(profile.name)」，操作不可撤销。")
            }
        }
    }

    @ViewBuilder
    private func profileRow(_ profile: ConfigProfile) -> some View {
        let isActive = (profile.id == store.activeProfileID)
        let isUpdating = (store.updatingProfileID == profile.id)
        let yaml = store.yamlText(for: profile)

        HStack(spacing: 12) {
            Button {
                if !isActive {
                    store.selectProfile(profile)
                }
            } label: {
                HStack(spacing: 12) {
                    LiquidGlassIcon(systemName: isActive ? "checkmark.seal.fill" : "doc.text.fill",
                                    size: 42, active: isActive)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(profile.name)
                                .font(.body.weight(isActive ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if isActive { countChip("当前", tint: .accentColor) }
                        }
                        HStack(spacing: 5) {
                            countChip("\(profile.nodeCount) 节点")
                            if profile.groupCount > 0 {
                                countChip("\(profile.groupCount) 策略组")
                            }
                            countChip(Self.formatBytes(profile.byteCount))
                            if profile.sourceHost != nil {
                                countChip("订阅", tint: .accentColor)
                            }
                        }
                        Text(metaLine(for: profile))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressBounceStyle())

            if isUpdating {
                ProgressView()
            } else {
                Button {
                    editingTarget = .edit(profile)
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(PressBounceStyle())
                .accessibilityLabel("编辑配置")
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDelete = profile
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                editingTarget = .edit(profile)
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            .tint(.blue)
        }
        .contextMenu {
            if !isActive {
                Button {
                    store.selectProfile(profile)
                } label: {
                    Label("设为当前配置", systemImage: "checkmark.circle")
                }
            }
            Button {
                editingTarget = .edit(profile)
            } label: {
                Label("修改编辑", systemImage: "pencil")
            }
            if profile.sourceURL != nil {
                Button {
                    Task { await store.refreshSubscription(profile: profile) }
                } label: {
                    Label("更新订阅", systemImage: "arrow.clockwise")
                }
            }
            Button {
                UIPasteboard.general.string = yaml
                copiedToast = "已复制「\(profile.name)」YAML 全文（\(yaml.utf8.count) 字节）"
            } label: {
                Label("复制 YAML", systemImage: "doc.on.doc")
            }
            if !yaml.isEmpty {
                ShareLink(item: yaml, subject: Text(profile.name)) {
                    Label("导出 / 分享", systemImage: "square.and.arrow.up")
                }
            }
            Divider()
            Button(role: .destructive) {
                pendingDelete = profile
            } label: {
                Label("删除配置", systemImage: "trash")
            }
        }
    }

    private func metaLine(for profile: ConfigProfile) -> String {
        var parts: [String] = []
        if let host = profile.sourceHost {
            parts.append(host)
        }
        parts.append("更新于 " + Self.timeFormatter.string(from: profile.updatedAt))
        return parts.joined(separator: " · ")
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.2f MB", kb / 1024.0)
    }
}

/// 配置新建 / 编辑页：支持修改名称、订阅地址与完整 YAML 正文，实时展示预检结果。
struct ProfileEditorView: View {
    @ObservedObject var store: ConfigStore
    let profile: ConfigProfile?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var sourceURL: String = ""
    @State private var draftYAML: String = ""
    @State private var showingErrorAlert = false

    private var isCreating: Bool { profile == nil }

    private var liveReport: ConfigInspect.Report {
        ConfigInspect.inspect(draftYAML)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Form {
                    Section {
                        HStack(spacing: 12) {
                            LiquidGlassIcon(systemName: isCreating ? "doc.badge.plus.fill" : "pencil.circle.fill",
                                            size: 44, active: true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(name.isEmpty ? (isCreating ? "新建配置" : "编辑配置") : name)
                                    .font(.headline).lineLimit(2)
                                Text(liveReport.summary)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 2)
                            if liveReport.connectBlocker == nil {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    Section("基本信息") {
                        TextField("配置名称（必填）", text: $name)
                        TextField("订阅 URL（可选，用于后续一键更新）", text: $sourceURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("实时预检")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(liveReport.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let blocker = liveReport.connectBlocker {
                                Label(blocker, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else {
                                Label("格式正常，可用于连接", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }

                    Section {
                        YAMLTextEditor(text: $draftYAML)
                            .frame(minHeight: 340)
                            .listRowInsets(EdgeInsets())
                    } header: {
                        HStack {
                            Text("Clash YAML 内容")
                            Spacer()
                            if isCreating {
                                Button("填入模板") {
                                    draftYAML = ConfigStore.starterYAMLTemplate
                                    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        name = "自定义配置"
                                    }
                                }
                                .font(.caption)
                            }
                            Button("复制全文") {
                                UIPasteboard.general.string = draftYAML
                            }
                            .font(.caption)
                            .disabled(draftYAML.isEmpty)
                        }
                    } footer: {
                        Text("已禁用智能引号与自动纠错，避免破坏 YAML 缩进和引号；修改当前激活配置后，需重连 VPN 生效。")
                    }
                }
            }
            .navigationTitle(isCreating ? "新建配置" : "编辑配置")
            .mengyuEntrance()
            .mengyuTint()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save()
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || draftYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
            .onAppear {
                if let profile {
                    name = profile.name
                    sourceURL = profile.sourceURL ?? ""
                    draftYAML = store.yamlText(for: profile)
                } else if draftYAML.isEmpty {
                    draftYAML = ConfigStore.starterYAMLTemplate
                }
            }
            .alert("保存失败", isPresented: $showingErrorAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text(store.message ?? "请检查配置格式")
            }
        }
    }

    private func save() {
        let ok: Bool
        if let profile {
            ok = store.saveEditedProfile(
                id: profile.id,
                name: name,
                yamlText: draftYAML,
                sourceURL: sourceURL
            )
        } else {
            ok = store.createProfile(
                name: name,
                rawText: draftYAML,
                sourceURL: sourceURL
            )
        }
        if ok {
            dismiss()
        } else {
            showingErrorAlert = true
        }
    }
}
