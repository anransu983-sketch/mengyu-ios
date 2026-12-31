import Foundation

// MARK: - 连接级抓包去广告分析
//
// 梦屿在隧道里能看到的是连接元数据：域名/IP/端口/命中规则/流量（类似 Surge 的连接列表），
// 看不到 HTTPS 的 URL 路径与正文（那需要 MITM + 用户手动安装并信任 CA，内核当前没有重写引擎）。
// 因此去广告走域名级拦截：从活跃连接中识别广告/追踪域名，生成 REJECT 规则提案，
// 经用户预览确认后生效，可回滚。同域混排的广告（YouTube/信息流内嵌广告）域名级拦不掉，
// 分析结果里会明确说明，不冒充能做到内容级去广告。

struct AdTrafficCandidate: Equatable, Sendable {
    var host: String
    var matchedSuffix: String
    var confidence: String
    var reason: String
    var connectionCount: Int
    var totalBytes: Int64
    var suggestedRule: String
    var alreadyBlocked: Bool
}

enum AdTrafficAnalyzer {
    /// 已知广告/追踪域名后缀（高置信，可整后缀拦截）。
    static let knownAdSuffixes: [String] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagmanager.com", "google-analytics.com", "adservice.google.com",
        "2mdn.net", "amazon-adsystem.com", "ads.yahoo.com", "advertising.com",
        "adnxs.com", "rubiconproject.com", "pubmatic.com", "openx.net",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "scorecardresearch.com", "quantserve.com", "moatads.com", "adsrvr.org",
        "smartadserver.com", "yieldmo.com", "adform.net", "bidswitch.net",
        "casalemedia.com", "sharethrough.com", "teads.tv", "triplelift.com",
        "lijit.com", "sovrn.com", "media.net", "mgid.com", "revcontent.com",
        "unityads.unity3d.com", "applovin.com", "ironsrc.com", "vungle.com",
        "chartboost.com", "adcolony.com", "inmobi.com", "admaster.com.cn",
        "tanx.com", "alimama.com", "mmstat.com", "cnzz.com", "umeng.com",
        "umtrack.com", "talkingdata.com", "miaozhen.com", "domob.cn",
        "gdt.qq.com", "e.qq.com", "adview.cn", "mediav.com", "ipinyou.com",
        "adsame.com", "wrating.com", "gridsumdissector.com",
    ]

    /// 主机名标签命中这些词时为中置信（只建议拦该主机，不整域拦截）。
    static let keywordLabels: Set<String> = [
        "ad", "ads", "advert", "advertising", "banner", "tracking", "tracker",
        "analytics", "telemetry", "metrics", "adservice", "adserver", "adpush",
    ]

    static func isIPAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ Int($0) != nil }) { return true }
        return host.contains(":")
    }

    static func classify(host rawHost: String) -> (suffix: String, confidence: String, reason: String)? {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !host.isEmpty, !isIPAddress(host), host.contains(".") else { return nil }
        for suffix in knownAdSuffixes where host == suffix || host.hasSuffix("." + suffix) {
            return (suffix, "high", "已知广告/追踪域名后缀 \(suffix)")
        }
        let labels = host.split(separator: ".").map(String.init)
        // 只看子域名标签，避免把 adidas.com 这类正常域名误判。
        for label in labels.dropLast(2) where keywordLabels.contains(label) {
            return (host, "medium", "子域名标签含广告/追踪关键词「\(label)」")
        }
        return nil
    }

    static func analyze(
        connections: [ActiveConnection],
        rules: [RuleItem]
    ) -> [AdTrafficCandidate] {
        var grouped: [String: AdTrafficCandidate] = [:]
        for conn in connections {
            let host = conn.host.lowercased()
            guard let hit = classify(host: host) else { continue }
            let blocked = rules.contains { rule in
                rule.proxy.uppercased() == "REJECT"
                    && (host == rule.payload.lowercased()
                        || host.hasSuffix("." + rule.payload.lowercased()))
            } || conn.rule.uppercased().contains("REJECT")
            let rule = hit.confidence == "high"
                ? "DOMAIN-SUFFIX,\(hit.suffix),REJECT"
                : "DOMAIN,\(host),REJECT"
            let key = rule
            if var existing = grouped[key] {
                existing.connectionCount += 1
                existing.totalBytes += conn.upload + conn.download
                existing.alreadyBlocked = existing.alreadyBlocked && blocked
                grouped[key] = existing
            } else {
                grouped[key] = AdTrafficCandidate(
                    host: host,
                    matchedSuffix: hit.suffix,
                    confidence: hit.confidence,
                    reason: hit.reason,
                    connectionCount: 1,
                    totalBytes: conn.upload + conn.download,
                    suggestedRule: rule,
                    alreadyBlocked: blocked
                )
            }
        }
        return grouped.values.sorted {
            if $0.alreadyBlocked != $1.alreadyBlocked { return !$0.alreadyBlocked }
            if $0.confidence != $1.confidence { return $0.confidence == "high" }
            return $0.totalBytes > $1.totalBytes
        }
    }
}
