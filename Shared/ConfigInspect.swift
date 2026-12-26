import Foundation

/// 配置格式判定与连接前预检（脱敏：只数个数，不记内容）。
///
/// 0.1.4 背景：订阅导入成功但连接静默失败，日志只有「首行类型=纯文本」，
/// 分不清拿到的是 Clash YAML、sing-box JSON 还是别的。连接前先在这里判定：
/// 格式不对/没有节点直接弹窗明示，不让内核静默死。
enum ConfigInspect {
    enum Format: String {
        case clashYAML = "clash-yaml"
        case singboxJSON = "singbox-json"
        case jsonUnknown = "json-unknown"
        case linkList = "link-list"
        case base64 = "base64"
        case html = "html"
        case unknown = "unknown"
    }

    struct Report {
        var format: Format
        /// proxies 条目数（YAML/JSON 都数；数不出为 nil）
        var proxyCount: Int?
        var providerCount: Int
        var groupCount: Int
        var byteCount: Int

        /// 能不能交给 mihomo 内核连接；不能时给出中文原因。
        var connectBlocker: String? {
            switch format {
            case .clashYAML:
                if (proxyCount ?? 0) > 0 || providerCount > 0 { return nil }
                return "配置里没有节点（proxies 为空、也没有 proxy-providers），"
                    + "多半订阅返回的格式不对。换 Clash/mihomo 格式的订阅重新导入。"
            case .singboxJSON:
                return "这是 sing-box 格式的配置，梦屿内核（mihomo）读不了。"
                    + "订阅地址里把 format 改成 clash/mihomo 后重新导入。"
            case .jsonUnknown:
                return "这是 JSON 配置但不是 Clash 格式，内核读不了。"
                    + "换 Clash YAML 格式的订阅重新导入。"
            case .html:
                return "导入的内容是网页不是配置，多半订阅地址失效或要登录。"
                    + "检查订阅地址后重新导入。"
            case .linkList, .base64:
                return "配置还没转换成 Clash YAML，重新导入一次订阅。"
            case .unknown:
                return "认不出这份配置的格式，重新导入 Clash YAML 订阅试试。"
            }
        }

        var summary: String {
            var parts = ["格式=\(format.rawValue)", "\(byteCount) 字节"]
            if let proxyCount { parts.append("proxies=\(proxyCount)") }
            if providerCount > 0 { parts.append("proxy-providers=\(providerCount)") }
            if groupCount > 0 { parts.append("proxy-groups=\(groupCount)") }
            return parts.joined(separator: "，")
        }
    }

    static func inspect(_ raw: String) -> Report {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = raw.utf8.count
        guard !text.isEmpty else {
            return Report(format: .unknown, proxyCount: nil,
                          providerCount: 0, groupCount: 0, byteCount: bytes)
        }
        let lower = text.lowercased()
        if lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") {
            return Report(format: .html, proxyCount: nil,
                          providerCount: 0, groupCount: 0, byteCount: bytes)
        }
        if text.hasPrefix("{") || text.hasPrefix("[") {
            return inspectJSON(text, byteCount: bytes)
        }
        if isClashYAML(text) {
            return Report(
                format: .clashYAML,
                proxyCount: countYAMLProxyEntries(text),
                providerCount: countYAMLSectionKeys(text, section: "proxy-providers"),
                groupCount: countYAMLListEntries(text, section: "proxy-groups"),
                byteCount: bytes)
        }
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let linkLines = lines.filter { $0.contains("://") }
        if !linkLines.isEmpty, linkLines.count >= max(1, lines.count / 2) {
            return Report(format: .linkList, proxyCount: linkLines.count,
                          providerCount: 0, groupCount: 0, byteCount: bytes)
        }
        if let decoded = decodeBase64(text),
           let decodedText = String(data: decoded, encoding: .utf8),
           decodedText.contains("://") || isClashYAML(decodedText)
               || decodedText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            var inner = inspect(decodedText)
            inner.format = .base64
            inner.byteCount = bytes
            return inner
        }
        return Report(format: .unknown, proxyCount: nil,
                      providerCount: 0, groupCount: 0, byteCount: bytes)
    }

    // MARK: - JSON

    private static func inspectJSON(_ text: String, byteCount: Int) -> Report {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return Report(format: .jsonUnknown, proxyCount: nil,
                          providerCount: 0, groupCount: 0, byteCount: byteCount)
        }
        // sing-box：outbounds 数组（type/tag），或 inbounds+route 组合
        if let outbounds = dict["outbounds"] as? [[String: Any]] {
            let usable = outbounds.filter {
                !["direct", "block", "dns", "selector", "urltest"].contains(
                    ($0["type"] as? String ?? "").lowercased())
            }.count
            return Report(format: .singboxJSON, proxyCount: usable,
                          providerCount: 0, groupCount: 0, byteCount: byteCount)
        }
        if dict["inbounds"] != nil, dict["route"] != nil {
            return Report(format: .singboxJSON, proxyCount: nil,
                          providerCount: 0, groupCount: 0, byteCount: byteCount)
        }
        // Clash 的 JSON 形态（proxies 数组）：mihomo 能读 JSON 也是 YAML 子集
        if let proxies = dict["proxies"] as? [Any] {
            let providers = (dict["proxy-providers"] as? [String: Any])?.count ?? 0
            let groups = (dict["proxy-groups"] as? [Any])?.count ?? 0
            return Report(format: .clashYAML, proxyCount: proxies.count,
                          providerCount: providers, groupCount: groups,
                          byteCount: byteCount)
        }
        return Report(format: .jsonUnknown, proxyCount: nil,
                      providerCount: 0, groupCount: 0, byteCount: byteCount)
    }

    // MARK: - YAML 计数（只数条目，不解析值）

    static func isClashYAML(_ text: String) -> Bool {
        let pattern = #"(?m)^[ \t]*["']?(proxies|proxy-groups|proxy-providers)["']?[ \t]*:"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// proxies 段条目数：段内 `- name:` / `- {name:` / 单独 `-` 起的条目。
    /// flow 风格 `proxies: [{...}, {...}]` 按 `{` 个数粗数。
    static func countYAMLProxyEntries(_ text: String) -> Int {
        if let flow = flowListCount(text, key: "proxies") { return flow }
        return countYAMLListEntries(text, section: "proxies")
    }

    /// 顶层段内列表条目数：段 = 顶层 `key:` 到下一个顶层键之间，
    /// 条目 = 段内最小缩进层级的 `- ` 行。
    static func countYAMLListEntries(_ text: String, section: String) -> Int {
        let lines = sectionLines(text, section: section)
        let dashLines = lines.compactMap { line -> Int? in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed == "-" || trimmed.hasPrefix("- ") else { return nil }
            return line.count - trimmed.count
        }
        guard let minIndent = dashLines.min() else { return 0 }
        return dashLines.filter { $0 == minIndent }.count
    }

    /// 顶层段内二级键个数（proxy-providers 的 provider 名）。
    static func countYAMLSectionKeys(_ text: String, section: String) -> Int {
        let lines = sectionLines(text, section: section)
        var indents: [Int] = []
        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !trimmed.hasPrefix("#"),
                  trimmed.contains(":") else { continue }
            indents.append(line.count - trimmed.count)
        }
        guard let minIndent = indents.min(), minIndent > 0 else { return 0 }
        return indents.filter { $0 == minIndent }.count
    }

    /// 取顶层段的正文行（不含段头行，到下一个顶层键为止）。
    private static func sectionLines(_ text: String, section: String) -> [String] {
        var result: [String] = []
        var inSection = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if let key = topLevelKey(of: line) {
                if inSection { break }
                inSection = (key == section)
                continue
            }
            if inSection { result.append(line) }
        }
        return result
    }

    /// `key: [{...}, {...}]` 单行 flow 列表粗数；不是 flow 风格返回 nil。
    private static func flowListCount(_ text: String, key: String) -> Int? {
        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine)
            guard topLevelKey(of: line) == key,
                  let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("[") else { return nil }
            if value == "[]" { return 0 }
            let braces = value.filter { $0 == "{" }.count
            return braces > 0 ? braces : nil
        }
        return nil
    }

    private static func topLevelKey(of line: String) -> String? {
        guard let first = line.first, first != " ", first != "\t",
              first != "#", first != "-" else { return nil }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        if (key.hasPrefix("\"") && key.hasSuffix("\""))
            || (key.hasPrefix("'") && key.hasSuffix("'")), key.count >= 2 {
            key = String(key.dropFirst().dropLast())
        }
        return key.isEmpty ? nil : key
    }

    // MARK: - base64（与 ConfigStore 同口径的容错解码）

    private static func decodeBase64(_ raw: String) -> Data? {
        var cleaned = raw.filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = cleaned.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { cleaned += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: cleaned)
    }
}
