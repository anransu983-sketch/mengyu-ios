import Foundation

/// 策略组编辑（0.7.1，借鉴录屏 Surge 策略组编辑）：解析/写回当前配置 YAML 的
/// proxy-groups。只管理 name/type/proxies/use/include-all-proxies/dialer-proxy/hidden，
/// 其余字段（url/interval/tolerance/filter 等）原样保留，不丢配置。
enum ProxyGroupEdit {
    struct Group: Equatable {
        var name: String = ""
        var type: String = "select"
        var members: [String] = []
        /// mihomo `use`：外部代理列表（proxy-providers 名称）。
        var use: [String] = []
        var includeAllProxies: Bool = false
        var dialerProxy: String = ""
        var hidden: Bool = false
        /// 未管理字段的原始行（相对原缩进逐字保留）。
        var extraLines: [String] = []
    }

    enum EditError: LocalizedError {
        case groupNotFound(String)
        case emptyName
        case duplicateName(String)
        case unsupportedType(String)
        case emptyMembers

        var errorDescription: String? {
            switch self {
            case .groupNotFound(let n): return "当前配置 proxy-groups 里没有「\(n)」，无法编辑（GLOBAL 等内核合成组不在配置中）"
            case .emptyName: return "组名称不能为空"
            case .duplicateName(let n): return "已有同名策略组「\(n)」"
            case .unsupportedType(let t): return "内核不支持组类型「\(t)」，未保存"
            case .emptyMembers: return "成员为空：至少添加一个成员，或开启包含所有代理/外部代理列表"
            }
        }
    }

    /// mihomo 内核支持的组类型；Smart/Subnet 为 Surge 类型，内核不支持，如实标注不可用。
    static let supportedTypes: [(value: String, title: String)] = [
        ("select", "手动选择"),
        ("url-test", "自动测试"),
        ("fallback", "故障转移"),
        ("load-balance", "负载均衡"),
        ("relay", "链式代理"),
    ]
    static let unsupportedTypes: [(value: String, title: String)] = [
        ("smart", "Smart（内核不支持）"),
        ("subnet", "Subnet 子网（内核不支持）"),
    ]

    static func isSupportedType(_ type: String) -> Bool {
        supportedTypes.contains { $0.value == type.lowercased() }
    }

    // MARK: 解析

    private struct Block {
        var start: Int          // `- name:` 行下标
        var end: Int            // 块结束（不含）
        var itemIndent: String
        var group: Group
    }

    private static func indent(of line: String) -> String {
        String(line.prefix(while: { $0 == " " || $0 == "\t" }))
    }

    private static func unquote(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") {
            s = decodeYAMLEscapes(String(s.dropFirst().dropLast()))
        } else if s.count >= 2, s.hasPrefix("'"), s.hasSuffix("'") {
            s = String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        // 去掉行尾注释（未加引号时）
        if let hash = s.range(of: " #") { s = String(s[..<hash.lowerBound]) }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// YAML 双引号转义解码（单遍）：\\UXXXXXXXX / \\uXXXX / \\xXX / \\n / \\\\ / \\" 等。
    /// 0.7.3 修复：此前不解码，国旗节点名 "\\U0001F1FA..." 被当字面量，
    /// 写回时反斜杠翻倍，内核报节点 not found。
    static func decodeYAMLEscapes(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            guard c == "\\" else { out.append(c); i = s.index(after: i); continue }
            let n = s.index(after: i)
            guard n < s.endIndex else { out.append(c); break }
            let e = s[n]
            func hex(_ count: Int) -> (Unicode.Scalar, String.Index)? {
                var idx = s.index(after: n); var digits = ""
                for _ in 0..<count {
                    guard idx < s.endIndex, s[idx].isHexDigit else { return nil }
                    digits.append(s[idx]); idx = s.index(after: idx)
                }
                guard let v = UInt32(digits, radix: 16), let sc = Unicode.Scalar(v) else { return nil }
                return (sc, idx)
            }
            switch e {
            case "U": if let (sc, idx) = hex(8) { out.unicodeScalars.append(sc); i = idx; continue }
            case "u": if let (sc, idx) = hex(4) { out.unicodeScalars.append(sc); i = idx; continue }
            case "x": if let (sc, idx) = hex(2) { out.unicodeScalars.append(sc); i = idx; continue }
            case "n": out.append("\n"); i = s.index(after: n); continue
            case "t": out.append("\t"); i = s.index(after: n); continue
            case "r": out.append("\r"); i = s.index(after: n); continue
            case "0": out.append("\0"); i = s.index(after: n); continue
            default: out.append(e); i = s.index(after: n); continue
            }
            out.append(c); i = n
        }
        return out
    }

    /// 自动修复已被写坏的配置：字面量 \\UXXXXXXXX / \\uXXXX（含双反斜杠形态）
    /// 还原为真实字符。返回 (修复后文本, 还原处数)。
    static func repairEscapedUnicode(_ yaml: String) -> (String, Int) {
        guard yaml.contains("\\U") || yaml.contains("\\u") else { return (yaml, 0) }
        var count = 0
        var out = yaml
        for (pattern, digits) in [(#"\\\\{1,2}U([0-9A-Fa-f]{8})"#, 8),
                                  (#"\\\\{1,2}u([0-9A-Fa-f]{4})"#, 4)] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = out as NSString
            var result = ""; var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                let hexStr = ns.substring(with: m.range(at: 1))
                guard hexStr.count == digits, let v = UInt32(hexStr, radix: 16),
                      v >= 0x80, let sc = Unicode.Scalar(v) else { continue }
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                result.unicodeScalars.append(sc)
                last = m.range.location + m.range.length
                count += 1
            }
            if count > 0 {
                result += ns.substring(from: last)
                out = result
            }
        }
        return (out, count)
    }

    private static func flowList(_ raw: String) -> [String] {
        var s = raw.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("["), s.hasSuffix("]") else { return [] }
        s = String(s.dropFirst().dropLast())
        if s.trimmingCharacters(in: .whitespaces).isEmpty { return [] }
        return s.split(separator: ",").map { unquote(String($0)) }.filter { !$0.isEmpty }
    }

    /// 定位 proxy-groups 段内所有组块。
    private static func blocks(in lines: [String]) -> [Block] {
        guard let header = lines.firstIndex(where: {
            indent(of: $0).isEmpty && $0.trimmingCharacters(in: .whitespaces).hasPrefix("proxy-groups:")
        }) else { return [] }
        var result: [Block] = []
        var i = header + 1
        var itemIndent: String?
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { i += 1; continue }
            let ind = indent(of: line)
            if ind.isEmpty { break }  // 下一个顶层键
            if itemIndent == nil {
                guard trimmed.hasPrefix("- ") || trimmed == "-" else { break }
                itemIndent = ind
            }
            guard ind == itemIndent, trimmed.hasPrefix("- ") || trimmed == "-" else {
                i += 1; continue
            }
            // 组块：到下一个同缩进条目或顶层键
            var j = i + 1
            while j < lines.count {
                let l = lines[j]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { j += 1; continue }
                let li = indent(of: l)
                if li.isEmpty { break }
                if li == itemIndent, t.hasPrefix("- ") || t == "-" { break }
                j += 1
            }
            result.append(Block(start: i, end: j, itemIndent: ind,
                                group: parseBlock(lines: Array(lines[i..<j]), itemIndent: ind)))
            i = j
        }
        return result
    }

    private static func parseBlock(lines: [String], itemIndent: String) -> Group {
        var group = Group()
        let managed: Set<String> = ["name", "type", "proxies", "use",
                                    "include-all-proxies", "include-all",
                                    "dialer-proxy", "hidden"]
        // 键行缩进：首行 `- key:` 之后其余键与之对齐（itemIndent + 2 空格惯例，取实际出现值）
        var keyIndent: String?
        var idx = 0
        while idx < lines.count {
            var line = lines[idx]
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { idx += 1; continue }
            if idx == 0 {
                // 去掉条目横线，余下按 key: value 解析
                let ind = indent(of: line)
                var rest = String(line.dropFirst(ind.count))
                if rest.hasPrefix("- ") { rest = String(rest.dropFirst(2)) }
                else if rest == "-" { rest = "" }
                line = ind + "  " + rest
                trimmed = line.trimmingCharacters(in: .whitespaces)
                if rest.trimmingCharacters(in: .whitespaces).isEmpty { idx += 1; continue }
            }
            let ind = indent(of: line)
            if keyIndent == nil { keyIndent = ind }
            guard ind == keyIndent, let colon = trimmed.firstIndex(of: ":") else {
                idx += 1; continue
            }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let value = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            // 收集该键的嵌套行（更深缩进）
            var nested: [String] = []
            var j = idx + 1
            while j < lines.count {
                let l = lines[j]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") { j += 1; continue }
                if indent(of: l).count > ind.count { nested.append(l); j += 1 } else { break }
            }
            switch key {
            case "name": group.name = unquote(value)
            case "type": group.type = unquote(value).lowercased()
            case "proxies", "use":
                var items = flowList(value)
                if items.isEmpty {
                    items = nested.compactMap { l in
                        let t = l.trimmingCharacters(in: .whitespaces)
                        guard t.hasPrefix("- ") else { return nil }
                        return unquote(String(t.dropFirst(2)))
                    }.filter { !$0.isEmpty }
                }
                if key == "proxies" { group.members = items } else { group.use = items }
            case "include-all-proxies", "include-all":
                group.includeAllProxies = ["true", "yes"].contains(unquote(value).lowercased())
            case "dialer-proxy": group.dialerProxy = unquote(value)
            case "hidden":
                group.hidden = ["true", "yes"].contains(unquote(value).lowercased())
            default:
                if !managed.contains(key) {
                    group.extraLines.append(lines[idx])
                    group.extraLines.append(contentsOf: nested)
                }
            }
            idx = j
        }
        return group
    }

    static func parse(yaml: String, groupName: String) -> Group? {
        let lines = yaml.components(separatedBy: "\n")
        return blocks(in: lines).first { $0.group.name == groupName }?.group
    }

    static func allGroupNames(yaml: String) -> [String] {
        blocks(in: yaml.components(separatedBy: "\n")).map(\.group.name)
    }

    /// proxy-providers 名称（外部代理列表候选）。
    static func providerNames(yaml: String) -> [String] {
        let lines = yaml.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: {
            indent(of: $0).isEmpty && $0.trimmingCharacters(in: .whitespaces).hasPrefix("proxy-providers:")
        }) else { return [] }
        var names: [String] = []
        var childIndent: String?
        for line in lines[(header + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let ind = indent(of: line)
            if ind.isEmpty { break }
            if childIndent == nil { childIndent = ind }
            if ind == childIndent, let colon = trimmed.firstIndex(of: ":") {
                names.append(unquote(String(trimmed[..<colon])))
            }
        }
        return names
    }

    // MARK: 写回

    private static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// 把编辑后的组写回 YAML；改名时同步 rules/其他组 proxies/dialer-proxy 引用。
    static func applying(_ group: Group, originalName: String, to yaml: String) throws -> String {
        let name = group.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw EditError.emptyName }
        guard isSupportedType(group.type) else { throw EditError.unsupportedType(group.type) }
        let members = group.members.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !members.isEmpty || group.includeAllProxies || !group.use.isEmpty else {
            throw EditError.emptyMembers
        }
        var lines = repairEscapedUnicode(yaml).0.components(separatedBy: "\n")
        let all = blocks(in: lines)
        guard let target = all.first(where: { $0.group.name == originalName }) else {
            throw EditError.groupNotFound(originalName)
        }
        if name != originalName, all.contains(where: { $0.group.name == name }) {
            throw EditError.duplicateName(name)
        }
        let ind = target.itemIndent
        let key = ind + "  "
        var block: [String] = []
        block.append("\(ind)- name: \(quote(name))")
        block.append("\(key)type: \(group.type.lowercased())")
        if !members.isEmpty {
            block.append("\(key)proxies:")
            block.append(contentsOf: members.map { "\(key)  - \(quote($0))" })
        }
        if !group.use.isEmpty {
            block.append("\(key)use:")
            block.append(contentsOf: group.use.map { "\(key)  - \(quote($0))" })
        }
        if group.includeAllProxies {
            block.append("\(key)include-all-proxies: true")
        }
        let dialer = group.dialerProxy.trimmingCharacters(in: .whitespaces)
        if !dialer.isEmpty {
            block.append("\(key)dialer-proxy: \(quote(dialer))")
        }
        if group.hidden {
            block.append("\(key)hidden: true")
        }
        block.append(contentsOf: group.extraLines)
        lines.replaceSubrange(target.start..<target.end, with: block)

        if name != originalName {
            lines = renameReferences(lines: lines, from: originalName, to: name,
                                     skipRange: target.start..<(target.start + block.count))
        }
        return lines.joined(separator: "\n")
    }

    private static func renameReferences(lines: [String], from old: String, to new: String,
                                         skipRange: Range<Int>) -> [String] {
        lines.enumerated().map { idx, line in
            if skipRange.contains(idx) { return line }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // 其他组 proxies 条目：- Old / - "Old"
            if trimmed == "- \(old)" || trimmed == "- \(quote(old))" || trimmed == "- '\(old)'" {
                return indent(of: line) + "- " + quote(new)
            }
            // dialer-proxy: Old
            if trimmed.hasPrefix("dialer-proxy:") {
                let value = unquote(String(trimmed.dropFirst("dialer-proxy:".count)))
                if value == old { return indent(of: line) + "dialer-proxy: " + quote(new) }
            }
            // flow 列表：proxies: [Old, X]
            if trimmed.contains("["), trimmed.contains(old) {
                var out = line
                for pat in ["[\(old)]", "[\(old),", ", \(old)]", ", \(old),",
                            "[\"\(old)\"]", "[\"\(old)\",", ", \"\(old)\"]", ", \"\(old)\","] {
                    out = out.replacingOccurrences(
                        of: pat,
                        with: pat.replacingOccurrences(of: old, with: new)
                            .replacingOccurrences(of: "\"", with: ""))
                }
                if out != line { return out }
            }
            // rules 条目：- TYPE,内容,Old[,参数]
            if trimmed.hasPrefix("- "), trimmed.contains(",") {
                var parts = String(trimmed.dropFirst(2))
                    .split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                var changed = false
                for k in parts.indices
                where parts[k].trimmingCharacters(in: .whitespaces) == old && k >= 1 {
                    parts[k] = new; changed = true
                }
                if changed { return indent(of: line) + "- " + parts.joined(separator: ",") }
            }
            return line
        }
    }
}
