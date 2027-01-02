import NetworkExtension
import SwiftUI
import UIKit

/// 「代理」页：展示真实运行的 mihomo 策略组、节点列表、模式切换、手动选节点与单节点/整组延迟测速。
struct ProxiesView: View {
    @ObservedObject var tunnel: TunnelManager
    @ObservedObject var store: ConfigStore
    var onGoHome: () -> Void

    @State private var mode: ProxyMode = .rule
    @State private var snapshot = ProxiesSnapshot(groups: [], nodesByName: [:])
    @State private var expandedGroups: Set<String> = []
    @State private var hasInitializedExpansion = false
    @State private var searchText = ""
    @State private var loading = false
    @State private var testingGroups: Set<String> = []
    @State private var testingNodes: Set<String> = []
    @State private var liveDelays: [String: Int] = [:]
    @State private var failedDelayNodes: Set<String> = []
    @State private var errorMessage: String?
    @ObservedObject private var latencyHistory = LatencyHistoryStore.shared
    @ObservedObject private var nodeIcons = NodeIconStore.shared
    @State private var detailSelection: NodeDetailSelection?
    @State private var testingAll = false
    @State private var testAllMessage: String?
    @State private var recentlyTested: Set<String> = []
    @State private var editingGroup: String?
    @State private var customizingGroup: String?
    @ObservedObject private var cardStyle = GroupCardStyle.shared
    @State private var hiddenGroups: Set<String> = []
    @State private var recursiveTesting = false
    @State private var savedMessage: String?

    private var filteredGroups: [ProxyGroupInfo] {
        let base = snapshot.groups.filter { group in
            if !cardStyle.showHidden && hiddenGroups.contains(group.name) {
                return false
            }
            if mode == .global {
                return true
            }
            return group.name != "GLOBAL"
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { group in
            group.name.lowercased().contains(q)
                || group.now.lowercased().contains(q)
                || group.all.contains { $0.lowercased().contains(q) }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if tunnel.status != .connected {
                    disconnectedPlaceholder
                } else {
                    connectedContent
                }
            }
            .navigationTitle("代理")
            .toolbar {
                if tunnel.status == .connected {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await runAllGroupsDelayTest() }
                        } label: {
                            if testingAll {
                                ProgressView()
                            } else {
                                Label("测全部", systemImage: "bolt.fill")
                            }
                        }
                        .disabled(testingAll || loading)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        proxyMenu
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await refreshAll() }
                        } label: {
                            if loading {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(loading)
                    }
                }
            }
            .task(id: tunnel.status) {
                if tunnel.status == .connected {
                    await refreshAll()
                } else {
                    snapshot = ProxiesSnapshot(groups: [], nodesByName: [:])
                    errorMessage = nil
                }
            }
        }
    }

    private var proxyMenu: some View {
                        Menu {
                            Menu {
                                Picker("布局", selection: $cardStyle.viewMode) {
                                    Label("网格", systemImage: "square.grid.2x2")
                                        .tag(GroupCardStyle.ViewMode.card)
                                    Label("列表", systemImage: "list.bullet")
                                        .tag(GroupCardStyle.ViewMode.list)
                                }
                                Picker("卡片布局", selection: $cardStyle.layout) {
                                    ForEach(GroupCardStyle.Layout.allCases, id: \.self) { layout in
                                        Text(layout.title).tag(layout)
                                    }
                                }
                            } label: {
                                Label("布局", systemImage: "square.grid.2x2")
                            }
                            Menu {
                                Picker("图标大小", selection: $cardStyle.iconSize) {
                                    ForEach(GroupCardStyle.IconSize.allCases, id: \.self) { size in
                                        Text(size.title).tag(size)
                                    }
                                }
                            } label: {
                                Label("图标大小", systemImage: "textformat.size")
                            }
                            Divider()
                            Button {
                                withAnimation {
                                    expandedGroups = Set(filteredGroups.map(\.name))
                                }
                            } label: {
                                Label("展开全部策略组", systemImage: "chevron.down.circle")
                            }
                            Button {
                                withAnimation { expandedGroups = [] }
                            } label: {
                                Label("折叠全部策略组", systemImage: "chevron.up.circle")
                            }
                            Divider()
                            Toggle(isOn: $cardStyle.sortByDelay) {
                                Label("按延迟排序", systemImage: "arrow.up.arrow.down")
                            }
                            Button {
                                Task { await runRecursiveDelayTest() }
                            } label: {
                                Label(recursiveTesting ? "递归测速中…" : "递归延迟测试",
                                      systemImage: "arrow.triangle.branch")
                            }
                            .disabled(recursiveTesting)
                            Toggle(isOn: $cardStyle.showHidden) {
                                Label("显示隐藏项", systemImage: "eye")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }

    }

    @ViewBuilder
    private var groupsArea: some View {
                // 策略组卡片双列（借鉴录屏）：组图标+组名+当前节点+延迟点，点卡展开
                Section {
                    Group {
                    if cardStyle.viewMode == .list {
                        VStack(spacing: 8) {
                            ForEach(filteredGroups) { group in
                                groupCard(group)
                            }
                        }
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                            spacing: 10
                        ) {
                            ForEach(filteredGroups) { group in
                                groupCard(group)
                            }
                        }
                    }
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                if let savedMessage {
                    Section {
                        Label(savedMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote).foregroundStyle(.green)
                    }
                }
                ForEach(filteredGroups.filter {
                    expandedGroups.contains($0.name)
                        || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
                }) { group in
                    groupSection(group).mengyuEntrance()
                }
    }

    private var disconnectedPlaceholder: some View {
        VStack(spacing: 4) {
            MengyuEmptyState(title: "隧道未连接", systemImage: "bolt.slash",
                             description: "连接 VPN 后即可查看内核实时策略组、切换节点并测速。")
            Button("去首页连接") { onGoHome() }
                .buttonStyle(.borderedProminent)
                .mengyuEntrance(delay: 0.08)
        }
    }

    private var connectedContent: some View {
        List {
            Section("出站模式") {
                Picker("模式", selection: Binding(
                    get: { mode },
                    set: { newMode in
                        guard newMode != mode else { return }
                        Task { await updateMode(newMode) }
                    }
                )) {
                    ForEach(ProxyMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
            }

            if testingAll {
                Section {
                    HStack(spacing: 8) {
                        PulseDot(color: .accentColor)
                        Text("正在测试节点").font(.subheadline.weight(.medium))
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if filteredGroups.isEmpty {
                Section {
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在从内核读取策略组…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(searchText.isEmpty ? "当前配置没有可展示的策略组" : "没有匹配的策略组或节点")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                groupsArea
            }
        }
        .searchable(text: $searchText, prompt: "搜索策略组或节点")
        .refreshable {
            await refreshAll()
        }
        .overlay(alignment: .bottom) {
            if testingAll || testAllMessage != nil {
                HStack(spacing: 8) {
                    if testingAll { PulseDot(color: .accentColor) }
                    Text(testingAll ? "正在测试所有节点组…" : (testAllMessage ?? ""))
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 0.8))
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: testingAll)
        .animation(.easeInOut(duration: 0.25), value: testAllMessage)
        .sheet(item: Binding(
            get: { editingGroup.map { EditingGroupRef(name: $0) } },
            set: { editingGroup = $0?.name }
        )) { ref in
            ProxyGroupEditSheet(
                originalName: ref.name,
                candidates: Array(Set(snapshot.nodesByName.keys))
                    .sorted() + snapshot.groups.map(\.name).filter { $0 != ref.name }
                    + ["DIRECT", "REJECT"],
                otherGroups: snapshot.groups.map(\.name).filter { $0 != ref.name },
                store: store
            ) {
                savedMessage = "策略组已保存，断开重连后生效"
                Task { await refreshAll() }
            }
            .presentationDetents([.large])
        }
        .sheet(item: Binding(
            get: { customizingGroup.map { EditingGroupRef(name: $0) } },
            set: { customizingGroup = $0?.name }
        )) { ref in
            let group = snapshot.groups.first { $0.name == ref.name }
            GroupCustomizeSheet(
                groupName: ref.name,
                subtitle: group.map { groupSubtitle($0) } ?? "",
                typeTitle: "",
                delay: group.flatMap { delayForNode($0.now) })
            .presentationDetents([.large])
        }
        .sheet(item: $detailSelection) { selection in
            NodeDetailSheet(
                groupName: selection.groupName,
                nodeName: selection.nodeName,
                protocolName: Self.resolvedProtocolName(
                    nodeName: selection.nodeName,
                    fallback: snapshot.nodesByName[selection.nodeName]?.type ?? "节点",
                    activeYAML: store.activeProfile.map { store.yamlText(for: $0) }
                ),
                isSelected: snapshot.groups.first(where: { $0.name == selection.groupName })?.now == selection.nodeName,
                isSelectable: snapshot.groups.first(where: { $0.name == selection.groupName })?.isSelectable ?? false,
                delay: delayForNode(selection.nodeName),
                isTesting: testingNodes.contains(selection.nodeName) || testingGroups.contains(selection.groupName),
                onSelect: { Task { await selectNode(group: selection.groupName, node: selection.nodeName) } },
                onTest: { Task { await runSingleNodeDelayTest(selection.nodeName) } }
            )
            .presentationDetents([.medium, .large])
        }
    }

    /// 策略组卡（双列/列表）：大图标在上+组名+当前节点副标题；点卡展开，长按两项菜单。
    @ViewBuilder
    private func groupCard(_ group: ProxyGroupInfo) -> some View {
        let isExpanded = expandedGroups.contains(group.name)
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if isExpanded { expandedGroups.remove(group.name) }
                else { expandedGroups.insert(group.name) }
            }
        } label: {
            GroupCardFace(
                name: group.name,
                subtitle: groupSubtitle(group),
                typeTitle: "",
                delay: delayForNode(group.now),
                iconValue: nodeIcons.icon(for: "group:" + group.name),
                expanded: isExpanded)
        }
        .buttonStyle(PressBounceStyle())
        .contextMenu {
            Button {
                editingGroup = group.name
            } label: {
                Label("编辑策略组…", systemImage: "pencil")
            }
            Button {
                customizingGroup = group.name
            } label: {
                Label("自定义…", systemImage: "paintpalette")
            }
        }
    }

    @ViewBuilder
    private func groupSection(_ group: ProxyGroupInfo) -> some View {
        let isExpanded = expandedGroups.contains(group.name) || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
        let isTesting = testingGroups.contains(group.name)
        let members = visibleMembers(for: group)

        Section {
            // 策略组标题行
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if expandedGroups.contains(group.name) {
                            expandedGroups.remove(group.name)
                        } else {
                            expandedGroups.insert(group.name)
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(group.name)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(group.typeDisplayName)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                            HStack(spacing: 6) {
                                Text(group.now.isEmpty ? "未选择" : "当前：\(group.now)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let currentDelay = delayForNode(group.now) {
                                    Text("\(currentDelay) ms")
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(Self.delayColor(currentDelay))
                                    LatencyTrendArrow(trend: latencyHistory.trend(for: group.now))
                                    LatencySparkline(points: latencyHistory.points(for: group.now),
                                                     height: 14, showPlaceholder: false)
                                        .frame(width: 52)
                                }
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressBounceStyle())

                Spacer()

                Button {
                    editingGroup = group.name
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    Task { await runGroupDelayTest(group.name) }
                } label: {
                    if isTesting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("测速", systemImage: "bolt.horizontal")
                            .font(.caption.weight(.medium))
                            .labelStyle(.titleAndIcon)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTesting)
            }
            .padding(.vertical, 2)

            if isExpanded {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(members, id: \.self) { memberName in
                        nodeCard(group: group, nodeName: memberName)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private func nodeCard(group: ProxyGroupInfo, nodeName: String) -> some View {
        let isSelected = group.now == nodeName
        let node = snapshot.nodesByName[nodeName]
        let delay = delayForNode(nodeName)
        let isTimedOut = failedDelayNodes.contains(nodeName) && delay == nil
        let isTestingNode = testingNodes.contains(nodeName) || testingGroups.contains(group.name)

        Button {
            detailSelection = NodeDetailSelection(groupName: group.name, nodeName: nodeName)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        NodeIconView(value: nodeIcons.icon(for: nodeName))
                        Text(nodeName)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Text(node?.type ?? "节点")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(isSelected ? Color.white.opacity(0.25)
                                               : Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                        .lineLimit(1)
                    if isTestingNode {
                        Text("测速中…").font(.caption2).foregroundStyle(.secondary)
                    } else if recentlyTested.contains(nodeName) {
                        Text("已测速")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 4) {
                    if isTestingNode {
                        PulseDot(color: .accentColor)
                    } else if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(Color.white)
                    }
                    if let delay {
                        Text("\(delay) ms")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Self.delayColor(delay).opacity(0.15), in: Capsule())
                            .foregroundStyle(Self.delayColor(delay))
                    } else if isTimedOut || node?.alive == false {
                        Text("失败").font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.red.opacity(0.14), in: Capsule())
                            .foregroundStyle(.red)
                    } else {
                        Text("—").font(.caption2).foregroundStyle(.tertiary)
                    }
                    LatencySparkline(points: latencyHistory.points(for: nodeName),
                                     height: 22, showPlaceholder: false)
                        .frame(width: 58)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isSelected ? 1.5 : 0.8)
            )
        }
        .buttonStyle(PressBounceStyle())
        .contextMenu {
            Button {
                editingGroup = group.name
            } label: {
                Label("编辑策略", systemImage: "pencil")
            }
            Button {
                detailSelection = NodeDetailSelection(groupName: group.name, nodeName: nodeName)
            } label: {
                Label("节点详情", systemImage: "info.circle")
            }
            if group.isSelectable {
                Button {
                    Task { await selectNode(group: group.name, node: nodeName) }
                } label: {
                    Label("切换到此节点", systemImage: "checkmark.circle")
                }
            }
            Button {
                Task { await runSingleNodeDelayTest(nodeName) }
            } label: {
                Label("测此节点延迟", systemImage: "bolt.horizontal")
            }
        }
    }

    private func visibleMembers(for group: ProxyGroupInfo) -> [String] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var members: [String]
        if q.isEmpty || group.name.lowercased().contains(q) {
            members = group.all
        } else {
            members = group.all.filter { $0.lowercased().contains(q) }
        }
        if cardStyle.sortByDelay {
            members = members.sorted {
                (delayForNode($0) ?? Int.max) < (delayForNode($1) ?? Int.max)
            }
        }
        return members
    }

    /// 副标题「类型 · 当前链路」：嵌套组逐级展开到底层节点。
    private func groupSubtitle(_ group: ProxyGroupInfo) -> String {
        let typeTitle: String
        switch group.type.lowercased() {
        case "selector": typeTitle = "手动选择"
        case "urltest": typeTitle = "延迟测试"
        case "fallback": typeTitle = "故障转移"
        case "loadbalance": typeTitle = "负载均衡"
        case "smart": return "智能选优 · \(group.all.count) 个策略"
        default: typeTitle = group.typeDisplayName
        }
        var chain: [String] = []
        var current = group.now
        var seen: Set<String> = [group.name]
        while !current.isEmpty {
            chain.append(current)
            guard let next = snapshot.groups.first(where: { $0.name == current }),
                  !seen.contains(current) else { break }
            seen.insert(current)
            current = next.now
        }
        if chain.isEmpty { return typeTitle }
        return "\(typeTitle) · \(chain.joined(separator: " › "))"
    }

    /// 递归延迟测试：嵌套组递归到底层节点逐个测速并落历史。
    private func runRecursiveDelayTest() async {
        guard !recursiveTesting else { return }
        recursiveTesting = true
        defer { recursiveTesting = false }
        var leaves: [String] = []
        var seenGroups: Set<String> = []
        func collect(_ group: ProxyGroupInfo) {
            guard seenGroups.insert(group.name).inserted else { return }
            for member in group.all {
                if let nested = snapshot.groups.first(where: { $0.name == member }) {
                    collect(nested)
                } else if !leaves.contains(member) {
                    leaves.append(member)
                }
            }
        }
        for group in filteredGroups { collect(group) }
        AppLog.log("[代理] 递归延迟测试：\(leaves.count) 个底层节点")
        testAllMessage = "递归测速中：0/\(leaves.count)"
        for (idx, leaf) in leaves.enumerated() {
            await runSingleNodeDelayTest(leaf)
            testAllMessage = "递归测速中：\(idx + 1)/\(leaves.count)"
        }
        testAllMessage = "递归测速完成：\(leaves.count) 个节点"
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        if !recursiveTesting { testAllMessage = nil }
    }

    private func delayForNode(_ name: String) -> Int? {
        if let live = liveDelays[name], live > 0 { return live }
        return snapshot.nodesByName[name]?.latestDelay
    }

    private static func delayColor(_ delay: Int) -> Color {
        DelayTier.color(delay)
    }

    // MARK: - 内核交互

    private func refreshAll() async {
        guard let endpoint = tunnel.controllerEndpoint else {
            errorMessage = "未拿到控制器会话令牌，请断开重连一次"
            return
        }
        loading = true
        defer { loading = false }
        do {
            async let fetchedMode = ClashAPIClient.fetchMode(endpoint: endpoint)
            async let fetchedProxies = ClashAPIClient.fetchProxies(endpoint: endpoint)
            let (m, p) = try await (fetchedMode, fetchedProxies)
            mode = m
            snapshot = p
            errorMessage = nil
            if let yaml = ConfigStore.currentYAML() {
                hiddenGroups = Set(ProxyGroupEdit.allGroupNames(yaml: yaml).filter {
                    ProxyGroupEdit.parse(yaml: yaml, groupName: $0)?.hidden == true
                })
            }
            if !hasInitializedExpansion {
                hasInitializedExpansion = true
                if p.groups.count <= 3 {
                    expandedGroups = Set(p.groups.map(\.name))
                } else if let first = p.groups.first(where: { $0.name != "GLOBAL" }) ?? p.groups.first {
                    expandedGroups = [first.name]
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updateMode(_ newMode: ProxyMode) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        let old = mode
        mode = newMode
        do {
            try await ClashAPIClient.setMode(newMode, endpoint: endpoint)
            errorMessage = nil
            AppLog.log("[代理] 出站模式切换为 \(newMode.rawValue)")
        } catch {
            mode = old
            errorMessage = "切换模式失败：\(error.localizedDescription)"
        }
    }

    private func selectNode(group: String, node: String) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        do {
            try await ClashAPIClient.selectProxy(group: group, name: node, endpoint: endpoint)
            errorMessage = nil
            AppLog.log("[代理] 策略组「\(group)」已切换至「\(node)」")
            snapshot = try await ClashAPIClient.fetchProxies(endpoint: endpoint)
        } catch {
            errorMessage = "切换节点失败：\(error.localizedDescription)"
        }
    }

    private func runGroupDelayTest(_ groupName: String) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        testingGroups.insert(groupName)
        defer { testingGroups.remove(groupName) }
        do {
            let result = try await ClashAPIClient.testGroupDelay(group: groupName, endpoint: endpoint)
            for (name, delay) in result {
                liveDelays[name] = delay
                failedDelayNodes.remove(name)
                latencyHistory.record(node: name, delay: delay)
                recentlyTested.insert(name)
            }
            if let group = snapshot.groups.first(where: { $0.name == groupName }) {
                for member in group.all where result[member] == nil {
                    failedDelayNodes.insert(member)
                }
            }
            errorMessage = nil
            snapshot = (try? await ClashAPIClient.fetchProxies(endpoint: endpoint)) ?? snapshot
        } catch {
            errorMessage = "策略组测速失败：\(error.localizedDescription)"
        }
    }

    private func runSingleNodeDelayTest(_ nodeName: String) async {
        guard let endpoint = tunnel.controllerEndpoint else { return }
        testingNodes.insert(nodeName)
        defer { testingNodes.remove(nodeName) }
        do {
            let delay = try await ClashAPIClient.testNodeDelay(name: nodeName, endpoint: endpoint)
            if delay > 0 {
                liveDelays[nodeName] = delay
                failedDelayNodes.remove(nodeName)
                latencyHistory.record(node: nodeName, delay: delay)
                recentlyTested.insert(nodeName)
            } else {
                liveDelays.removeValue(forKey: nodeName)
                failedDelayNodes.insert(nodeName)
            }
            errorMessage = nil
        } catch {
            liveDelays.removeValue(forKey: nodeName)
            failedDelayNodes.insert(nodeName)
        }
    }

    private func runAllGroupsDelayTest() async {
        guard !testingAll else { return }
        let groups = filteredGroups
        guard !groups.isEmpty else { return }
        testingAll = true
        testAllMessage = nil
        AppLog.log("[代理] 一键测全部：\(groups.count) 个策略组")
        for group in groups {
            await runGroupDelayTest(group.name)
        }
        testingAll = false
        testAllMessage = "测速完成：\(groups.count) 个策略组"
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        if !testingAll { testAllMessage = nil }
    }
    private static func resolvedProtocolName(
        nodeName: String,
        fallback: String,
        activeYAML: String?
    ) -> String {
        if let yaml = activeYAML,
           TsubasaYAMLTools.extractNodes(from: yaml).contains(where: { $0.name == nodeName }) {
            return "Tsubasa (旁路 SOCKS5)"
        }
        return fallback
    }
}

struct EditingGroupRef: Identifiable {
    let name: String
    var id: String { name }
}

struct NodeDetailSelection: Identifiable {
    let groupName: String
    let nodeName: String
    var id: String { groupName + "|" + nodeName }
}

/// 节点详情 sheet：真实延迟历史大曲线与统计，选择/单独测速/换图标。
struct NodeDetailSheet: View {
    let groupName: String
    let nodeName: String
    let protocolName: String
    let isSelected: Bool
    let isSelectable: Bool
    let delay: Int?
    let isTesting: Bool
    var onSelect: () -> Void
    var onTest: () -> Void

    @ObservedObject private var latencyHistory = LatencyHistoryStore.shared
    @ObservedObject private var nodeIcons = NodeIconStore.shared
    @State private var showIconPicker = false
    @Environment(\.dismiss) private var dismiss

    private static let symbolChoices = ["bolt.fill", "globe", "paperplane.fill", "shield.fill",
                                        "antenna.radiowaves.left.and.right", "wifi", "server.rack",
                                        "location.fill", "star.fill", "heart.fill", "flame.fill", "leaf.fill"]
    private static let emojiChoices = ["🚀", "🌏", "⚡", "🛡️", "📡", "🔥", "⭐", "🍀", "🐳", "🦊", "🌸", "🎮"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        NodeIconView(value: nodeIcons.icon(for: nodeName), size: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(nodeName).font(.title3.weight(.semibold)).lineLimit(2)
                            HStack(spacing: 6) {
                                Text(protocolName)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                Text("所属：\(groupName)").font(.caption).foregroundStyle(.secondary)
                                if isSelected {
                                    Label("当前选中", systemImage: "checkmark.circle.fill")
                                        .font(.caption).foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        Spacer()
                        if isTesting { PulseDot(color: .accentColor) }
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let delay {
                            Text("\(delay)").font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(DelayTier.color(delay))
                            Text("ms").font(.headline).foregroundStyle(.secondary)
                        } else {
                            Text("暂无延迟").font(.title3.weight(.medium)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isTesting {
                            Text("测速中…").font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    LatencyBigChart(points: latencyHistory.points(for: nodeName))
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12))

                    if let stats = latencyHistory.stats(for: nodeName) {
                        Text("最近 \(stats.count) 次测速 · 最低 \(stats.min)ms · 平均 \(stats.avg)ms · 最高 \(stats.max)ms")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("暂无测速记录").font(.caption).foregroundStyle(.secondary)
                    }

                    VStack(spacing: 10) {
                        if isSelectable && !isSelected {
                            Button {
                                onSelect(); dismiss()
                            } label: {
                                Label("选择此节点", systemImage: "checkmark.circle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button {
                            onTest()
                        } label: {
                            Label(isTesting ? "测速中…" : "单独测速", systemImage: "bolt.horizontal")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isTesting)
                        HStack(spacing: 10) {
                            Button {
                                showIconPicker = true
                            } label: {
                                Label("换图标", systemImage: "photo").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            Button(role: .destructive) {
                                nodeIcons.setIcon(nil, for: nodeName)
                            } label: {
                                Label("恢复默认图标", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(nodeIcons.icon(for: nodeName) == nil)
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("节点详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showIconPicker) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text("符号").font(.headline)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 14) {
                                ForEach(Self.symbolChoices, id: \.self) { symbol in
                                    Button {
                                        nodeIcons.setIcon("sf:" + symbol, for: nodeName)
                                        showIconPicker = false
                                    } label: {
                                        Image(systemName: symbol).font(.title2)
                                            .frame(width: 44, height: 44)
                                            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                                    }
                                    .buttonStyle(PressBounceStyle())
                                }
                            }
                            Text("表情").font(.headline)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 14) {
                                ForEach(Self.emojiChoices, id: \.self) { emoji in
                                    Button {
                                        nodeIcons.setIcon("emoji:" + emoji, for: nodeName)
                                        showIconPicker = false
                                    } label: {
                                        Text(emoji).font(.title2)
                                            .frame(width: 44, height: 44)
                                            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                                    }
                                    .buttonStyle(PressBounceStyle())
                                }
                            }
                        }
                        .padding(16)
                    }
                    .navigationTitle("选择图标")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showIconPicker = false }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
