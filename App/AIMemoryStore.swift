import Foundation

// MARK: - AI 助手记忆（保留 + 学习 + 工作台账，避免重复工作）
//
// 三层记忆，全部只存主 App 沙盒、落盘前统一脱敏：
// 1. 对话保留：气泡与对话轮次持久化，退出页面/杀进程/升级后恢复（上限 2000 条）。
// 2. 长期记忆：用户明说「记住/以后/不要…」即时学习；写提案的确认/拒绝决定即时学习；
//    每新增 60 条对话轮次（或手动触发）用当前模型整理一次，抽取偏好/决定/诊断结论去重合并。
// 3. 工作台账：每次工具调用记指纹+结果摘要，注入系统提示，要求助手先查台账、
//    不重复刚做过的检查（实时数据除外），也不重复提出被拒绝的变更。

struct AIMemoryEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var text: String
    var category: String
    var source: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// 被新证据推翻后作废（可选字段兼容旧存档）；作废条目不注入上下文。
    var invalidatedReason: String?
    var invalidatedAt: Date?
    var isInvalidated: Bool { invalidatedReason != nil }
}

struct AIWorkLedgerEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var fingerprint: String
    var toolName: String
    var argsSummary: String
    var outcome: String
    var summary: String
    var repeatCount: Int = 1
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// 被新证据推翻后作废（可选字段兼容旧存档）；作废条目不注入上下文。
    var invalidatedReason: String?
    var invalidatedAt: Date?
    var isInvalidated: Bool { invalidatedReason != nil }
}

struct AIPersistedBubble: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    /// user / assistant / tool / error
    var kind: String
    var text: String = ""
    var reasoning: String = ""
    var toolName: String = ""
    var argsSummary: String = ""
    var outcome: String = ""
    var isError: Bool = false
    var outputPreview: String = ""
    var proposalID: String?
    var attachmentName: String?
    var attachmentKind: String?
    var attachmentDetail: String?
    var thumbFile: String?
}

struct AIPersistedTurn: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var role: String
    var content: String
    var timestamp: Date = Date()
}

struct AIMemoryState: Codable, Equatable, Sendable {
    var version: Int = 1
    var retainEnabled: Bool = true
    var autoLearnEnabled: Bool = true
    var bubbles: [AIPersistedBubble] = []
    var turns: [AIPersistedTurn] = []
    var memories: [AIMemoryEntry] = []
    var ledger: [AIWorkLedgerEntry] = []
    /// 历史总轮次（turns 被上限裁剪后仍单调递增，用于判断整理进度）。
    var totalTurnsEver: Int = 0
    /// 已整理到的总轮次序号。
    var consolidatedThroughTurn: Int = 0
    var lastConsolidatedAt: Date?
    var summary: String = ""
    /// 长任务状态（目标/已做/待验证），重启可续（可选字段兼容旧存档）。
    var agentTask: AgentTaskState?

    var unconsolidatedTurnCount: Int {
        max(0, totalTurnsEver - consolidatedThroughTurn)
    }
}

enum AIMemoryEngine {
    static let maxBubbles = 2000
    static let maxTurns = 2000
    static let maxMemories = 300
    static let maxLedger = 200
    /// 每新增这么多条对话轮次自动整理一次长期记忆（避免频繁烧 token）。
    static let consolidateEveryTurns = 60
    /// 每轮请求最多带入的历史轮次与总字数（均衡版：记得住，又不把上下文撑爆）。
    static let contextMaxTurns = 60
    static let contextMaxChars = 60_000

    static func cleaned(_ text: String, limit: Int = 20_000) -> String {
        let masked = SensitiveMasker.maskText(text)
        return String(masked.prefix(limit))
    }

    // MARK: 即时学习：用户明说的偏好/指令

    static func extractExplicitMemories(from userText: String) -> [String] {
        let text = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let triggers = ["记住", "记一下", "以后", "今后", "不要再", "别再", "我喜欢", "我习惯", "默认用", "默认走"]
        guard triggers.contains(where: { text.contains($0) }) else { return [] }
        // 只学短句指令，长篇粘贴（日志/配置）不进长期记忆。
        guard text.count <= 300 else { return [] }
        return [cleaned(text, limit: 300)]
    }

    static func mergeMemories(
        into state: inout AIMemoryState,
        newTexts: [(text: String, category: String, source: String)]
    ) -> Int {
        var added = 0
        for item in newTexts {
            let text = cleaned(item.text.trimmingCharacters(in: .whitespacesAndNewlines), limit: 500)
            guard text.count >= 4 else { continue }
            let key = normalizedKey(text)
            if let idx = state.memories.firstIndex(where: { !$0.isInvalidated && normalizedKey($0.text) == key }) {
                state.memories[idx].updatedAt = Date()
                continue
            }
            // 新记忆与旧记忆高度重叠时更新旧条，避免同义堆积。
            if let idx = state.memories.firstIndex(where: {
                let old = normalizedKey($0.text)
                return old.count >= 12 && (key.contains(old) || old.contains(key))
            }) {
                state.memories[idx].text = text
                state.memories[idx].updatedAt = Date()
                continue
            }
            state.memories.append(AIMemoryEntry(
                text: text, category: item.category, source: item.source))
            added += 1
        }
        prune(&state)
        return added
    }

    static func normalizedKey(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    // MARK: 工作台账（防重复）

    static func fingerprint(toolName: String, argsSummary: String) -> String {
        "\(toolName)|\(normalizedKey(argsSummary))"
    }

    static func recordToolWork(
        into state: inout AIMemoryState,
        toolName: String,
        argsSummary: String,
        outcome: String,
        summary: String
    ) {
        let fp = fingerprint(toolName: toolName, argsSummary: argsSummary)
        let now = Date()
        if let idx = state.ledger.lastIndex(where: {
            $0.fingerprint == fp && now.timeIntervalSince($0.updatedAt) < 3600
        }) {
            state.ledger[idx].repeatCount += 1
            state.ledger[idx].outcome = outcome
            state.ledger[idx].summary = cleaned(summary, limit: 300)
            state.ledger[idx].updatedAt = now
            return
        }
        state.ledger.append(AIWorkLedgerEntry(
            fingerprint: fp,
            toolName: toolName,
            argsSummary: cleaned(argsSummary, limit: 200),
            outcome: outcome,
            summary: cleaned(summary, limit: 300)
        ))
        prune(&state)
    }

    static func recordProposalDecision(
        into state: inout AIMemoryState,
        title: String,
        statusRawName: String
    ) {
        let verb: String
        switch statusRawName {
        case "applied": verb = "用户已确认生效"
        case "rejected": verb = "用户已拒绝，不要重复提出相同变更"
        case "failed": verb = "执行失败，修复前不要原样重试"
        default: return
        }
        _ = mergeMemories(into: &state, newTexts: [
            (text: "\(verb)：\(title)", category: "决定", source: "写提案")
        ])
    }

    // MARK: 上下文组装

    static func recentTurnsForContext(_ turns: [AIPersistedTurn]) -> [AIPersistedTurn] {
        var picked: [AIPersistedTurn] = []
        var chars = 0
        for turn in turns.reversed() {
            if picked.count >= contextMaxTurns { break }
            if chars + turn.content.count > contextMaxChars, !picked.isEmpty { break }
            picked.append(turn)
            chars += turn.content.count
        }
        return picked.reversed()
    }

    /// 注入系统提示的记忆块：长期记忆 + 摘要 + 最近工作台账 + 防重复规则。
    static func contextBlock(state: AIMemoryState, now: Date = Date()) -> String {
        guard state.retainEnabled else { return "" }
        var lines: [String] = []
        if !state.summary.isEmpty {
            lines.append("【历史对话摘要】\n\(String(state.summary.prefix(3000)))")
        }
        if state.memories.contains(where: { !$0.isInvalidated }) {
            let recent = state.memories.filter { !$0.isInvalidated }.sorted { $0.updatedAt > $1.updatedAt }.prefix(120)
            let body = recent.map { "- [\($0.category)] \($0.text)" }.joined(separator: "\n")
            lines.append("【长期记忆（用户偏好、已做决定、诊断结论；与当前请求冲突时以当前请求为准）】\n\(String(body.prefix(12_000)))")
        }
        if state.ledger.contains(where: { !$0.isInvalidated }) {
            let fmt = DateFormatter()
            fmt.dateFormat = "MM-dd HH:mm"
            let recent = state.ledger.filter { !$0.isInvalidated }.sorted { $0.updatedAt > $1.updatedAt }.prefix(30)
            let body = recent.map { entry in
                let repeatText = entry.repeatCount > 1 ? "（已重复 \(entry.repeatCount) 次）" : ""
                return "- \(fmt.string(from: entry.updatedAt)) \(entry.toolName) \(entry.argsSummary) → \(entry.outcome)：\(entry.summary)\(repeatText)"
            }.joined(separator: "\n")
            lines.append("【最近已做的工作台账】\n\(String(body.prefix(6000)))")
        }
        guard !lines.isEmpty else { return "" }
        lines.append("""
        【不要重复工作】
        1. 回答前先对照长期记忆与工作台账：刚查过且状态没有变化迹象的，不要重复调用相同工具，直接引用上次结果并注明时间。
        2. 用户已拒绝的变更不要重复提出；已生效的变更不要重复提议。
        3. 例外：用户明确要求刷新/再查，或问的是当前实时状态（连接、延迟、流量、活跃连接），必须重新调用工具拿实时数据，不得拿旧台账冒充当前值。
        4. 工具结果与记忆冲突时以工具实时结果为准，并在回答中指出变化。
        5. 台账与记忆里的旧结论在修复/版本变化后必须重测，不得引旧结论拒绝执行；新证据推翻旧结论时用 propose_invalidate_ledger 作废。
        """)
        return "\n\n" + lines.joined(separator: "\n\n")
    }

    // MARK: 定期整理（模型抽取）

    static func shouldConsolidate(state: AIMemoryState) -> Bool {
        state.retainEnabled && state.autoLearnEnabled
            && state.unconsolidatedTurnCount >= consolidateEveryTurns
    }

    static func consolidationPrompt(state: AIMemoryState) -> String {
        let pending = Array(state.turns.suffix(max(0, state.unconsolidatedTurnCount)))
        let transcript = pending.map { "\($0.role == "user" ? "用户" : "助手")：\(String($0.content.prefix(2000)))" }
            .joined(separator: "\n")
        let existing = state.memories.map { "- \($0.text)" }.joined(separator: "\n")
        return """
        你是记忆整理器。从下面的梦屿 AI 助手对话中抽取值得长期保留的信息，只保留：用户偏好与习惯、已确认/已拒绝的配置决定、稳定的诊断结论、常用节点与分流取向。不要保留：一次性实时数据（延迟/流量/连接状态）、寒暄、已被推翻的结论、任何密码/Key/订阅链接/节点凭据。
        已有长期记忆（不要重复输出）：
        \(existing.isEmpty ? "（无）" : String(existing.prefix(6000)))
        对话：
        \(String(transcript.prefix(30_000)))
        只输出 JSON，不要解释：{"summary":"不超过300字的阶段摘要","memories":[{"text":"一条记忆","category":"偏好|决定|诊断|习惯"}]}
        没有值得保留的就输出 {"summary":"","memories":[]}。
        """
    }

    static func parseConsolidationResponse(_ raw: String) -> (summary: String, memories: [(text: String, category: String)]) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"),
              let data = String(text[start...end]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", [])
        }
        let summary = cleaned((obj["summary"] as? String) ?? "", limit: 3000)
        var memories: [(String, String)] = []
        for item in (obj["memories"] as? [[String: Any]]) ?? [] {
            guard let t = item["text"] as? String, !t.isEmpty else { continue }
            memories.append((t, (item["category"] as? String) ?? "诊断"))
        }
        return (summary, memories)
    }

    /// 作废与 query 匹配的台账/长期记忆结论（被新证据推翻时调用，写明证据）。
    /// 返回作废条数；作废条目保留在记忆页可见，但不再注入上下文。
    @discardableResult
    static func invalidateConclusions(
        into state: inout AIMemoryState, query: String, evidence: String
    ) -> Int {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard q.count >= 2 else { return 0 }
        let reason = cleaned(evidence, limit: 300)
        var count = 0
        for idx in state.ledger.indices where !state.ledger[idx].isInvalidated {
            let hay = (state.ledger[idx].toolName + " " + state.ledger[idx].argsSummary
                + " " + state.ledger[idx].outcome + " " + state.ledger[idx].summary).lowercased()
            if hay.contains(q) {
                state.ledger[idx].invalidatedReason = reason
                state.ledger[idx].invalidatedAt = Date()
                count += 1
            }
        }
        for idx in state.memories.indices where !state.memories[idx].isInvalidated {
            if state.memories[idx].text.lowercased().contains(q) {
                state.memories[idx].invalidatedReason = reason
                state.memories[idx].invalidatedAt = Date()
                count += 1
            }
        }
        return count
    }

    static func prune(_ state: inout AIMemoryState) {
        if state.bubbles.count > maxBubbles {
            state.bubbles.removeFirst(state.bubbles.count - maxBubbles)
        }
        if state.turns.count > maxTurns {
            state.turns.removeFirst(state.turns.count - maxTurns)
        }
        if state.memories.count > maxMemories {
            state.memories = Array(state.memories.sorted { $0.updatedAt > $1.updatedAt }.prefix(maxMemories))
        }
        if state.ledger.count > maxLedger {
            state.ledger.removeFirst(state.ledger.count - maxLedger)
        }
    }
}

// MARK: - 落盘

enum AIMemoryStore {
    static func fileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MengYu/ai-memory-v1.json")
    }

    static func load() -> AIMemoryState {
        let url = fileURL()
        guard let data = try? Data(contentsOf: url) else { return AIMemoryState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let state = try? decoder.decode(AIMemoryState.self, from: data) {
            return state
        }
        // 文件损坏时改名保留，避免下一次保存直接覆盖掉可恢复的数据。
        let backup = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: url, to: backup)
        return AIMemoryState()
    }

    static func save(_ state: AIMemoryState) {
        guard state.retainEnabled else { return }
        let url = fileURL()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: [.atomic])
        } catch {
            AppLog.log("[AI记忆] 保存失败：\(error.localizedDescription)")
        }
    }

    static func deleteFile() {
        try? FileManager.default.removeItem(at: fileURL())
    }
}
