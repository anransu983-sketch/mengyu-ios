import Darwin
import Foundation

/// 0.7.0 首页卡片流 / 工具页的纯逻辑（Foundation only，供 selftest 覆盖）。
/// 数据全部来自 mihomo 内核连接与流量接口的真实采样，不编造。

struct UsageDay: Codable, Equatable, Sendable {
    var dayKey: String          // yyyy-MM-dd（本地时区）
    var download: Int64 = 0
    var upload: Int64 = 0
    var proxyBytes: Int64 = 0   // 经代理出口的字节（连接链非 DIRECT）
    var directBytes: Int64 = 0
    var hourly: [Int64] = Array(repeating: 0, count: 24)  // 当日逐小时总字节
    var total: Int64 { download + upload }
}

enum StatsLogic {
    /// 从任意响应（JSON/纯文本/HTML）提取第一个合法 IPv4 或 IPv6（使用 inet_pton 严检，排除 `::`、`12:34:56` 等误匹配）。
    static func extractIP(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let fullRange = NSRange(text.startIndex..., in: text)

        if let re4 = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#) {
            for m in re4.matches(in: text, range: fullRange) {
                guard let r = Range(m.range, in: text) else { continue }
                let ip = String(text[r])
                var addr4 = in_addr()
                if inet_pton(AF_INET, ip, &addr4) == 1 {
                    return ip
                }
            }
        }

        if let re6 = try? NSRegularExpression(pattern: #"(?<![0-9A-Fa-f:])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![0-9A-Fa-f:])"#) {
            for m in re6.matches(in: text, range: fullRange) {
                guard let r = Range(m.range, in: text) else { continue }
                let ip = String(text[r])
                if ip == "::" || ip == "::1" || ip.hasPrefix("::") && ip.count <= 3 { continue }
                var addr6 = in6_addr()
                if inet_pton(AF_INET6, ip, &addr6) == 1 {
                    let isZero = withUnsafeBytes(of: &addr6) { bytes in
                        bytes.allSatisfy { $0 == 0 }
                    }
                    if !isZero { return ip }
                }
            }
        }
        return nil
    }
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func monthKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// 内核累计计数差分：计数回退（重连清零）时增量记 0，不产生负数假流量。
    static func counterDelta(previous: Int64?, current: Int64) -> Int64 {
        guard let previous else { return 0 }
        return current > previous ? current - previous : 0
    }

    static func applyUsage(to day: inout UsageDay, downloadDelta: Int64, uploadDelta: Int64,
                           proxyDelta: Int64, directDelta: Int64, hour: Int) {
        day.download += max(0, downloadDelta)
        day.upload += max(0, uploadDelta)
        day.proxyBytes += max(0, proxyDelta)
        day.directBytes += max(0, directDelta)
        if day.hourly.count != 24 { day.hourly = Array(repeating: 0, count: 24) }
        if (0..<24).contains(hour) {
            day.hourly[hour] += max(0, downloadDelta) + max(0, uploadDelta)
        }
    }

    static func sum(days: [UsageDay], monthPrefix: String) -> UsageDay {
        var out = UsageDay(dayKey: monthPrefix)
        for d in days where d.dayKey.hasPrefix(monthPrefix) {
            out.download += d.download
            out.upload += d.upload
            out.proxyBytes += d.proxyBytes
            out.directBytes += d.directBytes
            for h in 0..<24 where h < d.hourly.count { out.hourly[h] += d.hourly[h] }
        }
        return out
    }

    struct RankEntry: Identifiable, Equatable, Sendable {
        var id: String { name }
        var name: String
        var bytes: Int64
        var count: Int
    }

    /// 排行聚合：按名称汇总字节与条数，降序，占比由调用方按总和算。
    static func ranking(_ pairs: [(name: String, bytes: Int64)], limit: Int = 8) -> [RankEntry] {
        var map: [String: RankEntry] = [:]
        for p in pairs where !p.name.isEmpty {
            var e = map[p.name] ?? RankEntry(name: p.name, bytes: 0, count: 0)
            e.bytes += max(0, p.bytes)
            e.count += 1
            map[p.name] = e
        }
        return Array(map.values.sorted { $0.bytes > $1.bytes }.prefix(limit))
    }

    static func share(part: Int64, total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(part) / Double(total)))
    }

    // MARK: 事件（从 App 日志真实行解析）

    struct LogEvent: Identifiable, Equatable, Sendable {
        var id: String { "\(stamp)-\(text)" }
        var stamp: String
        var text: String
        var isWarning: Bool
    }

    static func parseEvents(logText: String, limit: Int = 50) -> [LogEvent] {
        var out: [LogEvent] = []
        for line in logText.split(separator: "\n").reversed() {
            let s = String(line)
            let warn = s.contains("失败") || s.contains("错误") || s.contains("警告")
                || s.contains("拦截") || s.contains("超时")
            guard warn || s.contains("[连接]") || s.contains("[MCP]") else { continue }
            var stamp = ""
            var text = s
            if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
                stamp = String(s[s.index(after: s.startIndex)..<close])
                text = String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            }
            out.append(LogEvent(stamp: stamp, text: text, isWarning: warn))
            if out.count >= limit { break }
        }
        return out
    }

    /// 通知/事件分类（策略组/脚本/资源/网络/其他）
    static func eventCategory(_ text: String) -> String {
        if text.contains("策略") || text.contains("节点") || text.contains("测速") { return "策略组" }
        if text.contains("模块") || text.contains("脚本") || text.contains("改包") { return "脚本" }
        if text.contains("订阅") || text.contains("配置") || text.contains("导入") { return "资源" }
        if text.contains("连接") || text.contains("隧道") || text.contains("DNS") { return "网络" }
        return "其他"
    }

    // MARK: 临时规则注入（连接时 prepend 到 rules 头部，真实生效）

    struct TempRule: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var type: String        // DOMAIN / DOMAIN-SUFFIX / DOMAIN-KEYWORD / IP-CIDR / GEOIP
        var content: String
        var policy: String      // DIRECT / REJECT / 策略组名
        var comment: String
        var enabled: Bool
        var ruleLine: String {
            content.isEmpty ? "\(type),\(policy)" : "\(type),\(content),\(policy)"
        }
    }

    /// 把启用的临时规则插到 YAML rules: 列表头部，跟随现有条目缩进；无 rules 时新建。
    static func injectTempRules(yaml: String, rules: [TempRule]) -> String {
        let active = rules.filter { $0.enabled && !$0.policy.isEmpty }
        guard !active.isEmpty else { return yaml }
        var lines = yaml.components(separatedBy: "\n")
        if let idx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == "rules:"
                && !$0.hasPrefix(" ") && !$0.hasPrefix("\t")
        }) {
            var indent = "  "
            for j in (idx + 1)..<lines.count {
                let t = lines[j].trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("- ") || t == "-" {
                    indent = String(lines[j].prefix(while: { $0 == " " }))
                    if indent.isEmpty { indent = "  " }
                    break
                }
                if !t.isEmpty && !t.hasPrefix("#") { break }
            }
            let injected = active.map { "\(indent)- \($0.ruleLine)" }
            lines.insert(contentsOf: injected, at: idx + 1)
            return lines.joined(separator: "\n")
        }
        var out = yaml
        if !out.hasSuffix("\n") { out += "\n" }
        out += "rules:\n" + active.map { "  - \($0.ruleLine)" }.joined(separator: "\n")
            + "\n  - MATCH,DIRECT\n"
        return out
    }

    // MARK: 首页卡片显隐排序

    static func mergedCardOrder(saved: [String], all: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in saved where all.contains(id) && !seen.contains(id) {
            seen.insert(id); out.append(id)
        }
        for id in all where !seen.contains(id) { out.append(id) }
        return out
    }

    // MARK: IP 隐私打码（0.7.1：默认隐藏中间段，点开才看全）

    /// IPv4 保留首尾段、IPv6 保留首尾组，中间打码；非 IP 原样返回空串处理。
    static func maskedIP(_ ip: String) -> String {
        let t = ip.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return t }
        if t.contains(":") {
            let groups = t.split(separator: ":", omittingEmptySubsequences: false)
            guard groups.count >= 3, let first = groups.first, let last = groups.last,
                  !first.isEmpty else { return "••••" }
            return "\(first):••••:\(last)"
        }
        let parts = t.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return "\(parts[0]).••.••.\(parts[3])"
        }
        return "••••"
    }

    // MARK: DNS 缓存条目过期判定

    static func dnsRemainingSeconds(expiresAt: Date, now: Date) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now)))
    }
}
