import Foundation

// MARK: - 模块引擎（Surge/Loon 风格子集，梦屿原生实现）
//
// 模块是纯文本，AI 助手可写、用户可导入/手改，启用前必须经用户在模块页确认。
// 支持的段：
//   #!name=模块名
//   #!desc=说明
//   [Rule]
//   DOMAIN-SUFFIX,ads.example.com,REJECT
//   [URL Rewrite]
//   ^https://api\.example\.com/ad/ - reject
//   ^https://api\.example\.com/splash - reject-dict
//   ^https://api\.example\.com/list - reject-array
//   ^https://old\.example\.com/(.*) https://new.example.com/$1 302
//   [Body Rewrite]
//   http-response ^https://api\.example\.com/feed json-del data.ads
//   http-response ^https://api\.example\.com/feed json-set data.ad null
//   http-response ^https://api\.example\.com/feed regex-replace "ad" "xx"
//   [Script]
//   ad-clean type=http-response pattern=^https://api\.example\.com/feed requires-body=true
//   [Script Code ad-clean]
//   let obj = JSON.parse($response.body); delete obj.data.ads; $done({body: JSON.stringify(obj)});
//   [MITM]
//   hostname = %APPEND% api.example.com, *.example.com
//
// 改包只对 [MITM] 域名生效，且需用户手动安装并信任梦屿 CA；证书绑定的 App 改不了。

struct MengYuModule: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var desc: String
    var rules: [String]
    var urlRewrites: [ModuleURLRewrite]
    var bodyRewrites: [ModuleBodyRewrite]
    var scripts: [ModuleScript]
    var mitmHostnames: [String]
    var rawText: String
    var parseErrors: [String]
}

struct ModuleURLRewrite: Equatable, Sendable {
    var pattern: String
    var action: String  // reject / reject-dict / reject-array / redirect
    var replacement: String?
}

struct ModuleBodyRewrite: Equatable, Sendable {
    var pattern: String
    var operation: String  // json-del / json-set / regex-replace
    var arguments: [String]
}

struct ModuleScript: Equatable, Sendable {
    var name: String
    var type: String  // http-request / http-response
    var pattern: String
    var requiresBody: Bool
    var code: String
}

enum ModuleEngine {
    static func parse(id: String, text: String) -> MengYuModule {
        var name = id
        var desc = ""
        var rules: [String] = []
        var urlRewrites: [ModuleURLRewrite] = []
        var bodyRewrites: [ModuleBodyRewrite] = []
        var scripts: [ModuleScript] = []
        var hostnames: [String] = []
        var errors: [String] = []
        var section = ""
        var scriptCodeName: String?
        var scriptCodeLines: [String] = []
        var scriptMeta: [String: (type: String, pattern: String, requiresBody: Bool)] = [:]

        func flushScriptCode() {
            guard let codeName = scriptCodeName else { return }
            let meta = scriptMeta[codeName]
            scripts.append(ModuleScript(
                name: codeName,
                type: meta?.type ?? "http-response",
                pattern: meta?.pattern ?? "",
                requiresBody: meta?.requiresBody ?? true,
                code: scriptCodeLines.joined(separator: "\n")))
            scriptCodeName = nil
            scriptCodeLines = []
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if scriptCodeName != nil {
                if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                    flushScriptCode()
                } else {
                    scriptCodeLines.append(line)
                    continue
                }
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#!") == false && trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#!name=") {
                    name = String(trimmed.dropFirst("#!name=".count))
                } else if trimmed.hasPrefix("#!desc=") {
                    desc = String(trimmed.dropFirst("#!desc=".count))
                }
                continue
            }
            if trimmed.hasPrefix("#!name=") {
                name = String(trimmed.dropFirst("#!name=".count)); continue
            }
            if trimmed.hasPrefix("#!desc=") {
                desc = String(trimmed.dropFirst("#!desc=".count)); continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let inner = String(trimmed.dropFirst().dropLast())
                if inner.lowercased().hasPrefix("script code ") {
                    scriptCodeName = String(inner.dropFirst("script code ".count))
                        .trimmingCharacters(in: .whitespaces)
                    section = "scriptcode"
                } else {
                    section = inner.lowercased()
                }
                continue
            }

            switch section {
            case "rule":
                rules.append(trimmed)
            case "url rewrite":
                let parts = splitRespectingQuotes(trimmed)
                guard parts.count >= 3 else {
                    errors.append("URL Rewrite 行无法解析：\(trimmed)"); continue
                }
                let pattern = parts[0]
                if parts[1] == "-" {
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: parts[2].lowercased(), replacement: nil))
                } else {
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: "redirect", replacement: parts[1]))
                }
            case "body rewrite":
                let parts = splitRespectingQuotes(trimmed)
                guard parts.count >= 3, parts[0] == "http-response" else {
                    errors.append("Body Rewrite 行无法解析：\(trimmed)"); continue
                }
                bodyRewrites.append(ModuleBodyRewrite(
                    pattern: parts[1], operation: parts[2].lowercased(),
                    arguments: Array(parts.dropFirst(3))))
            case "script":
                // name type=http-response pattern=^https://... requires-body=true
                let parts = splitRespectingQuotes(trimmed)
                guard let scriptName = parts.first else { continue }
                var type = "http-response"
                var pattern = ""
                var requiresBody = true
                for part in parts.dropFirst() {
                    if part.hasPrefix("type=") { type = String(part.dropFirst(5)) }
                    if part.hasPrefix("pattern=") { pattern = String(part.dropFirst(8)) }
                    if part.hasPrefix("requires-body=") {
                        requiresBody = part.hasSuffix("true")
                    }
                }
                if pattern.isEmpty {
                    errors.append("Script \(scriptName) 缺少 pattern=")
                }
                scriptMeta[scriptName] = (type, pattern, requiresBody)
            case "mitm":
                if trimmed.lowercased().hasPrefix("hostname") {
                    let value = trimmed.split(separator: "=", maxSplits: 1)
                        .last.map(String.init) ?? ""
                    for host in value.split(separator: ",") {
                        let h = host.trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "%APPEND%", with: "")
                            .trimmingCharacters(in: .whitespaces)
                            .lowercased()
                        if !h.isEmpty && h != "-*" { hostnames.append(h) }
                    }
                }
            default:
                break
            }
        }
        flushScriptCode()

        return MengYuModule(
            id: id, name: name, desc: desc, rules: rules,
            urlRewrites: urlRewrites, bodyRewrites: bodyRewrites,
            scripts: scripts, mitmHostnames: hostnames,
            rawText: text, parseErrors: errors)
    }

    /// 按空白拆分，但保留双引号内的空格（引号本身去掉）。
    static func splitRespectingQuotes(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { parts.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    static func hostnameMatches(_ host: String, patterns: [String]) -> Bool {
        let h = host.lowercased()
        // 否定项优先：-safe.example.com 应压过 *.example.com
        let ordered = patterns.filter { $0.hasPrefix("-") }
            + patterns.filter { !$0.hasPrefix("-") }
        for raw in ordered {
            var pattern = raw.lowercased()
            var negate = false
            if pattern.hasPrefix("-") {
                negate = true
                pattern = String(pattern.dropFirst())
            }
            let matched: Bool
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(1))
                matched = h.hasSuffix(suffix) && h != String(suffix.dropFirst())
            } else if pattern.contains("*") {
                let regexPattern = "^" + NSRegularExpression.escapedPattern(for: pattern)
                    .replacingOccurrences(of: "\\*", with: ".*") + "$"
                matched = regexMatches(regexPattern, h)
            } else {
                matched = h == pattern
            }
            if matched { return !negate }
        }
        return false
    }

    static func regexMatches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    enum URLAction: Equatable {
        case pass
        case reject
        case rejectDict
        case rejectArray
        case redirect(String)
    }

    static func urlAction(for url: String, modules: [MengYuModule]) -> URLAction {
        for module in modules {
            for rewrite in module.urlRewrites where regexMatches(rewrite.pattern, url) {
                switch rewrite.action {
                case "reject": return .reject
                case "reject-dict": return .rejectDict
                case "reject-array": return .rejectArray
                case "redirect":
                    if let replacement = rewrite.replacement,
                       let regex = try? NSRegularExpression(pattern: rewrite.pattern) {
                        let result = regex.stringByReplacingMatches(
                            in: url, range: NSRange(url.startIndex..., in: url),
                            withTemplate: replacement)
                        return .redirect(result)
                    }
                default: break
                }
            }
        }
        return .pass
    }

    /// 应用声明式响应体改写，返回改后文本与命中的操作说明。
    static func applyBodyRewrites(
        url: String, body: String, modules: [MengYuModule]
    ) -> (body: String, applied: [String]) {
        var current = body
        var applied: [String] = []
        for module in modules {
            for rewrite in module.bodyRewrites where regexMatches(rewrite.pattern, url) {
                switch rewrite.operation {
                case "json-del":
                    for path in rewrite.arguments {
                        if let next = jsonDelete(current, path: path) {
                            current = next
                            applied.append("\(module.name) json-del \(path)")
                        }
                    }
                case "json-set":
                    if rewrite.arguments.count >= 2,
                       let next = jsonSet(current, path: rewrite.arguments[0],
                                          rawValue: rewrite.arguments[1]) {
                        current = next
                        applied.append("\(module.name) json-set \(rewrite.arguments[0])")
                    }
                case "regex-replace":
                    if rewrite.arguments.count >= 2,
                       let regex = try? NSRegularExpression(pattern: rewrite.arguments[0]) {
                        let next = regex.stringByReplacingMatches(
                            in: current,
                            range: NSRange(current.startIndex..., in: current),
                            withTemplate: rewrite.arguments[1])
                        if next != current {
                            current = next
                            applied.append("\(module.name) regex-replace")
                        }
                    }
                default:
                    break
                }
            }
        }
        return (current, applied)
    }

    static func jsonDelete(_ text: String, path: String) -> String? {
        guard let data = text.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let keys = path.split(separator: ".").map(String.init)
        guard !keys.isEmpty else { return nil }
        root = deleteValue(in: root, keys: keys[...])
        guard let out = try? JSONSerialization.data(withJSONObject: root),
              let result = String(data: out, encoding: .utf8) else { return nil }
        return result
    }

    private static func deleteValue(in node: Any, keys: ArraySlice<String>) -> Any {
        guard let key = keys.first else { return node }
        if var dict = node as? [String: Any] {
            if keys.count == 1 {
                dict.removeValue(forKey: key)
            } else if let child = dict[key] {
                dict[key] = deleteValue(in: child, keys: keys.dropFirst())
            }
            return dict
        }
        if var array = node as? [Any], key == "*" {
            return array.map { deleteValue(in: $0, keys: keys.dropFirst()) }
        }
        if var array = node as? [Any], let index = Int(key),
           array.indices.contains(index) {
            if keys.count == 1 {
                array.remove(at: index)
            } else {
                array[index] = deleteValue(in: array[index], keys: keys.dropFirst())
            }
            return array
        }
        return node
    }

    static func jsonSet(_ text: String, path: String, rawValue: String) -> String? {
        guard let data = text.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let value: Any
        if rawValue == "null" {
            value = NSNull()
        } else if let number = Double(rawValue) {
            value = number
        } else if rawValue == "true" || rawValue == "false" {
            value = rawValue == "true"
        } else {
            value = rawValue
        }
        let keys = path.split(separator: ".").map(String.init)
        guard !keys.isEmpty else { return nil }
        root = setValue(in: root, keys: keys[...], value: value)
        guard let out = try? JSONSerialization.data(withJSONObject: root),
              let result = String(data: out, encoding: .utf8) else { return nil }
        return result
    }

    private static func setValue(in node: Any, keys: ArraySlice<String>, value: Any) -> Any {
        guard let key = keys.first else { return value }
        var dict = (node as? [String: Any]) ?? [:]
        if keys.count == 1 {
            dict[key] = value
        } else {
            dict[key] = setValue(in: dict[key] ?? [:], keys: keys.dropFirst(), value: value)
        }
        return dict
    }
}
