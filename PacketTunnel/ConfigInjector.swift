import Foundation

/// 在用户 Clash YAML 之上注入梦屿的运行时设置：
/// - 本地回环入站 port 3080 / socks-port 3090，只绑 127.0.0.1
/// - tun 开启（gvisor 栈、auto-route、dns-hijack、loopback-address 10.7.0.1）
/// 用户配置里同名的顶层键会被剔除后以注入值为准；proxies / proxy-groups / rules / dns 原样保留。
enum ConfigInjector {
    private static let overriddenKeys: Set<String> = [
        "port", "socks-port", "mixed-port", "redir-port", "tproxy-port",
        "allow-lan", "bind-address", "tun", "external-controller",
        "external-ui", "secret", "log-level", "ipv6",
    ]

    static func inject(userYAML: String, loopbackEnabled: Bool) -> String {
        let body = stripTopLevelKeys(userYAML, keys: overriddenKeys)
        var header = """
        port: \(SharedState.httpPort)
        socks-port: \(SharedState.socksPort)
        allow-lan: false
        bind-address: 127.0.0.1
        log-level: info
        ipv6: false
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
