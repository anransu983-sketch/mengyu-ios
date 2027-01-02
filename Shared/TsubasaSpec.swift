import CryptoKit
import Foundation

// MARK: - Tsubasa v2 节点配置、URI 解析、Argon2id PSK 预派生与旁路 SOCKS5 YAML 重写
//
// 说明：tsubasa / yamabiko 协议规范参考 AFK-in-RL/tsubasa (Wire Protocol v2)。
// Argon2id 密钥派生需要 64 MiB 内存，iOS PacketTunnel 扩展内存上限约 50 MiB，
// 因此 PSK 必须在主 App 进程预派生后经 providerConfiguration 传给扩展，扩展内零 64 MiB 分配。

enum TsubasaSpecError: LocalizedError, Equatable {
    case invalidURI(String)
    case invalidConfig(String)

    var errorDescription: String? {
        switch self {
        case .invalidURI(let msg): return "Tsubasa 链接无效：\(msg)"
        case .invalidConfig(let msg): return "Tsubasa 配置无效：\(msg)"
        }
    }
}

struct TsubasaNodeConfig: Codable, Equatable, Sendable {
    var name: String
    var server: String
    var port: Int
    var password: String
    var transport: String = "udp"
    var obfs: Bool = false
    var obfsPrefix: String = ""
    var look: String = ""
    var lookName: String = ""
    var hello: String = ""
    var also: String = ""
    var ports: String = ""
    var via: String = ""
    var ip: String = ""
    var paths: Int = 1
    var mtu: Int = 1380
    var fec: Bool = true
    var udp: Bool = true

    func validate() throws {
        let srv = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !srv.isEmpty else {
            throw TsubasaSpecError.invalidConfig("缺少 server 地址")
        }
        guard (1...65535).contains(port) else {
            throw TsubasaSpecError.invalidConfig("端口越界（\(port)），须在 1-65535")
        }
        guard !password.isEmpty else {
            throw TsubasaSpecError.invalidConfig("缺少 password")
        }
        let tr = transport.isEmpty ? "udp" : transport.lowercased()
        guard ["udp", "faketcp", "auto", "faketcp-auto"].contains(tr) else {
            throw TsubasaSpecError.invalidConfig("不支持的 transport：\(transport)")
        }
        let lk = look.lowercased()
        let obfsPref = obfsPrefix.lowercased()
        if !obfsPref.isEmpty && obfsPref != "none" && !(obfsPref == "tls" && obfs) {
            throw TsubasaSpecError.invalidConfig("obfs-prefix 仅支持 none 或 tls（且须开启 obfs）")
        }
        switch lk {
        case "":
            break
        case "quic":
            if obfs {
                throw TsubasaSpecError.invalidConfig("look=quic 与 obfs 互斥，不可同时开启")
            }
            if tr == "faketcp" {
                throw TsubasaSpecError.invalidConfig("look=quic 仅适用于 UDP 传输")
            }
        case "tls":
            if obfs {
                throw TsubasaSpecError.invalidConfig("look=tls 与 obfs 互斥，不可同时开启")
            }
            if tr != "faketcp" {
                throw TsubasaSpecError.invalidConfig("look=tls 仅适用于 faketcp 传输")
            }
        default:
            throw TsubasaSpecError.invalidConfig("不支持的 look：\(look)")
        }
        if !also.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !via.isEmpty || tr == "faketcp" || lk == "tls" {
                throw TsubasaSpecError.invalidConfig("also 仅适用于直连 UDP 节点，不可与 via / faketcp / look=tls 同用")
            }
            let parts = also.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.isEmpty || parts.contains(where: { $0.isEmpty }) || parts.count > 15 {
                throw TsubasaSpecError.invalidConfig("also 列表格式错误或超过 15 项")
            }
        }
        if !ports.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !via.isEmpty || tr == "faketcp" || lk == "tls" {
                throw TsubasaSpecError.invalidConfig("ports 仅适用于直连 UDP 节点，不可与 via / faketcp / look=tls 同用")
            }
            let parsed = try Self.parsePorts(ports)
            if parsed.isEmpty || parsed.count > 8 {
                throw TsubasaSpecError.invalidConfig("ports 数量须在 1-8 个之间")
            }
        }
        guard (1...16).contains(paths) else {
            throw TsubasaSpecError.invalidConfig("paths 须在 1-16 之间")
        }
        guard (1200...65507).contains(mtu) else {
            throw TsubasaSpecError.invalidConfig("mtu 须在 1200-65507 之间")
        }
    }

    static func parsePorts(_ raw: String) throws -> [UInt16] {
        var result: [UInt16] = []
        var seen: Set<UInt16> = []
        for item in raw.split(separator: ",") {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let num = UInt16(trimmed), num > 0, seen.insert(num).inserted else {
                throw TsubasaSpecError.invalidConfig("ports 含无效或重复端口：\(trimmed)")
            }
            result.append(num)
        }
        if result.count > 8 {
            throw TsubasaSpecError.invalidConfig("ports 最多支持 8 个端口")
        }
        return result
    }

    /// 展开候选 UDP 端点（支持 ports 端口列表与 also 备用地址）。
    func candidateEndpoints() -> [(host: String, port: UInt16)] {
        let basePort = UInt16(max(1, min(65535, port)))
        let customPorts = (try? Self.parsePorts(ports)) ?? []
        let primaryPorts = customPorts.isEmpty ? [basePort] : customPorts

        var endpoints: [(String, UInt16)] = []
        var seen: Set<String> = []
        func appendUnique(_ h: String, _ p: UInt16) {
            let cleanHost = h.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHost.isEmpty, p > 0 else { return }
            let key = "\(cleanHost)|\(p)"
            if seen.insert(key).inserted {
                endpoints.append((cleanHost, p))
            }
        }

        let overrideIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overrideIP.isEmpty {
            for p in primaryPorts {
                appendUnique(overrideIP, p)
            }
        }
        for p in primaryPorts {
            appendUnique(server, p)
        }

        if !also.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for raw in also.split(separator: ",") {
                let entry = raw.trimmingCharacters(in: .whitespaces)
                if entry.isEmpty { continue }
                if let (h, p) = Self.splitHostPort(entry) {
                    appendUnique(h, p)
                } else {
                    let clean = entry.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    for p in primaryPorts {
                        appendUnique(clean, p)
                    }
                }
            }
        }
        return endpoints
    }

    static func splitHostPort(_ raw: String) -> (String, UInt16)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let after = s[s.index(after: close)...]
            guard after.hasPrefix(":"), let p = UInt16(after.dropFirst()), p > 0 else { return nil }
            return (host, p)
        }
        let colonCount = s.filter { $0 == ":" }.count
        guard colonCount == 1, let colon = s.lastIndex(of: ":") else { return nil }
        let host = String(s[..<colon])
        let portStr = String(s[s.index(after: colon)...])
        guard !host.isEmpty, let p = UInt16(portStr), p > 0 else { return nil }
        return (host, p)
    }

    /// 导出为 Clash / mihomo / aster-core 兼容 YAML 节点条目。
    func toClashYAML() -> String {
        var fields: [(String, String)] = [
            ("type", "tsubasa"),
            ("server", server),
            ("port", "\(port)"),
            ("password", Self.yamlQuote(password)),
            ("udp", udp ? "true" : "false"),
        ]
        if !transport.isEmpty && transport != "udp" {
            fields.append(("transport", transport))
        }
        if obfs {
            fields.append(("obfs", "true"))
            if !obfsPrefix.isEmpty {
                fields.append(("obfs-prefix", obfsPrefix))
            }
        }
        if !look.isEmpty {
            fields.append(("look", look))
            if !lookName.isEmpty {
                fields.append(("sni", lookName))
            }
            if !hello.isEmpty {
                fields.append(("hello", hello))
            }
        }
        if !also.isEmpty {
            fields.append(("also", Self.yamlQuote(also)))
        }
        if !ports.isEmpty {
            fields.append(("ports", Self.yamlQuote(ports)))
        }
        if !via.isEmpty {
            fields.append(("via", Self.yamlQuote(via)))
        }
        if !ip.isEmpty {
            fields.append(("ip", Self.yamlQuote(ip)))
        }
        if paths != 1 {
            fields.append(("paths", "\(paths)"))
        }
        if mtu != 1380 {
            fields.append(("mtu", "\(mtu)"))
        }
        if !fec {
            fields.append(("fec", "false"))
        }
        let body = fields.map { "    \($0.0): \($0.1)" }.joined(separator: "\n")
        return "  - name: \(Self.yamlQuote(name))\n" + body
    }

    /// 反向生成标准 `tsubasa://` 分享链接。
    func toShareURI() -> String {
        var comps = URLComponents()
        comps.scheme = "tsubasa"
        comps.user = password
        comps.host = server
        comps.port = port
        var query: [URLQueryItem] = []
        if !transport.isEmpty && transport != "udp" {
            query.append(URLQueryItem(name: "transport", value: transport))
        }
        if obfs {
            query.append(URLQueryItem(name: "obfs", value: obfsPrefix.isEmpty ? "tls" : obfsPrefix))
        }
        if !look.isEmpty {
            query.append(URLQueryItem(name: "look", value: look))
            if !lookName.isEmpty { query.append(URLQueryItem(name: "sni", value: lookName)) }
            if !hello.isEmpty { query.append(URLQueryItem(name: "hello", value: hello)) }
        }
        if !also.isEmpty { query.append(URLQueryItem(name: "also", value: also)) }
        if !ports.isEmpty { query.append(URLQueryItem(name: "ports", value: ports)) }
        if !via.isEmpty { query.append(URLQueryItem(name: "via", value: via)) }
        if !ip.isEmpty { query.append(URLQueryItem(name: "ip", value: ip)) }
        if !query.isEmpty { comps.queryItems = query }
        if !name.isEmpty { comps.fragment = name }
        return comps.string ?? "tsubasa://\(server):\(port)"
    }

    /// 脱敏摘要（不含任何 password / via 凭据）。
    func summaryDescription() -> String {
        var parts = ["\(server):\(port)", "transport=\(transport)"]
        if obfs {
            parts.append("obfs=\(obfsPrefix.isEmpty ? "tls" : obfsPrefix)")
        }
        if !look.isEmpty {
            parts.append("look=\(look)\(lookName.isEmpty ? "" : "(\(lookName))")")
        }
        if !also.isEmpty {
            parts.append("also=\(also.split(separator: ",").count)条")
        }
        if !ports.isEmpty {
            parts.append("ports=\(ports)")
        }
        if !via.isEmpty {
            parts.append("via=已配置中继")
        }
        return parts.joined(separator: " · ")
    }

    private static func yamlQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

// MARK: - tsubasa:// 链接解析（完全对齐 AFK-in-RL/tsubasa subscribe.ParseURI）

enum TsubasaURI {
    static func parse(_ raw: String, fallbackName: String = "") throws -> TsubasaNodeConfig {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "tsubasa" else {
            throw TsubasaSpecError.invalidURI("不是 tsubasa:// 协议链接")
        }
        guard let host = comps.host, !host.isEmpty else {
            throw TsubasaSpecError.invalidURI("缺少服务器地址")
        }
        guard let port = comps.port, (1...65535).contains(port) else {
            throw TsubasaSpecError.invalidURI("缺少或非法的端口号")
        }

        // 密码可能含冒号（URLComponents 会拆成 user + password）
        var password = comps.user ?? ""
        if let pass = comps.password {
            password = password.isEmpty ? pass : "\(password):\(pass)"
        }
        guard !password.isEmpty else {
            throw TsubasaSpecError.invalidURI("缺少节点密码")
        }

        var query: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            query[item.name.lowercased()] = item.value ?? ""
        }

        var transport = (query["transport"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if transport.isEmpty { transport = "udp" }
        var look = (query["look"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 对齐上游：旧版 transport=tcp 自动映射为 udp（look=tls -> look=quic）
        if transport == "tcp" {
            transport = "udp"
            if look == "tls" { look = "quic" }
        }

        let obfsRaw = (query["obfs"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let obfs: Bool
        let obfsPrefix: String
        switch obfsRaw {
        case "", "0", "false", "no":
            obfs = false
            obfsPrefix = ""
        case "none":
            obfs = true
            obfsPrefix = "none"
        case "tls", "1", "true", "yes":
            obfs = true
            obfsPrefix = "tls"
        default:
            throw TsubasaSpecError.invalidURI("不支持的 obfs 参数：\(obfsRaw)")
        }

        var lookName = (query["sni"] ?? query["look-name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hello = (query["hello"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if look.isEmpty {
            lookName = "" // 上游规范：未指定 look 时忽略 sni/look-name
        }

        let also = (query["also"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ports = (query["ports"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let via = (query["via"] ?? query["via-password"] ?? "")
        let ip = (query["ip"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let paths = Int(query["paths"] ?? "") ?? 1
        let mtu = Int(query["mtu"] ?? "") ?? 1380
        let fec: Bool
        if let f = query["fec"]?.lowercased(), ["0", "false", "no"].contains(f) {
            fec = false
        } else {
            fec = true
        }

        let fragment = comps.fragment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultName = fallbackName.isEmpty ? "\(host):\(port)" : fallbackName
        let name = fragment.isEmpty ? defaultName : fragment

        let node = TsubasaNodeConfig(
            name: name,
            server: host,
            port: port,
            password: password,
            transport: transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            look: look,
            lookName: lookName,
            hello: hello,
            also: also,
            ports: ports,
            via: via,
            ip: ip,
            paths: paths,
            mtu: mtu,
            fec: fec,
            udp: true
        )
        try node.validate()
        return node
    }
}

// MARK: - 预派生 PSK 载荷（主 App 派生 -> PacketTunnel 零内存开销直用）

struct TsubasaSidecarNode: Codable, Equatable, Sendable {
    var name: String
    var localPort: UInt16
    var server: String
    var port: Int
    var transport: String
    var obfs: Bool
    var obfsPrefix: String
    var look: String
    var lookName: String
    var hello: String
    var also: String
    var ports: String
    var ip: String = ""
    var paths: Int
    var mtu: Int
    var fec: Bool
    var udp: Bool
    var pskBase64: String
    var viaPSKBase64: String?

    var pskData: Data? { Data(base64Encoded: pskBase64) }
    var viaPSKData: Data? { viaPSKBase64.flatMap { Data(base64Encoded: $0) } }

    func candidateEndpoints() -> [(host: String, port: UInt16)] {
        TsubasaNodeConfig(
            name: name,
            server: server,
            port: port,
            password: "x",
            transport: transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            look: look,
            lookName: lookName,
            hello: hello,
            also: also,
            ports: ports,
            via: viaPSKBase64 != nil ? "x" : "",
            ip: ip,
            paths: paths,
            mtu: mtu,
            fec: fec,
            udp: udp
        ).candidateEndpoints()
    }
}

enum TsubasaPayloadCodec {
    static func encode(_ nodes: [TsubasaSidecarNode]) -> String? {
        guard !nodes.isEmpty,
              let data = try? JSONEncoder().encode(nodes),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    static func decode(_ text: String) -> [TsubasaSidecarNode]? {
        guard let data = text.data(using: .utf8),
              let nodes = try? JSONDecoder().decode([TsubasaSidecarNode].self, from: data) else {
            return nil
        }
        return nodes
    }

    /// 在主 App 中为 YAML 内所有 Tsubasa 节点预派生 Argon2id PSK，生成传给扩展的旁路载荷。
    static func buildPayload(from yaml: String, basePort: UInt16 = SharedState.tsubasaBasePort) -> [TsubasaSidecarNode] {
        let (_, mappings) = TsubasaYAMLTools.rewriteForSidecar(yaml: yaml, basePort: basePort)
        guard !mappings.isEmpty else { return [] }
        return mappings.map { item in
            let node = item.node
            let psk = TsubasaCrypto.derivePSK(password: node.password)
            let viaPSK: String? = node.via.isEmpty
                ? nil
                : TsubasaCrypto.derivePSK(password: node.via).base64EncodedString()
            return TsubasaSidecarNode(
                name: node.name,
                localPort: item.localPort,
                server: node.server,
                port: node.port,
                transport: node.transport,
                obfs: node.obfs,
                obfsPrefix: node.obfsPrefix,
                look: node.look,
                lookName: node.lookName,
                hello: node.hello,
                also: node.also,
                ports: node.ports,
                ip: node.ip,
                paths: node.paths,
                mtu: node.mtu,
                fec: node.fec,
                udp: node.udp,
                pskBase64: psk.base64EncodedString(),
                viaPSKBase64: viaPSK
            )
        }
    }
}

// MARK: - YAML Tsubasa 节点提取与旁路 SOCKS5 透明重写

enum TsubasaYAMLTools {
    struct RewriteResult {
        var yaml: String
        var mappings: [(node: TsubasaNodeConfig, localPort: UInt16)]
    }

    static func isTsubasaType(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "tsubasa" || lower == "tsubasa-tun"
    }

    static func extractNodes(from yaml: String) -> [TsubasaNodeConfig] {
        rewriteForSidecar(yaml: yaml).mappings.map(\.node)
    }

    /// 将 YAML `proxies:` 段中所有 `type: tsubasa` / `type: tsubasa-tun` 节点透明替换为
    /// `type: socks5` 指向本地旁路端口（127.0.0.1:basePort+i），供上游 mihomo 内核无缝接管。
    /// 用户保存的原始 YAML 不做改动，仅在连接注入时使用。
    static func rewriteForSidecar(
        yaml: String,
        basePort: UInt16 = SharedState.tsubasaBasePort
    ) -> (rewrittenYAML: String, mappings: [(node: TsubasaNodeConfig, localPort: UInt16)]) {
        let normalized = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        var mappings: [(node: TsubasaNodeConfig, localPort: UInt16)] = []
        var nextPort = Int(basePort)

        var i = 0
        var inProxies = false

        while i < lines.count {
            let line = lines[i]
            if let topKey = topLevelKey(of: line) {
                inProxies = (topKey.lowercased() == "proxies")
                out.append(line)
                i += 1
                continue
            }

            if !inProxies {
                out.append(line)
                i += 1
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let indentCount = line.prefix(while: { $0 == " " || $0 == "\t" }).count

            guard trimmed == "-" || trimmed.hasPrefix("- ") else {
                out.append(line)
                i += 1
                continue
            }

            // 情况 1：单行 flow 风格 `- {name: ..., type: tsubasa, ...}`（容忍行尾 `# 注释`）
            let flowCandidate = stripInlineComment(trimmed)
            if flowCandidate.hasPrefix("- {"), flowCandidate.hasSuffix("}") {
                let inner = String(flowCandidate.dropFirst(3).dropLast())
                let dict = parseFlowMapping(inner)
                if let typeVal = dict["type"], isTsubasaType(typeVal),
                   let node = buildNode(from: dict), (try? node.validate()) != nil {
                    let assignedPort = UInt16(min(65535, nextPort))
                    nextPort += 1
                    mappings.append((node, assignedPort))
                    let indent = String(line.prefix(indentCount))
                    out.append(renderSocks5Block(name: node.name, port: assignedPort, indent: indent, udp: node.udp))
                    i += 1
                    continue
                }
                out.append(line)
                i += 1
                continue
            }

            // 情况 2：多行 block 风格
            var blockEnd = i + 1
            while blockEnd < lines.count {
                let nextLine = lines[blockEnd]
                if topLevelKey(of: nextLine) != nil { break }
                let nextTrim = nextLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if nextTrim.isEmpty || nextTrim.hasPrefix("#") {
                    blockEnd += 1
                    continue
                }
                let nextIndent = nextLine.prefix(while: { $0 == " " || $0 == "\t" }).count
                if nextIndent <= indentCount && (nextTrim == "-" || nextTrim.hasPrefix("- ")) {
                    break
                }
                if nextIndent <= indentCount {
                    break
                }
                blockEnd += 1
            }

            let blockLines = Array(lines[i..<blockEnd])
            let dict = parseBlockMapping(blockLines)
            if let typeVal = dict["type"], isTsubasaType(typeVal),
               let node = buildNode(from: dict), (try? node.validate()) != nil {
                let assignedPort = UInt16(min(65535, nextPort))
                nextPort += 1
                mappings.append((node, assignedPort))
                let indent = String(line.prefix(indentCount))
                out.append(renderSocks5Block(name: node.name, port: assignedPort, indent: indent, udp: node.udp))
            } else {
                out.append(contentsOf: blockLines)
            }
            i = blockEnd
        }

        return (out.joined(separator: "\n"), mappings)
    }

    private static func renderSocks5Block(name: String, port: UInt16, indent: String, udp: Bool) -> String {
        let quoted = "'" + name.replacingOccurrences(of: "'", with: "''") + "'"
        let child = indent + "  "
        return [
            "\(indent)- name: \(quoted)",
            "\(child)type: socks5",
            "\(child)server: 127.0.0.1",
            "\(child)port: \(port)",
            "\(child)udp: \(udp ? "true" : "false")",
        ].joined(separator: "\n")
    }

    private static func parseBlockMapping(_ lines: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for (idx, raw) in lines.enumerated() {
            var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if idx == 0 {
                if trimmed == "-" { continue }
                if trimmed.hasPrefix("- ") {
                    trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = unquote(String(trimmed[..<colon])).lowercased()
            let val = unquote(stripInlineComment(String(trimmed[trimmed.index(after: colon)...])))
            if !key.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    private static func parseFlowMapping(_ inner: String) -> [String: String] {
        var map: [String: String] = [:]
        var parts: [String] = []
        var current = ""
        var quote: Character? = nil
        var escaped = false
        var depth = 0
        for ch in inner {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote == "\"" {
                current.append(ch)
                escaped = true
                continue
            }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                current.append(ch)
            } else if ch == "{" || ch == "[" {
                depth += 1
                current.append(ch)
            } else if ch == "}" || ch == "]" {
                depth = max(0, depth - 1)
                current.append(ch)
            } else if ch == "," && depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        for part in parts {
            guard let colon = part.firstIndex(of: ":") else { continue }
            let key = unquote(String(part[..<colon])).lowercased()
            let val = unquote(String(part[part.index(after: colon)...]))
            if !key.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    private static func buildNode(from dict: [String: String]) -> TsubasaNodeConfig? {
        guard let name = dict["name"], !name.isEmpty,
              let server = dict["server"], !server.isEmpty,
              let portStr = dict["port"], let port = Int(portStr),
              let password = dict["password"], !password.isEmpty else {
            return nil
        }
        let transport = (dict["transport"] ?? "udp").lowercased()
        let obfsRaw = (dict["obfs"] ?? "").lowercased()
        let obfs = ["true", "1", "yes", "tls", "none"].contains(obfsRaw)
        var obfsPrefix = (dict["obfs-prefix"] ?? "").lowercased()
        if obfsRaw == "none" && obfsPrefix.isEmpty { obfsPrefix = "none" }
        if obfs && obfsPrefix.isEmpty { obfsPrefix = "tls" }
        let look = (dict["look"] ?? "").lowercased()
        let lookName = dict["look-name"] ?? dict["sni"] ?? ""
        let hello = (dict["hello"] ?? "").lowercased()
        let also = dict["also"] ?? ""
        let ports = dict["ports"] ?? ""
        let via = dict["via"] ?? dict["via-password"] ?? ""
        let ip = dict["ip"] ?? ""
        let paths = Int(dict["paths"] ?? "") ?? 1
        let mtu = Int(dict["mtu"] ?? "") ?? 1380
        let fec: Bool = {
            if let f = dict["fec"]?.lowercased(), ["false", "0", "no"].contains(f) { return false }
            return true
        }()
        let udp: Bool = {
            if let u = dict["udp"]?.lowercased(), ["false", "0", "no"].contains(u) { return false }
            return true
        }()

        return TsubasaNodeConfig(
            name: name,
            server: server,
            port: port,
            password: password,
            transport: transport.isEmpty ? "udp" : transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            look: look,
            lookName: look.isEmpty ? "" : lookName,
            hello: hello,
            also: also,
            ports: ports,
            via: via,
            ip: ip,
            paths: paths,
            mtu: mtu,
            fec: fec,
            udp: udp
        )
    }

    private static func stripInlineComment(_ raw: String) -> String {
        var out = ""
        var quote: Character?
        var escaped = false
        var prevSpace = true
        for ch in raw {
            if escaped {
                out.append(ch); escaped = false; prevSpace = false; continue
            }
            if ch == "\\" && quote == "\"" {
                out.append(ch); escaped = true; prevSpace = false; continue
            }
            if let q = quote {
                out.append(ch)
                if ch == q { quote = nil }
                prevSpace = false
            } else if ch == "'" || ch == "\"" {
                quote = ch
                out.append(ch)
                prevSpace = false
            } else if ch == "#" && prevSpace {
                break
            } else {
                out.append(ch)
                prevSpace = ch.isWhitespace
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unquote(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("'") && s.hasSuffix("'"), s.count >= 2 {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if s.hasPrefix("\"") && s.hasSuffix("\""), s.count >= 2 {
            return String(s.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return s
    }

    private static func topLevelKey(of line: String) -> String? {
        guard let first = line.first, first != " ", first != "\t", first != "#", first != "-" else {
            return nil
        }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = unquote(String(line[..<colon]))
        return key.isEmpty ? nil : key
    }
}

// MARK: - 纯 Swift RFC 7693 BLAKE2b 与 RFC 9106 Argon2id（与 Go golang.org/x/crypto/argon2 字节级一致）

enum TsubasaCrypto {
    private static let pskSalt = Data("tsubasa-psk-v1\0\0".utf8)
    private static let cacheLock = NSLock()
    private static var pskCache: [Data: Data] = [:]

    /// 派生 Tsubasa v2 预共享密钥（Argon2id: t=3, m=65536 KiB, p=4, tag=32, salt="tsubasa-psk-v1\0\0"）。
    /// 带线程安全内存缓存（按 SHA256(password) 索引），避免重复 64 MiB 派生。
    static func derivePSK(password: String) -> Data {
        let digest = Data(SHA256.hash(data: Data(password.utf8)))
        cacheLock.lock()
        if let cached = pskCache[digest] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let derived = argon2id(
            password: Data(password.utf8),
            salt: pskSalt,
            iterations: 3,
            memoryKiB: 64 * 1024,
            parallelism: 4,
            tagLength: 32
        )

        cacheLock.lock()
        if pskCache.count > 32 { pskCache.removeAll() }
        pskCache[digest] = derived
        cacheLock.unlock()
        return derived
    }

    // MARK: - RFC 7693 BLAKE2b

    private static let blake2bIV: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]

    private static let blake2bSigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    ]

    static func blake2b(_ data: Data, digestLength: Int = 64) -> Data {
        let outLen = max(1, min(64, digestLength))
        var h = blake2bIV
        h[0] ^= 0x01010000 ^ UInt64(outLen)

        let bytes = Array(data)
        var t0: UInt64 = 0
        var t1: UInt64 = 0
        var offset = 0

        @inline(__always)
        func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
            (x >> n) | (x << (64 - n))
        }

        @inline(__always)
        func mix(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
            v[a] = v[a] &+ v[b] &+ x
            v[d] = rotr64(v[d] ^ v[a], 32)
            v[c] = v[c] &+ v[d]
            v[b] = rotr64(v[b] ^ v[c], 24)
            v[a] = v[a] &+ v[b] &+ y
            v[d] = rotr64(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]
            v[b] = rotr64(v[b] ^ v[c], 63)
        }

        func compress(block: [UInt8], isLast: Bool) {
            var m = [UInt64](repeating: 0, count: 16)
            for i in 0..<16 {
                let b = i * 8
                var w: UInt64 = UInt64(block[b])
                w |= UInt64(block[b + 1]) << 8
                w |= UInt64(block[b + 2]) << 16
                w |= UInt64(block[b + 3]) << 24
                w |= UInt64(block[b + 4]) << 32
                w |= UInt64(block[b + 5]) << 40
                w |= UInt64(block[b + 6]) << 48
                w |= UInt64(block[b + 7]) << 56
                m[i] = w
            }
            var v = [UInt64](repeating: 0, count: 16)
            for i in 0..<8 {
                v[i] = h[i]
                v[i + 8] = blake2bIV[i]
            }
            v[12] ^= t0
            v[13] ^= t1
            if isLast { v[14] = ~v[14] }

            for r in 0..<12 {
                let s = blake2bSigma[r]
                mix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
                mix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
                mix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
                mix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
                mix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
                mix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
                mix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
                mix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
            }
            for i in 0..<8 {
                h[i] ^= v[i] ^ v[i + 8]
            }
        }

        if bytes.isEmpty {
            compress(block: [UInt8](repeating: 0, count: 128), isLast: true)
        } else {
            while bytes.count - offset > 128 {
                let (newT0, overflow) = t0.addingReportingOverflow(128)
                t0 = newT0
                if overflow { t1 &+= 1 }
                compress(block: Array(bytes[offset..<(offset + 128)]), isLast: false)
                offset += 128
            }
            let remaining = bytes.count - offset
            let (newT0, overflow) = t0.addingReportingOverflow(UInt64(remaining))
            t0 = newT0
            if overflow { t1 &+= 1 }
            var finalBlock = [UInt8](repeating: 0, count: 128)
            for i in 0..<remaining {
                finalBlock[i] = bytes[offset + i]
            }
            compress(block: finalBlock, isLast: true)
        }

        var out = Data(capacity: outLen)
        for i in 0..<outLen {
            let word = h[i >> 3]
            out.append(UInt8(truncatingIfNeeded: word >> UInt64((i & 7) * 8)))
        }
        return out
    }

    // MARK: - RFC 9106 Argon2id

    static func argon2id(
        password: Data,
        salt: Data,
        secret: Data = Data(),
        associatedData: Data = Data(),
        iterations: Int = 3,
        memoryKiB: Int = 65536,
        parallelism: Int = 4,
        tagLength: Int = 32
    ) -> Data {
        let p = max(1, parallelism)
        let t = max(1, iterations)
        let mPrime = max(8 * p, (memoryKiB / (4 * p)) * (4 * p))
        let q = mPrime / p
        let segLen = q / 4

        func appendLE32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        func hPrime(_ input: Data, _ tau: Int) -> Data {
            var prefixed = Data(capacity: 4 + input.count)
            appendLE32(&prefixed, UInt32(tau))
            prefixed.append(input)
            if tau <= 64 {
                return blake2b(prefixed, digestLength: tau)
            }
            let r = (tau + 31) / 32 - 2
            var v = blake2b(prefixed, digestLength: 64)
            var out = Data(capacity: tau)
            out.append(v.prefix(32))
            if r > 1 {
                for _ in 1..<r {
                    v = blake2b(v, digestLength: 64)
                    out.append(v.prefix(32))
                }
            }
            let rem = tau - 32 * r
            out.append(blake2b(v, digestLength: rem))
            return out
        }

        var h0In = Data()
        appendLE32(&h0In, UInt32(p))
        appendLE32(&h0In, UInt32(tagLength))
        appendLE32(&h0In, UInt32(memoryKiB))
        appendLE32(&h0In, UInt32(t))
        appendLE32(&h0In, 0x13) // version 1.3
        appendLE32(&h0In, 2)    // Argon2id
        appendLE32(&h0In, UInt32(password.count))
        h0In.append(password)
        appendLE32(&h0In, UInt32(salt.count))
        h0In.append(salt)
        appendLE32(&h0In, UInt32(secret.count))
        h0In.append(secret)
        appendLE32(&h0In, UInt32(associatedData.count))
        h0In.append(associatedData)
        let h0 = blake2b(h0In, digestLength: 64)

        // 单一扁平缓冲区（每块 128 × UInt64 = 1024 字节），零嵌套数组开销
        var mem = [UInt64](repeating: 0, count: mPrime * 128)

        func loadBlock(from data: Data, into blockIndex: Int) {
            let base = blockIndex * 128
            data.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self)
                for k in 0..<128 {
                    let o = k * 8
                    var w: UInt64 = UInt64(ptr[o])
                    w |= UInt64(ptr[o + 1]) << 8
                    w |= UInt64(ptr[o + 2]) << 16
                    w |= UInt64(ptr[o + 3]) << 24
                    w |= UInt64(ptr[o + 4]) << 32
                    w |= UInt64(ptr[o + 5]) << 40
                    w |= UInt64(ptr[o + 6]) << 48
                    w |= UInt64(ptr[o + 7]) << 56
                    mem[base + k] = w
                }
            }
        }

        for lane in 0..<p {
            var d0 = h0
            appendLE32(&d0, 0)
            appendLE32(&d0, UInt32(lane))
            loadBlock(from: hPrime(d0, 1024), into: lane * q + 0)

            var d1 = h0
            appendLE32(&d1, 1)
            appendLE32(&d1, UInt32(lane))
            loadBlock(from: hPrime(d1, 1024), into: lane * q + 1)
        }

        @inline(__always)
        func rotr64(_ x: UInt64, _ n: UInt64) -> UInt64 {
            (x >> n) | (x << (64 - n))
        }

        @inline(__always)
        func fBlaMka(_ x: UInt64, _ y: UInt64) -> UInt64 {
            let m = (x & 0xFFFFFFFF) &* (y & 0xFFFFFFFF)
            return x &+ y &+ (m &<< 1)
        }

        @inline(__always)
        func gRound(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            v[a] = fBlaMka(v[a], v[b]); v[d] = rotr64(v[d] ^ v[a], 32)
            v[c] = fBlaMka(v[c], v[d]); v[b] = rotr64(v[b] ^ v[c], 24)
            v[a] = fBlaMka(v[a], v[b]); v[d] = rotr64(v[d] ^ v[a], 16)
            v[c] = fBlaMka(v[c], v[d]); v[b] = rotr64(v[b] ^ v[c], 63)
        }

        @inline(__always)
        func pPermute(
            _ v: inout [UInt64],
            _ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int,
            _ i4: Int, _ i5: Int, _ i6: Int, _ i7: Int,
            _ i8: Int, _ i9: Int, _ i10: Int, _ i11: Int,
            _ i12: Int, _ i13: Int, _ i14: Int, _ i15: Int
        ) {
            gRound(&v, i0, i4, i8, i12)
            gRound(&v, i1, i5, i9, i13)
            gRound(&v, i2, i6, i10, i14)
            gRound(&v, i3, i7, i11, i15)
            gRound(&v, i0, i5, i10, i15)
            gRound(&v, i1, i6, i11, i12)
            gRound(&v, i2, i7, i8, i13)
            gRound(&v, i3, i4, i9, i14)
        }

        var tmpR = [UInt64](repeating: 0, count: 128)
        var tmpQ = [UInt64](repeating: 0, count: 128)

        func compressBuffers(_ x: [UInt64], _ y: [UInt64], out: inout [UInt64]) {
            for k in 0..<128 {
                let r = x[k] ^ y[k]
                tmpR[k] = r
                tmpQ[k] = r
            }
            for row in 0..<8 {
                let b = row * 16
                pPermute(
                    &tmpQ,
                    b, b + 1, b + 2, b + 3, b + 4, b + 5, b + 6, b + 7,
                    b + 8, b + 9, b + 10, b + 11, b + 12, b + 13, b + 14, b + 15
                )
            }
            for col in 0..<8 {
                let c = col * 2
                pPermute(
                    &tmpQ,
                    c, c + 1, 16 + c, 17 + c, 32 + c, 33 + c, 48 + c, 49 + c,
                    64 + c, 65 + c, 80 + c, 81 + c, 96 + c, 97 + c, 112 + c, 113 + c
                )
            }
            for k in 0..<128 {
                out[k] = tmpQ[k] ^ tmpR[k]
            }
        }

        func compressMemBlocks(prevBase: Int, refBase: Int, dstBase: Int, xorIntoDst: Bool) {
            for k in 0..<128 {
                let r = mem[prevBase + k] ^ mem[refBase + k]
                tmpR[k] = r
                tmpQ[k] = r
            }
            for row in 0..<8 {
                let b = row * 16
                pPermute(
                    &tmpQ,
                    b, b + 1, b + 2, b + 3, b + 4, b + 5, b + 6, b + 7,
                    b + 8, b + 9, b + 10, b + 11, b + 12, b + 13, b + 14, b + 15
                )
            }
            for col in 0..<8 {
                let c = col * 2
                pPermute(
                    &tmpQ,
                    c, c + 1, 16 + c, 17 + c, 32 + c, 33 + c, 48 + c, 49 + c,
                    64 + c, 65 + c, 80 + c, 81 + c, 96 + c, 97 + c, 112 + c, 113 + c
                )
            }
            if xorIntoDst {
                for k in 0..<128 {
                    mem[dstBase + k] ^= tmpQ[k] ^ tmpR[k]
                }
            } else {
                for k in 0..<128 {
                    mem[dstBase + k] = tmpQ[k] ^ tmpR[k]
                }
            }
        }

        let zeroBlock = [UInt64](repeating: 0, count: 128)
        var addrInput = [UInt64](repeating: 0, count: 128)
        var addrMid = [UInt64](repeating: 0, count: 128)
        var addrVals = [UInt64](repeating: 0, count: 128)

        for passNum in 0..<t {
            for sl in 0..<4 {
                for lane in 0..<p {
                    let dataIndep = (passNum == 0 && sl < 2)
                    var addrCounter: UInt64 = 0
                    var hasAddr = false
                    let startIdx = (passNum == 0 && sl == 0) ? 2 : 0
                    let laneBase = lane * q

                    for idx in startIdx..<segLen {
                        let currOffset = sl * segLen + idx
                        let prevOffset = (currOffset == 0) ? (q - 1) : (currOffset - 1)
                        let jVal: UInt64
                        if dataIndep {
                            if (idx & 127) == 0 || !hasAddr {
                                addrCounter &+= 1
                                for k in 0..<128 { addrInput[k] = 0 }
                                addrInput[0] = UInt64(passNum)
                                addrInput[1] = UInt64(lane)
                                addrInput[2] = UInt64(sl)
                                addrInput[3] = UInt64(mPrime)
                                addrInput[4] = UInt64(t)
                                addrInput[5] = 2
                                addrInput[6] = addrCounter
                                compressBuffers(zeroBlock, addrInput, out: &addrMid)
                                compressBuffers(zeroBlock, addrMid, out: &addrVals)
                                hasAddr = true
                            }
                            jVal = addrVals[idx & 127]
                        } else {
                            jVal = mem[(laneBase + prevOffset) * 128]
                        }

                        let j1 = jVal & 0xFFFFFFFF
                        let j2 = (jVal >> 32) & 0xFFFFFFFF
                        let refLane = (passNum == 0 && sl == 0) ? lane : Int(j2 % UInt64(p))

                        let refAreaSize: Int
                        if passNum == 0 {
                            if sl == 0 {
                                refAreaSize = idx - 1
                            } else if refLane == lane {
                                refAreaSize = sl * segLen + idx - 1
                            } else {
                                refAreaSize = sl * segLen - (idx == 0 ? 1 : 0)
                            }
                        } else {
                            if refLane == lane {
                                refAreaSize = q - segLen + idx - 1
                            } else {
                                refAreaSize = q - segLen - (idx == 0 ? 1 : 0)
                            }
                        }

                        let x = (j1 &* j1) >> 32
                        let y = (UInt64(refAreaSize) &* x) >> 32
                        let relPos = UInt64(refAreaSize) - 1 - y
                        let startPos = (passNum == 0 || sl == 3) ? 0 : (sl + 1) * segLen
                        let refIdx = (startPos + Int(relPos)) % q

                        compressMemBlocks(
                            prevBase: (laneBase + prevOffset) * 128,
                            refBase: (refLane * q + refIdx) * 128,
                            dstBase: (laneBase + currOffset) * 128,
                            xorIntoDst: passNum > 0
                        )
                    }
                }
            }
        }

        var finalBlock = [UInt64](repeating: 0, count: 128)
        let firstTail = (q - 1) * 128
        for k in 0..<128 { finalBlock[k] = mem[firstTail + k] }
        if p > 1 {
            for lane in 1..<p {
                let tail = (lane * q + q - 1) * 128
                for k in 0..<128 { finalBlock[k] ^= mem[tail + k] }
            }
        }
        var finalBytes = Data(capacity: 1024)
        for word in finalBlock {
            var le = word.littleEndian
            withUnsafeBytes(of: &le) { finalBytes.append(contentsOf: $0) }
        }
        return hPrime(finalBytes, tagLength)
    }
}
