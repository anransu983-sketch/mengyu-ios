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
    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let maxRegexCache = 512

    private static let knownSectionHeaders: Set<String> = [
        "general", "replica", "rule", "url rewrite", "body rewrite",
        "header rewrite", "map local", "script", "mitm", "host", "panel"
    ]

    static func isModuleSectionHeader(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 3 else {
            return false
        }
        let inner = String(trimmed.dropFirst().dropLast())
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        if inner.hasPrefix("script code ") && inner.count > "script code ".count {
            return true
        }
        return knownSectionHeaders.contains(inner)
    }

    static func compiledRegex(_ pattern: String) -> NSRegularExpression? {
        guard !pattern.isEmpty else { return nil }
        regexCacheLock.lock()
        if let cached = regexCache[pattern] {
            regexCacheLock.unlock()
            return cached
        }
        regexCacheLock.unlock()
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCacheLock.lock()
        if regexCache.count >= maxRegexCache {
            regexCache.removeAll(keepingCapacity: true)
        }
        regexCache[pattern] = regex
        regexCacheLock.unlock()
        return regex
    }

    static func parse(id: String, text: String, keepRawText: Bool = true) -> MengYuModule {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var name = id
        var desc = ""
        var headerArgs: [String: String] = [:]
        var rules: [String] = []
        var urlRewrites: [ModuleURLRewrite] = []
        var bodyRewrites: [ModuleBodyRewrite] = []
        var declaredScripts: [ModuleScript] = []
        var codeBlocks: [String: String] = [:]
        var codeBlockOrder: [String] = []
        var codePool: [String: String] = [:]
        var hostnames: [String] = []
        var errors: [String] = []
        var section = ""
        var scriptCodeName: String?
        var scriptCodeLines: [String] = []

        func internCode(_ raw: String) -> String {
            if let existing = codePool[raw] { return existing }
            codePool[raw] = raw
            return raw
        }

        func flushScriptCode() {
            guard let codeName = scriptCodeName else { return }
            let joined = internCode(scriptCodeLines.joined(separator: "\n"))
            if codeBlocks[codeName] == nil {
                codeBlockOrder.append(codeName)
            }
            codeBlocks[codeName] = joined
            scriptCodeName = nil
            scriptCodeLines = []
        }

        func parseHeaderArguments(_ raw: String) {
            var items: [String] = []
            var current = ""
            var quote: Character?
            var escaped = false
            for ch in raw {
                if escaped {
                    current.append(ch); escaped = false; continue
                }
                if ch == "\\" && quote != nil {
                    current.append(ch); escaped = true; continue
                }
                if let q = quote {
                    if ch == q { quote = nil } else { current.append(ch) }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == "," {
                    items.append(current); current = ""
                } else {
                    current.append(ch)
                }
            }
            if !current.isEmpty { items.append(current) }
            for item in items {
                guard let colon = item.firstIndex(of: ":") else { continue }
                let k = String(item[..<colon]).trimmingCharacters(in: .whitespaces)
                let v = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !k.isEmpty { headerArgs[k] = v }
            }
        }

        func applyHeaderArgs(_ raw: String?) -> String? {
            guard var out = raw, !headerArgs.isEmpty else { return raw }
            for (k, v) in headerArgs {
                out = out.replacingOccurrences(of: "{{{\(k)}}}", with: v)
            }
            return out
        }

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if scriptCodeName != nil {
                if isModuleSectionHeader(trimmed) {
                    flushScriptCode()
                } else {
                    scriptCodeLines.append(line)
                    continue
                }
            }
            if trimmed.hasPrefix("#!name=") {
                name = String(trimmed.dropFirst("#!name=".count)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if trimmed.hasPrefix("#!desc=") {
                desc = String(trimmed.dropFirst("#!desc=".count)).trimmingCharacters(in: .whitespaces)
                continue
            }
            if trimmed.hasPrefix("#!arguments=") {
                parseHeaderArguments(String(trimmed.dropFirst("#!arguments=".count)))
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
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
                let pattern = applyHeaderArgs(parts[0]) ?? parts[0]
                if compiledRegex(pattern) == nil {
                    errors.append("URL Rewrite 正则无效：\(pattern)")
                }
                let mode = parts[2].lowercased()
                if parts[1] == "-" {
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: mode, replacement: nil))
                } else if mode == "header" || mode == "header-replace" {
                    continue
                } else {
                    let repl = applyHeaderArgs(parts[1]) ?? parts[1]
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: "redirect", replacement: repl))
                }
            case "body rewrite":
                let parts = splitRespectingQuotes(trimmed)
                guard parts.count >= 3, parts[0] == "http-response" else {
                    errors.append("Body Rewrite 行无法解析：\(trimmed)"); continue
                }
                let bPattern = applyHeaderArgs(parts[1]) ?? parts[1]
                if compiledRegex(bPattern) == nil {
                    errors.append("Body Rewrite 正则无效：\(bPattern)")
                }
                bodyRewrites.append(ModuleBodyRewrite(
                    pattern: bPattern, operation: parts[2].lowercased(),
                    arguments: Array(parts.dropFirst(3)).map { applyHeaderArgs($0) ?? $0 }))
            case "script":
                if let parsed = parseScriptLine(trimmed) {
                    let resolvedPattern = applyHeaderArgs(parsed.pattern) ?? parsed.pattern
                    if resolvedPattern.isEmpty {
                        errors.append("Script \(parsed.name) 缺少 pattern=")
                    } else if compiledRegex(resolvedPattern) == nil {
                        errors.append("Script \(parsed.name) 正则无效：\(resolvedPattern)")
                    }
                    declaredScripts.append(ModuleScript(
                        name: parsed.name,
                        type: parsed.type,
                        pattern: resolvedPattern,
                        requiresBody: parsed.requiresBody,
                        code: "",
                        binaryBody: parsed.binaryBody,
                        scriptPath: applyHeaderArgs(parsed.scriptPath),
                        argument: applyHeaderArgs(parsed.argument)))
                } else {
                    errors.append("Script 行无法解析：\(trimmed)")
                }
            case "map local":
                if let rawPat = splitRespectingQuotes(trimmed).first {
                    let pattern = applyHeaderArgs(rawPat) ?? rawPat
                    urlRewrites.append(ModuleURLRewrite(
                        pattern: pattern, action: "reject-dict", replacement: nil))
                }
            case "mitm":
                let lower = trimmed.lowercased()
                guard lower.hasPrefix("hostname") && !lower.hasPrefix("hostname-disabled") else { continue }
                let rawVal = trimmed.split(separator: "=", maxSplits: 1)
                    .last.map(String.init) ?? ""
                let value = applyHeaderArgs(rawVal) ?? rawVal
                for host in value.split(separator: ",") {
                    var h = host.trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "%APPEND%", with: "", options: .caseInsensitive)
                        .replacingOccurrences(of: "%INSERT%", with: "", options: .caseInsensitive)
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    if let colon = h.lastIndex(of: ":"),
                       Int(h[h.index(after: colon)...]) != nil {
                        h = String(h[..<colon])
                    }
                    if !h.isEmpty && h != "-*" { hostnames.append(h) }
                }
            default:
                break
            }
        }
        flushScriptCode()

        var usedCodeNames: Set<String> = []
        var scripts: [ModuleScript] = declaredScripts.map { script in
            var s = script
            if let code = codeBlocks[script.name] {
                s.code = code
                usedCodeNames.insert(script.name)
            }
            return s
        }
        for codeName in codeBlockOrder where !usedCodeNames.contains(codeName) {
            scripts.append(ModuleScript(
                name: codeName, type: "http-response", pattern: "",
                requiresBody: true, code: codeBlocks[codeName] ?? "",
                binaryBody: false, scriptPath: nil, argument: nil))
        }

        return MengYuModule(
            id: id, name: name, desc: desc, rules: rules,
            urlRewrites: urlRewrites, bodyRewrites: bodyRewrites,
            scripts: scripts, mitmHostnames: hostnames,
            rawText: keepRawText ? normalized : "", parseErrors: errors)
    }

    private static func unquoteParam(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.count >= 2 else { return s }
        if s.hasPrefix("\"") && s.hasSuffix("\"") {
            let inner = String(s.dropFirst().dropLast())
            return unescapeDoubleQuoted(inner)
        }
        if s.hasPrefix("'") && s.hasSuffix("'") {
            return String(s.dropFirst().dropLast())
                .replacingOccurrences(of: "''", with: "'")
        }
        return s
    }

    private static func unescapeDoubleQuoted(_ s: String) -> String {
        var out = ""
        var escaped = false
        for ch in s {
            if escaped {
                switch ch {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "/": out.append("/")
                default:
                    out.append("\\")
                    out.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped { out.append("\\") }
        return out
    }

    private static func isScriptParamKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        for scalar in key.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 97 && v <= 122) || (v >= 65 && v <= 90) || (v >= 48 && v <= 57) || v == 45 || v == 95
            if !ok { return false }
        }
        let lower = key.lowercased()
        let known: Set<String> = [
            "type", "pattern", "script-path", "requires-body", "binary-body-mode",
            "timeout", "argument", "engine", "max-size", "script-update-interval",
            "debug", "ability", "enable", "cronexp", "wake-system", "event-name"
        ]
        return known.contains(lower)
    }

    /// 解析一行脚本声明，兼容梦屿空格格式与 Surge 逗号格式（支持任意键名、带引号正则/参数与转义）。
    static func parseScriptLine(_ line: String) -> (
        name: String, type: String, pattern: String,
        requiresBody: Bool, binaryBody: Bool, scriptPath: String?,
        argument: String?
    )? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var name = ""
        var rest = ""

        if let eqRange = trimmed.range(of: "=") {
            let beforeEq = String(trimmed[..<eqRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let afterEq = String(trimmed[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let beforeLooksLikeName = !beforeEq.isEmpty && !isScriptParamKey(beforeEq)
                && !beforeEq.contains(" type") && !beforeEq.contains(" pattern")
            if beforeLooksLikeName && (afterEq.lowercased().hasPrefix("type=") || afterEq.contains("pattern=")) {
                name = beforeEq
                rest = afterEq
            }
        }
        if name.isEmpty {
            if let ws = trimmed.firstIndex(where: { $0.isWhitespace }) {
                name = String(trimmed[..<ws])
                rest = String(trimmed[ws...]).trimmingCharacters(in: .whitespaces)
            } else {
                return nil
            }
        }

        var positions: [(key: String, start: String.Index, valueStart: String.Index)] = []
        var idx = rest.startIndex
        var quote: Character?
        var escaped = false
        while idx < rest.endIndex {
            let ch = rest[idx]
            if escaped {
                escaped = false
                idx = rest.index(after: idx)
                continue
            }
            if ch == "\\" && quote == "\"" {
                escaped = true
                idx = rest.index(after: idx)
                continue
            }
            if let q = quote {
                if ch == q { quote = nil }
                idx = rest.index(after: idx)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                idx = rest.index(after: idx)
                continue
            }
            let atBoundary = (idx == rest.startIndex)
                || rest[rest.index(before: idx)] == ","
                || rest[rest.index(before: idx)].isWhitespace
            if atBoundary {
                if ch == "," || ch.isWhitespace {
                    idx = rest.index(after: idx)
                    continue
                }
                if let eqIdx = rest[idx...].firstIndex(of: "=") {
                    let candidateKey = String(rest[idx..<eqIdx])
                    if isScriptParamKey(candidateKey) {
                        positions.append((
                            key: candidateKey.lowercased(),
                            start: idx,
                            valueStart: rest.index(after: eqIdx)
                        ))
                        idx = rest.index(after: eqIdx)
                        continue
                    }
                }
            }
            idx = rest.index(after: idx)
        }

        var params: [String: String] = [:]
        for (i, pos) in positions.enumerated() {
            let end = i + 1 < positions.count ? positions[i + 1].start : rest.endIndex
            var value = String(rest[pos.valueStart..<end]).trimmingCharacters(in: .whitespaces)
            if value.hasSuffix(",") { value = String(value.dropLast()).trimmingCharacters(in: .whitespaces) }
            params[pos.key] = value
        }

        let requiresBody = ["true", "1"].contains(
            unquoteParam(params["requires-body"] ?? "true").lowercased())
        let binaryBody = ["true", "1"].contains(
            unquoteParam(params["binary-body-mode"] ?? "false").lowercased())
        let pattern = unquoteParam(params["pattern"] ?? "")
        let scriptPath = params["script-path"].map { unquoteParam($0) }
        let argument = params["argument"].map { unquoteParam($0) }
        let type = unquoteParam(params["type"] ?? "http-response")
        return (
            name: name,
            type: type.isEmpty ? "http-response" : type,
            pattern: pattern,
            requiresBody: requiresBody,
            binaryBody: binaryBody,
            scriptPath: (scriptPath?.isEmpty == false) ? scriptPath : nil,
            argument: argument)
    }

    /// 按空白拆分，保留引号内的空格、保留空引号参数 `""`，支持双引号/单引号与反斜杠转义。
    static func splitRespectingQuotes(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var hasToken = false
        var quote: Character?
        var escaped = false
        for ch in line {
            if escaped {
                current.append(ch)
                hasToken = true
                escaped = false
                continue
            }
            if ch == "\\" && quote == "\"" {
                escaped = true
                hasToken = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                hasToken = true
            } else if ch == "\"" || ch == "'" {
                quote = ch
                hasToken = true
            } else if ch.isWhitespace {
                if hasToken {
                    parts.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(ch)
                hasToken = true
            }
        }
        if hasToken { parts.append(current) }
        return parts
    }

    static func hostnameMatches(_ host: String, patterns: [String]) -> Bool {
        let h = host.lowercased()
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
        guard let regex = compiledRegex(pattern) else { return false }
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
                case "reject", "reject-drop": return .reject
                case "reject-dict", "reject-200", "reject-img", "reject-tinygif": return .rejectDict
                case "reject-array": return .rejectArray
                case "redirect":
                    if let replacement = rewrite.replacement,
                       let regex = compiledRegex(rewrite.pattern) {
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
                       let regex = compiledRegex(rewrite.arguments[0]) {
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
        var changed = false
        root = deleteValue(in: root, keys: keys[...], changed: &changed)
        guard changed,
              let out = try? JSONSerialization.data(withJSONObject: root),
              let result = String(data: out, encoding: .utf8) else { return nil }
        return result
    }

    private static func deleteValue(in node: Any, keys: ArraySlice<String>, changed: inout Bool) -> Any {
        guard let key = keys.first else { return node }
        if var dict = node as? [String: Any] {
            if keys.count == 1 {
                if dict.removeValue(forKey: key) != nil { changed = true }
            } else if let child = dict[key] {
                dict[key] = deleteValue(in: child, keys: keys.dropFirst(), changed: &changed)
            }
            return dict
        }
        if let array = node as? [Any], key == "*" {
            if keys.count == 1 {
                if !array.isEmpty { changed = true }
                return [Any]()
            }
            return array.map { deleteValue(in: $0, keys: keys.dropFirst(), changed: &changed) }
        }
        if var array = node as? [Any], let index = Int(key),
           array.indices.contains(index) {
            if keys.count == 1 {
                array.remove(at: index)
                changed = true
            } else {
                array[index] = deleteValue(in: array[index], keys: keys.dropFirst(), changed: &changed)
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
        } else if rawValue == "true" || rawValue == "false" {
            value = rawValue == "true"
        } else if let number = Double(rawValue), number.isFinite {
            value = number
        } else {
            value = rawValue
        }
        let keys = path.split(separator: ".").map(String.init)
        guard !keys.isEmpty else { return nil }
        root = setValue(in: root, keys: keys[...], value: value)
        guard JSONSerialization.isValidJSONObject(root),
              let out = try? JSONSerialization.data(withJSONObject: root),
              let result = String(data: out, encoding: .utf8) else { return nil }
        return result
    }

    private static func setValue(in node: Any, keys: ArraySlice<String>, value: Any) -> Any {
        guard let key = keys.first else { return value }
        if var array = node as? [Any], let index = Int(key), array.indices.contains(index) {
            if keys.count == 1 {
                array[index] = value
            } else {
                array[index] = setValue(in: array[index], keys: keys.dropFirst(), value: value)
            }
            return array
        }
        var dict = (node as? [String: Any]) ?? [:]
        if keys.count == 1 {
            dict[key] = value
        } else {
            dict[key] = setValue(in: dict[key] ?? [:], keys: keys.dropFirst(), value: value)
        }
        return dict
    }

    // MARK: - Egern YAML 模块转换

    static func isEgernYAML(_ text: String) -> Bool {
        let norm = text.replacingOccurrences(of: "\r\n", with: "\n")
        return norm.contains("\nscriptings:") || norm.hasPrefix("scriptings:")
            || (norm.contains("\nmitm:") && (norm.contains("compat_arguments") || norm.contains("\nrewrites:")))
    }

    private static func stripYAMLComment(_ raw: String) -> String {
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
            } else if ch == "\"" || ch == "'" {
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
        return out
    }

    private static func yamlScalar(_ raw: String) -> String {
        let stripped = stripYAMLComment(raw).trimmingCharacters(in: .whitespaces)
        return unquoteParam(stripped)
    }

    private static func isBlockScalarIndicator(_ raw: String) -> Bool {
        let s = stripYAMLComment(raw).trimmingCharacters(in: .whitespaces)
        return s == ">" || s == ">-" || s == ">+" || s == "|" || s == "|-" || s == "|+"
    }

    private static func parseYAMLKeyValue(_ trimmed: String) -> (key: String, rawValue: String)? {
        var quote: Character?
        var escaped = false
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if escaped {
                escaped = false; idx = trimmed.index(after: idx); continue
            }
            if ch == "\\" && quote == "\"" {
                escaped = true; idx = trimmed.index(after: idx); continue
            }
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ":" {
                let next = trimmed.index(after: idx)
                if next == trimmed.endIndex || trimmed[next].isWhitespace {
                    let rawKey = String(trimmed[..<idx]).trimmingCharacters(in: .whitespaces)
                    let key = unquoteParam(rawKey)
                    let rawVal = next < trimmed.endIndex ? String(trimmed[next...]) : ""
                    return (key, rawVal)
                }
            }
            idx = trimmed.index(after: idx)
        }
        return nil
    }

    private static func parseInlineYAMLArray(_ raw: String) -> [String]? {
        let s = stripYAMLComment(raw).trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("[") && s.hasSuffix("]") else { return nil }
        let inner = String(s.dropFirst().dropLast())
        return inner.split(separator: ",").map { yamlScalar(String($0)) }.filter { !$0.isEmpty }
    }

    static func convertEgernYAML(_ text: String) -> String? {
        guard isEgernYAML(text) else { return nil }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var name = "Egern 模块"
        var desc = ""
        var compatArgs: [String: String] = [:]
        var section = ""
        var ruleLines: [String] = []
        var rewriteLines: [String] = []

        struct PendingScript {
            var kind: String = ""
            var name: String = ""
            var match: String = ""
            var url: String = ""
            var argument: String = ""
            var env: [(key: String, value: String)] = []
            var binary: Bool = false
            var bodyRequired: Bool = true
        }
        var collectedScripts: [PendingScript] = []
        var curScript = PendingScript()
        var inEnvIndent: Int? = nil

        var mitmIncludes: [String] = []
        var mitmExcludes: [String] = []

        var ruleDomain: String?; var ruleSuffix = false
        var ruleUDP = false; var ruleReject = false
        var ruleSubClause = ""

        struct PendingRewrite {
            var match: String
            var kind: String
            var status: String = ""
            var location: String = ""
        }
        var rewriteMatch: String?
        var curRewrite: PendingRewrite?
        var mitmList = ""

        var blockKey = ""
        var blockBaseIndent = -1
        var blockFolded = true
        var blockLines: [String] = []

        func flushRule() {
            if let domain = ruleDomain, ruleUDP, ruleReject {
                let type = ruleSuffix ? "DOMAIN-SUFFIX" : "DOMAIN"
                ruleLines.append("AND,((\(type),\(domain)),(NETWORK,UDP)),REJECT")
            }
            ruleDomain = nil; ruleSuffix = false; ruleUDP = false; ruleReject = false
            ruleSubClause = ""
        }

        func flushRewrite() {
            guard let rw = curRewrite else { return }
            if !rw.location.isEmpty {
                rewriteLines.append("\(rw.match) \(rw.location) 302")
            } else if rw.kind == "respond" {
                let action = rw.status == "404" ? "reject" : "reject-dict"
                rewriteLines.append("\(rw.match) - \(action)")
            }
            curRewrite = nil
        }

        func flushScript() {
            inEnvIndent = nil
            guard !curScript.kind.isEmpty, !curScript.match.isEmpty else {
                curScript = PendingScript()
                return
            }
            collectedScripts.append(curScript)
            curScript = PendingScript()
        }

        func commitBlockScalar() {
            guard !blockKey.isEmpty else { return }
            let joined: String
            if blockFolded {
                joined = blockLines.map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "")
            } else {
                joined = blockLines.joined(separator: "\n")
            }
            let value = unquoteParam(joined)
            switch blockKey {
            case "rewrite.match":
                rewriteMatch = value
            case "script.match":
                curScript.match = value
            case "script.argument":
                curScript.argument = value
            default:
                break
            }
            blockKey = ""
            blockBaseIndent = -1
            blockLines = []
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let indent = rawLine.prefix(while: { $0 == " " }).count

            if !blockKey.isEmpty {
                if trimmed.isEmpty {
                    if !blockFolded { blockLines.append("") }
                    continue
                }
                let isSiblingKey: Bool = {
                    if indent <= blockBaseIndent {
                        if trimmed.hasPrefix("- ") || parseYAMLKeyValue(trimmed) != nil {
                            return true
                        }
                    }
                    return false
                }()
                if !isSiblingKey {
                    blockLines.append(rawLine)
                    continue
                } else {
                    commitBlockScalar()
                }
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if indent == 0, !trimmed.hasPrefix("- "), let kv = parseYAMLKeyValue(trimmed) {
                flushRule(); flushRewrite(); flushScript()
                let value = yamlScalar(kv.rawValue)
                switch kv.key {
                case "name": name = value; section = ""
                case "description": desc = value; section = ""
                case "compat_arguments", "arguments": section = "compat"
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
                if indent > 0, let kv = parseYAMLKeyValue(trimmed) {
                    if !kv.key.isEmpty {
                        compatArgs[kv.key] = yamlScalar(kv.rawValue)
                    }
                }
            case "rules":
                if trimmed.hasPrefix("- and:") || trimmed == "- and:" {
                    flushRule()
                } else if trimmed.hasPrefix("- domain_suffix:") {
                    ruleSubClause = "domain_suffix"; ruleSuffix = true
                } else if trimmed.hasPrefix("- domain:") {
                    ruleSubClause = "domain"; ruleSuffix = false
                } else if trimmed.hasPrefix("- protocol:") {
                    ruleSubClause = "protocol"
                } else if trimmed.hasPrefix("- ") {
                    ruleSubClause = "other"
                } else if let kv = parseYAMLKeyValue(trimmed) {
                    let val = yamlScalar(kv.rawValue)
                    if kv.key == "match" {
                        if ruleSubClause == "protocol" || val.uppercased() == "UDP" {
                            if val.uppercased() == "UDP" { ruleUDP = true }
                        } else if ruleSubClause == "domain" || ruleSubClause == "domain_suffix" {
                            if !val.isEmpty { ruleDomain = val }
                        }
                    } else if kv.key == "policy" {
                        ruleReject = val.uppercased() == "REJECT"
                    }
                }
            case "rewrites":
                if trimmed.hasPrefix("- match:") {
                    flushRewrite()
                    rewriteMatch = nil
                    let rawVal = String(trimmed.dropFirst("- match:".count))
                    if isBlockScalarIndicator(rawVal) || yamlScalar(rawVal).isEmpty {
                        blockKey = "rewrite.match"
                        blockBaseIndent = indent
                        blockFolded = !rawVal.contains("|")
                        blockLines = []
                    } else {
                        rewriteMatch = yamlScalar(rawVal)
                    }
                } else if trimmed.hasPrefix("- redirect:") {
                    flushRewrite()
                    if let match = rewriteMatch {
                        curRewrite = PendingRewrite(match: match, kind: "redirect")
                    }
                } else if trimmed.hasPrefix("- respond:") {
                    flushRewrite()
                    if let match = rewriteMatch {
                        curRewrite = PendingRewrite(match: match, kind: "respond")
                    }
                } else if let kv = parseYAMLKeyValue(trimmed) {
                    let k = kv.key.lowercased()
                    let val = yamlScalar(kv.rawValue)
                    if k == "status" {
                        curRewrite?.status = val
                    } else if k == "location" {
                        curRewrite?.location = val
                    }
                }
            case "scriptings":
                if trimmed.hasPrefix("- ") {
                    let itemBody = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if itemBody.hasPrefix("http_request:") {
                        flushScript(); curScript.kind = "http-request"
                    } else if itemBody.hasPrefix("http_response:") {
                        flushScript(); curScript.kind = "http-response"
                    } else if itemBody.hasSuffix(":") {
                        flushScript()
                    }
                    continue
                }
                guard !curScript.kind.isEmpty else { continue }
                if let envInd = inEnvIndent, indent <= envInd {
                    inEnvIndent = nil
                }
                if let kv = parseYAMLKeyValue(trimmed) {
                    if let envInd = inEnvIndent, indent > envInd {
                        if kv.key == "_compat.$argument" {
                            if isBlockScalarIndicator(kv.rawValue) || yamlScalar(kv.rawValue).isEmpty {
                                blockKey = "script.argument"
                                blockBaseIndent = indent
                                blockFolded = !kv.rawValue.contains("|")
                                blockLines = []
                            } else {
                                curScript.argument = yamlScalar(kv.rawValue)
                            }
                        } else if !kv.key.isEmpty {
                            curScript.env.append((kv.key, yamlScalar(kv.rawValue)))
                        }
                        continue
                    }
                    switch kv.key {
                    case "env":
                        inEnvIndent = indent
                    case "name":
                        curScript.name = yamlScalar(kv.rawValue)
                    case "match":
                        if isBlockScalarIndicator(kv.rawValue) || yamlScalar(kv.rawValue).isEmpty {
                            blockKey = "script.match"
                            blockBaseIndent = indent
                            blockFolded = !kv.rawValue.contains("|")
                            blockLines = []
                        } else {
                            curScript.match = yamlScalar(kv.rawValue)
                        }
                    case "script_url":
                        curScript.url = yamlScalar(kv.rawValue)
                    case "_compat.$argument":
                        if isBlockScalarIndicator(kv.rawValue) || yamlScalar(kv.rawValue).isEmpty {
                            blockKey = "script.argument"
                            blockBaseIndent = indent
                            blockFolded = !kv.rawValue.contains("|")
                            blockLines = []
                        } else {
                            curScript.argument = yamlScalar(kv.rawValue)
                        }
                    case "binary_body":
                        curScript.binary = yamlScalar(kv.rawValue).lowercased() == "true"
                    case "body_required":
                        curScript.bodyRequired = yamlScalar(kv.rawValue).lowercased() == "true"
                    default:
                        break
                    }
                }
            case "mitm":
                if let kv = parseYAMLKeyValue(trimmed) {
                    if kv.key == "includes" {
                        mitmList = "includes"
                        if let inline = parseInlineYAMLArray(kv.rawValue) {
                            mitmIncludes.append(contentsOf: inline)
                        }
                    } else if kv.key == "excludes" {
                        mitmList = "excludes"
                        if let inline = parseInlineYAMLArray(kv.rawValue) {
                            mitmExcludes.append(contentsOf: inline)
                        }
                    } else if kv.key == "hostnames" {
                        mitmList = "includes"
                        if let inline = parseInlineYAMLArray(kv.rawValue) {
                            mitmIncludes.append(contentsOf: inline)
                        }
                    }
                } else if trimmed.hasPrefix("- ") {
                    let host = yamlScalar(String(trimmed.dropFirst(2)))
                    if !host.isEmpty {
                        if mitmList == "excludes" { mitmExcludes.append(host) }
                        else { mitmIncludes.append(host) }
                    }
                }
            default:
                break
            }
        }
        commitBlockScalar()
        flushRule(); flushRewrite(); flushScript()

        func substituteArgs(_ value: String) -> String {
            var out = value
            for (key, defaultValue) in compatArgs {
                out = out.replacingOccurrences(of: "{{{\(key)}}}", with: defaultValue)
            }
            return out
        }

        var scriptLines: [String] = []
        for (idx, s) in collectedScripts.enumerated() {
            let safeName = s.name.isEmpty ? "script-\(idx + 1)" : s.name
            let matchVal = substituteArgs(s.match)
            var argVal = substituteArgs(s.argument)
            if argVal.isEmpty && !s.env.isEmpty {
                var envObj: [String: Any] = [:]
                for (ek, ev) in s.env {
                    let resolved = substituteArgs(ev)
                    if resolved == "true" || resolved == "false" {
                        envObj[ek] = (resolved == "true")
                    } else if let num = Double(resolved), num.isFinite {
                        envObj[ek] = num
                    } else {
                        envObj[ek] = resolved
                    }
                }
                if let jsonData = try? JSONSerialization.data(withJSONObject: envObj, options: [.sortedKeys]),
                   let jsonStr = String(data: jsonData, encoding: .utf8) {
                    argVal = jsonStr
                }
            }
            var line = "\(safeName) = type=\(s.kind), pattern=\(matchVal), requires-body=\(s.bodyRequired)"
            if s.binary { line += ", binary-body-mode=true" }
            if !s.url.isEmpty { line += ", script-path=\(s.url)" }
            if !argVal.isEmpty {
                let escapedArg = argVal.replacingOccurrences(of: "'", with: "''")
                line += ", argument='\(escapedArg)'"
            }
            scriptLines.append(line)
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
