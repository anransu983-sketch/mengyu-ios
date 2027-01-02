import SwiftUI

/// 编辑策略 sheet（0.7.1，借鉴录屏 Surge 策略组编辑）：
/// 名称/类型/成员拖动排序删除添加/同时包含/选项，保存真实写回配置 YAML。
struct ProxyGroupEditSheet: View {
    let originalName: String
    /// 候选成员：全部节点 + 其他策略组 + DIRECT/REJECT。
    let candidates: [String]
    let otherGroups: [String]
    @ObservedObject var store: ConfigStore
    var onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var nodeIcons = NodeIconStore.shared
    @State private var group = ProxyGroupEdit.Group()
    @State private var loaded = false
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var showAddMember = false
    @State private var showIconPicker = false
    @State private var providers: [String] = []
    @State private var useText = ""

    private var iconKey: String { "group:" + originalName }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle).foregroundStyle(.orange)
                        Text(loadError).multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                } else if !loaded {
                    ProgressView()
                } else {
                    form
                }
            }
            .navigationTitle("编辑策略")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!loaded || loadError != nil)
                }
            }
            .onAppear { load() }
            .sheet(isPresented: $showAddMember) { addMemberSheet }
            .sheet(isPresented: $showIconPicker) { iconPickerSheet }
        }
    }

    private var form: some View {
        List {
            Section("策略组") {
                HStack(spacing: 10) {
                    NodeIconView(value: nodeIcons.icon(for: iconKey), size: 20)
                    TextField("组名称", text: $group.name)
                    Button("换图标") { showIconPicker = true }
                        .font(.caption)
                }
                Picker("组类型", selection: $group.type) {
                    ForEach(ProxyGroupEdit.supportedTypes, id: \.value) { t in
                        Text(t.title).tag(t.value)
                    }
                    ForEach(ProxyGroupEdit.unsupportedTypes, id: \.value) { t in
                        Text(t.title).tag(t.value)
                    }
                }
                if !ProxyGroupEdit.isSupportedType(group.type) {
                    Label("该类型内核不支持，保存会被拒绝，请改选可用类型",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            Section {
                ForEach(group.members, id: \.self) { member in
                    HStack(spacing: 8) {
                        Button(role: .destructive) {
                            group.members.removeAll { $0 == member }
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        Text(member).lineLimit(1)
                        Spacer()
                        if otherGroups.contains(member) {
                            Text("策略组").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .onMove { from, to in group.members.move(fromOffsets: from, toOffset: to) }
                Button {
                    showAddMember = true
                } label: {
                    Label("添加策略", systemImage: "plus.circle")
                }
            } header: {
                Text("成员（拖动排序）")
            } footer: {
                Text("成员可为节点、其他策略组、DIRECT 或 REJECT。")
            }

            Section("同时包含") {
                Toggle("包含所有代理", isOn: $group.includeAllProxies)
                if !providers.isEmpty {
                    ForEach(providers, id: \.self) { provider in
                        Toggle("外部代理列表：\(provider)", isOn: Binding(
                            get: { group.use.contains(provider) },
                            set: { on in
                                if on { group.use.append(provider) }
                                else { group.use.removeAll { $0 == provider } }
                            }))
                    }
                }
                HStack {
                    Text("外部代理列表")
                    Spacer()
                    TextField("provider 名，逗号分隔", text: $useText)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                }
                Text("包含另一个策略组：在上方成员里添加该组即可（内核以成员引用实现）。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("选项") {
                Picker("通过另一个代理连接", selection: $group.dialerProxy) {
                    Text("无").tag("")
                    ForEach(candidates.filter { $0 != originalName }, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                Toggle("在选项列表中隐藏", isOn: $group.hidden)
                LabeledContent("类别分类", value: "内核无对应项，不保存")
                    .foregroundStyle(.secondary)
                LabeledContent("维持策略（PCC）", value: "内核无对应项，不保存")
                    .foregroundStyle(.secondary)
                LabeledContent("不显示策略变换通知", value: "内核无对应项，不保存")
                    .foregroundStyle(.secondary)
            }

            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .environment(\.editMode, .constant(.active))
    }

    private var addMemberSheet: some View {
        NavigationStack {
            List {
                ForEach(candidates.filter { !group.members.contains($0) }, id: \.self) { name in
                    Button {
                        group.members.append(name)
                        showAddMember = false
                    } label: {
                        HStack {
                            Text(name).foregroundStyle(.primary).lineLimit(1)
                            Spacer()
                            if otherGroups.contains(name) {
                                Text("策略组").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("添加策略")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAddMember = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var iconPickerSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("符号").font(.headline)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 14) {
                        ForEach(["folder.fill", "bolt.fill", "globe", "paperplane.fill", "shield.fill",
                                 "antenna.radiowaves.left.and.right", "wifi", "server.rack",
                                 "location.fill", "star.fill", "flame.fill", "leaf.fill"], id: \.self) { symbol in
                            Button {
                                nodeIcons.setIcon("sf:" + symbol, for: iconKey)
                                showIconPicker = false
                            } label: {
                                Image(systemName: symbol).font(.title2)
                                    .frame(width: 44, height: 44)
                                    .background(Color.accentColor.opacity(0.1),
                                                in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(PressBounceStyle())
                        }
                    }
                    Text("表情").font(.headline)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 14) {
                        ForEach(["🚀", "🌏", "⚡", "🛡️", "📡", "🔥", "⭐", "🍀", "🐳", "🦊", "🌸", "🎮"],
                                id: \.self) { emoji in
                            Button {
                                nodeIcons.setIcon("emoji:" + emoji, for: iconKey)
                                showIconPicker = false
                            } label: {
                                Text(emoji).font(.title2)
                                    .frame(width: 44, height: 44)
                                    .background(Color.accentColor.opacity(0.1),
                                                in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(PressBounceStyle())
                        }
                    }
                    Button(role: .destructive) {
                        nodeIcons.setIcon(nil, for: iconKey)
                        showIconPicker = false
                    } label: {
                        Label("恢复默认图标", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(nodeIcons.icon(for: iconKey) == nil)
                }
                .padding(16)
            }
            .navigationTitle("组图标")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showIconPicker = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func load() {
        guard !loaded else { return }
        guard let yaml = ConfigStore.currentYAML() else {
            loadError = "没有当前配置，无法编辑策略组"
            return
        }
        guard let parsed = ProxyGroupEdit.parse(yaml: yaml, groupName: originalName) else {
            loadError = ProxyGroupEdit.EditError.groupNotFound(originalName).errorDescription
            return
        }
        group = parsed
        providers = ProxyGroupEdit.providerNames(yaml: yaml)
        useText = parsed.use.filter { !providers.contains($0) }.joined(separator: ",")
        loaded = true
    }

    private func save() {
        saveError = nil
        guard let yaml = ConfigStore.currentYAML() else {
            saveError = "没有当前配置，无法保存"
            return
        }
        var edited = group
        let extraUse = useText.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        edited.use = Array(NSOrderedSet(array: edited.use + extraUse)) as? [String] ?? edited.use
        do {
            let updated = try ProxyGroupEdit.applying(edited, originalName: originalName, to: yaml)
            // 完整校验管道（normalize + inspect），不过不落盘
            _ = try ConfigYAMLTools.validateYAML(updated)
            store.refresh()
            guard let active = store.activeProfile else {
                saveError = "没有配置档案，无法写回（当前为旧镜像配置）"
                return
            }
            let ok = store.saveEditedProfile(id: active.id, name: active.name,
                                             yamlText: updated, sourceURL: active.sourceURL)
            if ok {
                AppLog.log("[代理] 策略组「\(originalName)」编辑已保存，重连生效")
                onSaved()
                dismiss()
            } else {
                saveError = store.message ?? "保存失败"
            }
        } catch {
            saveError = error.localizedDescription
        }
    }
}

/// 组卡样式（0.7.1 自定义）：背景/卡片延迟全局生效，视图模式/布局落盘立即生效。
@MainActor
final class GroupCardStyle: ObservableObject {
    static let shared = GroupCardStyle()
    enum Background: String, CaseIterable { case none, gradient, solid
        var title: String { switch self {
            case .none: return "无"; case .gradient: return "主题渐变"; case .solid: return "纯色" } } }
    enum DelayDisplay: String, CaseIterable { case dotAndDelay, dotOnly, delayOnly, hidden
        var title: String { switch self {
            case .dotAndDelay: return "圆点和延迟"; case .dotOnly: return "仅圆点"
            case .delayOnly: return "仅延迟"; case .hidden: return "隐藏" } } }
    enum ViewMode: String, CaseIterable { case card, list
        var title: String { self == .card ? "卡片视图" : "列表视图" } }
    enum Layout: String, CaseIterable { case full, compact
        var title: String { self == .full ? "完整" : "紧凑" } }
    enum IconSize: String, CaseIterable { case xs, s, m, l, xl
        var title: String { switch self {
            case .xs: return "超小"; case .s: return "小"; case .m: return "中"
            case .l: return "大"; case .xl: return "超大" } }
        var scale: CGFloat { switch self {
            case .xs: return 0.6; case .s: return 0.8; case .m: return 1
            case .l: return 1.3; case .xl: return 1.7 } } }

    @Published var background: Background { didSet { save() } }
    @Published var delayDisplay: DelayDisplay { didSet { save() } }
    @Published var viewMode: ViewMode { didSet { save() } }
    @Published var layout: Layout { didSet { save() } }
    @Published var iconSize: IconSize { didSet { save() } }
    @Published var sortByDelay: Bool { didSet { save() } }
    @Published var showHidden: Bool { didSet { save() } }

    private init() {
        let d = UserDefaults.standard
        background = Background(rawValue: d.string(forKey: "mengyu.groupCard.bg") ?? "") ?? .gradient
        delayDisplay = DelayDisplay(rawValue: d.string(forKey: "mengyu.groupCard.delay") ?? "") ?? .dotAndDelay
        viewMode = ViewMode(rawValue: d.string(forKey: "mengyu.groupCard.view") ?? "") ?? .card
        layout = Layout(rawValue: d.string(forKey: "mengyu.groupCard.layout") ?? "") ?? .full
        iconSize = IconSize(rawValue: d.string(forKey: "mengyu.groupCard.iconSize") ?? "") ?? .m
        sortByDelay = d.bool(forKey: "mengyu.groupCard.sortByDelay")
        showHidden = d.bool(forKey: "mengyu.groupCard.showHidden")
    }
    private func save() {
        let d = UserDefaults.standard
        d.set(background.rawValue, forKey: "mengyu.groupCard.bg")
        d.set(delayDisplay.rawValue, forKey: "mengyu.groupCard.delay")
        d.set(viewMode.rawValue, forKey: "mengyu.groupCard.view")
        d.set(layout.rawValue, forKey: "mengyu.groupCard.layout")
        d.set(iconSize.rawValue, forKey: "mengyu.groupCard.iconSize")
        d.set(sortByDelay, forKey: "mengyu.groupCard.sortByDelay")
        d.set(showHidden, forKey: "mengyu.groupCard.showHidden")
    }
}

/// 组卡外观渲染（预览与真实卡共用，保证所见即所得）。
struct GroupCardFace: View {
    let name: String
    let subtitle: String
    let typeTitle: String
    let delay: Int?
    let iconValue: String?
    @ObservedObject var style: GroupCardStyle = .shared
    var expanded: Bool = false

    private var compact: Bool { style.layout == .compact }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 6) {
            HStack(alignment: .top, spacing: 6) {
                // 大图标在上：水果 emoji / 符号，无自定义用文件夹
                if let iconValue, iconValue.hasPrefix("emoji:") {
                    Text(String(iconValue.dropFirst(6)))
                        .font(.system(size: (compact ? 20 : 30) * style.iconSize.scale))
                } else if let iconValue, iconValue.hasPrefix("sf:") {
                    Image(systemName: String(iconValue.dropFirst(3)))
                        .font(.system(size: (compact ? 18 : 26) * style.iconSize.scale))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Image(systemName: "folder.fill")
                        .font(.system(size: (compact ? 18 : 26) * style.iconSize.scale))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 2)
                if style.delayDisplay == .dotAndDelay || style.delayDisplay == .dotOnly {
                    Circle()
                        .fill(delay.map { DelayTier.color($0) } ?? Color.secondary.opacity(0.4))
                        .frame(width: 8, height: 8)
                        .padding(.top, 4)
                }
            }
            Text(name).font(compact ? .subheadline.weight(.semibold) : .headline)
                .foregroundStyle(.primary).lineLimit(1)
            Text(subtitle.isEmpty ? typeTitle : subtitle)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 6) {
                if !typeTitle.isEmpty {
                    Text(typeTitle)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                if style.delayDisplay == .dotAndDelay || style.delayDisplay == .delayOnly,
                   let delay {
                    Text("\(delay) ms")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DelayTier.color(delay))
                }
                Spacer()
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(compact ? 8 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { cardBackground.clipShape(RoundedRectangle(cornerRadius: 12)) }
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(expanded ? Color.accentColor : Color.secondary.opacity(0.18),
                        lineWidth: expanded ? 1.5 : 0.8))
    }

    @ViewBuilder
    private var cardBackground: some View {
        switch style.background {
        case .none:
            Color(.secondarySystemGroupedBackground)
        case .solid:
            Color.accentColor.opacity(0.16)
        case .gradient:
            LinearGradient(colors: [Color.accentColor.opacity(0.28),
                                    Color.accentColor.opacity(0.06)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// 自定义 sheet：卡片实时预览 + 背景 + 水果图标 + 全局卡片延迟。
struct GroupCustomizeSheet: View {
    let groupName: String
    let subtitle: String
    let typeTitle: String
    let delay: Int?
    @ObservedObject private var style: GroupCardStyle = .shared
    @ObservedObject private var nodeIcons = NodeIconStore.shared
    @Environment(\.dismiss) private var dismiss

    private var iconKey: String { "group:" + groupName }
    static let fruits = ["🌰", "🍅", "🍉", "🍑", "🍊", "🥭", "🫐", "🍐",
                         "🍎", "🍇", "🍓", "🍒", "🍍", "🥝", "🍋", "🍌",
                         "🥑", "🍆", "🌽", "🥕", "🍄", "🌶️", "🫒", "🥥"]

    var body: some View {
        NavigationStack {
            List {
                Section("预览") {
                    GroupCardFace(name: groupName, subtitle: subtitle, typeTitle: typeTitle,
                                  delay: delay, iconValue: nodeIcons.icon(for: iconKey))
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                Section("背景") {
                    Picker("背景", selection: $style.background) {
                        ForEach(GroupCardStyle.Background.allCases, id: \.self) { bg in
                            Text(bg.title).tag(bg)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section("图标") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                        ForEach(Self.fruits, id: \.self) { fruit in
                            Button {
                                nodeIcons.setIcon("emoji:" + fruit, for: iconKey)
                            } label: {
                                Text(fruit).font(.title2)
                                    .frame(width: 44, height: 44)
                                    .background(
                                        nodeIcons.icon(for: iconKey) == "emoji:" + fruit
                                            ? Color.accentColor.opacity(0.25)
                                            : Color.accentColor.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(PressBounceStyle())
                        }
                    }
                    .padding(.vertical, 4)
                    Button(role: .destructive) {
                        nodeIcons.setIcon(nil, for: iconKey)
                    } label: {
                        Label("恢复默认图标", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(nodeIcons.icon(for: iconKey) == nil)
                }
                Section("图标大小") {
                    Picker("图标大小", selection: $style.iconSize) {
                        ForEach(GroupCardStyle.IconSize.allCases, id: \.self) { size in
                            Text(size.title).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Picker("卡片延迟", selection: $style.delayDisplay) {
                        ForEach(GroupCardStyle.DelayDisplay.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } footer: {
                    Text("对所有策略组卡片生效。")
                }
            }
            .navigationTitle("自定义")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
