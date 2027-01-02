import Foundation

// MARK: - MITM 抓包样本 / 失败日志去重 / fail-open 熔断（纯逻辑，App 与隧道扩展共用，可自测）

enum CaptureSample {
    /// 给 agent 分析的响应样本：JSON/文本给脱敏文本样本；二进制/非 JSON 给
    /// protobuf 字段直方图 + 前若干字节 hex 摘要，不只给字节数。
    /// 不再被 content-type 挡住：空、octet-stream、x-protobuf 等变体都按非文本处理。
    static func describe(body: Data, contentType: String) -> String {
        guard !body.isEmpty else { return "" }
        let ct = contentType.lowercased()
        let declaredText = ct.contains("json") || ct.contains("text")
            || ct.contains("javascript") || ct.contains("xml")
            || ct.contains("x-www-form-urlencoded")
        if declaredText {
            if body.count <= 64 * 1024,
               let text = String(data: body, encoding: .utf8) {
                return " 样本:\(SensitiveMasker.maskText(String(text.prefix(600))))"
            }
            let prefixData = Data(body.prefix(1024))
            let preview = String(decoding: prefixData, as: UTF8.self)
            return " 文本样本[ct=\(ct) \(body.count)B]:\(SensitiveMasker.maskText(String(preview.prefix(400))))"
        }
        if body.count <= 64 * 1024, isMostlyPrintableText(body),
           let text = String(data: body, encoding: .utf8) {
            return " 样本:\(SensitiveMasker.maskText(String(text.prefix(600))))"
        }
        let histogram = protobufFieldHistogram(body)
        let hex = body.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
        var out = " 二进制样本[ct=\(ct.isEmpty ? "空" : ct)] hex前\(min(48, body.count))B:\(hex)"
        if !histogram.isEmpty {
            out += " proto字段:\(histogram)"
        }
        return out
    }

    static func isMostlyPrintableText(_ body: Data) -> Bool {
        guard body.count <= 64 * 1024 else { return false }
        let sample = body.prefix(512)
        guard !sample.isEmpty else { return false }
        let printable = sample.filter {
            $0 == 0x0A || $0 == 0x0D || $0 == 0x09 || (0x20...0x7E).contains($0) || $0 >= 0x80
        }.count
        // 含大量控制字节即二进制；纯 UTF-8 文本的非 ASCII 字节也算可打印，
        // 故再要求整体能解码且无 NUL。
        return printable == sample.count && !sample.contains(0)
            && String(data: body, encoding: .utf8) != nil
    }

    /// 顶层 protobuf 字段直方图（字段号:次数/总字节），供 agent 判断广告字段位置。
    static func protobufFieldHistogram(_ data: Data) -> String {
        var stats: [Int: (count: Int, bytes: Int)] = [:]
        var index = data.startIndex
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index = data.index(after: index)
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        var guardCount = 0
        while index < data.endIndex, guardCount < 100_000 {
            guardCount += 1
            let fieldStart = index
            guard let tag = readVarint(), tag > 0 else { break }
            let field = Int(tag >> 3)
            let wire = Int(tag & 0x07)
            switch wire {
            case 0:
                guard readVarint() != nil else { return histogramText(stats) }
            case 1:
                guard data.distance(from: index, to: data.endIndex) >= 8 else {
                    return histogramText(stats)
                }
                index = data.index(index, offsetBy: 8)
            case 2:
                guard let length = readVarint(),
                      length <= UInt64(data.distance(from: index, to: data.endIndex))
                else { return histogramText(stats) }
                index = data.index(index, offsetBy: Int(length))
            case 5:
                guard data.distance(from: index, to: data.endIndex) >= 4 else {
                    return histogramText(stats)
                }
                index = data.index(index, offsetBy: 4)
            default:
                return histogramText(stats)
            }
            let size = data.distance(from: fieldStart, to: index)
            var entry = stats[field] ?? (0, 0)
            entry.count += 1
            entry.bytes += size
            stats[field] = entry
        }
        return histogramText(stats)
    }

    private static func histogramText(_ stats: [Int: (count: Int, bytes: Int)]) -> String {
        stats.keys.sorted().prefix(40)
            .map { "\($0):x\(stats[$0]!.count)/\(stats[$0]!.bytes)B" }
            .joined(separator: ",")
    }
}

/// 同类失败日志去重限频：60 秒窗口内同 key 只打第一条，其余计数；
/// 窗口过期后的下一条带上「窗口内共 N 次」汇总，不刷屏淹没有效行。
final class FailureLogDeduper: @unchecked Sendable {
    static let windowSeconds: TimeInterval = 60
    static let maxEntries = 256
    private let lock = NSLock()
    private var entries: [String: (windowStart: Date, count: Int)] = [:]

    /// 返回应打的日志行（nil = 本条被合并抑制）。
    func line(key: String, message: String, now: Date = Date()) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if entries.count >= Self.maxEntries {
            entries = entries.filter { now.timeIntervalSince($0.value.windowStart) < Self.windowSeconds * 2 }
            if entries.count >= Self.maxEntries {
                let oldestKeys = entries
                    .sorted { $0.value.windowStart < $1.value.windowStart }
                    .prefix(entries.count - Self.maxEntries / 2)
                    .map(\.key)
                for k in oldestKeys { entries.removeValue(forKey: k) }
            }
        }
        if let entry = entries[key],
           now.timeIntervalSince(entry.windowStart) < Self.windowSeconds {
            entries[key] = (entry.windowStart, entry.count + 1)
            return nil
        }
        let previous = entries[key]?.count ?? 0
        entries[key] = (now, 1)
        if previous > 1 {
            return "\(message)（上一窗口同类失败共 \(previous) 次，已合并）"
        }
        return message
    }

    func suppressedCount(key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return max(0, (entries[key]?.count ?? 1) - 1)
    }
}

/// fail-open 熔断：同一 host 上游连续失败达阈值后，冷却期内对该 host 透传不解密
/// （先保证 App 能正常用），冷却后仅放行单个半开试探，试探失败立刻重开冷却。
/// 保守值：连续失败 5 次熔断，冷却 300 秒。
final class MITMCircuitBreaker: @unchecked Sendable {
    static let failureThreshold = 5
    static let cooldownSeconds: TimeInterval = 300
    /// 半开试探名额超时：试探连接若中途断开未回报成功/失败，名额不能被永久占用，
    /// 超过该时长视为名额自动释放，可重新放行一条试探。
    static let probingTimeoutSeconds: TimeInterval = 60

    private let lock = NSLock()
    private var consecutiveFailures: [String: Int] = [:]
    private var openUntil: [String: Date] = [:]
    /// 试探名额占用时间（host → 开始试探时刻）。
    private var probingSince: [String: Date] = [:]

    /// 当前是否应透传（熔断中）。冷却到期自动半开：只放行 1 条 MITM 试探，避免并发惊群；
    /// 试探超过 probingTimeoutSeconds 未回报则名额过期，重新放行一条。
    func shouldBypass(host: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let until = openUntil[host] else { return false }
        if now < until { return true }
        if let since = probingSince[host],
           now.timeIntervalSince(since) < Self.probingTimeoutSeconds {
            return true
        }
        probingSince[host] = now
        return false
    }

    /// 清空全部熔断状态（隧道 stop 时调用，重启后不带旧状态）。
    func reset() {
        lock.lock()
        consecutiveFailures.removeAll()
        openUntil.removeAll()
        probingSince.removeAll()
        lock.unlock()
    }

    func isOpen(host: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let until = openUntil[host] else { return false }
        return now < until
    }

    func openHosts(now: Date = Date()) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return openUntil.filter { now < $0.value }.map { $0.key }.sorted()
    }

    /// 记录一次上游失败；刚触发熔断或半开试探失败重开时返回提示文案，否则 nil。
    func recordFailure(host: String, now: Date = Date()) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if probingSince.removeValue(forKey: host) != nil {
            openUntil[host] = now.addingTimeInterval(Self.cooldownSeconds)
            return "[mitm] 半开试探失败 host=\(host)：继续熔断透传 \(Int(Self.cooldownSeconds)) 秒"
        }
        let count = (consecutiveFailures[host] ?? 0) + 1
        consecutiveFailures[host] = count
        if count >= Self.failureThreshold, openUntil[host] == nil {
            openUntil[host] = now.addingTimeInterval(Self.cooldownSeconds)
            return "[mitm] 熔断开启 host=\(host)：上游连续失败 \(count) 次，"
                + "\(Int(Self.cooldownSeconds)) 秒内该 host 透传不解密（fail-open，先保证能用），冷却后自动重试 MITM"
        }
        return nil
    }

    func recordSuccess(host: String) {
        lock.lock()
        consecutiveFailures[host] = 0
        openUntil.removeValue(forKey: host)
        probingSince.removeValue(forKey: host)
        lock.unlock()
    }
}

/// 根据 MITM 域名列表计算 NEProxySettings.matchDomains，
/// 在仅启用 MITM（未开回环）时只将目标域名送进 MITM 代理，避免无关 App 流量占用扩展线程与内存。
enum ProxyMatchDomainBuilder {
    static func matchDomains(
        mitmHostnames: [String],
        loopbackEnabled: Bool,
        urlRewritePatterns: [String] = []
    ) -> [String] {
        if loopbackEnabled { return [""] }
        // 若存在可能命中明文 HTTP 的 URL Rewrite（非 ^https: / ^https\: 开头），回退全域名接管避免漏改写。
        for pattern in urlRewritePatterns {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty { continue }
            if !(trimmed.hasPrefix("^https:") || trimmed.hasPrefix("^https\\:")) {
                return [""]
            }
        }
        var result: [String] = []
        var seen: Set<String> = []
        for raw in mitmHostnames {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || trimmed.hasPrefix("-") { continue }
            // 去掉可选 :port 后缀
            let hostPart: String
            if let colon = trimmed.lastIndex(of: ":"),
               !trimmed.contains("]"),
               Int(trimmed[trimmed.index(after: colon)...]) != nil {
                hostPart = String(trimmed[..<colon])
            } else {
                hostPart = trimmed
            }
            var domain = hostPart
            if domain.hasPrefix("*.") {
                domain = String(domain.dropFirst(2))
            } else if domain.hasPrefix(".") {
                domain = String(domain.dropFirst(1))
            }
            // 含通配符、空串、纯 IP 或非法字符时保守回退全域名
            if domain.isEmpty || domain.contains("*") || domain.contains("?")
                || !domain.contains(".") || isIPv4Literal(domain) {
                return [""]
            }
            if seen.insert(domain).inserted {
                result.append(domain)
            }
        }
        return result.isEmpty ? [""] : result
    }

    private static func isIPv4Literal(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let n = Int(part) else { return false }
            return (0...255).contains(n)
        }
    }
}

