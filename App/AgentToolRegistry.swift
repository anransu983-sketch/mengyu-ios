import Foundation

// MARK: - 统一工具权限域（MCP 与 App 内 AI 助手共用）

enum ToolPermissionScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case status
    case traffic
    case proxies
    case rules
    case dns
    case logs
    case writeRuntime
    case writeConfig
    // 0.5.8 受控写扩容：MCP 默认关，用户在 MCP 页逐项开；App 内 AI 助手默认可用但全部走预览确认。
    case writeProfile
    case writeModules
    case writeSwitches
    case writeConnection
    case writeSkillMemory

    var id: String { rawValue }

    var isWriteScope: Bool {
        switch self {
        case .writeRuntime, .writeConfig, .writeProfile, .writeModules,
             .writeSwitches, .writeConnection, .writeSkillMemory: return true
        default: return false
        }
    }

    var title: String {
        switch self {
        case .status: return "连接状态与配置摘要"
        case .traffic: return "流量统计与活跃连接"
        case .proxies: return "策略组与节点测速"
        case .rules: return "规则列表、命中与诊断"
        case .dns: return "DNS 查询与追踪"
        case .logs: return "运行日志（已脱敏）"
        case .writeRuntime: return "受控写：切换模式与策略组"
        case .writeConfig: return "受控写：加规则、改配置与回滚"
        case .writeProfile: return "受控写：切换配置与订阅导入/更新"
        case .writeModules: return "受控写：模块写/启停与远程更新"
        case .writeSwitches: return "受控写：MITM 改包与本地回环开关"
        case .writeConnection: return "受控写：断开/重连 VPN 与测速选最快"
        case .writeSkillMemory: return "受控写：skill 与长期记忆管理"
        }
    }

    var description: String {
        switch self {
        case .status: return "读取 VPN 状态、运行时长、内核版本、配置摘要与快照列表"
        case .traffic: return "读取实时速率、累计流量、扩展内存与活跃连接"
        case .proxies: return "读取策略组与节点列表，触发单节点延迟测试"
        case .rules: return "读取规则命中排行、规则列表与域名规则匹配诊断"
        case .dns: return "查询内核 DNS 解析结果、上游应答与缓存状态"
        case .logs: return "读取 App 日志与隧道内核日志尾部（默认脱敏）"
        case .writeRuntime: return "提交切换出站模式或策略组节点提案（必须人工确认后才生效）"
        case .writeConfig: return "提交新增分流规则、编辑配置或快照回滚提案（走全量校验+预览确认）"
        case .writeProfile: return "提交切换配置档案、导入订阅（URL 须用户提供）或更新已保存订阅提案，确认后生效并留快照"
        case .writeModules: return "提交写模块、模块启停、远程模块手动更新提案，确认后生效、重连验证"
        case .writeSwitches: return "提交 MITM 改包开关、本地回环开关变更提案，确认后生效"
        case .writeConnection: return "提交断开/重连 VPN、策略组测速选最快节点提案，测速结果预览后确认"
        case .writeSkillMemory: return "提交新增/编辑/删除 skill、作废台账结论提案，确认后生效"
        }
    }
}

struct ToolAccessPolicy: Equatable, Codable, Sendable {
    /// MCP 侧开放的权限域。0.5.8 新增受控写域默认关，用户在 MCP 页逐项开。
    var enabledScopes: Set<ToolPermissionScope> = ToolAccessPolicy.defaultMCPScopes
    var maskSensitiveData: Bool = true
    /// App 内 AI 助手侧权限域（可选字段兼容旧存档；nil = 镜像 MCP 已开域 + 0.5.8 新受控写域）。
    /// AI 助手的新受控写默认可用，但全部走预览+手动确认，skill 不得绕过。
    var aiEnabledScopes: Set<ToolPermissionScope>?

    static let newWriteScopes: Set<ToolPermissionScope> = [
        .writeProfile, .writeModules, .writeSwitches, .writeConnection, .writeSkillMemory,
    ]
    static var defaultMCPScopes: Set<ToolPermissionScope> {
        Set(ToolPermissionScope.allCases).subtracting(newWriteScopes)
    }

    func allows(_ scope: ToolPermissionScope) -> Bool {
        enabledScopes.contains(scope)
    }

    func allows(_ scope: ToolPermissionScope, caller: ToolCallerKind) -> Bool {
        switch caller {
        case .mcp:
            return enabledScopes.contains(scope)
        case .aiAssistant:
            if let aiEnabledScopes { return aiEnabledScopes.contains(scope) }
            return enabledScopes.contains(scope) || Self.newWriteScopes.contains(scope)
        }
    }
}

// MARK: - 活动审计日志（不记录 Bearer 令牌与 API Key）

enum ToolCallerKind: String, Codable, Sendable {
    case mcp = "MCP"
    case aiAssistant = "AI 助手"
}

enum ToolActivityOutcome: String, Codable, Sendable {
    case ok
    case pending
    case denied
    case error
}

struct ToolActivityEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var timestamp: Date
    var caller: ToolCallerKind
    var toolName: String
    var argumentSummary: String
    var outcome: ToolActivityOutcome
    var detail: String
    var durationMs: Int
}

final class ToolActivityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ToolActivityEntry] = []
    private let maxEntries = 200
    private let fileURL: URL?
    var onChange: (([ToolActivityEntry]) -> Void)?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ToolActivityEntry].self, from: data) {
            entries = Array(decoded.prefix(maxEntries))
        }
    }

    func record(
        caller: ToolCallerKind,
        toolName: String,
        arguments: [String: Any],
        outcome: ToolActivityOutcome,
        detail: String,
        durationMs: Int
    ) {
        let entry = ToolActivityEntry(
            id: UUID(),
            timestamp: Date(),
            caller: caller,
            toolName: toolName,
            argumentSummary: Self.summarizeArguments(arguments),
            outcome: outcome,
            detail: SensitiveMasker.maskText(String(detail.prefix(240))),
            durationMs: max(0, durationMs)
        )
        let snapshot: [ToolActivityEntry]
        let callback: (([ToolActivityEntry]) -> Void)?
        lock.lock()
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        snapshot = entries
        callback = onChange
        lock.unlock()
        persist(snapshot)
        callback?(snapshot)
    }

    func list() -> [ToolActivityEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func clear() {
        let callback: (([ToolActivityEntry]) -> Void)?
        lock.lock()
        entries = []
        callback = onChange
        lock.unlock()
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        callback?([])
    }

    private func persist(_ items: [ToolActivityEntry]) {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func summarizeArguments(_ args: [String: Any]) -> String {
        guard !args.isEmpty else { return "{}" }
        let pairs = args.keys.sorted().map { key -> String in
            if key == "yaml" {
                let len = (args[key] as? String)?.utf8.count ?? 0
                return "yaml=(\(len)字节)"
            }
            let raw = "\(args[key] ?? "")"
            let safe = SensitiveMasker.maskText(String(raw.prefix(60)))
            return "\(key)=\(safe)"
        }
        return pairs.joined(separator: ", ")
    }
}

// MARK: - 统一工具定义与执行结果

struct AgentToolDefinition: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let title: String
    let description: String
    let scope: ToolPermissionScope
    let isWrite: Bool
    /// JSON Schema 字符串（同时兼容 MCP tools/list 与 OpenAI function calling）。
    let inputSchemaJSON: String

    func inputSchemaObject() -> [String: Any] {
        guard let data = inputSchemaJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["type": "object", "properties": [:]]
        }
        return obj
    }

    /// 导出为 MCP `tools/list` 条目。
    func mcpDescriptor() -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchemaObject(),
            "annotations": [
                "title": title,
                "readOnlyHint": !isWrite,
                "destructiveHint": false,
                "idempotentHint": !isWrite,
                "openWorldHint": false,
            ],
        ]
    }

    /// 导出为 OpenAI Chat Completions `tools` 条目。
    func openAIDescriptor() -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": inputSchemaObject(),
            ],
        ]
    }
}

struct AgentToolCallResult: Sendable {
    let isError: Bool
    let text: String
    let permissionDenied: Bool
    let proposalID: String?

    init(isError: Bool, text: String, permissionDenied: Bool, proposalID: String? = nil) {
        self.isError = isError
        self.text = text
        self.permissionDenied = permissionDenied
        self.proposalID = proposalID
    }
}

// MARK: - 运行时数据提供与受控执行协议

struct ToolRuntimeStatusSnapshot: Sendable {
    var vpnStatus: String
    var isConnected: Bool
    var connectedSeconds: Int?
    var coreVersion: String
    var activeProfileName: String
    var activeProfileNodeCount: Int
    var activeProfileGroupCount: Int
    var loopbackEnabled: Bool
    var controllerPort: UInt16
    var mitmEnabled: Bool = false
}

struct ToolProfileSummary: Sendable {
    var id: String
    var name: String
    var isActive: Bool
    var nodeCount: Int
    var groupCount: Int
    var byteCount: Int
    var sourceHost: String?
    var sourceURL: String?
    var updatedAtISO: String
}

struct ActiveProfileDetail: Sendable {
    var id: String
    var name: String
    var yaml: String
}

protocol AgentToolDataSource: Sendable {
    func runtimeStatus() async -> ToolRuntimeStatusSnapshot
    func profileSummaries() async -> [ToolProfileSummary]
    func activeProfileDetail() async -> ActiveProfileDetail?
    func fetchMode() async throws -> ProxyMode
    func fetchTraffic() async throws -> TrafficSnapshot
    func fetchMemory() async throws -> MemorySnapshot
    func fetchConnections() async throws -> ConnectionsSnapshot
    func fetchProxies() async throws -> ProxiesSnapshot
    func testNodeDelay(name: String, timeoutMs: Int) async throws -> Int
    func fetchRuleHits(limit: Int) async throws -> RuleHitsPage
    func fetchRules() async throws -> [RuleItem]
    func matchRule(host: String, port: Int) async throws -> RuleMatchResult
    func explainDNS(domain: String, type: String) async throws -> DNSExplainResult
    func queryDNS(domain: String, type: String) async throws -> DNSQueryResult
    func readLogs(source: String, maxLines: Int) async -> (appLog: String, tunnelLog: String)
    func moduleSummaries() async -> [[String: Any]]
    func saveModule(id: String, text: String, enable: Bool) async -> [String: Any]
    func setModuleEnabled(id: String, enabled: Bool) async -> [String: Any]

    // 以下写方法仅在用户手动确认 WriteProposal 后由 AgentToolRegistry.confirmProposal 调用
    func applySetMode(_ mode: ProxyMode) async throws
    func applySelectProxy(group: String, node: String) async throws
    func applyUpdatedConfig(
        profileID: String,
        newName: String,
        newYAML: String,
        reconnectIfConnected: Bool
    ) async throws
    // 0.5.8 受控写扩容执行（仅确认提案后调用）
    func applySwitchProfile(profileID: String) async throws
    func applyImportSubscription(url: String, name: String) async throws -> String
    func applyUpdateSubscription(profileID: String) async throws -> String
    func applyUpdateRemoteModule(id: String) async throws -> String
    func applySetMITMEnabled(_ enabled: Bool) async
    func applySetLoopbackEnabled(_ enabled: Bool) async
    func applySetVPNConnected(_ connected: Bool) async throws
    func applyUpsertSkill(_ skill: AgentSkill) async
    func applyDeleteSkill(id: String) async throws
    func applyInvalidateLedger(query: String, evidence: String) async -> Int
    func ledgerMatchCount(query: String) async -> Int
}

// MARK: - 共用工具注册表（只读工具 + 受控写提案工具，供 MCP 与 App 内 AI 助手共用；写工具全部预览确认）

final class AgentToolRegistry: @unchecked Sendable {
    static let allDefinitions: [AgentToolDefinition] = [
        // --- 只读工具 ---
        AgentToolDefinition(
            name: "get_connection_status",
            title: "获取连接状态",
            description: "获取梦屿当前 VPN 连接状态、运行时长、出站模式、内核版本、扩展内存占用与当前启用配置摘要。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_profiles_summary",
            title: "获取配置列表摘要",
            description: "列出已保存的所有配置档案（名称、节点数、策略组数、字节数、更新时间、来源域名；订阅链接自动脱敏）。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_traffic_stats",
            title: "获取流量与内存统计",
            description: "获取内核当前实时上下行速率、本次会话累计流量、活跃连接数与隧道扩展物理内存占用。",
            scope: .traffic,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_active_connections",
            title: "获取活跃连接",
            description: "列出当前内核活跃连接（支持按域名/规则/出口筛选并限制条数）以及按出口聚合的流量统计。",
            scope: .traffic,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"可选关键词，按域名/规则/出口过滤"},"limit":{"type":"integer","description":"最多返回条数，默认 40，上限 200"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_proxy_groups",
            title: "获取策略组与节点延迟",
            description: "获取当前生效的策略组、当前选中节点、可选成员及其最近延迟（可指定 group 名称只看单组）。",
            scope: .proxies,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"group":{"type":"string","description":"可选策略组名称，留空返回全部策略组"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "test_node_delay",
            title: "测速单个节点",
            description: "对指定节点执行一次真实连通性延迟测速，返回毫秒延迟（只读诊断，不会切换当前选中节点）。",
            scope: .proxies,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"name":{"type":"string","description":"节点名称"},"timeout_ms":{"type":"integer","description":"超时毫秒数，默认 5000"}},"required":["name"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_rule_hits",
            title: "获取规则命中排行",
            description: "获取本次会话中实际被命中的分流规则及命中次数排行。",
            scope: .rules,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"limit":{"type":"integer","description":"最多返回条数，默认 50，上限 200"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_rules",
            title: "获取已加载分流规则",
            description: "列出当前内核加载的分流规则，支持按关键词过滤规则类型、域名/CIDR 或目标策略。",
            scope: .rules,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"可选筛选关键词"},"limit":{"type":"integer","description":"最多返回条数，默认 80，上限 300"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "match_rule",
            title: "规则匹配诊断",
            description: "测试指定域名或 IP 在当前配置下会命中哪条规则、目标策略与完整出站链路。",
            scope: .rules,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"host":{"type":"string","description":"待诊断的域名或 IP"},"port":{"type":"integer","description":"目标端口，默认 443"}},"required":["host"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "explain_dns",
            title: "DNS 查询与上游追踪",
            description: "通过内核 DNS 解析器查询域名记录，返回应答 IP、实际应答上游 DNS、候选上游与缓存命中状态。",
            scope: .dns,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"domain":{"type":"string","description":"待查询域名"},"type":{"type":"string","description":"记录类型：A / AAAA / HTTPS / CNAME / TXT，默认 A"}},"required":["domain"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_logs",
            title: "获取运行日志",
            description: "读取主 App 日志或隧道内核日志的最近若干行（开启脱敏时自动遮蔽凭据与订阅链接）。",
            scope: .logs,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"source":{"type":"string","enum":["app","tunnel","both"],"description":"日志来源，默认 both"},"max_lines":{"type":"integer","description":"每个来源最多返回行数，默认 80，上限 300；原文过长时用 offset 分段按需读取，不硬截断丢弃"},"offset":{"type":"integer","description":"从尾部往前跳过的行数，默认 0，分段读更早日志"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "analyze_ad_traffic",
            title: "抓包分析广告/追踪域名",
            description: "连接级抓包去广告：分析当前活跃连接的域名/规则/流量，识别广告与追踪域名并给出 REJECT 拦截规则建议（只分析不生效，生效需再走 propose_add_rules 预览确认）。只能看到连接元数据，看不到 HTTPS 正文；与内容同域混排的广告（如 YouTube 信息流广告）域名级拦截无效，结果中会注明。",
            scope: .traffic,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "list_config_snapshots",
            title: "获取配置回滚快照列表",
            description: "列出历次受控修改配置前自动保存的快照（含 snapshot_id、配置名、原因、时间与节点数），供回滚使用。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_write_proposal_status",
            title: "查询写提案确认状态",
            description: "查询已提交的受控写提案当前状态（pending 待确认 / applied 已生效 / rejected 已拒绝 / failed 失败）。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"proposal_id":{"type":"string","description":"写提案 ID，例如 chg-1a2b3c4d"}},"required":["proposal_id"],"additionalProperties":false}"#
        ),

        AgentToolDefinition(
            name: "list_modules",
            title: "列出改包模块",
            description: "列出梦屿模块与 MITM 改包状态：模块名、启用状态、URL/Body 改写与脚本数量、MITM 域名、CA 是否已生成、改包开关。写模块前先查，避免重复创建。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_mitm_capture",
            title: "读取 MITM 抓包记录",
            description: "读取最近的 MITM 抓包记录（[mitm] 日志：方法、URL、状态、字节、已应用改写、JSON 响应样本脱敏截断）。写去广告模块前先让用户打开目标 App 产生流量，再用本工具看真实接口与广告字段；改完启用后用本工具验证改写是否命中。",
            scope: .logs,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"limit":{"type":"integer","description":"最多返回样本条数，默认 30，上限 100；同类失败做去重汇总计数，样本保留原文"}},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "get_tsubasa_status",
            title: "获取 Tsubasa 协议节点状态",
            description: "列出当前启用配置中的所有 Tsubasa 协议节点、传输参数（transport/obfs/look/also/ports/via，密码已脱敏）及旁路 SOCKS5 监听端口分配情况。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),

        // --- 受控写提案工具（5 个：全部必须经预览 + 用户手动确认才生效，绝不静默直写） ---
        AgentToolDefinition(
            name: "propose_set_mode",
            title: "提议切换出站模式",
            description: "提交切换出站模式（rule / global / direct）的变更预览，需用户在梦屿 App 内确认后生效。",
            scope: .writeRuntime,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"mode":{"type":"string","enum":["rule","global","direct"],"description":"目标出站模式"}},"required":["mode"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_select_proxy",
            title: "提议切换策略组节点",
            description: "提交切换指定手动选择（Selector）策略组当前节点的变更预览，校验合法后需用户在 App 内确认生效。",
            scope: .writeRuntime,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"group":{"type":"string","description":"策略组名称，如 Proxy"},"node":{"type":"string","description":"该策略组内的目标节点名"}},"required":["group","node"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_add_rules",
            title: "提议添加分流规则",
            description: "向当前配置 YAML 的 rules 顶部插入一条或多条 Clash 分流规则（如 DOMAIN-SUFFIX,icloud.com,DIRECT），自动走全量语法与配置预检校验并生成 Diff 预览，用户确认后自动备份快照并生效。",
            scope: .writeConfig,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"rules":{"type":"array","items":{"type":"string"},"description":"待添加的 Clash 规则数组，例如 ["DOMAIN-SUFFIX,icloud.com,DIRECT"]"},"reason":{"type":"string","description":"可选变更说明"}},"required":["rules"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_update_config",
            title: "提议修改当前配置 YAML",
            description: "提交完整的目标 Clash YAML 更新当前配置，强制走与手动导入完全相同的 ConfigStore + ConfigInspect 校验管道并生成脱敏 Diff 预览，用户确认后自动备份快照并生效。",
            scope: .writeConfig,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"yaml":{"type":"string","description":"完整的目标 Clash YAML 正文"},"name":{"type":"string","description":"可选新配置名称，留空保持原名"},"reason":{"type":"string","description":"可选变更说明"}},"required":["yaml"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "write_module",
            title: "写改包模块",
            description: "提交保存梦屿改包模块的提案（Surge 风格子集：[URL Rewrite] reject/reject-dict/reject-array/redirect、[Body Rewrite] json-del/json-set/regex-replace、[Script]+[Script Code 名称] JS 用 $response/$done（binary 脚本 $response.body 为 Uint8Array、兼容 bodyBase64，console.log 回传隧道日志，$done({}) 保持原响应）、[MITM] hostname 清单）。enable=true 表示确认后保存并启用。全部走预览+用户手动确认，确认后回读 list_modules 核对并提示断开重连验证。先用 get_mitm_capture 看真实流量再写，不要凭空编域名。",
            scope: .writeModules,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string","description":"模块 ID，英文小写加连字符，如 bilibili-adblock"},"text":{"type":"string","description":"模块全文，含 #!name= 与各段"},"enable":{"type":"boolean","description":"是否直接启用，仅用户明确要求自动化时传 true"}},"required":["id","text"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "set_module_enabled",
            title: "启用/停用模块",
            description: "提交启用或停用已保存改包模块的提案，预览+用户手动确认后生效；确认后回读 list_modules 核对，变更需断开重连 VPN 生效。",
            scope: .writeModules,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string"},"enabled":{"type":"boolean"}},"required":["id","enabled"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_rollback_config",
            title: "提议回滚配置到快照",
            description: "根据 list_config_snapshots 返回的 snapshot_id 生成回滚 Diff 预览，用户确认后自动备份当前版本并回滚恢复。",
            scope: .writeConfig,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"snapshot_id":{"type":"string","description":"目标快照 ID"}},"required":["snapshot_id"],"additionalProperties":false}"#
        ),

        // --- Skill 只读（正文按需加载） ---
        AgentToolDefinition(
            name: "list_skills",
            title: "列出可用 Skill",
            description: "列出已启用 skill 的名称与触发说明（不含正文）。任务匹配时用 load_skill 加载手册。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "load_skill",
            title: "加载 Skill 手册",
            description: "按 id 或名称加载 skill 手册正文并按手册流程推进。skill 只指导流程，不得绕过受控写确认与密钥打码。",
            scope: .status,
            isWrite: false,
            inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string","description":"skill id 或名称"}},"required":["id"],"additionalProperties":false}"#
        ),

        // --- 0.5.8 受控写扩容（预览 + 手动确认 + 快照/活动日志） ---
        AgentToolDefinition(
            name: "propose_switch_profile",
            title: "提议切换配置档案",
            description: "提交切换当前配置档案的提案（先 get_profiles_summary 拿 profile_id）。确认后切换并留回滚快照，提示重连生效。",
            scope: .writeProfile,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"profile_id":{"type":"string"}},"required":["profile_id"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_import_subscription",
            title: "提议导入订阅",
            description: "提交导入订阅提案。URL 必须由用户在本轮提供，不得静默抓新源或编造链接；预览只显示域名（脱敏），确认后下载校验保存并留快照。",
            scope: .writeProfile,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"url":{"type":"string","description":"用户提供的订阅 URL"},"name":{"type":"string","description":"可选配置名称"}},"required":["url"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_update_subscription",
            title: "提议更新订阅",
            description: "提交更新已保存订阅的提案（只用该配置已保存的订阅地址，不抓新源）。确认后下载校验，失败保留旧配置并显示原因。",
            scope: .writeProfile,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"profile_id":{"type":"string"}},"required":["profile_id"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_update_remote_module",
            title: "提议更新远程模块",
            description: "提交手动更新远程模块的提案。确认后拉取更新，失败保留旧版并显示原因；更新后提示断开重连验证。",
            scope: .writeModules,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"id":{"type":"string","description":"模块 ID"}},"required":["id"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_set_mitm_enabled",
            title: "提议开关 MITM 改包",
            description: "提交打开/关闭 MITM 改包开关的提案，确认后生效，提示断开重连验证。",
            scope: .writeSwitches,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"enabled":{"type":"boolean"}},"required":["enabled"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_set_loopback_enabled",
            title: "提议开关本地回环",
            description: "提交打开/关闭本地回环（10.7.0.1）的提案，确认后生效，提示断开重连验证。",
            scope: .writeSwitches,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"enabled":{"type":"boolean"}},"required":["enabled"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_set_vpn_connected",
            title: "提议断开/重连 VPN",
            description: "提交断开或重新连接 VPN 的提案，用户确认后执行。重连用于让模块/配置变更生效。",
            scope: .writeConnection,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"connected":{"type":"boolean","description":"true=连接/重连，false=断开"}},"required":["connected"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_fastest_proxy",
            title: "提议测速选最快节点",
            description: "对指定 Selector 策略组成员逐个测速，把测速结果与最快节点做成预览提案，用户确认后才切换。",
            scope: .writeConnection,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"group":{"type":"string","description":"策略组名称"}},"required":["group"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_manage_skill",
            title: "提议管理 Skill",
            description: "提交新增/编辑/删除用户 skill 的提案（action=upsert/delete）。手册不得含真实凭据；内置 skill 不可删。确认后生效。",
            scope: .writeSkillMemory,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"action":{"type":"string","enum":["upsert","delete"]},"id":{"type":"string"},"name":{"type":"string"},"trigger":{"type":"string","description":"触发说明"},"body":{"type":"string","description":"手册正文"},"enabled":{"type":"boolean"}},"required":["action","id"],"additionalProperties":false}"#
        ),
        AgentToolDefinition(
            name: "propose_invalidate_ledger",
            title: "提议作废台账结论",
            description: "新证据推翻旧台账/长期记忆结论时，提交作废提案：query 为匹配关键词，evidence 写明被什么新证据推翻。确认后作废条目不再注入上下文。",
            scope: .writeSkillMemory,
            isWrite: true,
            inputSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string"},"evidence":{"type":"string"}},"required":["query","evidence"],"additionalProperties":false}"#
        ),
    ]

    private let dataSource: any AgentToolDataSource
    private let policyProvider: @Sendable () -> ToolAccessPolicy
    let activityLog: ToolActivityLog
    let proposalStore: WriteProposalStore
    let snapshotStore: ConfigSnapshotStore
    var onChangeNotice: ((ChangeNotice) -> Void)?
    private let confirmLock = NSLock()
    private var confirmingProposalIDs: Set<String> = []

    init(
        dataSource: any AgentToolDataSource,
        policyProvider: @escaping @Sendable () -> ToolAccessPolicy,
        activityLog: ToolActivityLog,
        proposalStore: WriteProposalStore = WriteProposalStore(),
        snapshotStore: ConfigSnapshotStore = ConfigSnapshotStore(directory: ConfigSnapshotStore.defaultDirectory())
    ) {
        self.dataSource = dataSource
        self.policyProvider = policyProvider
        self.activityLog = activityLog
        self.proposalStore = proposalStore
        self.snapshotStore = snapshotStore
    }

    func availableDefinitions(caller: ToolCallerKind = .mcp) -> [AgentToolDefinition] {
        let policy = policyProvider()
        return Self.allDefinitions.filter { policy.allows($0.scope, caller: caller) }
    }

    func callTool(
        name: String,
        arguments: [String: Any],
        caller: ToolCallerKind
    ) async -> AgentToolCallResult {
        let started = Date()
        guard let def = Self.allDefinitions.first(where: { $0.name == name }) else {
            let msg = "未知工具：\(name)"
            activityLog.record(
                caller: caller, toolName: name, arguments: arguments,
                outcome: .error, detail: msg, durationMs: elapsedMs(since: started)
            )
            return AgentToolCallResult(isError: true, text: msg, permissionDenied: false)
        }

        let policy = policyProvider()
        guard policy.allows(def.scope, caller: caller) else {
            let msg = caller == .mcp
                ? "权限被拒绝：MCP 当前未开放「\(def.scope.title)」权限（新受控写默认关），请在梦屿「工具 → MCP 服务」中逐项开启。"
                : "权限被拒绝：当前未开放「\(def.scope.title)」权限，请在梦屿「工具 → MCP 服务」中开启。"
            activityLog.record(
                caller: caller, toolName: name, arguments: arguments,
                outcome: .denied, detail: msg, durationMs: elapsedMs(since: started)
            )
            return AgentToolCallResult(isError: true, text: msg, permissionDenied: true)
        }

        do {
            if def.isWrite {
                let proposal = try await buildWriteProposal(
                    name: name,
                    arguments: arguments,
                    caller: caller,
                    mask: policy.maskSensitiveData
                )
                try Task.checkCancellation()
                proposalStore.enqueue(proposal)
                let responseObj: [String: Any] = [
                    "status": "pending_confirmation",
                    "proposalId": proposal.id,
                    "title": proposal.title,
                    "summary": proposal.summary,
                    "validation": proposal.validationSummary,
                    "diffPreview": proposal.diffPreview,
                    "message": "已生成变更预览，等待用户在梦屿 App 内确认后才会生效；请勿假定已生效。确认后须回读状态核对并提示断开重连验证；pending 时停下等确认，不要反复轮询。",
                ]
                let text = encodeJSON(responseObj)
                activityLog.record(
                    caller: caller, toolName: name, arguments: arguments,
                    outcome: .pending, detail: "待确认 \(proposal.id)：\(proposal.title)",
                    durationMs: elapsedMs(since: started)
                )
                return AgentToolCallResult(
                    isError: false, text: text, permissionDenied: false, proposalID: proposal.id)
            }

            let payload = try await executeReadTool(name: name, arguments: arguments, mask: policy.maskSensitiveData)
            let jsonText = encodeJSON(payload)
            let finalText = policy.maskSensitiveData ? SensitiveMasker.maskText(jsonText) : jsonText
            activityLog.record(
                caller: caller, toolName: name, arguments: arguments,
                outcome: .ok, detail: "返回 \(finalText.count) 字", durationMs: elapsedMs(since: started)
            )
            return AgentToolCallResult(isError: false, text: finalText, permissionDenied: false)
        } catch {
            let msg = error.localizedDescription
            activityLog.record(
                caller: caller, toolName: name, arguments: arguments,
                outcome: .error, detail: msg, durationMs: elapsedMs(since: started)
            )
            return AgentToolCallResult(isError: true, text: "调用失败：\(msg)", permissionDenied: false)
        }
    }

    // MARK: - 人工确认/拒绝执行（仅由 App UI 按钮调用，绝不对 MCP / AI 直接暴露）

    func confirmProposal(id: String, reconnectIfConnected: Bool = true) async throws -> WriteProposal {
        let started = Date()
        let acquired = confirmLock.withLock { confirmingProposalIDs.insert(id).inserted }
        guard acquired else {
            throw ClashAPIError.invalidPayload("提案 \(id) 正在执行确认，请勿重复操作")
        }
        defer {
            confirmLock.withLock { _ = confirmingProposalIDs.remove(id) }
        }
        guard let proposal = proposalStore.proposal(id: id) else {
            throw ClashAPIError.invalidPayload("未找到提案 \(id)")
        }
        guard proposal.status == .pending else {
            throw ClashAPIError.invalidPayload("提案 \(id) 当前状态为「\(proposal.status.displayTitle)」，不能重复执行")
        }

        do {
            var backupSnapshotID: String?
            var noticeDetail = proposal.summary

            switch proposal.action {
            case .setMode(_, let targetMode):
                try await dataSource.applySetMode(targetMode)
                noticeDetail = "出站模式已切换为「\(targetMode.title)」"

            case .selectProxy(let group, _, let targetNode):
                try await dataSource.applySelectProxy(group: group, node: targetNode)
                noticeDetail = "策略组「\(group)」已切换至「\(targetNode)」"

            case .updateConfig(let profileID, let oldName, let newName, let newYAML, let reason):
                // 执行前二次走同一套配置校验（纵深防御）
                _ = try ConfigYAMLTools.validateYAML(newYAML)
                if let current = await dataSource.activeProfileDetail() {
                    let snap = try snapshotStore.saveSnapshot(
                        profileID: current.id,
                        profileName: current.name,
                        yaml: current.yaml,
                        reason: "修改前自动备份（\(reason)）"
                    )
                    backupSnapshotID = snap.id
                }
                try await dataSource.applyUpdatedConfig(
                    profileID: profileID,
                    newName: newName.isEmpty ? oldName : newName,
                    newYAML: newYAML,
                    reconnectIfConnected: reconnectIfConnected
                )
                noticeDetail = "已更新配置「\(newName.isEmpty ? oldName : newName)」，已自动保存回滚快照"

            case .rollbackConfig(_, let profileID, let profileName, let restoredYAML):
                _ = try ConfigYAMLTools.validateYAML(restoredYAML)
                if let current = await dataSource.activeProfileDetail() {
                    let snap = try snapshotStore.saveSnapshot(
                        profileID: current.id,
                        profileName: current.name,
                        yaml: current.yaml,
                        reason: "回滚前自动备份"
                    )
                    backupSnapshotID = snap.id
                }
                try await dataSource.applyUpdatedConfig(
                    profileID: profileID,
                    newName: profileName,
                    newYAML: restoredYAML,
                    reconnectIfConnected: reconnectIfConnected
                )
                noticeDetail = "已回滚配置「\(profileName)」到选定快照"

            case .switchProfile(let profileID, _, let toName):
                if let current = await dataSource.activeProfileDetail() {
                    let snap = try snapshotStore.saveSnapshot(
                        profileID: current.id, profileName: current.name,
                        yaml: current.yaml, reason: "切换配置前自动备份")
                    backupSnapshotID = snap.id
                }
                try await dataSource.applySwitchProfile(profileID: profileID)
                noticeDetail = "已切换到配置「\(toName)」，已留回滚快照；断开重连后生效"

            case .importSubscription(let url, let name):
                if let current = await dataSource.activeProfileDetail() {
                    let snap = try snapshotStore.saveSnapshot(
                        profileID: current.id, profileName: current.name,
                        yaml: current.yaml, reason: "导入订阅前自动备份")
                    backupSnapshotID = snap.id
                }
                noticeDetail = try await dataSource.applyImportSubscription(url: url, name: name)

            case .updateSubscription(let profileID, _):
                if let current = await dataSource.activeProfileDetail() {
                    let snap = try snapshotStore.saveSnapshot(
                        profileID: current.id, profileName: current.name,
                        yaml: current.yaml, reason: "更新订阅前自动备份")
                    backupSnapshotID = snap.id
                }
                noticeDetail = try await dataSource.applyUpdateSubscription(profileID: profileID)

            case .writeModule(let id, let text, let enable):
                let result = await dataSource.saveModule(id: id, text: text, enable: enable)
                noticeDetail = "模块「\(result["name"] ?? id)」已保存\(enable ? "并启用，断开重连后改包生效" : "为未启用草稿")；请回读 list_modules 核对"

            case .setModuleEnabled(let id, let name, let enabled):
                let result = await dataSource.setModuleEnabled(id: id, enabled: enabled)
                guard (result["exists"] as? Bool) == true else {
                    throw ClashAPIError.invalidPayload("模块「\(name)」不存在，启停未执行")
                }
                noticeDetail = "模块「\(name)」已\(enabled ? "启用" : "停用")，断开重连后生效"

            case .updateRemoteModule(let id, _):
                noticeDetail = try await dataSource.applyUpdateRemoteModule(id: id)

            case .setMITMEnabled(let enabled):
                await dataSource.applySetMITMEnabled(enabled)
                noticeDetail = "MITM 改包开关已\(enabled ? "打开" : "关闭")，断开重连后生效"

            case .setLoopbackEnabled(let enabled):
                await dataSource.applySetLoopbackEnabled(enabled)
                noticeDetail = "本地回环已\(enabled ? "打开" : "关闭")，断开重连后生效"

            case .setVPNConnected(let connected):
                try await dataSource.applySetVPNConnected(connected)
                noticeDetail = connected ? "已发起 VPN 连接/重连" : "已断开 VPN"

            case .upsertSkill(let skill):
                await dataSource.applyUpsertSkill(skill)
                noticeDetail = "Skill「\(skill.name)」已保存\(skill.enabled ? "并启用" : "（未启用）")"

            case .deleteSkill(let id, let name):
                try await dataSource.applyDeleteSkill(id: id)
                noticeDetail = "Skill「\(name)」已删除"

            case .invalidateLedger(let query, let evidence):
                let count = await dataSource.applyInvalidateLedger(query: query, evidence: evidence)
                noticeDetail = "已作废 \(count) 条与「\(query)」匹配的旧结论，不再注入上下文"
            }

            let updated = proposalStore.markApplied(id: id, snapshotIDBeforeApply: backupSnapshotID) ?? proposal
            activityLog.record(
                caller: proposal.caller,
                toolName: "\(proposal.toolName)#confirm",
                arguments: ["proposal_id": id],
                outcome: .ok,
                detail: "用户确认生效：\(noticeDetail)",
                durationMs: elapsedMs(since: started)
            )
            onChangeNotice?(ChangeNotice(
                title: proposal.title,
                detail: noticeDetail,
                isRollbackAvailable: backupSnapshotID != nil,
                snapshotID: backupSnapshotID
            ))
            return updated
        } catch {
            let msg = error.localizedDescription
            proposalStore.markFailed(id: id, error: msg)
            activityLog.record(
                caller: proposal.caller,
                toolName: "\(proposal.toolName)#confirm",
                arguments: ["proposal_id": id],
                outcome: .error,
                detail: "确认执行失败：\(msg)",
                durationMs: elapsedMs(since: started)
            )
            throw error
        }
    }

    func rejectProposal(id: String) {
        guard let proposal = proposalStore.proposal(id: id), proposal.status == .pending else { return }
        proposalStore.markRejected(id: id)
        activityLog.record(
            caller: proposal.caller,
            toolName: "\(proposal.toolName)#reject",
            arguments: ["proposal_id": id],
            outcome: .denied,
            detail: "用户拒绝了变更提案「\(proposal.title)」",
            durationMs: 0
        )
    }

    // MARK: - 模块写提案校验（保存/启停全部走预览确认，不再直写）

    private func validateModuleText(id: String, text: String) throws -> MengYuModule {
        let parsed = ModuleEngine.parse(id: id, text: text)
        if parsed.mitmHostnames.isEmpty
            && (!parsed.urlRewrites.isEmpty || !parsed.bodyRewrites.isEmpty
                || !parsed.scripts.isEmpty) {
            throw ClashAPIError.invalidPayload(
                "模块含改写/脚本但缺 [MITM] hostname 清单，改包不会生效；补上目标域名再保存。")
        }
        return parsed
    }

    // MARK: - 写提案构造与校验（不产生任何副作用）

    private func buildWriteProposal(
        name: String,
        arguments: [String: Any],
        caller: ToolCallerKind,
        mask: Bool
    ) async throws -> WriteProposal {
        let proposalID = WriteProposalStore.makeProposalID()
        switch name {
        case "propose_set_mode":
            guard let raw = (arguments["mode"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let target = ProxyMode(rawValue: raw) else {
                throw ClashAPIError.invalidPayload("mode 必须是 rule / global / direct")
            }
            let currentMode = try await dataSource.fetchMode()
            return WriteProposal(
                id: proposalID,
                caller: caller,
                toolName: name,
                title: "切换出站模式为「\(target.title)」",
                summary: "将实时出站模式从「\(currentMode.title)」切换为「\(target.title)」（立即生效，不断开 VPN）。",
                validationSummary: "运行态校验通过（内核在线）",
                diffPreview: "- mode: \(currentMode.rawValue) (\(currentMode.title))\n+ mode: \(target.rawValue) (\(target.title))",
                action: .setMode(from: currentMode, to: target),
                createdAt: Date(),
                status: .pending
            )

        case "propose_select_proxy":
            guard let groupName = (arguments["group"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !groupName.isEmpty,
                  let nodeName = (arguments["node"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !nodeName.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 group 或 node")
            }
            let snap = try await dataSource.fetchProxies()
            guard let group = snap.groups.first(where: { $0.name == groupName }) else {
                throw ClashAPIError.invalidPayload("未找到策略组「\(groupName)」")
            }
            guard group.isSelectable else {
                throw ClashAPIError.invalidPayload("策略组「\(groupName)」类型为 \(group.typeDisplayName)，仅手动选择（Selector）组支持切换节点")
            }
            guard group.all.contains(nodeName) else {
                throw ClashAPIError.invalidPayload("策略组「\(groupName)」中不存在节点「\(nodeName)」")
            }
            return WriteProposal(
                id: proposalID,
                caller: caller,
                toolName: name,
                title: "切换策略组「\(groupName)」",
                summary: "将策略组「\(groupName)」当前节点从「\(group.now)」切换至「\(nodeName)」（立即生效，不断开 VPN）。",
                validationSummary: "运行态校验通过：Selector 组存在且目标节点在候选列表中",
                diffPreview: "- \(groupName): \(group.now)\n+ \(groupName): \(nodeName)",
                action: .selectProxy(group: groupName, from: group.now, to: nodeName),
                createdAt: Date(),
                status: .pending
            )

        case "propose_add_rules":
            let rawRules: [String]
            if let arr = arguments["rules"] as? [String] {
                rawRules = arr
            } else if let anyArr = arguments["rules"] as? [Any] {
                rawRules = anyArr.compactMap { $0 as? String }
            } else {
                throw ClashAPIError.invalidPayload("缺少必需参数 rules（字符串数组）")
            }
            guard let current = await dataSource.activeProfileDetail() else {
                throw ClashAPIError.invalidPayload("当前没有已启用的配置档案")
            }
            let (updatedYAML, addedRules, validation) = try ConfigYAMLTools.insertRules(
                into: current.yaml, rawRules: rawRules)
            let reason = (arguments["reason"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let finalReason = (reason?.isEmpty == false) ? reason! : "新增 \(addedRules.count) 条分流规则"
            let diff = ConfigYAMLTools.unifiedDiffPreview(
                oldText: current.yaml, newText: updatedYAML, maskSensitive: mask)
            return WriteProposal(
                id: proposalID,
                caller: caller,
                toolName: name,
                title: "添加 \(addedRules.count) 条分流规则",
                summary: "向配置「\(current.name)」的 rules 顶部插入 \(addedRules.count) 条规则：\(addedRules.joined(separator: "；"))。确认后将先自动保存回滚快照。",
                validationSummary: "配置预检通过：\(validation.summary)",
                diffPreview: diff,
                action: .updateConfig(
                    profileID: current.id,
                    profileName: current.name,
                    newName: current.name,
                    newYAML: updatedYAML,
                    reason: finalReason
                ),
                createdAt: Date(),
                status: .pending
            )

        case "propose_update_config":
            guard let newRawYAML = arguments["yaml"] as? String,
                  !newRawYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 yaml")
            }
            guard let current = await dataSource.activeProfileDetail() else {
                throw ClashAPIError.invalidPayload("当前没有已启用的配置档案")
            }
            let validation = try ConfigYAMLTools.validateYAML(newRawYAML)
            let requestedName = (arguments["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let targetName = (requestedName?.isEmpty == false) ? requestedName! : current.name
            let reason = (arguments["reason"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let finalReason = (reason?.isEmpty == false) ? reason! : "受控更新配置 YAML"
            let diff = ConfigYAMLTools.unifiedDiffPreview(
                oldText: current.yaml, newText: validation.normalizedYAML, maskSensitive: mask)
            return WriteProposal(
                id: proposalID,
                caller: caller,
                toolName: name,
                title: "修改配置「\(targetName)」",
                summary: "更新配置「\(targetName)」（\(validation.nodeCount) 节点 · \(validation.groupCount) 策略组 · \(validation.byteCount) 字节）。确认后将先自动保存回滚快照。",
                validationSummary: "配置预检通过：\(validation.summary)",
                diffPreview: diff,
                action: .updateConfig(
                    profileID: current.id,
                    profileName: current.name,
                    newName: targetName,
                    newYAML: validation.normalizedYAML,
                    reason: finalReason
                ),
                createdAt: Date(),
                status: .pending
            )

        case "propose_rollback_config":
            guard let snapshotID = (arguments["snapshot_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !snapshotID.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 snapshot_id")
            }
            guard let (meta, snapYAML) = snapshotStore.readYAML(for: snapshotID) else {
                throw ClashAPIError.invalidPayload("未找到快照 \(snapshotID)")
            }
            guard let current = await dataSource.activeProfileDetail() else {
                throw ClashAPIError.invalidPayload("当前没有已启用的配置档案")
            }
            let validation = try ConfigYAMLTools.validateYAML(snapYAML)
            let diff = ConfigYAMLTools.unifiedDiffPreview(
                oldText: current.yaml, newText: validation.normalizedYAML, maskSensitive: mask)
            return WriteProposal(
                id: proposalID,
                caller: caller,
                toolName: name,
                title: "回滚配置「\(current.name)」",
                summary: "将配置「\(current.name)」回滚到快照（原因：\(meta.reason)）。确认前会再自动备份当前版本。",
                validationSummary: "快照预检通过：\(validation.summary)",
                diffPreview: diff,
                action: .rollbackConfig(
                    snapshotID: snapshotID,
                    profileID: current.id,
                    profileName: current.name,
                    restoredYAML: validation.normalizedYAML
                ),
                createdAt: Date(),
                status: .pending
            )

        case "write_module":
            guard let id = (arguments["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                  let text = arguments["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 id 或 text")
            }
            let parsed = try validateModuleText(id: id, text: text)
            let enable = (arguments["enable"] as? Bool) ?? false
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "保存模块「\(parsed.name)」\(enable ? "并启用" : "（草稿）")",
                summary: "保存模块 \(id)（URL重写 \(parsed.urlRewrites.count) · Body改写 \(parsed.bodyRewrites.count) · 脚本 \(parsed.scripts.count) · MITM域名 \(parsed.mitmHostnames.joined(separator: ", "))）。确认后\(enable ? "启用并打开改包开关，断开重连生效" : "保存为未启用草稿")。",
                validationSummary: parsed.parseErrors.isEmpty
                    ? "模块解析通过" : "解析提示：\(parsed.parseErrors.joined(separator: "；"))",
                diffPreview: String(SensitiveMasker.maskText(text).prefix(4000)),
                action: .writeModule(id: id, text: text, enable: enable),
                createdAt: Date(), status: .pending)

        case "set_module_enabled":
            guard let id = (arguments["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                  let enabled = arguments["enabled"] as? Bool else {
                throw ClashAPIError.invalidPayload("缺少必需参数 id 或 enabled")
            }
            let modules = await dataSource.moduleSummaries()
            guard let row = modules.first(where: { ($0["id"] as? String) == id }) else {
                throw ClashAPIError.invalidPayload("未找到模块 \(id)，先 list_modules 核对")
            }
            let moduleName = (row["name"] as? String) ?? id
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "\(enabled ? "启用" : "停用")模块「\(moduleName)」",
                summary: "确认后\(enabled ? "启用" : "停用")模块 \(id)，断开重连 VPN 后生效。",
                validationSummary: "模块存在校验通过",
                diffPreview: "- \(id) enabled=\((row["enabled"] as? Bool) ?? false)\n+ \(id) enabled=\(enabled)",
                action: .setModuleEnabled(id: id, name: moduleName, enabled: enabled),
                createdAt: Date(), status: .pending)

        case "propose_switch_profile":
            guard let profileID = (arguments["profile_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !profileID.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 profile_id")
            }
            let profiles = await dataSource.profileSummaries()
            guard let target = profiles.first(where: { $0.id == profileID }) else {
                throw ClashAPIError.invalidPayload("未找到配置档案 \(profileID)，先 get_profiles_summary 核对")
            }
            let currentName = profiles.first(where: { $0.isActive })?.name ?? "（无）"
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "切换配置到「\(target.name)」",
                summary: "从「\(currentName)」切换到「\(target.name)」（\(target.nodeCount) 节点 · \(target.groupCount) 策略组）。确认前自动留回滚快照，断开重连后生效。",
                validationSummary: "配置档案存在校验通过",
                diffPreview: "- 当前配置: \(currentName)\n+ 当前配置: \(target.name)",
                action: .switchProfile(profileID: profileID, fromName: currentName, toName: target.name),
                createdAt: Date(), status: .pending)

        case "propose_import_subscription":
            guard let urlText = (arguments["url"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: urlText),
                  url.scheme == "http" || url.scheme == "https",
                  let host = url.host else {
                throw ClashAPIError.invalidPayload("url 必须是用户提供的合法 http(s) 订阅链接")
            }
            let profileName = ((arguments["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? host
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "导入订阅「\(profileName)」",
                summary: "从 \(host) 导入订阅并保存为配置「\(profileName)」（链接脱敏预览，不回显 token）。确认前自动留快照，下载校验失败不落盘并显示原因。",
                validationSummary: "URL 格式校验通过（内容在确认后下载校验）",
                diffPreview: "+ 订阅来源: \(SensitiveMasker.maskURL(urlText))\n+ 配置名称: \(profileName)",
                action: .importSubscription(url: urlText, name: profileName),
                createdAt: Date(), status: .pending)

        case "propose_update_subscription":
            guard let profileID = (arguments["profile_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !profileID.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 profile_id")
            }
            let profiles = await dataSource.profileSummaries()
            guard let target = profiles.first(where: { $0.id == profileID }) else {
                throw ClashAPIError.invalidPayload("未找到配置档案 \(profileID)")
            }
            guard let saved = target.sourceURL, !saved.isEmpty else {
                throw ClashAPIError.invalidPayload("配置「\(target.name)」没有已保存的订阅地址，不能更新（不静默抓新源）")
            }
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "更新订阅「\(target.name)」",
                summary: "用已保存订阅地址（\(target.sourceHost ?? "未知域名")）更新「\(target.name)」。确认前自动留快照，失败保留旧配置并显示原因，断开重连后生效。",
                validationSummary: "已保存订阅地址校验通过",
                diffPreview: "  订阅来源: \(SensitiveMasker.maskURL(saved))\n  配置: \(target.name)（\(target.nodeCount) 节点）",
                action: .updateSubscription(profileID: profileID, profileName: target.name),
                createdAt: Date(), status: .pending)

        case "propose_update_remote_module":
            guard let id = (arguments["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 id")
            }
            let modules = await dataSource.moduleSummaries()
            guard let row = modules.first(where: { ($0["id"] as? String) == id }) else {
                throw ClashAPIError.invalidPayload("未找到模块 \(id)")
            }
            guard (row["isRemote"] as? Bool) == true else {
                throw ClashAPIError.invalidPayload("模块「\((row["name"] as? String) ?? id)」不是远程模块，没有可更新的来源链接")
            }
            let moduleName = (row["name"] as? String) ?? id
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "更新远程模块「\(moduleName)」",
                summary: "从已保存来源（\((row["remoteHost"] as? String) ?? "未知域名")）手动更新模块 \(id)。失败保留旧版并显示原因，更新后断开重连验证。",
                validationSummary: "远程模块校验通过",
                diffPreview: "  模块: \(moduleName)（\(id)）\n  来源: \((row["remoteHost"] as? String) ?? "?")",
                action: .updateRemoteModule(id: id, name: moduleName),
                createdAt: Date(), status: .pending)

        case "propose_set_mitm_enabled", "propose_set_loopback_enabled":
            guard let enabled = arguments["enabled"] as? Bool else {
                throw ClashAPIError.invalidPayload("缺少必需参数 enabled")
            }
            let status = await dataSource.runtimeStatus()
            let isMITM = name == "propose_set_mitm_enabled"
            let current = isMITM ? status.mitmEnabled : status.loopbackEnabled
            let label = isMITM ? "MITM 改包开关" : "本地回环（10.7.0.1）"
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "\(enabled ? "打开" : "关闭")\(label)",
                summary: "确认后\(label)将\(enabled ? "打开" : "关闭")，断开重连 VPN 后生效；确认后回读状态核对。",
                validationSummary: "当前状态已回读：\(current ? "开" : "关")",
                diffPreview: "- \(label): \(current ? "开" : "关")\n+ \(label): \(enabled ? "开" : "关")",
                action: isMITM ? .setMITMEnabled(enabled) : .setLoopbackEnabled(enabled),
                createdAt: Date(), status: .pending)

        case "propose_set_vpn_connected":
            guard let connected = arguments["connected"] as? Bool else {
                throw ClashAPIError.invalidPayload("缺少必需参数 connected")
            }
            let status = await dataSource.runtimeStatus()
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: connected ? "连接/重连 VPN" : "断开 VPN",
                summary: connected
                    ? "确认后用当前配置「\(status.activeProfileName)」发起连接（模块/配置变更随重连生效）。"
                    : "确认后断开 VPN，代理与改包随之停止。",
                validationSummary: "当前状态：\(status.vpnStatus)",
                diffPreview: "- VPN: \(status.vpnStatus)\n+ VPN: \(connected ? "连接" : "断开")",
                action: .setVPNConnected(connected),
                createdAt: Date(), status: .pending)

        case "propose_fastest_proxy":
            guard let groupName = (arguments["group"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !groupName.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 group")
            }
            let snap = try await dataSource.fetchProxies()
            guard let group = snap.groups.first(where: { $0.name == groupName }) else {
                throw ClashAPIError.invalidPayload("未找到策略组「\(groupName)」")
            }
            guard group.isSelectable else {
                throw ClashAPIError.invalidPayload("策略组「\(groupName)」不是手动选择（Selector）组，不能切换节点")
            }
            let candidates = Array(group.all.filter {
                !["DIRECT", "REJECT", "REJECT-DROP", "PASS"].contains($0.uppercased())
            }.prefix(30))
            guard !candidates.isEmpty else {
                throw ClashAPIError.invalidPayload("策略组「\(groupName)」没有可测速的节点成员")
            }
            let ds = dataSource
            let deadline = Date().addingTimeInterval(18)
            var results: [(name: String, delay: Int)] = []
            await withTaskGroup(of: (String, Int).self) { groupTask in
                var nextIdx = 0
                let concurrency = min(6, candidates.count)
                for _ in 0..<concurrency {
                    let node = candidates[nextIdx]
                    nextIdx += 1
                    groupTask.addTask {
                        let delay = (try? await ds.testNodeDelay(name: node, timeoutMs: 3500)) ?? 0
                        return (node, delay)
                    }
                }
                while let pair = await groupTask.next() {
                    results.append((pair.0, pair.1))
                    if Task.isCancelled || Date() >= deadline {
                        groupTask.cancelAll()
                        break
                    }
                    if nextIdx < candidates.count {
                        let node = candidates[nextIdx]
                        nextIdx += 1
                        groupTask.addTask {
                            let delay = (try? await ds.testNodeDelay(name: node, timeoutMs: 3500)) ?? 0
                            return (node, delay)
                        }
                    }
                }
            }
            try Task.checkCancellation()
            let reachable = results.filter { $0.delay > 0 }.sorted { $0.delay < $1.delay }
            guard let fastest = reachable.first else {
                throw ClashAPIError.invalidPayload(
                    "策略组「\(groupName)」\(results.count) 个节点测速全部失败，未生成切换提案；先查连接与节点状态")
            }
            let table = results.sorted { ($0.delay == 0 ? Int.max : $0.delay) < ($1.delay == 0 ? Int.max : $1.delay) }
                .map { "  \($0.name): \($0.delay > 0 ? "\($0.delay) ms" : "超时")" }
                .joined(separator: "\n")
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "切换「\(groupName)」到最快节点「\(fastest.name)」",
                summary: "已并发测速 \(results.count)/\(candidates.count) 个节点，最快「\(fastest.name)」\(fastest.delay) ms（当前「\(group.now)」）。确认后切换，立即生效不断开 VPN。",
                validationSummary: "测速完成：\(reachable.count)/\(results.count) 个可达",
                diffPreview: "- \(groupName): \(group.now)\n+ \(groupName): \(fastest.name)（\(fastest.delay) ms）\n测速结果:\n\(table)",
                action: .selectProxy(group: groupName, from: group.now, to: fastest.name),
                createdAt: Date(), status: .pending)

        case "propose_manage_skill":
            guard let actionRaw = (arguments["action"] as? String)?.lowercased(),
                  let skillID = (arguments["id"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !skillID.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 action 或 id")
            }
            let existing = AgentSkillStore.allSkills()
            if actionRaw == "delete" {
                guard let found = existing.first(where: { $0.id == skillID }) else {
                    throw ClashAPIError.invalidPayload("未找到 skill \(skillID)")
                }
                guard !found.isBuiltin else {
                    throw ClashAPIError.invalidPayload("内置 skill「\(found.name)」不可删除，只能停用")
                }
                return WriteProposal(
                    id: proposalID, caller: caller, toolName: name,
                    title: "删除 Skill「\(found.name)」",
                    summary: "确认后删除用户 skill \(skillID)，其手册不再注入索引。",
                    validationSummary: "用户 skill 校验通过",
                    diffPreview: "- skill: \(found.name)（\(skillID)）",
                    action: .deleteSkill(id: skillID, name: found.name),
                    createdAt: Date(), status: .pending)
            }
            guard actionRaw == "upsert",
                  let skillName = (arguments["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !skillName.isEmpty,
                  let trigger = (arguments["trigger"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !trigger.isEmpty,
                  let body = arguments["body"] as? String,
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ClashAPIError.invalidPayload("upsert 需要 name / trigger / body")
            }
            let skill = AgentSkill(
                id: skillID, name: skillName, trigger: trigger,
                body: SensitiveMasker.maskText(body),
                enabled: (arguments["enabled"] as? Bool) ?? true,
                isBuiltin: existing.first(where: { $0.id == skillID })?.isBuiltin ?? false)
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "保存 Skill「\(skillName)」",
                summary: "确认后保存 skill \(skillID)（\(skill.enabled ? "启用" : "未启用")），触发说明进上下文索引，正文按需加载。手册已脱敏，不得含真实凭据。",
                validationSummary: "skill 字段校验通过",
                diffPreview: "+ skill: \(skillName)（\(skillID)）\n+ 触发: \(trigger)\n+ 正文: \(body.count) 字（脱敏预览）\n\(String(SensitiveMasker.maskText(body).prefix(1500)))",
                action: .upsertSkill(skill: skill),
                createdAt: Date(), status: .pending)

        case "propose_invalidate_ledger":
            guard let query = (arguments["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), query.count >= 2,
                  let evidence = (arguments["evidence"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !evidence.isEmpty else {
                throw ClashAPIError.invalidPayload("需要 query（≥2字）与 evidence（新证据）")
            }
            let matchCount = await dataSource.ledgerMatchCount(query: query)
            return WriteProposal(
                id: proposalID, caller: caller, toolName: name,
                title: "作废旧结论「\(query)」",
                summary: "匹配到 \(matchCount) 条台账/长期记忆结论。确认后作废并记录证据，作废条目不再注入上下文（记忆页仍可见作废状态）。",
                validationSummary: "匹配 \(matchCount) 条",
                diffPreview: "- 作废匹配: \(query)\n+ 证据: \(SensitiveMasker.maskText(evidence))",
                action: .invalidateLedger(query: query, evidence: evidence),
                createdAt: Date(), status: .pending)

        default:
            throw ClashAPIError.invalidPayload("未实现的写提案工具 \(name)")
        }
    }

    // MARK: - 只读工具执行

    private func executeReadTool(
        name: String,
        arguments: [String: Any],
        mask: Bool
    ) async throws -> [String: Any] {
        switch name {
        case "get_connection_status":
            let st = await dataSource.runtimeStatus()
            var dict: [String: Any] = [
                "vpnStatus": st.vpnStatus,
                "isConnected": st.isConnected,
                "coreVersion": st.coreVersion,
                "activeProfile": [
                    "name": st.activeProfileName,
                    "nodeCount": st.activeProfileNodeCount,
                    "groupCount": st.activeProfileGroupCount,
                ],
                "loopbackEnabled": st.loopbackEnabled,
                "controllerPort": Int(st.controllerPort),
            ]
            if let secs = st.connectedSeconds {
                dict["connectedSeconds"] = secs
            }
            if st.isConnected {
                if let mode = try? await dataSource.fetchMode() {
                    dict["proxyMode"] = mode.rawValue
                }
                if let mem = try? await dataSource.fetchMemory() {
                    dict["extensionMemoryBytes"] = mem.displayBytes
                    dict["extensionMemoryReadable"] = ClashAPIClient.formatBytes(Int64(mem.displayBytes))
                }
            }
            dict["mitmEnabled"] = st.mitmEnabled
            return dict

        case "list_skills":
            let skills = AgentSkillStore.allSkills().filter { $0.enabled }
            return [
                "count": skills.count,
                "skills": skills.map {
                    ["id": $0.id, "name": $0.name, "trigger": $0.trigger,
                     "builtin": $0.isBuiltin] as [String: Any]
                },
                "hint": "任务匹配时用 load_skill 加载手册正文再推进。",
            ]

        case "load_skill":
            guard let key = (arguments["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 id")
            }
            guard let skill = AgentSkillEngine.find(
                idOrName: key, skills: AgentSkillStore.allSkills()) else {
                throw ClashAPIError.invalidPayload("未找到 skill「\(key)」，先 list_skills 核对")
            }
            guard skill.enabled else {
                throw ClashAPIError.invalidPayload("skill「\(skill.name)」已停用")
            }
            return [
                "id": skill.id, "name": skill.name, "trigger": skill.trigger,
                "body": skill.body,
                "note": "按手册推进；skill 只指导流程，不得绕过受控写确认与密钥打码。",
            ]

        case "get_profiles_summary":
            let items = await dataSource.profileSummaries()
            let serialized: [[String: Any]] = items.map { p in
                var row: [String: Any] = [
                    "id": p.id,
                    "name": p.name,
                    "isActive": p.isActive,
                    "nodeCount": p.nodeCount,
                    "groupCount": p.groupCount,
                    "byteCount": p.byteCount,
                    "updatedAt": p.updatedAtISO,
                ]
                if let host = p.sourceHost { row["sourceHost"] = host }
                if let rawURL = p.sourceURL, !rawURL.isEmpty {
                    row["sourceURL"] = mask ? SensitiveMasker.maskURL(rawURL) : rawURL
                }
                return row
            }
            return ["count": serialized.count, "profiles": serialized]

        case "get_traffic_stats":
            let traffic = try await dataSource.fetchTraffic()
            let memory = try? await dataSource.fetchMemory()
            let conns = try? await dataSource.fetchConnections()
            var dict: [String: Any] = [
                "uploadSpeedBytes": traffic.up,
                "downloadSpeedBytes": traffic.down,
                "uploadSpeed": ClashAPIClient.formatSpeed(traffic.up),
                "downloadSpeed": ClashAPIClient.formatSpeed(traffic.down),
                "uploadTotalBytes": traffic.upTotal,
                "downloadTotalBytes": traffic.downTotal,
                "uploadTotal": ClashAPIClient.formatBytes(traffic.upTotal),
                "downloadTotal": ClashAPIClient.formatBytes(traffic.downTotal),
            ]
            if let conns {
                dict["activeConnectionCount"] = conns.connections.count
            }
            if let memory {
                dict["extensionMemoryBytes"] = memory.displayBytes
                dict["extensionMemoryReadable"] = ClashAPIClient.formatBytes(Int64(memory.displayBytes))
            }
            return dict

        case "get_active_connections":
            let snap = try await dataSource.fetchConnections()
            let query = (arguments["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let limit = clampInt(arguments["limit"], defaultValue: 40, min: 1, max: 200)
            let filtered = query.isEmpty ? snap.connections : snap.connections.filter {
                $0.endpointText.lowercased().contains(query)
                    || $0.rule.lowercased().contains(query)
                    || $0.rulePayload.lowercased().contains(query)
                    || $0.chainText.lowercased().contains(query)
            }
            var byOutbound: [String: (Int, Int64)] = [:]
            for c in filtered {
                let cur = byOutbound[c.primaryOutbound] ?? (0, 0)
                byOutbound[c.primaryOutbound] = (cur.0 + 1, cur.1 + c.upload + c.download)
            }
            let outboundSummary: [[String: Any]] = byOutbound
                .sorted { $0.value.1 > $1.value.1 }
                .map { ["outbound": $0.key, "count": $0.value.0, "bytes": $0.value.1, "readable": ClashAPIClient.formatBytes($0.value.1)] }
            let list: [[String: Any]] = filtered.prefix(limit).map { c in
                [
                    "endpoint": c.endpointText,
                    "network": c.network,
                    "rule": c.rule,
                    "rulePayload": c.rulePayload,
                    "chain": c.chainText,
                    "uploadBytes": c.upload,
                    "downloadBytes": c.download,
                ]
            }
            return [
                "totalActive": snap.connections.count,
                "matchedCount": filtered.count,
                "returnedCount": list.count,
                "outboundSummary": outboundSummary,
                "connections": list,
            ]

        case "analyze_ad_traffic":
            let snap = try await dataSource.fetchConnections()
            let rules = (try? await dataSource.fetchRules()) ?? []
            let candidates = AdTrafficAnalyzer.analyze(connections: snap.connections, rules: rules)
            let pending = candidates.filter { !$0.alreadyBlocked }
            return [
                "totalActiveConnections": snap.connections.count,
                "candidateCount": candidates.count,
                "pendingCount": pending.count,
                "alreadyBlockedCount": candidates.count - pending.count,
                "candidates": candidates.map { c in
                    [
                        "host": c.host,
                        "matchedSuffix": c.matchedSuffix,
                        "confidence": c.confidence,
                        "reason": c.reason,
                        "connectionCount": c.connectionCount,
                        "totalBytes": c.totalBytes,
                        "suggestedRule": c.suggestedRule,
                        "alreadyBlocked": c.alreadyBlocked,
                    ] as [String: Any]
                },
                "suggestedRules": pending.map { $0.suggestedRule },
                "limits": "连接级抓包只看域名/IP/端口/命中规则/流量，看不到 HTTPS 的 URL 路径与正文；与内容同域混排的广告域名级拦截无效，需要 MITM 改包（梦屿当前无重写引擎）。",
                "nextStep": pending.isEmpty
                    ? "当前活跃连接未发现未拦截的广告/追踪域名，不要重复提议已拦截规则；可让用户打开目标 App 产生广告流量后再分析。"
                    : "向用户汇报候选与证据，优先高置信项；用户同意后用 propose_add_rules 提交 suggestedRules 预览确认，不要直接宣称已拦截。",
            ]

        case "list_modules":
            let items = await dataSource.moduleSummaries()
            return ["count": items.count, "modules": items]

        case "get_tsubasa_status":
            guard let active = await dataSource.activeProfileDetail() else {
                return ["count": 0, "nodes": [], "hint": "当前没有启用的配置档案"]
            }
            let (_, mappings) = TsubasaYAMLTools.rewriteForSidecar(
                yaml: active.yaml,
                basePort: SharedState.tsubasaBasePort
            )
            let rows: [[String: Any]] = mappings.map { item in
                [
                    "name": item.node.name,
                    "server": item.node.server,
                    "port": item.node.port,
                    "sidecarAddress": "127.0.0.1:\(item.localPort)",
                    "transport": item.node.transport,
                    "obfs": item.node.obfs,
                    "obfsPrefix": item.node.obfsPrefix,
                    "look": item.node.look,
                    "sni": item.node.lookName,
                    "hasViaRelay": !item.node.via.isEmpty,
                    "summary": item.node.summaryDescription(),
                ]
            }
            return [
                "profileName": active.name,
                "count": rows.count,
                "basePort": Int(SharedState.tsubasaBasePort),
                "nodes": rows,
            ]

        case "get_mitm_capture":
            let limit = clampInt(arguments["limit"], defaultValue: 30, min: 1, max: 100)
            let logs = await dataSource.readLogs(source: "tunnel", maxLines: 400)
            let lines = logs.tunnelLog.split(separator: "\n").map(String.init)
                .filter { $0.contains("[mitm]") }
            // 同类失败汇总计数，只回少量样本，避免刷屏撑爆上下文。
            var failureCounts: [String: Int] = [:]
            var samples: [String] = []
            var seenFailureKeys = Set<String>()
            for line in lines {
                let isFailure = line.contains("失败") || line.contains("-9806") || line.contains("熔断")
                if isFailure {
                    let key = Self.captureFailureKey(line)
                    failureCounts[key, default: 0] += 1
                    if seenFailureKeys.insert(key).inserted { samples.append(line) }
                } else {
                    samples.append(line)
                }
            }
            let hasYoutubei = lines.contains { $0.contains("youtubei") }
            let trimmed = Array(samples.suffix(limit)).map { String($0.prefix(600)) }
            var hint = "根据样本里的接口与广告字段写模块，启用后重连再用本工具验证改写命中。"
            if lines.isEmpty {
                hint = "暂无抓包记录：先 list_modules 确认改包开关、CA、已启用模块与熔断状态，再提示用户新开目标 App 产生流量后重读，不要空转读日志。"
            } else if !hasYoutubei {
                hint = "抓包里没有 youtubei 流量（可能熔断透传、模块未启用或用户未新开 YouTube）：先 list_modules 确认熔断与模块启用状态，提示用户新开 YouTube 播放产生流量后再读，不要空转读日志或凭空写脚本。"
            }
            return [
                "totalLines": lines.count,
                "returnedSamples": trimmed.count,
                "failureSummary": failureCounts.map { ["kind": $0.key, "count": $0.value] as [String: Any] },
                "hasYoutubei": hasYoutubei,
                "capture": trimmed,
                "hint": hint,
            ]

        case "get_proxy_groups":
            let snap = try await dataSource.fetchProxies()
            let filterGroup = (arguments["group"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let groups = filterGroup.isEmpty
                ? snap.groups
                : snap.groups.filter { $0.name.caseInsensitiveCompare(filterGroup) == .orderedSame }
            let serialized: [[String: Any]] = groups.map { g in
                let members: [[String: Any]] = g.all.map { member in
                    let info = snap.nodesByName[member]
                    var row: [String: Any] = [
                        "name": member,
                        "type": info?.type ?? "Unknown",
                        "alive": info?.alive ?? true,
                    ]
                    if let d = info?.latestDelay { row["delayMs"] = d }
                    return row
                }
                return [
                    "name": g.name,
                    "type": g.type,
                    "selectable": g.isSelectable,
                    "now": g.now,
                    "memberCount": g.all.count,
                    "members": members,
                ]
            }
            return ["groupCount": serialized.count, "groups": serialized]

        case "test_node_delay":
            guard let nodeName = (arguments["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !nodeName.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 name")
            }
            let timeout = clampInt(arguments["timeout_ms"], defaultValue: 5000, min: 1000, max: 15000)
            let delay = try await dataSource.testNodeDelay(name: nodeName, timeoutMs: timeout)
            return [
                "name": nodeName,
                "delayMs": delay,
                "reachable": delay > 0,
            ]

        case "get_rule_hits":
            let limit = clampInt(arguments["limit"], defaultValue: 50, min: 1, max: 200)
            let page = try await dataSource.fetchRuleHits(limit: limit)
            let sorted = page.rules.sorted { $0.hitCount > $1.hitCount }.prefix(limit)
            let list: [[String: Any]] = sorted.map { r in
                [
                    "index": r.index + 1,
                    "type": r.type,
                    "payload": r.payload,
                    "proxy": r.proxy,
                    "hitCount": r.hitCount,
                ]
            }
            return [
                "totalRules": page.total,
                "hitRuleCount": page.noted,
                "rules": list,
            ]

        case "get_rules":
            let all = try await dataSource.fetchRules()
            let query = (arguments["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let limit = clampInt(arguments["limit"], defaultValue: 80, min: 1, max: 300)
            let filtered = query.isEmpty ? all : all.filter {
                $0.type.lowercased().contains(query)
                    || $0.payload.lowercased().contains(query)
                    || $0.proxy.lowercased().contains(query)
            }
            let list: [[String: Any]] = filtered.prefix(limit).map { r in
                [
                    "index": r.index + 1,
                    "type": r.type,
                    "payload": r.payload,
                    "proxy": r.proxy,
                    "hitCount": r.hitCount,
                ]
            }
            return [
                "totalRules": all.count,
                "matchedCount": filtered.count,
                "returnedCount": list.count,
                "rules": list,
            ]

        case "match_rule":
            guard let host = (arguments["host"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 host")
            }
            let port = clampInt(arguments["port"], defaultValue: 443, min: 1, max: 65535)
            let res = try await dataSource.matchRule(host: host, port: port)
            var dict: [String: Any] = [
                "host": res.host.isEmpty ? host : res.host,
                "port": port,
                "mode": res.mode,
                "decided": res.decided,
                "proxy": res.proxy,
                "chain": res.chain,
                "notes": res.notes,
            ]
            if !res.resolvedIP.isEmpty {
                dict["resolvedIP"] = res.resolvedIP
                dict["fakeIP"] = res.fakeIP
            }
            if let rule = res.rule {
                dict["rule"] = [
                    "index": rule.index + 1,
                    "type": rule.type,
                    "payload": rule.payload,
                ]
            }
            if let err = res.error, !err.isEmpty {
                dict["error"] = err
            }
            return dict

        case "explain_dns":
            guard let domain = (arguments["domain"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !domain.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 domain")
            }
            let type = ((arguments["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "A"
            let explain = try? await dataSource.explainDNS(domain: domain, type: type)
            let query = try? await dataSource.queryDNS(domain: domain, type: type)
            if explain == nil && query == nil {
                throw ClashAPIError.invalidPayload("内核未返回 DNS 解析结果，请确认已连接且开启 DNS")
            }
            var dict: [String: Any] = ["domain": domain, "type": type]
            if let explain {
                dict["source"] = explain.source
                dict["matchedRule"] = explain.matchedRule
                dict["answeredBy"] = explain.answeredBy
                dict["candidates"] = explain.candidates
                dict["answer"] = explain.answer
                if let hit = explain.cacheHit { dict["cacheHit"] = hit }
            }
            if let query {
                dict["status"] = query.status
                dict["records"] = query.answers.map {
                    ["name": $0.name, "ttl": $0.ttl, "data": $0.data]
                }
            }
            return dict

        case "get_logs":
            let source = ((arguments["source"] as? String)?.lowercased()) ?? "both"
            let maxLines = clampInt(arguments["max_lines"], defaultValue: 80, min: 1, max: 300)
            let offset = clampInt(arguments["offset"], defaultValue: 0, min: 0, max: 100000)
            let logs = await dataSource.readLogs(source: source, maxLines: maxLines + offset)
            var dict: [String: Any] = ["source": source, "maxLines": maxLines,
                                       "note": "原文返回；过长时调大 max_lines 或用 offset 分段读取"]
            if source == "app" || source == "both" {
                let raw = mask ? SensitiveMasker.maskText(logs.appLog) : logs.appLog
                dict["appLog"] = Self.logSegment(raw, offset: offset, maxLines: maxLines)
            }
            if source == "tunnel" || source == "both" {
                let raw = mask ? SensitiveMasker.maskText(logs.tunnelLog) : logs.tunnelLog
                dict["tunnelLog"] = Self.logSegment(raw, offset: offset, maxLines: maxLines)
            }
            return dict

        case "list_config_snapshots":
            let fmt = ISO8601DateFormatter()
            let snaps = snapshotStore.list().map { s -> [String: Any] in
                [
                    "snapshotId": s.id,
                    "profileName": s.profileName,
                    "reason": s.reason,
                    "createdAt": fmt.string(from: s.createdAt),
                    "nodeCount": s.nodeCount,
                    "groupCount": s.groupCount,
                    "byteCount": s.byteCount,
                ]
            }
            return ["count": snaps.count, "snapshots": snaps]

        case "get_write_proposal_status":
            guard let id = (arguments["proposal_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw ClashAPIError.invalidPayload("缺少必需参数 proposal_id")
            }
            guard let p = proposalStore.proposal(id: id) else {
                throw ClashAPIError.invalidPayload("未找到提案 \(id)")
            }
            var dict: [String: Any] = [
                "proposalId": p.id,
                "title": p.title,
                "status": p.status.rawName,
                "statusText": p.status.displayTitle,
                "summary": p.summary,
            ]
            if let snap = p.snapshotIDBeforeApply {
                dict["rollbackSnapshotId"] = snap
            }
            return dict

        default:
            throw ClashAPIError.invalidPayload("未实现的工具 \(name)")
        }
    }

    private func elapsedMs(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private func clampInt(_ value: Any?, defaultValue: Int, min: Int, max: Int) -> Int {
        let raw: Int
        if let n = value as? NSNumber {
            raw = n.intValue
        } else if let s = value as? String, let v = Int(s) {
            raw = v
        } else {
            raw = defaultValue
        }
        return Swift.max(min, Swift.min(max, raw))
    }

    /// 日志分段读取：offset 为从尾部往前跳过的行数，原文返回不硬截断。
    static func logSegment(_ text: String, offset: Int, maxLines: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let end = max(0, lines.count - offset)
        let start = max(0, end - maxLines)
        return lines[start..<end].joined(separator: "\n")
    }

    /// 抓包失败归类键：去掉时间戳与具体子域名，同一类失败合并计数。
    static func captureFailureKey(_ line: String) -> String {
        var s = line
        if let r = s.range(of: "] [mitm] ") { s = String(s[r.upperBound...]) }
        for token in ["youtubei.googleapis.com", "googlevideo.com"] where s.contains(token) {
            s = s.replacingOccurrences(of: token, with: "<host>")
        }
        // rr2---sn-xxx.googlevideo.com 一类子域名统一
        if let r = s.range(of: "rr", options: []), s.contains("googlevideo") {
            s = String(s[..<r.lowerBound]) + "<host>" + (s.contains("上游") ? " 上游 TLS 握手失败" : "")
        }
        return String(s.prefix(80))
    }

    private func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
