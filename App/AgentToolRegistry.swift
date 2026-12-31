import Foundation

// MARK: - 统一工具权限域（MCP 与 App 内 AI 助手共用）

enum ToolPermissionScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case status
    case traffic
    case proxies
    case rules
    case dns
    case logs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .status: return "连接状态与配置摘要"
        case .traffic: return "流量统计与活跃连接"
        case .proxies: return "策略组与节点测速"
        case .rules: return "规则列表、命中与诊断"
        case .dns: return "DNS 查询与追踪"
        case .logs: return "运行日志（已脱敏）"
        }
    }

    var description: String {
        switch self {
        case .status: return "读取 VPN 状态、运行时长、内核版本、配置列表摘要"
        case .traffic: return "读取实时速率、累计流量、扩展内存与活跃连接"
        case .proxies: return "读取策略组与节点列表，触发单节点延迟测试"
        case .rules: return "读取规则命中排行、规则列表与域名规则匹配诊断"
        case .dns: return "查询内核 DNS 解析结果、上游应答与缓存状态"
        case .logs: return "读取 App 日志与隧道内核日志尾部（默认脱敏）"
        }
    }
}

struct ToolAccessPolicy: Equatable, Codable, Sendable {
    var enabledScopes: Set<ToolPermissionScope> = Set(ToolPermissionScope.allCases)
    var maskSensitiveData: Bool = true

    func allows(_ scope: ToolPermissionScope) -> Bool {
        enabledScopes.contains(scope)
    }
}

// MARK: - 活动审计日志（不记录 Bearer 令牌与 API Key）

enum ToolCallerKind: String, Codable, Sendable {
    case mcp = "MCP"
    case aiAssistant = "AI 助手"
}

enum ToolActivityOutcome: String, Codable, Sendable {
    case ok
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
}

// MARK: - 运行时数据提供协议（主 App 接真实内核/沙盒，selftest 可注入轻量桩数据）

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

protocol AgentToolDataSource: Sendable {
    func runtimeStatus() async -> ToolRuntimeStatusSnapshot
    func profileSummaries() async -> [ToolProfileSummary]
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
}

// MARK: - 共用工具注册表（11 个只读工具，供 MCP 与 App 内 AI 助手共用）

final class AgentToolRegistry: @unchecked Sendable {
    static let allDefinitions: [AgentToolDefinition] = [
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
            inputSchemaJSON: #"{"type":"object","properties":{"source":{"type":"string","enum":["app","tunnel","both"],"description":"日志来源，默认 both"},"max_lines":{"type":"integer","description":"每个来源最多返回行数，默认 80，上限 300"}},"additionalProperties":false}"#
        ),
    ]

    private let dataSource: any AgentToolDataSource
    private let policyProvider: @Sendable () -> ToolAccessPolicy
    let activityLog: ToolActivityLog

    init(
        dataSource: any AgentToolDataSource,
        policyProvider: @escaping @Sendable () -> ToolAccessPolicy,
        activityLog: ToolActivityLog
    ) {
        self.dataSource = dataSource
        self.policyProvider = policyProvider
        self.activityLog = activityLog
    }

    func availableDefinitions() -> [AgentToolDefinition] {
        let policy = policyProvider()
        return Self.allDefinitions.filter { policy.allows($0.scope) }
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
        guard policy.allows(def.scope) else {
            let msg = "权限被拒绝：当前未开放「\(def.scope.title)」权限，请在梦屿「工具 → MCP」中开启。"
            activityLog.record(
                caller: caller, toolName: name, arguments: arguments,
                outcome: .denied, detail: msg, durationMs: elapsedMs(since: started)
            )
            return AgentToolCallResult(isError: true, text: msg, permissionDenied: true)
        }

        do {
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
            return dict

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
            let logs = await dataSource.readLogs(source: source, maxLines: maxLines)
            var dict: [String: Any] = ["source": source, "maxLines": maxLines]
            if source == "app" || source == "both" {
                dict["appLog"] = mask ? SensitiveMasker.maskText(logs.appLog) : logs.appLog
            }
            if source == "tunnel" || source == "both" {
                dict["tunnelLog"] = mask ? SensitiveMasker.maskText(logs.tunnelLog) : logs.tunnelLog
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

    private func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
