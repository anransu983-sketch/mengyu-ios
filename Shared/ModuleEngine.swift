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
    var binaryBody: Bool = false
    var scriptPath: String? = nil
    var argument: String? = nil  // 注入脚本的 $argument（Surge/Egern 兼容）
    var kind: String { type == "http-request" ? "request" : "response" }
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
        var scriptMeta: [String: (type: String, pattern: String, requiresBody: Bool, binaryBody: Bool, scriptPath: String?, argument: String?)] = [:]

        func flushScriptCode() {
            guard let codeName = scriptCodeName else { return }
            let meta = scriptMeta[codeName]
            scripts.append(ModuleScript(
                name: codeName,
                type: meta?.type ?? "http-response",
                pattern: meta?.pattern ?? "",
                requiresBody: meta?.requiresBody ?? true,
                code: scriptCodeLines.joined(separator: "\n"),
                binaryBody: meta?.binaryBody ?? false,
                scriptPath: meta?.scriptPath,
                argument: meta?.argument))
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
                // 梦屿格式：name type=http-response pattern=^https://... requires-body=true
                // Surge 格式：name = type=http-response, pattern=^https://..., script-path=https://..., binary-body-mode=true
                if let parsed = parseScriptLine(trimmed) {
                    if parsed.pattern.isEmpty {
                        errors.append("Script \(parsed.name) 缺少 pattern=")
                    }
                    scriptMeta[parsed.name] = (parsed.type, parsed.pattern,
                                               parsed.requiresBody,
                                               parsed.binaryBody, parsed.scriptPath,
                                               parsed.argument)
                } else {
                    errors.append("Script 行无法解析：\(trimmed)")
                }
            case "map local":
                // Surge Map Local 近似为 URL 拒绝（空响应），覆盖广告接口足够。
                if let pattern = splitRespectingQuotes(trimmed).first {
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: "reject-dict", replacement: nil))
                }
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
        for (metaName, meta) in scriptMeta
        where !scripts.contains(where: { $0.name == metaName }) {
            scripts.append(ModuleScript(
                name: metaName, type: meta.type, pattern: meta.pattern,
                requiresBody: meta.requiresBody, code: "",
                binaryBody: meta.binaryBody, scriptPath: meta.scriptPath,
                argument: meta.argument))
        }

        return MengYuModule(
            id: id, name: name, desc: desc, rules: rules,
            urlRewrites: urlRewrites, bodyRewrites: bodyRewrites,
            scripts: scripts, mitmHostnames: hostnames,
            rawText: text, parseErrors: errors)
    }

    /// 解析一行脚本声明，兼容梦屿格式与 Surge 格式。
    static func parseScriptLine(_ line: String) -> (
        name: String, type: String, pattern: String,
        requiresBody: Bool, binaryBody: Bool, scriptPath: String?,
        argument: String?
    )? {
        var name = ""
        var rest = line
        if let eq = line.range(of: " = ") {
            name = String(line[..<eq.lowerBound]).trimmingCharacters(in: .whitespaces)
            rest = String(line[eq.upperBound...])
        } else {
            let parts = splitRespectingQuotes(line)
            guard let first = parts.first else { return nil }
            name = first
            rest = parts.dropFirst().joined(separator: ",")
        }
        // 按 key= 切分参数（pattern 里的逗号不误切：只认已知键名边界）
        let keys = ["type", "pattern", "script-path", "requires-body",
                    "binary-body-mode", "timeout", "argument", "engine",
                    "max-size", "script-update-interval"]
        var params: [String: String] = [:]
        var positions: [(key: String, start: String.Index, valueStart: String.Index)] = []
        for key in keys {
            var searchRange = rest.startIndex..<rest.endIndex
            while let range = rest.range(of: key + "=", range: searchRange) {
                let beforeOK = range.lowerBound == rest.startIndex
                    || rest[rest.index(before: range.lowerBound)] == ","
                    || rest[rest.index(before: range.lowerBound)] == " "
                if beforeOK {
                    positions.append((key, range.lowerBound, range.upperBound))
                    break
                }
                searchRange = range.upperBound..<rest.endIndex
            }
        }
        positions.sort { $0.start < $1.start }
        for (index, pos) in positions.enumerated() {
            let end = index + 1 < positions.count
                ? positions[index + 1].start : rest.endIndex
            var value = String(rest[pos.valueStart..<end])
                .trimmingCharacters(in: .whitespaces)
            if value.hasSuffix(",") { value = String(value.dropLast()) }
            params[pos.key] = value.trimmingCharacters(in: .whitespaces)
        }
        let requiresBody = ["true", "1"].contains(
            (params["requires-body"] ?? "true").lowercased())
        let binaryBody = ["true", "1"].contains(
            (params["binary-body-mode"] ?? "false").lowercased())
        var argument = params["argument"]
        if let arg = argument, arg.count >= 2,
           (arg.hasPrefix("\"") && arg.hasSuffix("\""))
            || (arg.hasPrefix("'") && arg.hasSuffix("'")) {
            argument = String(arg.dropFirst().dropLast())
        }
        return (
            name: name,
            type: params["type"] ?? "http-response",
            pattern: params["pattern"] ?? "",
            requiresBody: requiresBody,
            binaryBody: binaryBody,
            scriptPath: params["script-path"],
            argument: argument)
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

    // MARK: - Egern YAML 模块转换
    //
    // 只借鉴结构兼容：把 Egern YAML 模块（compat_arguments / rules /
    // rewrites / scriptings / mitm）转换成内部 sgmodule 文本，
    // 之后走与 Surge 模块相同的保存、脚本内嵌与运行流程。

    static func isEgernYAML(_ text: String) -> Bool {
        text.contains("\nscriptings:") || text.hasPrefix("scriptings:")
            || (text.contains("\nmitm:") && text.contains("compat_arguments"))
    }

    private static func yamlScalar(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if value.count >= 2,
           (value.hasPrefix("'") && value.hasSuffix("'"))
            || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    static func convertEgernYAML(_ text: String) -> String? {
        guard isEgernYAML(text) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var name = "Egern 模块"
        var desc = ""
        var compatArgs: [String: String] = [:]
        var section = ""
        var ruleLines: [String] = []
        var rewriteLines: [String] = []
        var scriptLines: [String] = []
        var mitmIncludes: [String] = []
        var mitmExcludes: [String] = []

        // 当前条目状态
        var ruleDomain: String?; var ruleSuffix = false
        var ruleUDP = false; var ruleReject = false
        var rewriteMatch: String?
        var scriptKind = ""; var scriptName = ""; var scriptMatch = ""
        var scriptURL = ""; var scriptArgument = ""
        var scriptBinary = false; var scriptBody = true
        var mitmList = ""
        var pendingKey = ""  // 值为空、下一行续写的键（match: 换行）

        func flushRule() {
            if let domain = ruleDomain, ruleUDP, ruleReject {
                let type = ruleSuffix ? "DOMAIN-SUFFIX" : "DOMAIN"
                ruleLines.append("AND,((\(type),\(domain)),(NETWORK,UDP)),REJECT")
            }
            ruleDomain = nil; ruleSuffix = false; ruleUDP = false; ruleReject = false
        }
        func flushScript() {
            guard !scriptKind.isEmpty, !scriptMatch.isEmpty else { return }
            let safeName = scriptName.isEmpty
                ? "script-\(scriptLines.count + 1)" : scriptName
            var line = "\(safeName) = type=\(scriptKind), pattern=\(scriptMatch), requires-body=\(scriptBody)"
            if scriptBinary { line += ", binary-body-mode=true" }
            if !scriptURL.isEmpty { line += ", script-path=\(scriptURL)" }
            if !scriptArgument.isEmpty { line += ", argument=\(scriptArgument)" }
            scriptLines.append(line)
            scriptKind = ""; scriptName = ""; scriptMatch = ""
            scriptURL = ""; scriptArgument = ""; scriptBinary = false; scriptBody = true
        }
        func substituteArgs(_ value: String) -> String {
            var out = value
            for (key, defaultValue) in compatArgs {
                out = out.replacingOccurrences(
                    of: "{{{\(key)}}}", with: defaultValue)
            }
            return out
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = rawLine.prefix(while: { $0 == " " }).count

            if !pendingKey.isEmpty {
                // 上一行键值为空，本行是续写值
                let value = yamlScalar(trimmed)
                switch pendingKey {
                case "match":
                    if section == "rewrites" { rewriteMatch = value }
                    else if section == "scriptings" { scriptMatch = value }
                case "_compat.$argument":
                    scriptArgument = substituteArgs(value)
                default: break
                }
                pendingKey = ""
                continue
            }

            if indent == 0, !trimmed.hasPrefix("- "), let colon = trimmed.firstIndex(of: ":") {
                flushRule(); flushScript()
                let key = String(trimmed[..<colon])
                let value = yamlScalar(String(trimmed[trimmed.index(after: colon)...]))
                switch key {
                case "name": name = value; section = ""
                case "description": desc = value; section = ""
                case "compat_arguments": section = "compat"
                case "rules": section = "rules"
                case "rewrites": section = "rewrites"
                case "scriptings": section = "scriptings"
                case "mitm": section = "mitm"
                default: section = "other"
                }
                continue
            }

            switch section {
            case "compat":
                if indent == 2, let colon = trimmed.firstIndex(of: ":") {
                    let key = String(trimmed[..<colon])
                        .trimmingCharacters(in: .whitespaces)
                    let value = yamlScalar(
                        String(trimmed[trimmed.index(after: colon)...]))
                    if !key.isEmpty { compatArgs[key] = value }
                }
            case "rules":
                if trimmed.hasPrefix("- and:") || trimmed == "- and:" {
                    flushRule()
                } else if trimmed.hasPrefix("- domain_suffix:") {
                    ruleSuffix = true
                } else if trimmed.hasPrefix("- domain:") {
                    ruleSuffix = false
                } else if trimmed.hasPrefix("match:") {
                    let value = yamlScalar(String(trimmed.dropFirst("match:".count)))
                    if value == "UDP" { ruleUDP = true }
                    else if !value.isEmpty { ruleDomain = value }
                } else if trimmed.hasPrefix("policy:") {
                    ruleReject = yamlScalar(
                        String(trimmed.dropFirst("policy:".count)))
                        .uppercased() == "REJECT"
                }
            case "rewrites":
                if trimmed.hasPrefix("- match:") {
                    let value = yamlScalar(String(trimmed.dropFirst("- match:".count)))
                    if value.isEmpty { pendingKey = "match" }
                    else { rewriteMatch = value }
                } else if trimmed.hasPrefix("- redirect:") {
                    if let match = rewriteMatch {
                        rewriteLines.append("__REDIRECT__ \(match)")
                    }
                } else if trimmed.hasPrefix("- respond:") {
                    if let match = rewriteMatch {
                        rewriteLines.append("__RESPOND__ \(match)")
                    }
                } else if trimmed.hasPrefix("status:") {
                    let status = yamlScalar(String(trimmed.dropFirst("status:".count)))
                    if let last = rewriteLines.last {
                        if last.hasPrefix("__RESPOND__") {
                            let match = String(last.dropFirst("__RESPOND__ ".count))
                            let action = status == "404" ? "reject" : "reject-dict"
                            rewriteLines[rewriteLines.count - 1] =
                                "\(match) - \(action)"
                        } else if last.hasPrefix("__REDIRECT__"), status != "302" {
                            // 非 302 重定向内部按 302 处理，保留占位等 location
                        }
                    }
                } else if trimmed.hasPrefix("location:") || trimmed.hasPrefix("Location:") {
                    let location = yamlScalar(
                        String(trimmed.dropFirst("location:".count)))
                    if let last = rewriteLines.last,
                       last.hasPrefix("__REDIRECT__") || last.hasPrefix("__RESPOND__") {
                        let match = String(last.dropFirst("__REDIRECT__ ".count))
                        rewriteLines[rewriteLines.count - 1] =
                            "\(match) \(location) 302"
                    }
                }
            case "scriptings":
                if trimmed.hasPrefix("- http_request:") {
                    flushScript(); scriptKind = "http-request"
                } else if trimmed.hasPrefix("- http_response:") {
                    flushScript(); scriptKind = "http-response"
                } else if trimmed.hasPrefix("name:") {
                    scriptName = yamlScalar(String(trimmed.dropFirst("name:".count)))
                } else if trimmed.hasPrefix("match:") {
                    let value = yamlScalar(String(trimmed.dropFirst("match:".count)))
                    if value.isEmpty { pendingKey = "match" }
                    else { scriptMatch = value }
                } else if trimmed.hasPrefix("script_url:") {
                    scriptURL = yamlScalar(
                        String(trimmed.dropFirst("script_url:".count)))
                } else if trimmed.hasPrefix("_compat.$argument:") {
                    let value = yamlScalar(
                        String(trimmed.dropFirst("_compat.$argument:".count)))
                    if value.isEmpty { pendingKey = "_compat.$argument" }
                    else { scriptArgument = substituteArgs(value) }
                } else if trimmed.hasPrefix("binary_body:") {
                    scriptBinary = yamlScalar(
                        String(trimmed.dropFirst("binary_body:".count))) == "true"
                } else if trimmed.hasPrefix("body_required:") {
                    scriptBody = yamlScalar(
                        String(trimmed.dropFirst("body_required:".count))) == "true"
                }
            case "mitm":
                if trimmed == "includes:" { mitmList = "includes" }
                else if trimmed == "excludes:" { mitmList = "excludes" }
                else if trimmed.hasPrefix("- ") {
                    let host = yamlScalar(String(trimmed.dropFirst(2)))
                    if mitmList == "includes" { mitmIncludes.append(host) }
                    else if mitmList == "excludes" { mitmExcludes.append(host) }
                }
            default:
                break
            }
        }
        flushRule(); flushScript()
        // 未拿到 location/status 的占位重写丢弃
        rewriteLines = rewriteLines.filter {
            !$0.hasPrefix("__REDIRECT__") && !$0.hasPrefix("__RESPOND__")
        }

        var out = "#!name=\(name)\n"
        if !desc.isEmpty { out += "#!desc=\(desc)\n" }
        if !ruleLines.isEmpty {
            out += "[Rule]\n" + ruleLines.joined(separator: "\n") + "\n"
        }
        if !rewriteLines.isEmpty {
            out += "[URL Rewrite]\n" + rewriteLines.joined(separator: "\n") + "\n"
        }
        if !scriptLines.isEmpty {
            out += "[Script]\n" + scriptLines.joined(separator: "\n") + "\n"
        }
        let hosts = mitmIncludes + mitmExcludes.map { "-\($0)" }
        if !hosts.isEmpty {
            out += "[MITM]\nhostname = %APPEND% "
                + hosts.joined(separator: ", ") + "\n"
        }
        return out
    }
}
