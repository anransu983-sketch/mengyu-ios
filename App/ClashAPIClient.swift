import Foundation

/// mihomo 内核本地回环控制器连接端点（127.0.0.1:<port> + 会话 Bearer 令牌，绝不落盘到日志）。
struct ClashControllerEndpoint: Equatable, Sendable {
    let port: UInt16
    let secret: String

    var baseURLString: String { "http://127.0.0.1:\(port)" }
}

enum ProxyMode: String, CaseIterable, Identifiable, Sendable {
    case rule
    case global
    case direct

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        }
    }

    init(apiValue: String) {
        switch apiValue.lowercased() {
        case "global": self = .global
        case "direct": self = .direct
        default: self = .rule
        }
    }
}

struct TrafficSnapshot: Equatable, Sendable {
    var up: Int64
    var down: Int64
    var upTotal: Int64
    var downTotal: Int64
    var rateFresh: Bool
}

struct MemorySnapshot: Equatable, Sendable {
    var inuse: UInt64
    var oslimit: UInt64
    var footprint: UInt64?

    /// iOS 扩展物理内存优先读 footprint，缺失时退回 Go 堆内存 inuse。
    var displayBytes: UInt64 { footprint ?? inuse }
}

struct ProxyNodeInfo: Identifiable, Equatable, Sendable {
    var id: String { name }
    var name: String
    var type: String
    var alive: Bool
    var udp: Bool
    var latestDelay: Int?
}

struct ProxyGroupInfo: Identifiable, Equatable, Sendable {
    var id: String { name }
    var name: String
    var type: String
    var now: String
    var all: [String]
    var udp: Bool
    var alive: Bool

    var isSelectable: Bool {
        type.caseInsensitiveCompare("Selector") == .orderedSame
    }

    var typeDisplayName: String {
        switch type.lowercased() {
        case "selector": return "手动选择"
        case "urltest": return "自动测速"
        case "fallback": return "故障转移"
        case "loadbalance": return "负载均衡"
        case "relay": return "链式代理"
        default: return type
        }
    }
}

struct ProxiesSnapshot: Equatable, Sendable {
    var groups: [ProxyGroupInfo]
    var nodesByName: [String: ProxyNodeInfo]
}

struct RuleItem: Identifiable, Equatable, Sendable {
    var id: String { "\(index)-\(type)-\(payload)-\(proxy)" }
    var index: Int
    var type: String
    var payload: String
    var proxy: String
    var size: Int
    var hitCount: UInt64
    var disabled: Bool
}

struct RuleHitsPage: Equatable, Sendable {
    var total: Int
    var noted: Int
    var rules: [RuleItem]
}

struct RuleMatchRuleDetail: Equatable, Sendable {
    var index: Int
    var type: String
    var payload: String
}

struct RuleMatchResult: Equatable, Sendable {
    var mode: String
    var host: String
    var resolvedIP: String
    var fakeIP: Bool
    var decided: Bool
    var rule: RuleMatchRuleDetail?
    var proxy: String
    var chain: [String]
    var notes: [String]
    var error: String?
}

struct ActiveConnection: Identifiable, Equatable, Sendable {
    var id: String
    var host: String
    var destinationIP: String
    var destinationPort: String
    var network: String
    var inboundType: String
    var sourceIP: String
    var sourcePort: String = ""
    var rule: String
    var rulePayload: String
    var chains: [String]
    var upload: Int64
    var download: Int64
    var start: String

    var displayHost: String {
        if !host.isEmpty { return host }
        if !destinationIP.isEmpty { return destinationIP }
        return "未知目标"
    }

    var endpointText: String {
        destinationPort.isEmpty ? displayHost : "\(displayHost):\(destinationPort)"
    }

    var primaryOutbound: String {
        chains.first ?? "DIRECT"
    }

    var chainText: String {
        chains.isEmpty ? "DIRECT" : chains.reversed().joined(separator: " → ")
    }
}

struct ConnectionsSnapshot: Equatable, Sendable {
    var downloadTotal: Int64
    var uploadTotal: Int64
    var connections: [ActiveConnection]
}

struct DNSExplainResult: Equatable, Sendable {
    var domain: String
    var type: String
    var source: String
    var matchedRule: String
    var candidates: [String]
    var answeredBy: String
    var answer: [String]
    var probed: Bool
    var cacheHit: Bool?
    var cacheExpiresAt: String?
    var cacheStale: Bool?
}

struct DNSAnswerRecord: Identifiable, Equatable, Sendable {
    var id: String { "\(name)-\(type)-\(data)-\(ttl)" }
    var name: String
    var type: Int
    var ttl: Int
    var data: String
}

struct DNSQueryResult: Equatable, Sendable {
    var status: Int
    var answers: [DNSAnswerRecord]
}

enum ClashAPIError: LocalizedError {
    case notConnected
    case invalidURL
    case httpStatus(Int, String)
    case invalidPayload(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "隧道尚未连接或本地控制器未就绪"
        case .invalidURL:
            return "控制接口地址无效"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "内核接口返回 HTTP \(code)" : "内核接口返回 HTTP \(code)：\(detail)"
        case .invalidPayload(let detail):
            return "内核返回数据不可解析：\(detail)"
        }
    }
}

/// 梦屿主 App 访问 mihomo 本地回环控制器（127.0.0.1:3092）的纯 Foundation 客户端：
/// - 全部请求强制绕过系统 HTTP 代理（connectionProxyDictionary = [:]）
/// - 全部请求携带每会话随机 Bearer 令牌
/// - 解码逻辑全部为静态纯函数，供 CI macOS selftest 直接覆盖验证。
enum ClashAPIClient {
    static let defaultDelayTestURL = "https://www.gstatic.com/generate_204"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#%")
        return set
    }()

    static func percentEncodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? value
    }

    // MARK: - 网络调用

    static func fetchTraffic(endpoint: ClashControllerEndpoint) async throws -> TrafficSnapshot {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/clash/v1/traffic")
        return try decodeTraffic(data)
    }

    static func fetchMemory(endpoint: ClashControllerEndpoint) async throws -> MemorySnapshot {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/clash/v1/memory")
        return try decodeMemory(data)
    }

    static func fetchMode(endpoint: ClashControllerEndpoint) async throws -> ProxyMode {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/configs")
        return try decodeMode(data)
    }

    static func setMode(_ mode: ProxyMode, endpoint: ClashControllerEndpoint) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["mode": mode.rawValue])
        _ = try await request(endpoint: endpoint, method: "PATCH", path: "/configs", body: body)
    }

    static func fetchProxies(endpoint: ClashControllerEndpoint) async throws -> ProxiesSnapshot {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/proxies")
        return try decodeProxies(data)
    }

    static func selectProxy(
        group: String,
        name: String,
        endpoint: ClashControllerEndpoint
    ) async throws {
        let encoded = percentEncodePathSegment(group)
        let body = try JSONSerialization.data(withJSONObject: ["name": name])
        _ = try await request(
            endpoint: endpoint, method: "PUT", path: "/proxies/\(encoded)", body: body)
    }

    static func testNodeDelay(
        name: String,
        url: String = defaultDelayTestURL,
        timeoutMs: Int = 5000,
        endpoint: ClashControllerEndpoint
    ) async throws -> Int {
        let encoded = percentEncodePathSegment(name)
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "timeout", value: String(timeoutMs)),
        ]
        let qs = query.percentEncodedQuery ?? ""
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/proxies/\(encoded)/delay?\(qs)",
            timeout: TimeInterval(timeoutMs) / 1000.0 + 3
        )
        return try decodeSingleDelay(data)
    }

    static func testGroupDelay(
        group: String,
        url: String = defaultDelayTestURL,
        timeoutMs: Int = 5000,
        endpoint: ClashControllerEndpoint
    ) async throws -> [String: Int] {
        let encoded = percentEncodePathSegment(group)
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "timeout", value: String(timeoutMs)),
        ]
        let qs = query.percentEncodedQuery ?? ""
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/group/\(encoded)/delay?\(qs)",
            timeout: TimeInterval(timeoutMs) / 1000.0 + 5
        )
        return try decodeGroupDelays(data)
    }

    static func fetchRules(endpoint: ClashControllerEndpoint) async throws -> [RuleItem] {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/rules")
        return try decodeRules(data)
    }

    static func fetchRuleHits(
        offset: Int = 0,
        limit: Int = 200,
        endpoint: ClashControllerEndpoint
    ) async throws -> RuleHitsPage {
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/clash/v1/rules-hits?offset=\(offset)&limit=\(limit)"
        )
        return try decodeRuleHits(data)
    }

    static func matchRule(
        host: String,
        port: Int = 443,
        endpoint: ClashControllerEndpoint
    ) async throws -> RuleMatchResult {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "host", value: host.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "port", value: String(max(1, min(65535, port)))),
        ]
        let qs = query.percentEncodedQuery ?? ""
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/clash/v1/rules/match?\(qs)"
        )
        return try decodeRuleMatch(data)
    }

    static func fetchConnections(endpoint: ClashControllerEndpoint) async throws -> ConnectionsSnapshot {
        let data = try await request(endpoint: endpoint, method: "GET", path: "/connections")
        return try decodeConnections(data)
    }

    static func closeConnection(id: String, endpoint: ClashControllerEndpoint) async throws {
        let encoded = percentEncodePathSegment(id)
        _ = try await request(endpoint: endpoint, method: "DELETE", path: "/connections/\(encoded)")
    }

    static func closeAllConnections(endpoint: ClashControllerEndpoint) async throws {
        _ = try await request(endpoint: endpoint, method: "DELETE", path: "/connections")
    }

    static func explainDNS(
        domain: String,
        type: String = "A",
        probe: Bool = true,
        endpoint: ClashControllerEndpoint
    ) async throws -> DNSExplainResult {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "domain", value: domain.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "type", value: type.uppercased()),
            URLQueryItem(name: "probe", value: probe ? "true" : "false"),
        ]
        let qs = query.percentEncodedQuery ?? ""
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/clash/v1/dns/explain?\(qs)",
            timeout: 10
        )
        return try decodeDNSExplain(data)
    }

    static func queryDNS(
        domain: String,
        type: String = "A",
        endpoint: ClashControllerEndpoint
    ) async throws -> DNSQueryResult {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "name", value: domain.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "type", value: type.uppercased()),
        ]
        let qs = query.percentEncodedQuery ?? ""
        let data = try await request(
            endpoint: endpoint,
            method: "GET",
            path: "/dns/query?\(qs)",
            timeout: 10
        )
        return try decodeDNSQuery(data)
    }

    private static func request(
        endpoint: ClashControllerEndpoint,
        method: String,
        path: String,
        body: Data? = nil,
        timeout: TimeInterval = 5
    ) async throws -> Data {
        guard let url = URL(string: endpoint.baseURLString + path) else {
            throw ClashAPIError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = extractErrorMessage(from: data)
            throw ClashAPIError.httpStatus(http.statusCode, msg)
        }
        return data
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = obj["message"] as? String, !message.isEmpty { return message }
            if let error = obj["error"] as? String, !error.isEmpty { return error }
        }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: - 纯函数解码器（便于 selftest 直接测试）

    static func decodeTraffic(_ data: Data) throws -> TrafficSnapshot {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("traffic")
        }
        return TrafficSnapshot(
            up: int64Value(obj["up"]),
            down: int64Value(obj["down"]),
            upTotal: int64Value(obj["upTotal"]),
            downTotal: int64Value(obj["downTotal"]),
            rateFresh: int64Value(obj["rateFresh"]) != 0
        )
    }

    static func decodeMemory(_ data: Data) throws -> MemorySnapshot {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("memory")
        }
        let footprint: UInt64? = (obj["footprint"] != nil && !(obj["footprint"] is NSNull))
            ? uint64Value(obj["footprint"]) : nil
        return MemorySnapshot(
            inuse: uint64Value(obj["inuse"]),
            oslimit: uint64Value(obj["oslimit"]),
            footprint: footprint
        )
    }

    static func decodeMode(_ data: Data) throws -> ProxyMode {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("configs")
        }
        let raw = obj["mode"] as? String ?? "rule"
        return ProxyMode(apiValue: raw)
    }

    static func decodeProxies(_ data: Data) throws -> ProxiesSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxiesMap = root["proxies"] as? [String: [String: Any]] else {
            throw ClashAPIError.invalidPayload("proxies")
        }

        let groupTypes: Set<String> = ["selector", "urltest", "fallback", "loadbalance", "relay"]
        var nodesByName: [String: ProxyNodeInfo] = [:]
        var groupsByName: [String: ProxyGroupInfo] = [:]

        for (name, dict) in proxiesMap {
            let type = dict["type"] as? String ?? "Unknown"
            let alive = dict["alive"] as? Bool ?? true
            let udp = dict["udp"] as? Bool ?? false
            var latestDelay: Int?
            if let history = dict["history"] as? [[String: Any]], let last = history.last {
                let d = intValue(last["delay"])
                if d > 0 { latestDelay = d }
            }
            nodesByName[name] = ProxyNodeInfo(
                name: name, type: type, alive: alive, udp: udp, latestDelay: latestDelay
            )

            if let all = dict["all"] as? [String],
               groupTypes.contains(type.lowercased()) {
                groupsByName[name] = ProxyGroupInfo(
                    name: name,
                    type: type,
                    now: dict["now"] as? String ?? "",
                    all: all,
                    udp: udp,
                    alive: alive
                )
            }
        }

        // 用 GLOBAL.all 恢复配置里的策略组顺序，未出现在 GLOBAL.all 里的按字母补在后面
        let globalOrder = (proxiesMap["GLOBAL"]?["all"] as? [String]) ?? []
        var orderedGroups: [ProxyGroupInfo] = []
        var seen: Set<String> = []
        for name in globalOrder where name != "GLOBAL" {
            if let group = groupsByName[name], seen.insert(name).inserted {
                orderedGroups.append(group)
            }
        }
        for name in groupsByName.keys.sorted() where name != "GLOBAL" && !seen.contains(name) {
            if let group = groupsByName[name] {
                orderedGroups.append(group)
            }
        }
        if let globalGroup = groupsByName["GLOBAL"] {
            orderedGroups.append(globalGroup)
        }

        return ProxiesSnapshot(groups: orderedGroups, nodesByName: nodesByName)
    }

    static func decodeSingleDelay(_ data: Data) throws -> Int {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("delay")
        }
        return intValue(obj["delay"])
    }

    static func decodeGroupDelays(_ data: Data) throws -> [String: Int] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("group-delay")
        }
        var out: [String: Int] = [:]
        for (k, v) in obj {
            let d = intValue(v)
            if d > 0 { out[k] = d }
        }
        return out
    }

    static func decodeRules(_ data: Data) throws -> [RuleItem] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["rules"] as? [[String: Any]] else {
            throw ClashAPIError.invalidPayload("rules")
        }
        return list.enumerated().map { idx, item in
            parseRuleItem(item, fallbackIndex: idx)
        }
    }

    static func decodeRuleHits(_ data: Data) throws -> RuleHitsPage {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("rules-hits")
        }
        let list = obj["rules"] as? [[String: Any]] ?? []
        let items = list.enumerated().map { idx, item in
            parseRuleItem(item, fallbackIndex: idx)
        }
        return RuleHitsPage(
            total: intValue(obj["total"]),
            noted: intValue(obj["noted"]),
            rules: items
        )
    }

    private static func parseRuleItem(_ item: [String: Any], fallbackIndex: Int) -> RuleItem {
        let extra = item["extra"] as? [String: Any]
        return RuleItem(
            index: item["index"] != nil ? intValue(item["index"]) : fallbackIndex,
            type: item["type"] as? String ?? "?",
            payload: item["payload"] as? String ?? "",
            proxy: item["proxy"] as? String ?? "",
            size: item["size"] != nil ? intValue(item["size"]) : -1,
            hitCount: uint64Value(extra?["hitCount"]),
            disabled: extra?["disabled"] as? Bool ?? false
        )
    }

    static func decodeRuleMatch(_ data: Data) throws -> RuleMatchResult {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("rules-match")
        }
        var detail: RuleMatchRuleDetail?
        if let r = obj["rule"] as? [String: Any] {
            detail = RuleMatchRuleDetail(
                index: intValue(r["index"]),
                type: r["type"] as? String ?? "",
                payload: r["payload"] as? String ?? ""
            )
        }
        return RuleMatchResult(
            mode: obj["mode"] as? String ?? "",
            host: obj["host"] as? String ?? "",
            resolvedIP: obj["resolvedIP"] as? String ?? "",
            fakeIP: obj["fakeIP"] as? Bool ?? false,
            decided: obj["decided"] as? Bool ?? false,
            rule: detail,
            proxy: obj["proxy"] as? String ?? "",
            chain: obj["chain"] as? [String] ?? [],
            notes: obj["notes"] as? [String] ?? [],
            error: obj["error"] as? String
        )
    }

    static func decodeConnections(_ data: Data) throws -> ConnectionsSnapshot {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("connections")
        }
        let rawList = obj["connections"] as? [[String: Any]] ?? []
        let list: [ActiveConnection] = rawList.map { item in
            let meta = item["metadata"] as? [String: Any] ?? [:]
            return ActiveConnection(
                id: item["id"] as? String ?? UUID().uuidString,
                host: meta["host"] as? String ?? "",
                destinationIP: meta["destinationIP"] as? String ?? "",
                destinationPort: "\(meta["destinationPort"] ?? "")",
                network: (meta["network"] as? String ?? "").uppercased(),
                inboundType: meta["type"] as? String ?? "",
                sourceIP: meta["sourceIP"] as? String ?? "",
                sourcePort: "\(meta["sourcePort"] ?? "")",
                rule: item["rule"] as? String ?? "",
                rulePayload: item["rulePayload"] as? String ?? "",
                chains: item["chains"] as? [String] ?? [],
                upload: int64Value(item["upload"]),
                download: int64Value(item["download"]),
                start: item["start"] as? String ?? ""
            )
        }
        return ConnectionsSnapshot(
            downloadTotal: int64Value(obj["downloadTotal"]),
            uploadTotal: int64Value(obj["uploadTotal"]),
            connections: list
        )
    }

    static func decodeDNSExplain(_ data: Data) throws -> DNSExplainResult {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("dns-explain")
        }
        let cache = obj["cache"] as? [String: Any]
        return DNSExplainResult(
            domain: obj["domain"] as? String ?? "",
            type: obj["type"] as? String ?? "A",
            source: obj["source"] as? String ?? "",
            matchedRule: obj["matchedRule"] as? String ?? "",
            candidates: obj["candidates"] as? [String] ?? [],
            answeredBy: obj["answeredBy"] as? String ?? "",
            answer: obj["answer"] as? [String] ?? [],
            probed: obj["probed"] as? Bool ?? false,
            cacheHit: cache?["hit"] as? Bool,
            cacheExpiresAt: cache?["expiresAt"] as? String,
            cacheStale: cache?["stale"] as? Bool
        )
    }

    static func decodeDNSQuery(_ data: Data) throws -> DNSQueryResult {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClashAPIError.invalidPayload("dns-query")
        }
        let rawAnswers = obj["Answer"] as? [[String: Any]] ?? []
        let answers = rawAnswers.map { item in
            DNSAnswerRecord(
                name: item["name"] as? String ?? "",
                type: intValue(item["type"]),
                ttl: intValue(item["TTL"]),
                data: item["data"] as? String ?? ""
            )
        }
        return DNSQueryResult(status: intValue(obj["Status"]), answers: answers)
    }

    // MARK: - 格式化工具

    static func formatBytes(_ bytes: Int64) -> String {
        let value = Double(max(0, bytes))
        if value < 1024 { return "\(max(0, bytes)) B" }
        let kb = value / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024)
    }

    static func formatSpeed(_ bytesPerSecond: Int64) -> String {
        "\(formatBytes(bytesPerSecond))/s"
    }

    private static func intValue(_ any: Any?) -> Int {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String, let v = Int(s) { return v }
        return 0
    }

    private static func int64Value(_ any: Any?) -> Int64 {
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String, let v = Int64(s) { return v }
        return 0
    }

    private static func uint64Value(_ any: Any?) -> UInt64 {
        if let n = any as? NSNumber { return n.uint64Value }
        if let s = any as? String, let v = UInt64(s) { return v }
        return 0
    }
}
