import NetworkExtension
import SwiftUI
import UIKit

/// 「代理」页：展示真实运行的 mihomo 策略组、节点列表、模式切换、手动选节点与单节点/整组延迟测速。
struct ProxiesView: View {
    @ObservedObject var tunnel: TunnelManager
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

    private var filteredGroups: [ProxyGroupInfo] {
        let base = snapshot.groups.filter { group in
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
                ForEach(filteredGroups) { group in
                    groupSection(group).mengyuEntrance()
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜索策略组或节点")
        .refreshable {
            await refreshAll()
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
            if group.isSelectable {
                Task { await selectNode(group: group.name, node: nodeName) }
            } else {
                Task { await runSingleNodeDelayTest(nodeName) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 4) {
                    Text(nodeName)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 2)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                HStack {
                    Text(node?.type ?? "节点")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if isTestingNode {
                        ProgressView()
                            .controlSize(.mini)
                    } else if let delay {
                        Text("\(delay) ms")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Self.delayColor(delay))
                    } else if isTimedOut {
                        Text("超时")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.red)
                    } else {
                        Text("—")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                if isTestingNode {
                    HStack(spacing: 6) {
                        PulseDot(color: .accentColor)
                        Text("测速中…").font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(height: 26, alignment: .leading)
                } else {
                    LatencySparkline(points: latencyHistory.points(for: nodeName))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isSelected ? 1.5 : 0.8)
            )
        }
        .buttonStyle(PressBounceStyle())
        .contextMenu {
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
        guard !q.isEmpty else { return group.all }
        if group.name.lowercased().contains(q) { return group.all }
        return group.all.filter { $0.lowercased().contains(q) }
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
}
