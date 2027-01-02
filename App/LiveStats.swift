import Foundation
import Network
import SwiftUI

/// 0.7.0 实时数据面：统一轮询 mihomo 内核（流量/连接/策略/模式/内存），
/// 供首页卡片流与工具页共用。全部真实采样，无数据源不显示假值。

struct RateSample: Identifiable, Equatable {
    var id: Int
    var down: Int64
    var up: Int64
}

struct RecentRequest: Identifiable, Equatable {
    var id: String
    var host: String
    var network: String
    var rule: String
    var policy: String
    var upload: Int64
    var download: Int64
    var start: String
    var destIP: String = ""
    var destPort: String = ""
    var sourcePort: String = ""
    var inboundType: String = ""
    var chains: [String] = []
    var closedAt: Date?
    var isActive: Bool { closedAt == nil }
}

struct DNSCacheEntry: Identifiable, Equatable {
    var id: String { "\(domain)-\(type)" }
    var domain: String
    var type: String
    var answers: [String]
    var ttl: Int
    var fetchedAt: Date
    var expiresAt: Date { fetchedAt.addingTimeInterval(TimeInterval(ttl)) }
}

struct ExternalIPInfo: Equatable {
    var ipv4: String = ""
    var ipv6: String = ""
    var region: String = ""
    var isp: String = ""
    var asn: String = ""
    var fetchedAt: Date?
    var error: String?
}

@MainActor
final class LiveStatsStore: ObservableObject {
    static let shared = LiveStatsStore()

    @Published var traffic: TrafficSnapshot?
    @Published var memory: MemorySnapshot?
    @Published var mode: ProxyMode = .rule
    @Published var connections: [ActiveConnection] = []
    @Published var proxies: ProxiesSnapshot?
    @Published var rateHistory: [RateSample] = []
    @Published var peakDown: Int64 = 0
    @Published var peakUp: Int64 = 0
    @Published var requestTotal: Int = 0
    @Published var recentRequests: [RecentRequest] = []
    @Published var usageDays: [UsageDay] = []
    @Published var dnsLatencySamples: [Int] = []
    @Published var dnsCache: [DNSCacheEntry] = []
    @Published var externalIP = ExternalIPInfo()
    @Published var networkKind: String = "未知"
    @Published var localIP: String = ""
    @Published var lastError: String?

    private var pollTask: Task<Void, Never>?
    private var sampleSeq = 0
    private var prevDownTotal: Int64?
    private var prevUpTotal: Int64?
    private var seenConnBytes: [String: (up: Int64, down: Int64, direct: Bool)] = [:]
    private var hasConnBaseline = false
    private var pathMonitor: NWPathMonitor?
    private let usageKey = "mengyu.usageDays.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: usageKey),
           let decoded = try? JSONDecoder().decode([UsageDay].self, from: data) {
            usageDays = decoded
        }
        startPathMonitor()
        refreshLocalIP()
    }

    // MARK: 轮询

    func start(tunnel: TunnelManager) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self, weak tunnel] in
            while !Task.isCancelled {
                if let self, let tunnel, tunnel.status == .connected,
                   let endpoint = tunnel.controllerEndpoint {
                    await self.poll(endpoint: endpoint)
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func poll(endpoint: ClashControllerEndpoint) async {
        sampleSeq += 1 // 独立计数：每次采样 tick 都递增，不依赖 traffic 请求成功
        async let t = try? ClashAPIClient.fetchTraffic(endpoint: endpoint)
        async let c = try? ClashAPIClient.fetchConnections(endpoint: endpoint)
        let (tv, cv) = await (t, c)
        if (sampleSeq - 1) % 5 == 0 {
            if let m = try? await ClashAPIClient.fetchMode(endpoint: endpoint) { mode = m }
            if let mem = try? await ClashAPIClient.fetchMemory(endpoint: endpoint) { memory = mem }
            if let p = try? await ClashAPIClient.fetchProxies(endpoint: endpoint) { proxies = p }
        }
        if let cv {
            connections = cv.connections
        }
        if let tv {
            traffic = tv
            rateHistory.append(RateSample(id: sampleSeq, down: tv.down, up: tv.up))
            if rateHistory.count > 3600 { rateHistory.removeFirst(rateHistory.count - 3600) }
            peakDown = max(peakDown, tv.down)
            peakUp = max(peakUp, tv.up)
            recordUsage(traffic: tv)
        }
        if let cv {
            trackRequests(cv.connections)
        }
        if tv == nil && cv == nil {
            lastError = "内核接口暂无响应"
        } else {
            lastError = nil
        }
    }

    private func recordUsage(traffic tv: TrafficSnapshot) {
        let downDelta = StatsLogic.counterDelta(previous: prevDownTotal, current: tv.downTotal)
        let upDelta = StatsLogic.counterDelta(previous: prevUpTotal, current: tv.upTotal)
        prevDownTotal = tv.downTotal
        prevUpTotal = tv.upTotal
        guard downDelta + upDelta > 0 else {
            // 首轮无增量也先建立基线，避免把启动前已存在连接的累计字节算作增量
            if !hasConnBaseline && !connections.isEmpty {
                for conn in connections {
                    let isDirect = conn.chains.contains("DIRECT") || conn.primaryOutbound == "DIRECT"
                    seenConnBytes[conn.id] = (conn.upload, conn.download, isDirect)
                }
                hasConnBaseline = true
            }
            return
        }
        // 代理/直连占比按当前连接字节增量估算分配（真实连接链判定；建立基线后新出现连接计入首轮字节）
        var proxyDelta: Int64 = 0
        var directDelta: Int64 = 0
        for conn in connections {
            let prev = seenConnBytes[conn.id]
            let prevUp: Int64? = prev?.up ?? (hasConnBaseline ? 0 : nil)
            let prevDown: Int64? = prev?.down ?? (hasConnBaseline ? 0 : nil)
            let dUp = StatsLogic.counterDelta(previous: prevUp, current: conn.upload)
            let dDown = StatsLogic.counterDelta(previous: prevDown, current: conn.download)
            let isDirect = conn.chains.contains("DIRECT") || conn.primaryOutbound == "DIRECT"
            if isDirect { directDelta += dUp + dDown } else { proxyDelta += dUp + dDown }
            seenConnBytes[conn.id] = (conn.upload, conn.download, isDirect)
        }
        if !connections.isEmpty { hasConnBaseline = true }
        let now = Date()
        let key = StatsLogic.dayKey(for: now)
        var day = usageDays.first(where: { $0.dayKey == key }) ?? UsageDay(dayKey: key)
        StatsLogic.applyUsage(to: &day, downloadDelta: downDelta, uploadDelta: upDelta,
                              proxyDelta: proxyDelta, directDelta: directDelta,
                              hour: Calendar.current.component(.hour, from: now))
        usageDays.removeAll { $0.dayKey == key }
        usageDays.append(day)
        usageDays.sort { $0.dayKey < $1.dayKey }
        if usageDays.count > 92 { usageDays.removeFirst(usageDays.count - 92) }
        if sampleSeq % 10 == 0, let data = try? JSONEncoder().encode(usageDays) {
            UserDefaults.standard.set(data, forKey: usageKey)
        }
    }

    private func trackRequests(_ active: [ActiveConnection]) {
        let activeIDs = Set(active.map(\.id))
        // id 字典定位已有请求，避免逐条线性查找；新请求先收集、最后整批插到头部
        // （逆序插入以保持原逐条 insert(at: 0) 的顺序）
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(recentRequests.count)
        for (idx, req) in recentRequests.enumerated() where indexByID[req.id] == nil {
            indexByID[req.id] = idx
        }
        var newRequests: [RecentRequest] = []
        var newIndexByID: [String: Int] = [:]
        for conn in active {
            if let idx = indexByID[conn.id] {
                recentRequests[idx].upload = conn.upload
                recentRequests[idx].download = conn.download
                recentRequests[idx].closedAt = nil
            } else if let idx = newIndexByID[conn.id] {
                newRequests[idx].upload = conn.upload
                newRequests[idx].download = conn.download
            } else {
                requestTotal += 1
                newIndexByID[conn.id] = newRequests.count
                newRequests.append(RecentRequest(
                    id: conn.id, host: conn.endpointText, network: conn.network,
                    rule: conn.rulePayload.isEmpty ? conn.rule : "\(conn.rule),\(conn.rulePayload)",
                    policy: conn.chainText, upload: conn.upload, download: conn.download,
                    start: conn.start, destIP: conn.destinationIP, destPort: conn.destinationPort,
                    sourcePort: conn.sourcePort, inboundType: conn.inboundType,
                    chains: conn.chains, closedAt: nil))
            }
        }
        if !newRequests.isEmpty {
            recentRequests.insert(contentsOf: newRequests.reversed(), at: 0)
        }
        for idx in recentRequests.indices
        where recentRequests[idx].closedAt == nil && !activeIDs.contains(recentRequests[idx].id) {
            recentRequests[idx].closedAt = Date()
        }
        if recentRequests.count > 300 {
            recentRequests.removeLast(recentRequests.count - 300)
        }
        // 清理已关闭连接的字节跟踪
        seenConnBytes = seenConnBytes.filter { activeIDs.contains($0.key) }
    }

    func clearSessionStats() {
        recentRequests = []
        requestTotal = 0
        rateHistory = []
        peakDown = 0
        peakUp = 0
    }

    // MARK: 用量查询

    func usage(period: Int) -> UsageDay {
        let now = Date()
        switch period {
        case 0:
            let key = StatsLogic.dayKey(for: now)
            return usageDays.first(where: { $0.dayKey == key }) ?? UsageDay(dayKey: key)
        case 1:
            return StatsLogic.sum(days: usageDays, monthPrefix: StatsLogic.monthKey(for: now))
        default:
            let last = Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now
            return StatsLogic.sum(days: usageDays, monthPrefix: StatsLogic.monthKey(for: last))
        }
    }

    // MARK: 排行

    func hostRanking() -> [StatsLogic.RankEntry] {
        StatsLogic.ranking(recentRequests.map {
            (name: $0.host, bytes: $0.upload + $0.download)
        })
    }

    func policyRanking() -> [StatsLogic.RankEntry] {
        StatsLogic.ranking(recentRequests.map {
            (name: $0.policy, bytes: $0.upload + $0.download)
        })
    }

    // MARK: DNS 延迟与缓存

    func measureDNSLatency(endpoint: ClashControllerEndpoint) async {
        let start = Date()
        do {
            let result = try await ClashAPIClient.queryDNS(
                domain: "www.apple.com", type: "A", endpoint: endpoint)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            dnsLatencySamples.append(ms)
            if dnsLatencySamples.count > 24 {
                dnsLatencySamples.removeFirst(dnsLatencySamples.count - 24)
            }
            recordDNSCache(domain: "www.apple.com", type: "A", result: result)
        } catch {
            lastError = "DNS 测速失败：\(error.localizedDescription)"
        }
    }

    func recordDNSCache(domain: String, type: String, result: DNSQueryResult) {
        let ttl = result.answers.map(\.ttl).min() ?? 0
        guard ttl > 0, !result.answers.isEmpty else { return }
        let entry = DNSCacheEntry(domain: domain, type: type,
                                  answers: result.answers.map(\.data),
                                  ttl: ttl, fetchedAt: Date())
        dnsCache.removeAll { $0.id == entry.id }
        dnsCache.insert(entry, at: 0)
        if dnsCache.count > 100 { dnsCache.removeLast(dnsCache.count - 100) }
    }

    func clearDNSCache() { dnsCache = []; dnsLatencySamples = [] }

    var dnsAverageLatency: Int? {
        guard !dnsLatencySamples.isEmpty else { return nil }
        return dnsLatencySamples.reduce(0, +) / dnsLatencySamples.count
    }

    // MARK: 外部 IP（经当前出站查询，连接时即出口 IP）

    func refreshExternalIP() async {
        var info = ExternalIPInfo()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var got = false
        func assignIP(_ ip: String) {
            if ip.contains(":") {
                info.ipv6 = ip
            } else {
                info.ipv4 = ip
            }
            got = true
        }
        // 主源 JSON（地区/运营商/ASN）；仅接受 HTTP 2xx 响应，非 JSON 也容错提取合法 IP
        if let (data, resp) = try? await session.data(
            from: URL(string: "https://ipapi.co/json/")!),
           let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ip = obj["ip"] as? String, !ip.isEmpty {
                assignIP(ip)
                let city = obj["city"] as? String ?? ""
                let country = obj["country_name"] as? String ?? ""
                info.region = [country, city].filter { !$0.isEmpty }.joined(separator: " · ")
                info.isp = obj["org"] as? String ?? ""
                info.asn = obj["asn"] as? String ?? ""
            } else if let ip = StatsLogic.extractIP(from: data) {
                assignIP(ip)
            }
        }
        // 兜底纯文本 IPv4
        if info.ipv4.isEmpty, let (data, resp) = try? await session.data(
            from: URL(string: "https://api.ipify.org")!),
           let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
           let ip = StatsLogic.extractIP(from: data) {
            assignIP(ip)
        }
        if info.ipv6.isEmpty, let (data6, resp6) = try? await session.data(
            from: URL(string: "https://api64.ipify.org")!),
           let http6 = resp6 as? HTTPURLResponse, (200...299).contains(http6.statusCode),
           let ip6 = StatsLogic.extractIP(from: data6), ip6.contains(":") {
            assignIP(ip6)
        }
        if got {
            info.fetchedAt = Date()
        } else {
            info.error = "出口 IP 查询失败"
            AppLog.log("[网络] 出口 IP 查询失败（主源与兜底均未返回可用 IP）")
        }
        externalIP = info
    }

    // MARK: 本地网络

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let kind: String
            if path.usesInterfaceType(.wifi) { kind = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { kind = "蜂窝" }
            else if path.usesInterfaceType(.wiredEthernet) { kind = "有线" }
            else { kind = path.status == .satisfied ? "已联网" : "无网络" }
            Task { @MainActor in
                self?.networkKind = kind
                self?.refreshLocalIP()
            }
        }
        monitor.start(queue: DispatchQueue(label: "mengyu.path"))
    }

    func refreshLocalIP() {
        var addr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addr) == 0, let first = addr else { return }
        defer { freeifaddrs(addr) }
        var wifi = ""
        var cell = ""
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let name = String(cString: cur.pointee.ifa_name)
            if cur.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(cur.pointee.ifa_addr, socklen_t(cur.pointee.ifa_addr!.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if name == "en0" { wifi = ip }
                    if name.hasPrefix("pdp_ip") { cell = ip }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        localIP = !wifi.isEmpty ? wifi : cell
    }
}

// MARK: - 临时规则存储

@MainActor
final class TempRuleStore: ObservableObject {
    static let shared = TempRuleStore()
    @Published var rules: [StatsLogic.TempRule] = []
    private let key = "mengyu.tempRules.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([StatsLogic.TempRule].self, from: data) {
            rules = decoded
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func add(_ rule: StatsLogic.TempRule) { rules.insert(rule, at: 0); save() }
    func remove(id: String) { rules.removeAll { $0.id == id }; save() }
}
