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
        quicBlockHosts: [String] = []
    ) -> String {
        var body = stripTopLevelKeys(userYAML, keys: overriddenKeys)
        body = stripUnavailableGeoReferences(body, geodata: geodata)
        let tsubasaRewrite = TsubasaYAMLTools.rewriteForSidecar(
            yaml: body,
            basePort: SharedState.tsubasaBasePort
        )
        body = tsubasaRewrite.rewrittenYAML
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
        if !quicBlockHosts.isEmpty {
            result = insertQUICBlockRules(result, hosts: quicBlockHosts)
        }
        if !containsTopLevelKey(body, key: "dns") {
            result += """

            dns:
              enable: true
              enhanced-mode: fake-ip
              fake-ip-range: 198.18.0.1/16
              nameserver:
                - 223.5.5.5
                - 8.8.8.8
            """
        }
        if !containsTopLevelKey(body, key: "rules") {
            result += "\nrules:\n  - MATCH,DIRECT\n"
        }
        return result
    }

    /// ProjectClash/Clash 在 iOS NE 下禁止联网拉 GeoData，若配置含未预置的 GEOIP/GEOSITE/IP-ASN
    /// 会直接拒绝启动。按实际磁盘可用情况清理缺失的 Geo 规则与 DNS geosite/geoip 项。
    static func stripUnavailableGeoReferences(
        _ yaml: String,
        geodata: GeodataAvailability
    ) -> String {
        if geodata.hasGeoIP && geodata.hasGeoSite && geodata.hasASN {
            return yaml
        }
        var out: [String] = []
        var currentSection: String? = nil
        var skippingIndentedBlockIndent: Int? = nil

        for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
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
                    // fallback-filter.geosite 列表整段跳过
                    if lower == "geosite:" || lower.hasPrefix("geosite: [") {
                        if lower == "geosite:" {
                            skippingIndentedBlockIndent = indent
                        }
                        continue
                    }
                    // fake-ip-filter / nameserver-policy 里的 geosite:... 条目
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
        var body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        if (body.hasPrefix("'") && body.hasSuffix("'"))
            || (body.hasPrefix("\"") && body.hasSuffix("\"")), body.count >= 2 {
            body = String(body.dropFirst().dropLast())
        }
        let upper = body.uppercased()
        if !geodata.hasGeoIP {
            // 保留 GEOIP,LAN 与 SRC-GEOIP,LAN（内核不要求预置 GeoIP 文件）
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
                    let arg = upperRule[valueRange].trimmingCharacters(in: .whitespaces)
                    if arg == "LAN" { continue }
                }
                return true
            }
        }
        return false
    }

    /// MITM 域名拦截 UDP/QUIC，逼流量回落 TCP 才能被改包代理解密
    /// （Surge/Loon YouTube 模块同款做法）。规则插到 rules 最前面。
    static func insertQUICBlockRules(_ yaml: String, hosts: [String]) -> String {
        var ruleLines: [String] = []
        for host in hosts where !host.hasPrefix("-") {
            if host.hasPrefix("*.") {
                ruleLines.append(
                    "  - AND,((DOMAIN-SUFFIX,\(host.dropFirst(2))),(NETWORK,UDP)),REJECT")
            } else if !host.contains("*") {
                ruleLines.append(
                    "  - AND,((DOMAIN,\(host)),(NETWORK,UDP)),REJECT")
            }
        }
        guard !ruleLines.isEmpty else { return yaml }
        var lines = yaml.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if let idx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == "rules:"
                && !$0.hasPrefix(" ") && !$0.hasPrefix("\t")
        }) {
            // 与既有规则条目同缩进，避免注入行缩进更深把后续规则吞成一条多行标量
            var indent = "  "
            for line in lines[(idx + 1)...] {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                }
                break
            }
            let adjusted = ruleLines.map { indent + $0.trimmingCharacters(in: .whitespaces) }
            lines.insert(contentsOf: adjusted, at: idx + 1)
            return lines.joined(separator: "\n")
        }
        return yaml + "\nrules:\n" + ruleLines.joined(separator: "\n")
            + "\n  - MATCH,DIRECT\n"
    }

    /// 删除指定顶层键及其缩进子行。顶层键 = 行首无缩进的 `key:`。
    static func stripTopLevelKeys(_ yaml: String, keys: Set<String>) -> String {
        var kept: [String] = []
        var skipping = false
        for line in yaml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let key = topLevelKey(of: line) {
                skipping = keys.contains(key)
            }
            if !skipping { kept.append(line) }
        }
        return kept.joined(separator: "\n")
    }

    static func containsTopLevelKey(_ yaml: String, key: String) -> Bool {
        yaml.split(separator: "\n").contains { topLevelKey(of: String($0)) == key }
    }

    private static func topLevelKey(of line: String) -> String? {
        guard let first = line.first, !first.isWhitespace, first != "#", first != "-" else {
            return nil
        }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key
    }
}
