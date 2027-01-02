import Foundation
import NetworkExtension

/// 真实运行数据源：把主 App 的 TunnelManager / ConfigStore / ClashAPIClient / 日志接入共用 AgentToolRegistry。
final class LiveAppToolDataSource: AgentToolDataSource, @unchecked Sendable {
    private weak var tunnel: TunnelManager?
    private weak var store: ConfigStore?

    init(tunnel: TunnelManager, store: ConfigStore) {
        self.tunnel = tunnel
        self.store = store
    }

    private func requireEndpoint() async throws -> ClashControllerEndpoint {
        let ep: ClashControllerEndpoint? = await MainActor.run {
            guard let tunnel = self.tunnel, tunnel.status == .connected else { return nil }
            return tunnel.controllerEndpoint
        }
        guard let ep else {
            throw ClashAPIError.notConnected
        }
        return ep
    }

    func runtimeStatus() async -> ToolRuntimeStatusSnapshot {
        await MainActor.run {
            let status = tunnel?.status ?? .invalid
            let isConnected = status == .connected
            let connectedSeconds: Int? = (isConnected && tunnel?.connectedDate != nil)
                ? max(0, Int(Date().timeIntervalSince(tunnel!.connectedDate!)))
                : nil
            let active = store?.activeProfile
            return ToolRuntimeStatusSnapshot(
                vpnStatus: TunnelManager.statusName(status),
                isConnected: isConnected,
                connectedSeconds: connectedSeconds,
                coreVersion: tunnel?.coreVersion ?? SharedState.coreVersion,
                activeProfileName: active?.name ?? (store?.configName ?? "未选择"),
                activeProfileNodeCount: active?.nodeCount ?? 0,
                activeProfileGroupCount: active?.groupCount ?? 0,
                loopbackEnabled: SharedState.loopbackEnabled,
                controllerPort: SharedState.controllerPort,
                mitmEnabled: ModuleStore.shared.mitmEnabled
            )
        }
    }

    func profileSummaries() async -> [ToolProfileSummary] {
        await MainActor.run {
            let fmt = ISO8601DateFormatter()
            let activeID = store?.activeProfileID
            return (store?.profiles ?? []).map { p in
                ToolProfileSummary(
                    id: p.id,
                    name: p.name,
                    isActive: p.id == activeID,
                    nodeCount: p.nodeCount,
                    groupCount: p.groupCount,
                    byteCount: p.byteCount,
                    sourceHost: p.sourceHost,
                    sourceURL: p.sourceURL,
                    updatedAtISO: fmt.string(from: p.updatedAt)
                )
            }
        }
    }

    func activeProfileDetail() async -> ActiveProfileDetail? {
        await MainActor.run {
            guard let store, let active = store.activeProfile else {
                return nil
            }
            let yaml = store.yamlText(for: active)
            guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return ActiveProfileDetail(id: active.id, name: active.name, yaml: yaml)
        }
    }

    func fetchMode() async throws -> ProxyMode {
        try await ClashAPIClient.fetchMode(endpoint: try await requireEndpoint())
    }

    func fetchTraffic() async throws -> TrafficSnapshot {
        try await ClashAPIClient.fetchTraffic(endpoint: try await requireEndpoint())
    }

    func fetchMemory() async throws -> MemorySnapshot {
        try await ClashAPIClient.fetchMemory(endpoint: try await requireEndpoint())
    }

    func fetchConnections() async throws -> ConnectionsSnapshot {
        try await ClashAPIClient.fetchConnections(endpoint: try await requireEndpoint())
    }

    func fetchProxies() async throws -> ProxiesSnapshot {
        try await ClashAPIClient.fetchProxies(endpoint: try await requireEndpoint())
    }

    func testNodeDelay(name: String, timeoutMs: Int) async throws -> Int {
        try await ClashAPIClient.testNodeDelay(
            name: name, timeoutMs: timeoutMs, endpoint: try await requireEndpoint())
    }

    func fetchRuleHits(limit: Int) async throws -> RuleHitsPage {
        try await ClashAPIClient.fetchRuleHits(
            offset: 0, limit: limit, endpoint: try await requireEndpoint())
    }

    func fetchRules() async throws -> [RuleItem] {
        try await ClashAPIClient.fetchRules(endpoint: try await requireEndpoint())
    }

    func matchRule(host: String, port: Int) async throws -> RuleMatchResult {
        try await ClashAPIClient.matchRule(
            host: host, port: port, endpoint: try await requireEndpoint())
    }

    func explainDNS(domain: String, type: String) async throws -> DNSExplainResult {
        try await ClashAPIClient.explainDNS(
            domain: domain, type: type, probe: true, endpoint: try await requireEndpoint())
    }

    func queryDNS(domain: String, type: String) async throws -> DNSQueryResult {
        try await ClashAPIClient.queryDNS(
            domain: domain, type: type, endpoint: try await requireEndpoint())
    }

    func readLogs(source: String, maxLines: Int) async -> (appLog: String, tunnelLog: String) {
        if (source == "tunnel" || source == "both"), let tunnel {
            let connected = await MainActor.run { tunnel.status == .connected }
            if connected {
                await tunnel.fetchExtensionLog(reason: "工具读取")
            }
        }
        let appTail = Self.tailLines(AppLog.read(), maxLines: maxLines)
        let tunnelTail = Self.tailLines(SharedState.readLog(), maxLines: maxLines)
        return (appTail, tunnelTail)
    }

    func moduleSummaries() async -> [[String: Any]] {
        await MainActor.run {
            let store = ModuleStore.shared
            store.reload()
            var rows: [[String: Any]] = store.modules.map { module in
                var row: [String: Any] = [
                    "id": module.id,
                    "name": module.name,
                    "desc": module.desc,
                    "enabled": store.enabledIDs.contains(module.id),
                    "urlRewrites": module.urlRewrites.count,
                    "bodyRewrites": module.bodyRewrites.count,
                    "scripts": module.scripts.count,
                    "mitmHostnames": module.mitmHostnames,
                    "parseErrors": module.parseErrors,
                    "isRemote": store.remoteMeta[module.id] != nil,
                ]
                if let meta = store.remoteMeta[module.id] {
                    row["remoteHost"] = URL(string: meta.sourceURL)?.host ?? ""
                    row["remoteUpdatedAt"] = ISO8601DateFormatter().string(from: meta.updatedAt)
                    if let err = meta.lastError { row["remoteLastError"] = err }
                }
                return row
            }
            rows.append([
                "mitmEnabled": store.mitmEnabled,
                "caExists": store.caExists,
                "hint": store.caExists
                    ? "CA 已生成；用户需已安装并完全信任证书，改包才生效。"
                    : "CA 未生成：让用户到「工具 → 模块与改包」生成并安装信任证书（一次性人工步骤）。",
            ])
            return rows
        }
    }

    func saveModule(id: String, text: String, enable: Bool) async -> [String: Any] {
        await MainActor.run {
            let store = ModuleStore.shared
            let module = store.saveModule(id: id, text: text)
            if enable {
                store.setEnabled(module.id, enabled: true)
                if !store.mitmEnabled { store.mitmEnabled = true }
            }
            AppLog.log("[模块] AI 保存模块 \(module.id) 启用=\(enable)")
            return [
                "id": module.id,
                "name": module.name,
                "enabled": store.enabledIDs.contains(module.id),
                "mitmEnabled": store.mitmEnabled,
                "caExists": store.caExists,
            ]
        }
    }

    func setModuleEnabled(id: String, enabled: Bool) async -> [String: Any] {
        await MainActor.run {
            let store = ModuleStore.shared
            store.reload()
            let exists = store.modules.contains { $0.id == id }
            if exists {
                store.setEnabled(id, enabled: enabled)
                if enabled && !store.mitmEnabled { store.mitmEnabled = true }
            }
            return [
                "id": id,
                "exists": exists,
                "enabled": exists && store.enabledIDs.contains(id),
                "mitmEnabled": store.mitmEnabled,
            ]
        }
    }

    // MARK: - 受控写执行（仅经用户显式确认 WriteProposal 后触发）

    func applySetMode(_ mode: ProxyMode) async throws {
        try await ClashAPIClient.setMode(mode, endpoint: try await requireEndpoint())
        AppLog.log("[变更] 用户确认切换出站模式为 \(mode.rawValue)")
    }

    func applySelectProxy(group: String, node: String) async throws {
        try await ClashAPIClient.selectProxy(group: group, name: node, endpoint: try await requireEndpoint())
        AppLog.log("[变更] 用户确认将策略组「\(group)」切换至「\(node)」")
    }

    func applyUpdatedConfig(
        profileID: String,
        newName: String,
        newYAML: String,
        reconnectIfConnected: Bool
    ) async throws {
        let shouldReconnect: Bool = try await MainActor.run {
            guard let store else {
                throw ClashAPIError.invalidPayload("配置仓库不可用")
            }
            let existingURL = store.profiles.first(where: { $0.id == profileID })?.sourceURL
            let ok = store.saveEditedProfile(
                id: profileID,
                name: newName,
                yamlText: newYAML,
                sourceURL: existingURL
            )
            guard ok else {
                throw ClashAPIError.invalidPayload(store.message ?? "保存配置未通过校验")
            }
            return reconnectIfConnected && (tunnel?.status == .connected)
        }

        if shouldReconnect, let tunnel {
            let loopback = SharedState.loopbackEnabled
            await tunnel.setEnabled(false, configYAML: nil, configName: newName, loopback: loopback)
            try? await Task.sleep(nanoseconds: 850_000_000)
            await tunnel.setEnabled(true, configYAML: newYAML, configName: newName, loopback: loopback)
        }
    }

    // MARK: - 0.5.8 受控写扩容执行（仅确认提案后）

    func applySwitchProfile(profileID: String) async throws {
        try await MainActor.run {
            guard let store, let profile = store.profiles.first(where: { $0.id == profileID }) else {
                throw ClashAPIError.invalidPayload("配置档案不存在，切换未执行")
            }
            store.selectProfile(profile)
            if store.messageIsError {
                throw ClashAPIError.invalidPayload(store.message ?? "切换配置失败")
            }
            AppLog.log("[变更] 用户确认切换配置「\(profile.name)」")
        }
    }

    func applyImportSubscription(url: String, name: String) async throws -> String {
        guard let store else { throw ClashAPIError.invalidPayload("配置仓库不可用") }
        await store.importSubscription(urlString: url, customName: name)
        return try await MainActor.run {
            if store.messageIsError {
                throw ClashAPIError.invalidPayload(store.message ?? "导入订阅失败")
            }
            AppLog.log("[变更] 用户确认导入订阅「\(name)」")
            return (store.message ?? "订阅已导入") + "；已留回滚快照，断开重连后生效"
        }
    }

    func applyUpdateSubscription(profileID: String) async throws -> String {
        guard let store else { throw ClashAPIError.invalidPayload("配置仓库不可用") }
        let profile = await MainActor.run { store.profiles.first(where: { $0.id == profileID }) }
        guard let profile else { throw ClashAPIError.invalidPayload("配置档案不存在") }
        await store.refreshSubscription(profile: profile)
        return try await MainActor.run {
            if store.messageIsError {
                throw ClashAPIError.invalidPayload(
                    (store.message ?? "更新订阅失败") + "（旧配置已保留）")
            }
            AppLog.log("[变更] 用户确认更新订阅「\(profile.name)」")
            return (store.message ?? "订阅已更新") + "；已留回滚快照，断开重连后生效"
        }
    }

    func applyUpdateRemoteModule(id: String) async throws -> String {
        let message = await ModuleStore.shared.updateRemoteModule(id)
        if message.hasPrefix("更新失败") || message == "不是远程模块" {
            throw ClashAPIError.invalidPayload(message)
        }
        AppLog.log("[变更] 用户确认更新远程模块 \(id)：\(message)")
        return message
    }

    func applySetMITMEnabled(_ enabled: Bool) async {
        await MainActor.run {
            ModuleStore.shared.mitmEnabled = enabled
            AppLog.log("[变更] 用户确认 MITM 改包开关=\(enabled)")
        }
    }

    func applySetLoopbackEnabled(_ enabled: Bool) async {
        SharedState.loopbackEnabled = enabled
        AppLog.log("[变更] 用户确认本地回环=\(enabled)")
    }

    func applySetVPNConnected(_ connected: Bool) async throws {
        guard let tunnel, let store else {
            throw ClashAPIError.invalidPayload("隧道或配置仓库不可用")
        }
        if !connected {
            await tunnel.setEnabled(false, configYAML: nil, configName: "", loopback: SharedState.loopbackEnabled)
            AppLog.log("[变更] 用户确认断开 VPN")
            return
        }
        let (yaml, name) = await MainActor.run { () -> (String, String) in
            guard let active = store.activeProfile else { return ("", "") }
            return (store.yamlText(for: active), active.name)
        }
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClashAPIError.invalidPayload("没有可用配置，先导入订阅或节点")
        }
        let wasConnected = await MainActor.run { tunnel.status == .connected }
        if wasConnected {
            await tunnel.setEnabled(false, configYAML: nil, configName: name, loopback: SharedState.loopbackEnabled)
            try? await Task.sleep(nanoseconds: 850_000_000)
        }
        await tunnel.setEnabled(true, configYAML: yaml, configName: name, loopback: SharedState.loopbackEnabled)
        if let err = await MainActor.run(body: { tunnel.lastError }) {
            throw ClashAPIError.invalidPayload(err)
        }
        AppLog.log("[变更] 用户确认连接/重连 VPN「\(name)」")
    }

    func applyUpsertSkill(_ skill: AgentSkill) async {
        var user = AgentSkillStore.loadUserSkills()
        AgentSkillEngine.upsert(into: &user, skill: skill)
        AgentSkillStore.saveUserSkills(user)
        AppLog.log("[变更] 用户确认保存 Skill「\(skill.name)」")
    }

    func applyDeleteSkill(id: String) async throws {
        var user = AgentSkillStore.loadUserSkills()
        guard AgentSkillEngine.remove(from: &user, id: id) else {
            throw ClashAPIError.invalidPayload("未找到用户 skill \(id)（内置 skill 不可删）")
        }
        AgentSkillStore.saveUserSkills(user)
        AppLog.log("[变更] 用户确认删除 Skill \(id)")
    }

    func applyInvalidateLedger(query: String, evidence: String) async -> Int {
        var state = AIMemoryStore.load()
        let count = AIMemoryEngine.invalidateConclusions(
            into: &state, query: query, evidence: evidence)
        AIMemoryStore.save(state)
        AppLog.log("[变更] 用户确认作废旧结论「\(query)」\(count) 条")
        return count
    }

    func ledgerMatchCount(query: String) async -> Int {
        var state = AIMemoryStore.load()
        return AIMemoryEngine.invalidateConclusions(
            into: &state, query: query, evidence: "预览计数")
    }

    private static func tailLines(_ text: String, maxLines: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= maxLines { return text }
        return lines.suffix(maxLines).joined(separator: "\n")
    }
}

/// 主 App 统一工具与 MCP 枢纽：
/// - 维护共用 AgentToolRegistry、细粒度权限、Keychain 令牌与活动审计日志
/// - 维护受控写操作待确认队列（WriteProposalStore）、回滚快照（ConfigSnapshotStore）与变更通知
/// - 驱动对外 MCPServer（仅跑在主 App，不进入隧道扩展）
/// - 同时为 App 内 AI 助手提供同一份工具注册表与安全确认机制。
@MainActor
final class AppToolHub: ObservableObject {
    private static let policyKey = "mengyu.mcp.policy.v2"
    private static let bindScopeKey = "mengyu.mcp.bindScope.v1"
    private static let portKey = "mengyu.mcp.port.v1"
    private static let enabledKey = "mengyu.mcp.enabled.v1"
    private static let recoveriesKey = "mengyu.mcp.autoRecoveries.v1"
    private static let lastStartedKey = "mengyu.mcp.lastStartedAt.v1"
    private static let lastErrorKey = "mengyu.mcp.lastError.v1"
    private static let tailnetTokenlessKey = "mengyu.mcp.tailnetTokenless.v1"
    private static let lastRemoteAtKey = "mengyu.mcp.lastRemoteAt.v1"
    private static let lastRemoteSourceKey = "mengyu.mcp.lastRemoteSource.v1"
    private static let externalServersKey = "mengyu.mcp.externalServers.v1"
    private static let tokenAccount = "mcp.bearer.token"

    @Published var policy: ToolAccessPolicy {
        didSet {
            savePolicy()
            policyBox.set(policy)
        }
    }
    @Published var bindScope: MCPBindScope {
        didSet {
            UserDefaults.standard.set(bindScope.rawValue, forKey: Self.bindScopeKey)
            if isServerRunning { restartServer() }
        }
    }
    @Published var port: UInt16 {
        didSet {
            UserDefaults.standard.set(Int(port), forKey: Self.portKey)
        }
    }
    @Published private(set) var isServerRunning = false
    @Published private(set) var serverEnabledDesired = false
    @Published private(set) var lastStartedAt: Date?
    @Published private(set) var autoRecoveries = 0
    @Published private(set) var activePort: UInt16 = 0
    @Published var lastServerError: String?
    /// Tailnet 免令牌（默认关；仅 tailnet 地址段可免 Bearer，见 MCPAuthPolicy）。
    @Published var tailnetTokenlessEnabled: Bool {
        didSet {
            UserDefaults.standard.set(tailnetTokenlessEnabled, forKey: Self.tailnetTokenlessKey)
            UserDefaults.standard.synchronize()
            AppLog.log("[MCP] Tailnet 免令牌=\(tailnetTokenlessEnabled ? "开" : "关")")
        }
    }
    @Published private(set) var lastRemoteConnectionAt: Date?
    @Published private(set) var lastRemoteSource: String?
    @Published private(set) var detectedAddresses: [MCPDetectedAddress] = []
    @Published private(set) var activityEntries: [ToolActivityEntry] = []
    @Published private(set) var proposals: [WriteProposal] = []
    @Published private(set) var snapshots: [ConfigSnapshotMeta] = []
    @Published private(set) var externalMCPServers: [ExternalMCPServerConfig] = []
    @Published var presentingProposal: WriteProposal?
    @Published var latestNotice: ChangeNotice?
    @Published private(set) var tokenMaskDisplay: String = ""

    private let policyBox: LockedValue<ToolAccessPolicy>
    private let tokenBox: LockedValue<String>
    let activityLog: ToolActivityLog
    let proposalStore: WriteProposalStore
    let snapshotStore: ConfigSnapshotStore
    private var server: MCPServer?
    private var recoveryTask: Task<Void, Never>?
    private var recoveryAttempts = 0
    private var registryStorage: AgentToolRegistry?
    private weak var attachedTunnel: TunnelManager?
    private var vpnObserver: NSObjectProtocol?

    deinit {
        if let vpnObserver {
            NotificationCenter.default.removeObserver(vpnObserver)
        }
        recoveryTask?.cancel()
        server?.stop()
    }

    init() {
        let initialPolicy: ToolAccessPolicy
        if let data = UserDefaults.standard.data(forKey: Self.policyKey),
           let decoded = try? JSONDecoder().decode(ToolAccessPolicy.self, from: data) {
            initialPolicy = decoded
        } else {
            initialPolicy = ToolAccessPolicy()
        }
        let initialScope = UserDefaults.standard.string(forKey: Self.bindScopeKey)
            .flatMap(MCPBindScope.init(rawValue:)) ?? .loopbackOnly
        let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
        let initialPort: UInt16 = (1024...65535).contains(savedPort) ? UInt16(savedPort) : 3095

        let token: String
        if let existing = KeychainStore.read(account: Self.tokenAccount), !existing.isEmpty {
            token = existing
        } else {
            let fresh = KeychainStore.generateToken(prefix: "my_mcp_")
            KeychainStore.save(fresh, account: Self.tokenAccount)
            token = fresh
        }

        self.policy = initialPolicy
        self.bindScope = initialScope
        self.port = initialPort
        self.serverEnabledDesired = UserDefaults.standard.bool(
            forKey: Self.enabledKey)
        self.autoRecoveries = UserDefaults.standard.integer(forKey: Self.recoveriesKey)
        let lastStartedTS = UserDefaults.standard.double(forKey: Self.lastStartedKey)
        self.lastStartedAt = lastStartedTS > 0
            ? Date(timeIntervalSince1970: lastStartedTS) : nil
        self.lastServerError = UserDefaults.standard.string(forKey: Self.lastErrorKey)
        self.tailnetTokenlessEnabled = UserDefaults.standard.bool(forKey: Self.tailnetTokenlessKey)
        let remoteTS = UserDefaults.standard.double(forKey: Self.lastRemoteAtKey)
        self.lastRemoteConnectionAt = remoteTS > 0 ? Date(timeIntervalSince1970: remoteTS) : nil
        self.lastRemoteSource = UserDefaults.standard.string(forKey: Self.lastRemoteSourceKey)
        AppLog.log("[MCP] 冷启动期望状态=\(UserDefaults.standard.bool(forKey: Self.enabledKey) ? "开" : "关")，累计自动恢复 \(UserDefaults.standard.integer(forKey: Self.recoveriesKey)) 次")
        self.policyBox = LockedValue(initialPolicy)
        self.tokenBox = LockedValue(token)
        self.tokenMaskDisplay = SensitiveMasker.maskSecretForDisplay(token)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let auditURL = docs?.appendingPathComponent("MengYu/mcp-activity.json")
        let log = ToolActivityLog(fileURL: auditURL)
        self.activityLog = log
        self.activityEntries = log.list()

        let pStore = WriteProposalStore()
        self.proposalStore = pStore
        self.proposals = pStore.all()

        let sStore = ConfigSnapshotStore(directory: ConfigSnapshotStore.defaultDirectory())
        self.snapshotStore = sStore
        self.snapshots = sStore.list()

        log.onChange = { [weak self] items in
            Task { @MainActor [weak self] in
                self?.activityEntries = items
            }
        }
        pStore.onChange = { [weak self] items in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let oldPendingIDs = Set(self.proposals.filter { $0.status == .pending }.map(\.id))
                self.proposals = items
                if let newestPending = items.first(where: { $0.status == .pending && !oldPendingIDs.contains($0.id) }) {
                    if self.presentingProposal == nil {
                        self.presentingProposal = newestPending
                    }
                }
            }
        }
        refreshDetectedAddresses()
        loadExternalMCPServers()
    }

    func attach(tunnel: TunnelManager, store: ConfigStore) {
        guard registryStorage == nil else {
            ensureServerRunning(reason: "App 启动")
            return
        }
        attachedTunnel = tunnel
        let dataSource = LiveAppToolDataSource(tunnel: tunnel, store: store)
        let box = policyBox
        let reg = AgentToolRegistry(
            dataSource: dataSource,
            policyProvider: { box.get() },
            activityLog: activityLog,
            proposalStore: proposalStore,
            snapshotStore: snapshotStore
        )
        reg.onChangeNotice = { [weak self] notice in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestNotice = notice
                self.snapshots = self.snapshotStore.list()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if self?.latestNotice?.id == notice.id {
                        self?.latestNotice = nil
                    }
                }
            }
        }
        registryStorage = reg
        // MCP 与 VPN 解耦：上次开着就自动拉起；隧道状态变化时检查自愈
        if let oldObs = vpnObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        vpnObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.ensureServerRunning(reason: "隧道状态变化")
            }
        }
        ensureServerRunning(reason: "App 启动")
    }

    /// 开关开着但服务不在跑时拉起（冷启动/回前台/隧道变化/监听意外退出共用，
    /// 不依赖进 MCP 页或连 VPN）。判定走纯逻辑 MCPAutoStartPolicy，失败原因落日志+MCP 页。
    func ensureServerRunning(reason: String) {
        switch MCPAutoStartPolicy.decide(
            desired: serverEnabledDesired, running: isServerRunning,
            registryReady: registryStorage != nil, trigger: reason) {
        case .alreadyRunning, .desiredOff:
            return
        case .waitRegistry:
            AppLog.log("[MCP] 自动启动等待工具注册表就绪（\(reason)），attach 后重试")
            lastServerError = "等待工具注册表就绪后自动启动"
            return
        case .start(let trigger):
            AppLog.log("[MCP] 自动拉起服务（\(trigger)）")
            startServer(reason: trigger,
                        countRecovery: MCPAutoStartPolicy.shouldCountRecovery(trigger: trigger))
        }
    }

    private func scheduleRecovery(reason: String) {
        guard serverEnabledDesired else { return }
        recoveryAttempts += 1
        let delay = min(30.0, pow(2.0, Double(min(recoveryAttempts, 5))))
        recoveryTask?.cancel()
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.recoveryTask = nil
            self.ensureServerRunning(reason: reason)
            // 若 startServer 失败已自行调用 scheduleRecovery，recoveryTask 非空，避免二次递增退避
            if !self.isServerRunning && self.recoveryTask == nil {
                self.scheduleRecovery(reason: reason)
            }
        }
    }

    var registry: AgentToolRegistry? { registryStorage }

    var isTunnelConnected: Bool {
        attachedTunnel?.status == .connected
    }

    var pendingProposals: [WriteProposal] {
        proposals.filter { $0.status == .pending }
    }

    var enabledToolCount: Int {
        AgentToolRegistry.allDefinitions.filter { policy.allows($0.scope) }.count
    }

    var enabledReadToolCount: Int {
        AgentToolRegistry.allDefinitions.filter { !$0.isWrite && policy.allows($0.scope) }.count
    }

    var aiEnabledToolCount: Int {
        let localCount = AgentToolRegistry.allDefinitions.filter { policy.allows($0.scope, caller: .aiAssistant) }.count
        let extCount = externalMCPServers.filter(\.enabled).reduce(0) { $0 + $1.cachedTools.count }
        return localCount + extCount
    }

    var enabledWriteToolCount: Int {
        AgentToolRegistry.allDefinitions.filter { $0.isWrite && policy.allows($0.scope) }.count
    }

    var rawTokenForAuthorizedCopy: String {
        tokenBox.get()
    }

    func confirmProposal(id: String, reconnectIfConnected: Bool) async throws {
        guard let registry = registryStorage else {
            throw ClashAPIError.invalidPayload("工具注册表未就绪")
        }
        _ = try await registry.confirmProposal(id: id, reconnectIfConnected: reconnectIfConnected)
        snapshots = snapshotStore.list()
        if presentingProposal?.id == id {
            presentingProposal = pendingProposals.first
        }
    }

    func rejectProposal(id: String) {
        registryStorage?.rejectProposal(id: id)
        if presentingProposal?.id == id {
            presentingProposal = pendingProposals.first
        }
    }

    /// 用户在 App 内一键发起快照回滚预览（仍走确认弹窗展示 Diff）。
    func startRollbackPreview(snapshotID: String) async {
        guard let registry = registryStorage else { return }
        _ = await registry.callTool(
            name: "propose_rollback_config",
            arguments: ["snapshot_id": snapshotID],
            caller: .aiAssistant
        )
    }

    func refreshSnapshots() {
        snapshots = snapshotStore.list()
    }

    func rotateToken() {
        let fresh = KeychainStore.generateToken(prefix: "my_mcp_")
        KeychainStore.save(fresh, account: Self.tokenAccount)
        tokenBox.set(fresh)
        tokenMaskDisplay = SensitiveMasker.maskSecretForDisplay(fresh)
        AppLog.log("[MCP] 已轮换访问令牌（Keychain 存储，令牌不进日志）")
    }

    func refreshDetectedAddresses() {
        detectedAddresses = MCPServer.detectReachableAddresses()
    }

    func setServerEnabled(_ enabled: Bool) {
        serverEnabledDesired = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        UserDefaults.standard.synchronize()
        AppLog.log("[MCP] 期望状态已持久化=\(enabled ? "开" : "关")")
        if enabled {
            recoveryAttempts = 0
            startServer(reason: "手动开启", countRecovery: false)
        } else {
            recoveryTask?.cancel()
            recoveryTask = nil
            stopServer()
        }
    }

    func startServer(reason: String = "手动开启", countRecovery: Bool = false) {
        guard let registry = registryStorage else {
            lastServerError = "工具注册表尚未就绪，attach 后将自动启动"
            UserDefaults.standard.set(lastServerError, forKey: Self.lastErrorKey)
            AppLog.log("[MCP] 启动失败：工具注册表尚未就绪（\(reason)）")
            return
        }
        stopServer()
        let tBox = tokenBox
        let srv = MCPServer(
            port: port,
            bindScope: bindScope,
            tokenProvider: { tBox.get() },
            tailnetTokenlessProvider: {
                // 在任意队列读取期望值：UserDefaults 线程安全
                UserDefaults.standard.bool(forKey: "mengyu.mcp.tailnetTokenless.v1")
            },
            registry: registry
        )
        srv.onRemoteConnection = { [weak self] source in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastRemoteConnectionAt = Date()
                self.lastRemoteSource = source
                UserDefaults.standard.set(
                    self.lastRemoteConnectionAt!.timeIntervalSince1970,
                    forKey: Self.lastRemoteAtKey)
                UserDefaults.standard.set(source, forKey: Self.lastRemoteSourceKey)
                AppLog.log("[MCP] 远程连接来源 \(source)")
            }
        }
        srv.onUnexpectedExit = { [weak self, weak srv] in
            Task { @MainActor [weak self, weak srv] in
                guard let self, let srv, self.server === srv, self.serverEnabledDesired else { return }
                self.server = nil
                self.isServerRunning = false
                self.activePort = 0
                self.lastServerError = "监听意外退出，正在自动恢复"
                AppLog.log("[MCP] 监听意外退出，自动恢复中")
                self.scheduleRecovery(reason: "监听意外退出")
            }
        }
        do {
            try srv.start()
            server = srv
            activePort = srv.boundPort
            isServerRunning = true
            lastStartedAt = Date()
            lastServerError = nil
            recoveryAttempts = 0
            if countRecovery { autoRecoveries += 1 }
            UserDefaults.standard.set(autoRecoveries, forKey: Self.recoveriesKey)
            UserDefaults.standard.set(lastStartedAt!.timeIntervalSince1970, forKey: Self.lastStartedKey)
            UserDefaults.standard.removeObject(forKey: Self.lastErrorKey)
            UserDefaults.standard.synchronize()
            refreshDetectedAddresses()
            AppLog.log("[MCP] 服务已启动 \(bindScope.bindAddress):\(srv.boundPort)（\(reason)，只读 \(enabledReadToolCount) / 受控写 \(enabledWriteToolCount)，累计自动恢复 \(autoRecoveries) 次）")
        } catch {
            isServerRunning = false
            activePort = 0
            lastServerError = "启动失败：\(error.localizedDescription)（将自动重试）"
            UserDefaults.standard.set(lastServerError, forKey: Self.lastErrorKey)
            UserDefaults.standard.synchronize()
            AppLog.log("[MCP] 启动失败（\(reason)）：\(error.localizedDescription)，自动重试中")
            scheduleRecovery(reason: "启动失败重试")
        }
    }

    func stopServer() {
        server?.stop()
        server = nil
        if isServerRunning {
            AppLog.log("[MCP] 服务已停止")
        }
        isServerRunning = false
        activePort = 0
    }

    func restartServer() {
        stopServer()
        startServer()
    }

    func clearActivityLog() {
        activityLog.clear()
    }

    func primaryEndpointURL() -> String {
        let p = activePort > 0 ? activePort : port
        if bindScope == .lanAndTailscale, let best = detectedAddresses.first {
            return "http://\(best.ip):\(p)/mcp"
        }
        return "http://127.0.0.1:\(p)/mcp"
    }

    func primarySSEEndpointURL() -> String {
        let p = activePort > 0 ? activePort : port
        if bindScope == .lanAndTailscale, let best = detectedAddresses.first {
            return "http://\(best.ip):\(p)/sse"
        }
        return "http://127.0.0.1:\(p)/sse"
    }

    func clientConfigSnippet(preset: MCPClientPreset = .claude, includeSecret: Bool) -> String {
        preset.renderSnippet(
            endpointURL: primaryEndpointURL(),
            sseURL: primarySSEEndpointURL(),
            token: tokenBox.get(),
            includeSecret: includeSecret
        )
    }

    func clientCLICommand(preset: MCPClientPreset, includeSecret: Bool) -> String? {
        preset.cliCommandHint(
            endpointURL: primaryEndpointURL(),
            token: tokenBox.get(),
            includeSecret: includeSecret
        )
    }

    // MARK: - 外部 MCP 服务端管理（供梦屿内置 AI 助手调用）

    private static func externalTokenAccount(for serverID: String) -> String {
        "mcp.external.token.\(serverID)"
    }

    func externalMCPToken(for serverID: String) -> String {
        KeychainStore.read(account: Self.externalTokenAccount(for: serverID)) ?? ""
    }

    func hasExternalMCPToken(for serverID: String) -> Bool {
        !externalMCPToken(for: serverID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func saveExternalMCPServer(
        id: String? = nil,
        name: String,
        url: String,
        transport: ExternalMCPTransport,
        bearerToken: String?,
        clearToken: Bool = false,
        enabled: Bool = true
    ) -> ExternalMCPServerConfig {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = id.flatMap { target in externalMCPServers.first(where: { $0.id == target }) }
        var config = existing ?? ExternalMCPServerConfig(
            name: cleanName.isEmpty ? "外部 MCP" : cleanName,
            url: cleanURL,
            transport: transport,
            enabled: enabled
        )
        config.name = cleanName.isEmpty ? "外部 MCP" : cleanName
        config.url = cleanURL
        config.transport = transport
        config.enabled = enabled

        if clearToken {
            KeychainStore.delete(account: Self.externalTokenAccount(for: config.id))
        } else if let bearerToken {
            let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                KeychainStore.save(trimmed, account: Self.externalTokenAccount(for: config.id))
            }
        }

        if let idx = externalMCPServers.firstIndex(where: { $0.id == config.id }) {
            externalMCPServers[idx] = config
        } else {
            externalMCPServers.append(config)
        }
        saveExternalMCPServers()
        return config
    }

    func setExternalMCPServerEnabled(id: String, enabled: Bool) {
        guard let idx = externalMCPServers.firstIndex(where: { $0.id == id }) else { return }
        externalMCPServers[idx].enabled = enabled
        saveExternalMCPServers()
    }

    func deleteExternalMCPServer(id: String) {
        KeychainStore.delete(account: Self.externalTokenAccount(for: id))
        externalMCPServers.removeAll { $0.id == id }
        saveExternalMCPServers()
    }

    func refreshExternalMCPServer(id: String) async {
        guard let idx = externalMCPServers.firstIndex(where: { $0.id == id }) else { return }
        let server = externalMCPServers[idx]
        let token = externalMCPToken(for: id)
        do {
            let tools = try await MCPClient.discoverTools(
                urlString: server.url,
                transport: server.transport,
                bearerToken: token.isEmpty ? nil : token,
                serverID: server.id,
                serverName: server.name
            )
            if let currentIdx = externalMCPServers.firstIndex(where: { $0.id == id }) {
                externalMCPServers[currentIdx].cachedTools = tools
                externalMCPServers[currentIdx].lastError = nil
                externalMCPServers[currentIdx].lastCheckedAt = Date()
                saveExternalMCPServers()
            }
            AppLog.log("[MCP客户端] 刷新「\(server.name)」成功，发现 \(tools.count) 个工具")
        } catch {
            if let currentIdx = externalMCPServers.firstIndex(where: { $0.id == id }) {
                externalMCPServers[currentIdx].lastError = error.localizedDescription
                externalMCPServers[currentIdx].lastCheckedAt = Date()
                saveExternalMCPServers()
            }
            AppLog.log("[MCP客户端] 刷新「\(server.name)」失败：\(error.localizedDescription)")
        }
    }

    func externalMCPToolDescriptorsForAI() -> [ExternalMCPToolDescriptor] {
        externalMCPServers
            .filter(\.enabled)
            .flatMap(\.cachedTools)
    }

    func externalMCPOpenAITools() -> [[String: Any]] {
        externalMCPToolDescriptorsForAI().map { $0.openAIDescriptor() }
    }

    func callExternalMCPTool(
        qualifiedName: String,
        arguments: [String: Any]
    ) async -> AgentToolCallResult? {
        let enabledServers = externalMCPServers.filter(\.enabled)
        var matchedServer: ExternalMCPServerConfig?
        var matchedTool: ExternalMCPToolDescriptor?
        for srv in enabledServers {
            if let tool = srv.cachedTools.first(where: { $0.qualifiedToolName == qualifiedName }) {
                matchedServer = srv
                matchedTool = tool
                break
            }
        }
        guard let server = matchedServer, let tool = matchedTool else { return nil }
        let started = Date()
        let token = externalMCPToken(for: server.id)
        do {
            let (rawText, isError) = try await MCPClient.callTool(
                urlString: server.url,
                transport: server.transport,
                bearerToken: token.isEmpty ? nil : token,
                toolName: tool.name,
                arguments: arguments
            )
            let finalText = policy.maskSensitiveData ? SensitiveMasker.maskText(rawText) : rawText
            let ms = max(0, Int(Date().timeIntervalSince(started) * 1000))
            activityLog.record(
                caller: .aiAssistant,
                toolName: qualifiedName,
                arguments: arguments,
                outcome: isError ? .error : .ok,
                detail: "外部 MCP[\(server.name)] 返回 \(finalText.count) 字",
                durationMs: ms
            )
            return AgentToolCallResult(isError: isError, text: finalText, permissionDenied: false)
        } catch {
            let ms = max(0, Int(Date().timeIntervalSince(started) * 1000))
            let msg = "外部 MCP[\(server.name)] 调用失败：\(error.localizedDescription)"
            activityLog.record(
                caller: .aiAssistant,
                toolName: qualifiedName,
                arguments: arguments,
                outcome: .error,
                detail: msg,
                durationMs: ms
            )
            return AgentToolCallResult(isError: true, text: msg, permissionDenied: false)
        }
    }

    private func loadExternalMCPServers() {
        if let data = UserDefaults.standard.data(forKey: Self.externalServersKey),
           let decoded = try? JSONDecoder().decode([ExternalMCPServerConfig].self, from: data) {
            externalMCPServers = decoded
        } else {
            externalMCPServers = []
        }
    }

    private func saveExternalMCPServers() {
        if let data = try? JSONEncoder().encode(externalMCPServers) {
            UserDefaults.standard.set(data, forKey: Self.externalServersKey)
        }
    }

    private func savePolicy() {
        if let data = try? JSONEncoder().encode(policy) {
            UserDefaults.standard.set(data, forKey: Self.policyKey)
        }
    }
}

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
