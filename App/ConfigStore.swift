import Foundation

/// 配置导入：订阅 URL / 粘贴 Clash YAML / 粘贴节点链接，统一落成 App Group 里的 config.yaml。
@MainActor
final class ConfigStore: ObservableObject {
    @Published var configName: String = SharedState.configName
    @Published var hasConfig: Bool = false
    @Published var busy = false
    @Published var message: String?

    init() { refresh() }

    func refresh() {
        configName = SharedState.configName
        if let url = SharedState.configFileURL {
            hasConfig = FileManager.default.fileExists(atPath: url.path)
        }
    }

    func importSubscription(urlString: String) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" else {
            message = "订阅地址不是合法的 http(s) URL"
            return
        }
        busy = true
        defer { busy = false }
        do {
            var request = URLRequest(url: url)
            request.setValue("MengYu/0.1.1 (Clash)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                message = "订阅下载失败：HTTP \(http.statusCode)"
                return
            }
            guard let text = String(data: data, encoding: .utf8) else {
                message = "订阅内容不是 UTF-8 文本"
                return
            }
            let name = url.host ?? "订阅"
            try save(converted: try Self.normalize(text), name: name)
            message = "已导入订阅「\(name)」"
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    func importPasted(_ text: String) {
        importText(text, name: "粘贴导入")
    }

    /// 文件导入（fileImporter / 其他 App 分享打开）：与粘贴走同一条解析链，
    /// 解析失败不覆盖现有配置（save 只在 normalize 成功后执行）。
    func importFile(at url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > Self.maxFileBytes {
                throw ImportError.fileTooLarge(size)
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxFileBytes else {
                throw ImportError.fileTooLarge(data.count)
            }
            guard let text = Self.decodeText(data) else {
                throw ImportError.unreadableEncoding
            }
            let name = url.deletingPathExtension().lastPathComponent
            importText(text, name: name.isEmpty ? "文件导入" : name)
        } catch let error as ImportError {
            message = "导入失败：\(error.localizedDescription)"
        } catch {
            message = "导入失败：读不到文件（\(error.localizedDescription)）"
        }
    }

    private func importText(_ text: String, name: String) {
        do {
            try save(converted: try Self.normalize(text), name: name)
            message = "已导入配置「\(name)」"
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    static let maxFileBytes = 10 * 1024 * 1024

    /// UTF-8 优先，失败依次试 UTF-16、GB18030（国内机场导出常见）。
    static func decodeText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gb18030)
    }

    private func save(converted yaml: String, name: String) throws {
        guard let url = SharedState.configFileURL else {
            throw ImportError.appGroupUnavailable
        }
        try yaml.write(to: url, atomically: true, encoding: .utf8)
        SharedState.configName = name
        SharedState.appendLog("[app] 已导入配置「\(name)」，\(yaml.utf8.count) 字节")
        refresh()
    }

    enum ImportError: LocalizedError {
        case appGroupUnavailable
        case unrecognized
        case unsupportedLink(String)
        case fileTooLarge(Int)
        case unreadableEncoding

        var errorDescription: String? {
            switch self {
            case .appGroupUnavailable: return "App Group 容器不可用（签名权益可能缺失）"
            case .unrecognized: return "内容既不是 Clash YAML 也不是可识别的节点链接"
            case .unsupportedLink(let scheme): return "暂不支持 \(scheme):// 链接，请改用 Clash YAML 导入"
            case .fileTooLarge(let size):
                return "文件太大（\(size / 1024 / 1024)MB），上限 10MB，确认选的是配置文件"
            case .unreadableEncoding: return "文件编码读不了，请转成 UTF-8 文本再导入"
            }
        }
    }

    /// 把订阅原文规范化为 Clash YAML：
    /// - 含 proxies: 的 YAML 原样保留
    /// - base64 编码的节点链接列表先解码
    /// - 单条/多条节点链接转换成最小 YAML（ss / trojan / vless / vmess）
    static func normalize(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("proxies:") || text.contains("proxy-providers:") {
            return text
        }
        var lines = text.split(whereSeparator: \.isNewline).map(String.init)
        if lines.count == 1, !lines[0].contains("://"),
           let decoded = Data(base64Encoded: lines[0]),
           let decodedText = String(data: decoded, encoding: .utf8) {
            lines = decodedText.split(whereSeparator: \.isNewline).map(String.init)
        }
        let links = lines.filter { $0.contains("://") }
        guard !links.isEmpty else { throw ImportError.unrecognized }
        var proxies: [String] = []
        var names: [String] = []
        for (index, link) in links.enumerated() {
            let (name, yaml) = try NodeLinkConverter.convert(link, fallbackName: "节点\(index + 1)")
            names.append(name)
            proxies.append(yaml)
        }
        let nameList = names.map { "      - \(yamlQuote($0))" }.joined(separator: "\n")
        return """
        proxies:
        \(proxies.joined(separator: "\n"))
        proxy-groups:
          - name: 代理
            type: select
            proxies:
        \(nameList)
              - DIRECT
        rules:
          - MATCH,代理
        """
    }

    nonisolated static func yamlQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

/// 节点链接 → mihomo proxies 条目。只覆盖常见字段，复杂传输参数请用 Clash YAML 导入。
enum NodeLinkConverter {
    static func convert(_ link: String, fallbackName: String) throws -> (String, String) {
        guard let schemeEnd = link.range(of: "://") else {
            throw ConfigStore.ImportError.unrecognized
        }
        let scheme = String(link[..<schemeEnd.lowerBound]).lowercased()
        switch scheme {
        case "ss": return try convertShadowsocks(link, fallbackName: fallbackName)
        case "trojan": return try convertTrojan(link, fallbackName: fallbackName)
        case "vless": return try convertVLESS(link, fallbackName: fallbackName)
        case "vmess": return try convertVMess(link, fallbackName: fallbackName)
        default: throw ConfigStore.ImportError.unsupportedLink(scheme)
        }
    }

    private static func fragmentName(_ url: URL, fallback: String) -> String {
        let raw = url.fragment?.removingPercentEncoding ?? ""
        return raw.isEmpty ? fallback : raw
    }

    private static func entry(_ fields: [(String, String)]) -> String {
        fields.map { "    \($0.0): \($0.1)" }.joined(separator: "\n")
    }

    private static func convertShadowsocks(_ link: String, fallbackName: String) throws -> (String, String) {
        // ss://base64(method:password)@host:port#name 或 ss://method:password@host:port#name
        guard let url = URL(string: link), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        var userinfo = url.user ?? ""
        if let password = url.password { userinfo += ":" + password }
        userinfo = userinfo.removingPercentEncoding ?? userinfo
        if !userinfo.contains(":"),
           let decoded = Data(base64Encoded: userinfo),
           let text = String(data: decoded, encoding: .utf8) {
            userinfo = text
        }
        let parts = userinfo.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw ConfigStore.ImportError.unrecognized }
        let name = fragmentName(url, fallback: fallbackName)
        let yaml = "  - name: \(ConfigStore.yamlQuote(name))\n" + entry([
            ("type", "ss"), ("server", host), ("port", "\(port)"),
            ("cipher", parts[0]), ("password", ConfigStore.yamlQuote(parts[1])),
            ("udp", "true"),
        ])
        return (name, yaml)
    }

    private static func convertTrojan(_ link: String, fallbackName: String) throws -> (String, String) {
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let password = url.user?.removingPercentEncoding else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "trojan"), ("server", host), ("port", "\(port)"),
            ("password", ConfigStore.yamlQuote(password)), ("udp", "true"),
        ]
        if let sni = query["sni"] ?? query["peer"] { fields.append(("sni", sni)) }
        if query["allowInsecure"] == "1" { fields.append(("skip-cert-verify", "true")) }
        return (name, "  - name: \(ConfigStore.yamlQuote(name))\n" + entry(fields))
    }

    private static func convertVLESS(_ link: String, fallbackName: String) throws -> (String, String) {
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let uuid = url.user else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "vless"), ("server", host), ("port", "\(port)"),
            ("uuid", uuid), ("udp", "true"),
        ]
        if let flow = query["flow"], !flow.isEmpty { fields.append(("flow", flow)) }
        let security = query["security"] ?? ""
        if security == "tls" || security == "reality" {
            fields.append(("tls", "true"))
            if let sni = query["sni"] { fields.append(("servername", sni)) }
            if let fp = query["fp"] { fields.append(("client-fingerprint", fp)) }
            if security == "reality", let pbk = query["pbk"] {
                var reality = "      public-key: \(pbk)"
                if let sid = query["sid"] { reality += "\n      short-id: \(sid)" }
                fields.append(("reality-opts", "\n" + reality))
            }
        }
        if let network = query["type"], network != "tcp" {
            fields.append(("network", network))
        }
        return (name, "  - name: \(ConfigStore.yamlQuote(name))\n" + entry(fields))
    }

    private static func convertVMess(_ link: String, fallbackName: String) throws -> (String, String) {
        let payload = String(link.dropFirst("vmess://".count))
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let host = json["add"] as? String,
              let uuid = json["id"] as? String else {
            throw ConfigStore.ImportError.unrecognized
        }
        let port = (json["port"] as? NSNumber)?.intValue ?? Int(json["port"] as? String ?? "") ?? 443
        let name = (json["ps"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        var fields: [(String, String)] = [
            ("type", "vmess"), ("server", host), ("port", "\(port)"),
            ("uuid", uuid),
            ("alterId", "\((json["aid"] as? NSNumber)?.intValue ?? 0)"),
            ("cipher", (json["scy"] as? String) ?? "auto"),
            ("udp", "true"),
        ]
        if (json["tls"] as? String) == "tls" {
            fields.append(("tls", "true"))
            if let sni = json["sni"] as? String, !sni.isEmpty {
                fields.append(("servername", sni))
            }
        }
        if let network = json["net"] as? String, network != "tcp" {
            fields.append(("network", network))
        }
        return (name, "  - name: \(ConfigStore.yamlQuote(name))\n" + entry(fields))
    }

    private static func queryItems(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            result[item.name] = item.value ?? ""
        }
        return result
    }
}
