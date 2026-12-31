import Foundation

/// 配置 YAML 安全编译、规则插入、合法性校验与变更差异（Diff）预览工具。
/// 纯 Foundation 实现，供受控写工具（AI 助手 / MCP）与 CI selftest 共用，
/// 严格复用 ConfigStore.normalize + ConfigInspect.inspect，绝不绕过校验直写。
enum ConfigYAMLTools {
    struct ValidationOutcome: Equatable, Sendable {
        var normalizedYAML: String
        var summary: String
        var nodeCount: Int
        var groupCount: Int
        var byteCount: Int
    }

    enum EditError: LocalizedError {
        case emptyRule
        case invalidRuleSyntax(String)
        case allRulesAlreadyExist
        case validationBlocked(String)

        var errorDescription: String? {
            switch self {
            case .emptyRule:
                return "规则列表为空"
            case .invalidRuleSyntax(let rule):
                return "分流规则格式不合法：\(rule)（示例：DOMAIN-SUFFIX,apple.com,DIRECT）"
            case .allRulesAlreadyExist:
                return "要添加的规则在当前配置中均已存在，无需重复添加"
            case .validationBlocked(let reason):
                return "配置校验未通过：\(reason)"
            }
        }
    }

    private static let allowedRuleTypes: Set<String> = [
        "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "DOMAIN-WILDCARD",
        "IP-CIDR", "IP-CIDR6", "SRC-IP-CIDR", "GEOIP", "SRC-GEOIP", "GEOSITE", "IP-ASN",
        "DST-PORT", "SRC-PORT", "IN-PORT", "IN-TYPE", "IN-USER", "IN-NAME",
        "PROCESS-NAME", "PROCESS-PATH", "NETWORK", "UID", "RULE-SET",
        "AND", "OR", "NOT", "SUB-RULE", "MATCH",
    ]

    /// 校验单条 Clash 分流规则语法并规范化（去掉前导 `- ` 与首尾引号/空白）。
    static func normalizeAndValidateRule(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("-") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if (s.hasPrefix("'") && s.hasSuffix("'")) || (s.hasPrefix("\"") && s.hasSuffix("\"")), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty, !s.contains("\n"), !s.contains("\r") else {
            throw EditError.invalidRuleSyntax(raw)
        }
        let parts = s.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstType = parts.first?.uppercased(), allowedRuleTypes.contains(firstType) else {
            throw EditError.invalidRuleSyntax(s)
        }
        if firstType == "MATCH" {
            guard parts.count == 2, !parts[1].isEmpty else {
                throw EditError.invalidRuleSyntax(s)
            }
        } else {
            guard parts.count >= 3, !parts[1].isEmpty, !parts[2].isEmpty else {
                throw EditError.invalidRuleSyntax(s)
            }
        }
        return s
    }

    /// 走与手动导入完全相同的 ConfigStore.normalize + ConfigInspect.inspect 校验管道。
    static func validateYAML(_ rawYAML: String) throws -> ValidationOutcome {
        let normalized: ConfigStore.Normalized
        do {
            normalized = try ConfigStore.normalize(rawYAML)
        } catch {
            throw EditError.validationBlocked(error.localizedDescription)
        }
        let report = ConfigInspect.inspect(normalized.yaml)
        if let blocker = report.connectBlocker {
            throw EditError.validationBlocked(blocker)
        }
        guard report.format == .clashYAML else {
            throw EditError.validationBlocked("仅支持标准 Clash YAML（当前识别为 \(report.format.rawValue)）")
        }
        return ValidationOutcome(
            normalizedYAML: normalized.yaml,
            summary: report.summary,
            nodeCount: report.proxyCount ?? 0,
            groupCount: report.groupCount,
            byteCount: normalized.yaml.utf8.count
        )
    }

    /// 将一条或多条分流规则插入当前 Clash YAML 的 `rules:` 顶部（优先于 MATCH 生效），
    /// 自动去重并通过完整配置校验。
    static func insertRules(
        into baseYAML: String,
        rawRules: [String]
    ) throws -> (updatedYAML: String, addedRules: [String], validation: ValidationOutcome) {
        guard !rawRules.isEmpty else { throw EditError.emptyRule }
        var validatedRules: [String] = []
        var seenInput: Set<String> = []
        for raw in rawRules {
            let clean = try normalizeAndValidateRule(raw)
            let key = clean.lowercased()
            if seenInput.insert(key).inserted {
                validatedRules.append(clean)
            }
        }

        let lines = baseYAML.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var rulesHeaderIndex: Int?
        var existingRules: Set<String> = []
        var ruleIndent = "  "

        var inRules = false
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isTopLevelKey(line, named: "rules") {
                rulesHeaderIndex = idx
                inRules = true
                continue
            }
            if inRules {
                if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("-") && !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                    inRules = false
                    continue
                }
                if trimmed.hasPrefix("-") {
                    let prefixSpaces = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    if !prefixSpaces.isEmpty { ruleIndent = prefixSpaces }
                    var body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                    if (body.hasPrefix("'") && body.hasSuffix("'")) || (body.hasPrefix("\"") && body.hasSuffix("\"")), body.count >= 2 {
                        body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                    }
                    existingRules.insert(body.lowercased())
                }
            }
        }

        let toInsert = validatedRules.filter { !existingRules.contains($0.lowercased()) }
        guard !toInsert.isEmpty else {
            throw EditError.allRulesAlreadyExist
        }

        let formattedInsertLines = toInsert.map { rule -> String in
            let needsQuote = rule.contains(":") || rule.contains("#")
            if needsQuote {
                let escaped = rule.replacingOccurrences(of: "'", with: "''")
                return "\(ruleIndent)- '\(escaped)'"
            }
            return "\(ruleIndent)- \(rule)"
        }

        var outLines = lines
        if let headerIdx = rulesHeaderIndex {
            // 若原行是 `rules: []`，替换为 `rules:`
            if outLines[headerIdx].trimmingCharacters(in: .whitespaces) != "rules:" {
                outLines[headerIdx] = "rules:"
            }
            outLines.insert(contentsOf: formattedInsertLines, at: headerIdx + 1)
        } else {
            if outLines.last?.isEmpty == false {
                outLines.append("")
            }
            outLines.append("rules:")
            outLines.append(contentsOf: formattedInsertLines)
        }

        let candidate = outLines.joined(separator: "\n")
        let validation = try validateYAML(candidate)
        return (validation.normalizedYAML, toInsert, validation)
    }

    /// 生成面向用户确认弹窗的精简行级 Diff 预览（自动脱敏凭据，限制最大行数）。
    static func unifiedDiffPreview(
        oldText: String,
        newText: String,
        maskSensitive: Bool = true,
        maxLines: Int = 40
    ) -> String {
        let oldLines = oldText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = newText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let diff = newLines.difference(from: oldLines)

        if diff.isEmpty {
            return "(无正文变化)"
        }

        var records: [(offset: Int, sign: String, text: String)] = []
        for change in diff {
            switch change {
            case .remove(let offset, let element, _):
                records.append((offset, "-", element))
            case .insert(let offset, let element, _):
                records.append((offset, "+", element))
            }
        }
        records.sort { a, b in
            if a.offset != b.offset { return a.offset < b.offset }
            return a.sign < b.sign // "-" before "+"
        }

        var rendered: [String] = []
        for rec in records.prefix(maxLines) {
            let safeLine = maskSensitive ? SensitiveMasker.maskText(rec.text) : rec.text
            rendered.append("\(rec.sign) L\(rec.offset + 1): \(safeLine)")
        }
        if records.count > maxLines {
            rendered.append("… 另有 \(records.count - maxLines) 行变更已省略")
        }
        return rendered.joined(separator: "\n")
    }

    private static func isTopLevelKey(_ line: String, named key: String) -> Bool {
        guard let first = line.first, !first.isWhitespace, first != "#", first != "-" else {
            return false
        }
        guard let colon = line.firstIndex(of: ":") else { return false }
        let rawKey = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return rawKey.caseInsensitiveCompare(key) == .orderedSame
    }
}

// MARK: - 配置回滚快照存储（每次受控写配置前自动保存，支持一键回滚）

struct ConfigSnapshotMeta: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var profileID: String
    var profileName: String
    var reason: String
    var createdAt: Date
    var byteCount: Int
    var nodeCount: Int
    var groupCount: Int
    var fileName: String
}

final class ConfigSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let indexURL: URL
    private let maxSnapshots = 30

    init(directory: URL) {
        self.directory = directory
        self.indexURL = directory.appendingPathComponent("snapshots.json")
    }

    static func defaultDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("MengYu/snapshots", isDirectory: true)
    }

    func list() -> [ConfigSnapshotMeta] {
        lock.lock()
        defer { lock.unlock() }
        return readIndexLocked()
    }

    @discardableResult
    func saveSnapshot(
        profileID: String,
        profileName: String,
        yaml: String,
        reason: String
    ) throws -> ConfigSnapshotMeta {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let fileName = "snap-\(id).yaml"
        let fileURL = directory.appendingPathComponent(fileName)
        try Data(yaml.utf8).write(to: fileURL, options: .atomic)

        let report = ConfigInspect.inspect(yaml)
        let meta = ConfigSnapshotMeta(
            id: id,
            profileID: profileID,
            profileName: profileName,
            reason: reason,
            createdAt: Date(),
            byteCount: yaml.utf8.count,
            nodeCount: report.proxyCount ?? 0,
            groupCount: report.groupCount,
            fileName: fileName
        )

        var items = readIndexLocked()
        items.insert(meta, at: 0)
        if items.count > maxSnapshots {
            let dropped = items.suffix(from: maxSnapshots)
            for old in dropped {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(old.fileName))
            }
            items = Array(items.prefix(maxSnapshots))
        }
        try writeIndexLocked(items)
        return meta
    }

    func readYAML(for snapshotID: String) -> (ConfigSnapshotMeta, String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let meta = readIndexLocked().first(where: { $0.id == snapshotID }) else {
            return nil
        }
        let fileURL = directory.appendingPathComponent(meta.fileName)
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        return (meta, text)
    }

    private func readIndexLocked() -> [ConfigSnapshotMeta] {
        guard let data = try? Data(contentsOf: indexURL),
              let items = try? JSONDecoder().decode([ConfigSnapshotMeta].self, from: data) else {
            return []
        }
        return items
    }

    private func writeIndexLocked(_ items: [ConfigSnapshotMeta]) throws {
        let data = try JSONEncoder().encode(items)
        try data.write(to: indexURL, options: .atomic)
    }
}
