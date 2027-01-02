import Foundation

/// 在用户 Clash YAML 之上注入梦屿的运行时设置：
/// - 本地回环入站 port 3080 / socks-port 3090，只绑 127.0.0.1
/// - tun 开启（gvisor 栈、auto-route、dns-hijack、loopback-address 10.7.0.1）
/// - 当工作目录未预置 GeoIP/GeoSite/ASN 文件时，剔除会导致内核在 NE 下拒启的 Geo 规则
///   （保留 GEOIP,LAN 等无需数据文件的规则），并关闭 fallback-filter.geoip。
/// 用户配置里同名的顶层键会被剔除后以注入值为准；proxies / proxy-groups / rules / dns 原样保留。
enum ConfigInjector {
    private static let overriddenKeys: Set<String> = [
        "port", "socks-port", "mixed-port", "redir-port", "tproxy-port",
        "allow-lan", "bind-address", "tun", "external-controller",
        "external-ui", "secret", "log-level", "ipv6",
    ]

    struct GeodataAvailability {
        var hasGeoIP: Bool
        var hasGeoSite: Bool
        var hasASN: Bool

        static let none = GeodataAvailability(hasGeoIP: false, hasGeoSite: false, hasASN: false)
        static let all = GeodataAvailability(hasGeoIP: true, hasGeoSite: true, hasASN: true)

        static func detect(in workingDirectory: URL) -> GeodataAvailability {
            let fm = FileManager.default
            let geoIP = fm.fileExists(atPath: workingDirectory.appendingPathComponent("geoip.metadb").path)
                || fm.fileExists(atPath: workingDirectory.appendingPathComponent("Country.mmdb").path)
                || fm.fileExists(atPath: workingDirectory.appendingPathComponent("GeoIP.dat").path)
            let geoSite = fm.fileExists(atPath: workingDirectory.appendingPathComponent("GeoSite.dat").path)
                || fm.fileExists(atPath: workingDirectory.appendingPathComponent("geosite.dat").path)
            let asn = fm.fileExists(atPath: workingDirectory.appendingPathComponent("ASN.mmdb").path)
            return GeodataAvailability(hasGeoIP: geoIP, hasGeoSite: geoSite, hasASN: asn)
        }
    }

    static func inject(
        userYAML: String,
        loopbackEnabled: Bool,
        geodata: GeodataAvailability = .none,
        controllerAddress: String? = nil,
        controllerSecret: String? = nil,
        quicBlockHosts: [String] = [],
        extraRules: [String] = []
    ) -> String {
        let normalizedYAML = userYAML
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var body = stripTopLevelKeys(normalizedYAML, keys: overriddenKeys)
        body = stripUnavailableGeoReferences(body, geodata: geodata)
        let tsubasaRewrite = TsubasaYAMLTools.rewriteForSidecar(
            yaml: body,
            basePort: SharedState.tsubasaBasePort
        )
        body = tsubasaRewrite.rewrittenYAML

        // 收集所有域名型 Tsubasa 服务端地址，注入 fake-ip-filter，防止默认 fake-ip DNS 把旁路拨号黑洞到 198.18.0.x。
        var tsubasaDomainHosts: [String] = []
        var seenHost: Set<String> = []
        func collectDomain(_ host: String) {
            let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty, !Self.isIPLiteral(clean), !seenHost.contains(clean) else { return }
            seenHost.insert(clean)
            tsubasaDomainHosts.append(clean)
        }
        for mapping in tsubasaRewrite.mappings {
            collectDomain(mapping.node.server)
            for ep in mapping.node.candidateEndpoints() {
                collectDomain(ep.host)
            }
        }

        var header = """
        port: \(SharedState.httpPort)
        socks-port: \(SharedState.socksPort)
        allow-lan: false
        bind-address: 127.0.0.1
        log-level: info
        ipv6: false
        """
        if let controllerAddress, !controllerAddress.isEmpty,
           let controllerSecret, !controllerSecret.isEmpty {
            let escapedSecret = controllerSecret.replacingOccurrences(of: "'", with: "''")
            header += "\nexternal-controller: \(controllerAddress)\nsecret: '\(escapedSecret)'"
        }
        header += """

        tun:
          enable: true
          stack: gvisor
          auto-route: true
          auto-detect-interface: true
          dns-hijack:
            - any:53
        """
        if loopbackEnabled {
            header += "\n  loopback-address:\n    - \(SharedState.loopbackAddress)"
        }
        var result = header + "\n" + body
        if !extraRules.isEmpty {
            result = insertRulesAtTop(result, rules: extraRules)
        }
        if !quicBlockHosts.isEmpty {
            result = insertQUICBlockRules(result, hosts: quicBlockHosts)
        }
        if !containsTopLevelKey(result, key: "dns") {
            var dnsBlock = """

            dns:
              enable: true
              enhanced-mode: fake-ip
              fake-ip-range: 198.18.0.1/16
            """
            if !tsubasaDomainHosts.isEmpty {
                dnsBlock += "\n  fake-ip-filter:"
                for h in tsubasaDomainHosts {
                    dnsBlock += "\n    - '\(h)'"
                }
            }
            dnsBlock += """

              nameserver:
                - 223.5.5.5
                - 8.8.8.8
            """
            result += dnsBlock
        } else if !tsubasaDomainHosts.isEmpty {
            result = insertFakeIPFilterHosts(result, hosts: tsubasaDomainHosts)
        }
        // 以注入后的 result 检查 rules，避免 insertQUICBlockRules 已新建 rules: 后又追加第二段覆盖掉。
        if !containsTopLevelKey(result, key: "rules") {
            result += "\nrules:\n  - MATCH,DIRECT\n"
        }
        return result
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 { return true }
        var v6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 { return true }
        return false
    }

    /// 在已有 `dns:` 节里追加 Tsubasa 服务端域名到 `fake-ip-filter`。
    private static func insertFakeIPFilterHosts(_ yaml: String, hosts: [String]) -> String {
        guard !hosts.isEmpty else { return yaml }
        var lines = yaml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let dnsIdx = lines.firstIndex(where: { topLevelKey(of: $0)?.lowercased() == "dns" }) else {
            return yaml
        }
        var dnsEnd = lines.count
        for i in (dnsIdx + 1)..<lines.count {
            if topLevelKey(of: lines[i]) != nil {
                dnsEnd = i
                break
            }
        }
        if let filterIdx = (dnsIdx + 1..<dnsEnd).first(where: {
            let t = lines[$0].trimmingCharacters(in: .whitespaces)
            return t == "fake-ip-filter:" || t.hasPrefix("fake-ip-filter: #")
        }) {
            let baseIndent = String(lines[filterIdx].prefix(while: { $0 == " " || $0 == "\t" }))
            var itemIndent = baseIndent + "  "
            for i in (filterIdx + 1)..<dnsEnd {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { continue }
                if t.hasPrefix("- ") {
                    itemIndent = String(lines[i].prefix(while: { $0 == " " || $0 == "\t" }))
                }
                break
            }
            let injected = hosts.map { "\(itemIndent)- '\($0)'" }
            lines.insert(contentsOf: injected, at: filterIdx + 1)
            return lines.joined(separator: "\n")
        }
        let block = ["  fake-ip-filter:"] + hosts.map { "    - '\($0)'" }
        lines.insert(contentsOf: block, at: dnsEnd)
        return lines.joined(separator: "\n")
    }

    /// ProjectClash/Clash 在 iOS NE 下禁止联网拉 GeoData，若配置含未预置的 GEOIP/GEOSITE/IP-ASN
    /// 会直接拒绝启动。按实际磁盘可用情况清理缺失的 Geo 规则与 DNS geosite/geoip 项。
    static func stripUnavailableGeoReferences(
        _ yaml: String,
        geodata: GeodataAvailability
    ) -> String {
        let normalized = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if geodata.hasGeoIP && geodata.hasGeoSite && geodata.hasASN {
            return normalized
        }
        var out: [String] = []
        var currentSection: String? = nil
        var skippingIndentedBlockIndent: Int? = nil

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).count

            if let blockIndent = skippingIndentedBlockIndent {
                if trimmed.isEmpty || trimmed.hasPrefix("#") || indent > blockIndent {
                    continue
                }
                skippingIndentedBlockIndent = nil
            }

            if let top = topLevelKey(of: line) {
                currentSection = top.lowercased()
                if !geodata.hasGeoIP && !geodata.hasGeoSite && currentSection == "geodata-mode" {
                    continue
                }
                out.append(line)
                continue
            }

            if currentSection == "rules" || currentSection == "sub-rules" {
                if shouldDropRuleLine(trimmed, geodata: geodata) {
                    continue
                }
                out.append(line)
                continue
            }

            if currentSection == "dns" {
                let lower = trimmed.lowercased()
                if !geodata.hasGeoIP, lower.hasPrefix("geoip:") {
                    let prefix = String(line.prefix(indent))
                    out.append("\(prefix)geoip: false")
                    continue
                }
                if !geodata.hasGeoSite {
                    if lower == "geosite:" || lower.hasPrefix("geosite: #") || lower.hasPrefix("geosite: [") {
                        if !lower.hasPrefix("geosite: [") {
                            skippingIndentedBlockIndent = indent
                        }
                        continue
                    }
                    if lower.contains("geosite:") {
                        if !trimmed.hasPrefix("-"), trimmed.hasSuffix(":") {
                            skippingIndentedBlockIndent = indent
                        }
                        continue
                    }
                }
                out.append(line)
                continue
            }

            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    private static func shouldDropRuleLine(
        _ trimmed: String,
        geodata: GeodataAvailability
    ) -> Bool {
        guard trimmed.hasPrefix("-") else { return false }
        var body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        if (body.hasPrefix("'") && body.hasSuffix("'"))
            || (body.hasPrefix("\"") && body.hasSuffix("\"")), body.count >= 2 {
            body = String(body.dropFirst().dropLast())
        }
        let upper = body.uppercased()
        if !geodata.hasGeoIP {
            if matchesGeoToken(upper, tokens: ["GEOIP", "SRC-GEOIP"], allowLAN: true) {
                return true
            }
        }
        if !geodata.hasGeoSite {
            if matchesGeoToken(upper, tokens: ["GEOSITE"], allowLAN: false) {
                return true
            }
        }
        if !geodata.hasASN {
            if matchesGeoToken(upper, tokens: ["IP-ASN", "SRC-IP-ASN"], allowLAN: false) {
                return true
            }
        }
        return false
    }

    private static func matchesGeoToken(
        _ upperRule: String,
        tokens: [String],
        allowLAN: Bool
    ) -> Bool {
        for token in tokens {
            let pattern = #"(?:^|\()\s*"# + NSRegularExpression.escapedPattern(for: token) + #"\s*,\s*([^,()]*)"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(upperRule.startIndex..., in: upperRule)
            for match in regex.matches(in: upperRule, range: range) {
                if allowLAN, match.numberOfRanges > 1,
                   let valueRange = Range(match.range(at: 1), in: upperRule) {
                    let arg = upperRule[valueRange].trimmingCharacters(in: .whitespacesAndNewlines)
                    if arg == "LAN" { continue }
                }
                return true
            }
        }
        return false
    }

    /// 通用规则前插工具：把规则插到 `rules:` 最前面，遵循既有缩进，无 `rules:` 时自动创建。
    static func insertRulesAtTop(_ yaml: String, rules: [String]) -> String {
        let normalized = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let cleanRules = rules
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !cleanRules.isEmpty else { return normalized }
        let formatted = cleanRules.map { $0.hasPrefix("- ") ? $0 : "- \($0)" }
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let idx = lines.firstIndex(where: { topLevelKey(of: $0)?.lowercased() == "rules" }) {
            var indent = "  "
            for line in lines[(idx + 1)...] {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                }
                break
            }
            let adjusted = formatted.map { indent + $0 }
            lines.insert(contentsOf: adjusted, at: idx + 1)
            return lines.joined(separator: "\n")
        }
        return normalized + "\nrules:\n" + formatted.map { "  \($0)" }.joined(separator: "\n")
            + "\n  - MATCH,DIRECT\n"
    }

    /// MITM 域名拦截 UDP/QUIC，逼流量回落 TCP 才能被改包代理解密
    /// （Surge/Loon YouTube 模块同款做法）。规则插到 rules 最前面。
    static func insertQUICBlockRules(_ yaml: String, hosts: [String]) -> String {
        var ruleLines: [String] = []
        for host in hosts where !host.hasPrefix("-") {
            if host.hasPrefix("*.") {
                ruleLines.append(
                    "AND,((DOMAIN-SUFFIX,\(host.dropFirst(2))),(NETWORK,UDP)),REJECT")
            } else if !host.contains("*") {
                ruleLines.append(
                    "AND,((DOMAIN,\(host)),(NETWORK,UDP)),REJECT")
            }
        }
        return insertRulesAtTop(yaml, rules: ruleLines)
    }

    /// 删除指定顶层键及其缩进子行。顶层键 = 行首无缩进的 `key:`。
    static func stripTopLevelKeys(_ yaml: String, keys: Set<String>) -> String {
        let normalized = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var kept: [String] = []
        var skipping = false
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let key = topLevelKey(of: line) {
                skipping = keys.contains(key.lowercased())
            }
            if !skipping { kept.append(line) }
        }
        return kept.joined(separator: "\n")
    }

    static func containsTopLevelKey(_ yaml: String, key: String) -> Bool {
        let target = key.lowercased()
        let normalized = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n").contains {
            topLevelKey(of: String($0))?.lowercased() == target
        }
    }

    private static func topLevelKey(of line: String) -> String? {
        guard let first = line.first, !first.isWhitespace, first != "#", first != "-" else {
            return nil
        }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var key = String(line[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
        if key.count >= 2,
           (key.hasPrefix("'") && key.hasSuffix("'"))
            || (key.hasPrefix("\"") && key.hasSuffix("\"")) {
            key = String(key.dropFirst().dropLast())
        }
        return key.isEmpty ? nil : key
    }
}
