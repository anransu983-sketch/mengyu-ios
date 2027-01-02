import Foundation

/// 常见 OpenAI 兼容服务商预置模板（不含任何密钥）。
struct AIProviderPreset: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let baseURL: String
    let defaultModel: String

    static let all: [AIProviderPreset] = [
        AIProviderPreset(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", defaultModel: "deepseek-chat"),
        AIProviderPreset(name: "OpenAI / GPT", baseURL: "https://api.openai.com/v1", defaultModel: "gpt-4o-mini"),
        AIProviderPreset(name: "Claude (兼容接口)", baseURL: "https://api.anthropic.com/v1", defaultModel: "claude-sonnet-4-20250514"),
        AIProviderPreset(name: "Gemini (OpenAI 兼容)", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", defaultModel: "gemini-2.5-flash"),
        AIProviderPreset(name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", defaultModel: "openai/gpt-4o-mini"),
        AIProviderPreset(name: "硅基流动", baseURL: "https://api.siliconflow.cn/v1", defaultModel: "Qwen/Qwen2.5-72B-Instruct"),
        AIProviderPreset(name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", defaultModel: "glm-4-flash"),
        AIProviderPreset(name: "自定义兼容接口", baseURL: "https://", defaultModel: ""),
    ]
}

struct OpenAIToolCall: Equatable, Sendable {
    var id: String
    var name: String
    var argumentsJSON: String

    func parsedArguments() -> [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }
}

struct OpenAITokenUsage: Equatable, Codable, Sendable {
    var promptTokens: Int
    var completionTokens: Int
    var totalTokens: Int
    var reasoningTokens: Int?

    static let zero = OpenAITokenUsage(promptTokens: 0, completionTokens: 0, totalTokens: 0, reasoningTokens: nil)

    mutating func accumulate(_ other: OpenAITokenUsage) {
        promptTokens += other.promptTokens
        completionTokens += other.completionTokens
        totalTokens += other.totalTokens
        if let r = other.reasoningTokens {
            reasoningTokens = (reasoningTokens ?? 0) + r
        }
    }

    var shortSummary: String {
        var text = "输入 \(promptTokens) · 输出 \(completionTokens) · 共 \(totalTokens) tokens"
        if let r = reasoningTokens, r > 0 {
            text += "（思考 \(r)）"
        }
        return text
    }
}

struct OpenAIQuotaInfo: Equatable, Codable, Sendable {
    var providerLabel: String
    var currency: String
    var remainingBalance: Double?
    var totalUsed: Double?
    var summaryText: String
    var checkedAt: Date
}

struct OpenAIChatMessage: Sendable {
    enum Role: String, Sendable {
        case system
        case user
        case assistant
        case tool
    }

    var role: Role
    var content: String?
    var toolCalls: [OpenAIToolCall] = []
    var toolCallID: String?
    var toolName: String?
    /// 思考模型（DeepSeek 等）的 reasoning_content 必须原样回传下一轮，
    /// 丢弃会让多步工具推理断链、越跑越笨甚至接口报错。
    var reasoningContent: String?
    /// 图片/视频帧 data URL（多模态视觉模型）；为空时走纯文本 content。
    var imageDataURLs: [String] = []

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["role": role.rawValue]
        if !imageDataURLs.isEmpty {
            var parts: [[String: Any]] = []
            if let content, !content.isEmpty {
                parts.append(["type": "text", "text": content])
            }
            for url in imageDataURLs {
                parts.append(["type": "image_url", "image_url": ["url": url]])
            }
            obj["content"] = parts
        } else if let content {
            obj["content"] = content
        } else if role == .assistant && !toolCalls.isEmpty {
            obj["content"] = NSNull()
        } else {
            obj["content"] = ""
        }
        if !toolCalls.isEmpty {
            obj["tool_calls"] = toolCalls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": call.argumentsJSON,
                    ],
                ]
            }
        }
        if let toolCallID {
            obj["tool_call_id"] = toolCallID
        }
        if let toolName {
            obj["name"] = toolName
        }
        if let reasoningContent, !reasoningContent.isEmpty {
            obj["reasoning_content"] = reasoningContent
        }
        return obj
    }
}

struct OpenAICompletionReply: Equatable, Sendable {
    var content: String
    var reasoning: String
    var toolCalls: [OpenAIToolCall]
    var finishReason: String
    var usage: OpenAITokenUsage?
}

enum OpenAIClientError: LocalizedError {
    case invalidBaseURL
    case missingAPIKey
    case missingModel
    case quotaUnsupported(String)
    case httpError(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "接口 Base URL 无效，请填写完整的 http:// 或 https:// 地址"
        case .missingAPIKey:
            return "未配置 API Key，请先在接口档案中保存"
        case .missingModel:
            return "未指定模型名称，请拉取模型列表或手动填写"
        case .quotaUnsupported(let reason):
            return reason
        case .httpError(let code, let detail):
            return detail.isEmpty ? "接口返回 HTTP \(code)" : "接口返回 HTTP \(code)：\(detail)"
        case .invalidResponse(let detail):
            return "模型接口响应不可解析：\(detail)"
        }
    }
}

/// 纯 Foundation 的 OpenAI 兼容客户端：
/// - 支持 `/models`、带 `tools` 与 `temperature` 的 `/chat/completions`
/// - 解析 `reasoning_content` / `reasoning` / `<think>...</think>` 思考过程与 `usage` Token 消耗
/// - 适配 DeepSeek / OpenRouter / 硅基流动 / 兼容计费接口的服务端余额查询
/// - API Key 仅放请求头，绝不写入日志。
enum OpenAIClient {
    /// AI 请求绕过系统代理开关（默认开）：梦屿连接时会把系统代理指向自家改包/内核端口，
    /// AI 接口请求若再走系统代理会多绕一跳且受 MITM 熔断影响；绕过后仍经 TUN 按分流规则出站，
    /// 不擅自改用户分流规则。关掉则恢复跟随系统代理。
    static var bypassSystemProxy: Bool {
        get { UserDefaults.standard.object(forKey: "mengyu.ai.bypassSystemProxy") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "mengyu.ai.bypassSystemProxy") }
    }

    private static func makeSession(bypassProxy: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if bypassProxy {
            config.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: config)
    }

    private static let bypassSession = makeSession(bypassProxy: true)
    private static let systemSession = makeSession(bypassProxy: false)
    private static var session: URLSession { bypassSystemProxy ? bypassSession : systemSession }

    /// 规范化 Base URL：去掉尾部 `/`；若用户只填了域名（无路径），自动补 `/v1`。
    static func normalizedBaseURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        if comps.path.isEmpty {
            comps.path = "/v1"
        }
        return comps.url
    }

    static func endpointURL(baseURL: String, suffix: String) -> URL? {
        guard let base = normalizedBaseURL(baseURL) else { return nil }
        let cleanSuffix = suffix.hasPrefix("/") ? String(suffix.dropFirst()) : suffix
        return base.appendingPathComponent(cleanSuffix)
    }

    static func originURL(baseURL: String) -> URL? {
        guard let url = normalizedBaseURL(baseURL),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }

    static func fetchModels(baseURL: String, apiKey: String) async throws -> [String] {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        guard let url = endpointURL(baseURL: baseURL, suffix: "models") else {
            throw OpenAIClientError.invalidBaseURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw OpenAIClientError.httpError(http.statusCode, extractAPIError(data))
        }
        return try decodeModelList(data)
    }

    /// 已知纯文本模型（发图片只会报错）：DeepSeek 全系（vl 除外）等。
    static func isLikelyTextOnlyModel(_ model: String) -> Bool {
        let name = model.lowercased()
        if name.contains("vl") || name.contains("vision")
            || name.contains("gpt-4o") || name.contains("gpt-5")
            || name.contains("claude") || name.contains("gemini") {
            return false
        }
        return name.contains("deepseek") || name.contains("qwen3-coder")
            || name.contains("glm-4") && !name.contains("v")
    }

    static func chatCompletion(
        baseURL: String,
        apiKey: String,
        model: String,
        messages: [OpenAIChatMessage],
        tools: [[String: Any]],
        temperature: Double = 0.3
    ) async throws -> OpenAICompletionReply {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw OpenAIClientError.missingModel
        }
        guard let url = endpointURL(baseURL: baseURL, suffix: "chat/completions") else {
            throw OpenAIClientError.invalidBaseURL
        }

        // 纯文本模型收到图片会整轮报错或断连：剥掉图片，换成文字说明让模型如实回应。
        var effectiveMessages = messages
        if isLikelyTextOnlyModel(cleanModel),
           effectiveMessages.contains(where: { !$0.imageDataURLs.isEmpty }) {
            effectiveMessages = effectiveMessages.map { message in
                var copy = message
                if !copy.imageDataURLs.isEmpty {
                    copy.imageDataURLs = []
                    copy.content = (copy.content ?? "") + "\n（用户附带了图片/视频帧，但当前模型不支持视觉，图片未发送；请如实说明看不到图片，并基于工具数据继续。）"
                }
                return copy
            }
        }
        // VPN 断开重连会杀掉在途请求（network connection was lost）/上下文过大响应慢超时：
        // 自动重试本步（最多 2 次），上下文不截断（用户明确不要限额），靠流式+连接复用降断线，
        // 不把断线当一轮结束。
        var lastError: Error?
        var includeStreamOptions = true
        for attempt in 0..<3 {
            let attemptMessages = effectiveMessages
            let bodyData = try buildChatRequestBody(
                model: cleanModel, messages: attemptMessages, tools: tools,
                temperature: temperature, stream: true, includeStreamOptions: includeStreamOptions)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = attempt == 0 ? 180 : 120
            req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            let started = Date()
            do {
                // 流式输出：首字节与增量持续到达，长思考不再整段无字节等到超时被掐。
                let (bytes, response) = try await session.bytes(for: req)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    var data = Data()
                    for try await byte in bytes { data.append(byte); if data.count > 65536 { break } }
                    let detail = extractAPIError(data)
                    if http.statusCode == 400 && includeStreamOptions && attempt < 2
                        && (detail.lowercased().contains("stream_options") || detail.lowercased().contains("unknown") || detail.lowercased().contains("unsupported")) {
                        includeStreamOptions = false
                        AppLog.log("[AI请求] host=\(url.host ?? "?") 不支持 stream_options，降级重试")
                        continue
                    }
                    throw OpenAIClientError.httpError(http.statusCode, detail)
                }
                let contentType = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if contentType.contains("application/json") && !contentType.contains("text/event-stream") {
                    var data = Data()
                    for try await byte in bytes { data.append(byte) }
                    let reply = try decodeChatReply(data)
                    AppLog.log("[AI请求] host=\(url.host ?? "?") attempt=\(attempt) body=\(bodyData.count)B "
                        + "耗时=\(Int(Date().timeIntervalSince(started)))s 流式=否(JSON兜底) 绕系统代理=\(bypassSystemProxy)")
                    return reply
                }
                var acc = StreamAccumulator()
                var rawLines: [String] = []
                for try await line in bytes.lines {
                    if rawLines.count < 64 { rawLines.append(line) }
                    acc.feed(line)
                }
                let reply = acc.reply()
                AppLog.log("[AI请求] host=\(url.host ?? "?") attempt=\(attempt) body=\(bodyData.count)B "
                    + "耗时=\(Int(Date().timeIntervalSince(started)))s 流式=是 绕系统代理=\(bypassSystemProxy)")
                if reply.content.isEmpty && reply.toolCalls.isEmpty && reply.reasoning.isEmpty {
                    let joined = rawLines.joined(separator: "\n")
                    if let fallbackData = joined.data(using: .utf8),
                       let decoded = try? decodeChatReply(fallbackData) {
                        return decoded
                    }
                    throw OpenAIClientError.invalidResponse("流式响应为空")
                }
                return reply
            } catch let error as URLError
            where [.networkConnectionLost, .cannotConnectToHost,
                   .notConnectedToInternet, .timedOut].contains(error.code) {
                lastError = error
                AppLog.log("[AI请求] 失败 host=\(url.host ?? "?") attempt=\(attempt) body=\(bodyData.count)B "
                    + "耗时=\(Int(Date().timeIntervalSince(started)))s 错误码=\(error.code.rawValue) \(error.localizedDescription)")
                if attempt < 2 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt + 1) * 1_500_000_000)
                }
            }
        }
        throw lastError ?? OpenAIClientError.invalidBaseURL
    }

    /// 按服务商真实接口查询服务端余额（支持 DeepSeek / OpenRouter / 硅基流动 / 常见中转计费接口，不支持时如实说明）。
    static func fetchServerQuota(baseURL: String, apiKey: String) async throws -> OpenAIQuotaInfo {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        guard let base = normalizedBaseURL(baseURL), let origin = originURL(baseURL: baseURL) else {
            throw OpenAIClientError.invalidBaseURL
        }
        let host = (base.host ?? "").lowercased()

        // 1. DeepSeek 官方余额接口：GET https://api.deepseek.com/user/balance
        if host.contains("deepseek.com") {
            let url = origin.appendingPathComponent("user/balance")
            let data = try await getJSON(url: url, apiKey: cleanKey)
            return try decodeDeepSeekBalance(data)
        }

        // 2. OpenRouter 官方额度接口：GET https://openrouter.ai/api/v1/credits（回退 /key）
        if host.contains("openrouter.ai") {
            if let creditsURL = endpointURL(baseURL: baseURL, suffix: "credits"),
               let data = try? await getJSON(url: creditsURL, apiKey: cleanKey),
               let parsed = try? decodeOpenRouterCredits(data) {
                return parsed
            }
            if let keyURL = endpointURL(baseURL: baseURL, suffix: "key") {
                let data = try await getJSON(url: keyURL, apiKey: cleanKey)
                return try decodeOpenRouterCredits(data)
            }
        }

        // 3. 硅基流动 SiliconFlow：GET https://api.siliconflow.cn/v1/user/info
        if host.contains("siliconflow.") {
            if let infoURL = endpointURL(baseURL: baseURL, suffix: "user/info") {
                let data = try await getJSON(url: infoURL, apiKey: cleanKey)
                return try decodeSiliconFlowUserInfo(data)
            }
        }

        // 4. 通用 OpenAI / One-API / New-API 兼容中转接口探测：
        //    依次尝试 /dashboard/billing/credit_grants 与 /dashboard/billing/subscription
        let candidates: [(URL, (Data) throws -> OpenAIQuotaInfo)] = [
            (base.appendingPathComponent("dashboard/billing/credit_grants"), decodeBillingCreditGrants),
            (base.appendingPathComponent("dashboard/billing/subscription"), decodeBillingSubscription),
            (origin.appendingPathComponent("user/balance"), decodeDeepSeekBalance),
        ]
        for (url, decoder) in candidates {
            if let data = try? await getJSON(url: url, apiKey: cleanKey),
               let info = try? decoder(data) {
                return info
            }
        }

        throw OpenAIClientError.quotaUnsupported(
            "该接口（\(host)）未提供公开余额查询接口（OpenAI 官方已停用密钥查询余额），本地仍会继续精确累计 Token 用量。"
        )
    }

    private static func getJSON(url: URL, apiKey: String) async throws -> Data {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw OpenAIClientError.httpError(http.statusCode, extractAPIError(data))
        }
        return data
    }

    // MARK: - 纯函数编解码（供 selftest 直接覆盖）

    static func buildChatRequestBody(
        model: String,
        messages: [OpenAIChatMessage],
        tools: [[String: Any]],
        temperature: Double = 0.3,
        stream: Bool = false,
        includeStreamOptions: Bool = true
    ) throws -> Data {
        var payload: [String: Any] = [
            "model": model,
            "messages": messages.map { $0.toJSONObject() },
            "temperature": max(0.0, min(2.0, temperature)),
        ]
        if stream {
            payload["stream"] = true
            if includeStreamOptions {
                payload["stream_options"] = ["include_usage": true]
            }
        }
        if !tools.isEmpty {
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    static func decodeModelList(_ data: Data) throws -> [String] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("models 非 JSON 对象")
        }
        let rawList: [[String: Any]]
        if let list = root["data"] as? [[String: Any]] {
            rawList = list
        } else if let list = root["models"] as? [[String: Any]] {
            rawList = list
        } else {
            throw OpenAIClientError.invalidResponse("响应中缺少 data 数组")
        }
        var seen: Set<String> = []
        var ids: [String] = []
        for item in rawList {
            if let id = item["id"] as? String, !id.isEmpty, seen.insert(id).inserted {
                ids.append(id)
            }
        }
        return ids.sorted()
    }

    /// SSE 流式增量累积（纯逻辑可自测）：content/reasoning_content/tool_calls 按 index 拼。
    struct StreamAccumulator {
        var content = ""
        var reasoning = ""
        var finishReason = ""
        var usage: OpenAITokenUsage?
        private var calls: [Int: (id: String, name: String, args: String)] = [:]

        mutating func feed(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { return }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]", let data = payload.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let u = decodeUsage(root["usage"] as? [String: Any]) { usage = u }
            guard let choices = root["choices"] as? [[String: Any]], let first = choices.first else { return }
            if let fr = first["finish_reason"] as? String, !fr.isEmpty { finishReason = fr }
            guard let delta = first["delta"] as? [String: Any] else { return }
            if let c = delta["content"] as? String { content += c }
            if let r = delta["reasoning_content"] as? String, !r.isEmpty {
                reasoning += r
            } else if let r = delta["reasoning"] as? String, !r.isEmpty {
                reasoning += r
            }
            if let rawCalls = delta["tool_calls"] as? [[String: Any]] {
                for item in rawCalls {
                    let idx = (item["index"] as? NSNumber)?.intValue ?? calls.count
                    var entry = calls[idx] ?? (id: "call_\(idx)", name: "", args: "")
                    if let id = item["id"] as? String, !id.isEmpty { entry.id = id }
                    if let fn = item["function"] as? [String: Any] {
                        if let n = fn["name"] as? String { entry.name += n }
                        if let a = fn["arguments"] as? String { entry.args += a }
                    }
                    calls[idx] = entry
                }
            }
        }

        func reply() -> OpenAICompletionReply {
            let (cleaned, inlineThink) = extractThinkTag(from: content)
            var r = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inlineThink.isEmpty { r = r.isEmpty ? inlineThink : r + "\n\n" + inlineThink }
            let toolCalls = calls.sorted { $0.key < $1.key }
                .filter { !$0.value.name.isEmpty }
                .map { OpenAIToolCall(id: $0.value.id, name: $0.value.name,
                                      argumentsJSON: $0.value.args.isEmpty ? "{}" : $0.value.args) }
            return OpenAICompletionReply(content: cleaned, reasoning: r, toolCalls: toolCalls,
                                         finishReason: finishReason, usage: usage)
        }
    }

    static func decodeChatReply(_ data: Data) throws -> OpenAICompletionReply {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("缺少 choices[0].message")
        }
        let finishReason = first["finish_reason"] as? String ?? ""
        var content: String
        if let text = message["content"] as? String {
            content = text
        } else if let parts = message["content"] as? [[String: Any]] {
            content = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        } else {
            content = ""
        }

        // 解析思考过程：优先字段 reasoning_content / reasoning，其次提取正文里的 <think>...</think>
        var reasoning = ""
        if let r = message["reasoning_content"] as? String, !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reasoning = r.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let r = message["reasoning"] as? String, !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reasoning = r.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let (cleanedContent, inlineThink) = extractThinkTag(from: content)
        content = cleanedContent
        if !inlineThink.isEmpty {
            reasoning = reasoning.isEmpty ? inlineThink : (reasoning + "\n\n" + inlineThink)
        }

        var toolCalls: [OpenAIToolCall] = []
        if let rawCalls = message["tool_calls"] as? [[String: Any]] {
            for (idx, item) in rawCalls.enumerated() {
                let id = (item["id"] as? String) ?? "call_\(idx)"
                if let fn = item["function"] as? [String: Any],
                   let name = fn["name"] as? String, !name.isEmpty {
                    let args: String
                    if let s = fn["arguments"] as? String {
                        args = s
                    } else if let dict = fn["arguments"] as? [String: Any],
                              let d = try? JSONSerialization.data(withJSONObject: dict),
                              let s = String(data: d, encoding: .utf8) {
                        args = s
                    } else {
                        args = "{}"
                    }
                    toolCalls.append(OpenAIToolCall(id: id, name: name, argumentsJSON: args))
                }
            }
        }

        let usage = decodeUsage(root["usage"] as? [String: Any])
        return OpenAICompletionReply(
            content: content,
            reasoning: reasoning,
            toolCalls: toolCalls,
            finishReason: finishReason,
            usage: usage
        )
    }

    static func decodeUsage(_ obj: [String: Any]?) -> OpenAITokenUsage? {
        guard let obj else { return nil }
        let prompt = intValue(obj["prompt_tokens"])
        let completion = intValue(obj["completion_tokens"])
        var total = intValue(obj["total_tokens"])
        if total == 0 && (prompt > 0 || completion > 0) {
            total = prompt + completion
        }
        guard total > 0 || prompt > 0 || completion > 0 else { return nil }
        var reasoningTokens: Int?
        if let details = obj["completion_tokens_details"] as? [String: Any],
           let r = details["reasoning_tokens"] {
            let rv = intValue(r)
            if rv > 0 { reasoningTokens = rv }
        }
        return OpenAITokenUsage(
            promptTokens: prompt,
            completionTokens: completion,
            totalTokens: total,
            reasoningTokens: reasoningTokens
        )
    }

    static func extractThinkTag(from raw: String) -> (content: String, thinking: String) {
        guard raw.contains("<think>") else { return (raw, "") }
        guard let regex = try? NSRegularExpression(
            pattern: #"<think>([\s\S]*?)</think>"#, options: [.caseInsensitive]) else {
            return (raw, "")
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (raw, "") }
        var thoughts: [String] = []
        let mutable = NSMutableString(string: raw)
        for m in matches.reversed() {
            if m.numberOfRanges > 1 {
                let inner = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { thoughts.insert(inner, at: 0) }
            }
            mutable.replaceCharacters(in: m.range, with: "")
        }
        let clean = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return (clean, thoughts.joined(separator: "\n\n"))
    }

    // MARK: - 服务端额度解码器

    static func decodeDeepSeekBalance(_ data: Data) throws -> OpenAIQuotaInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let infos = root["balance_infos"] as? [[String: Any]],
              !infos.isEmpty else {
            throw OpenAIClientError.invalidResponse("DeepSeek 余额响应缺少 balance_infos")
        }
        // balance_infos 含多币种条目（如 CNY 有余额、USD 为 0.00）：
        // 优先取非零余额条目（同为非零优先 CNY），避免取到 0.00 USD 误报低余额。
        let entries = infos.map { info in
            (info: info,
             currency: info["currency"] as? String ?? "CNY",
             total: doubleValue(info["total_balance"]) ?? 0)
        }
        let nonzero = entries.filter { $0.total > 0 }
        let chosen = nonzero.max { a, b in
            if a.total != b.total { return a.total < b.total }
            return a.currency != "CNY" && b.currency == "CNY"
        } ?? entries.first { $0.currency == "CNY" } ?? entries[0]
        let first = chosen.info
        let currency = chosen.currency
        let total = doubleValue(first["total_balance"])
        let granted = doubleValue(first["granted_balance"])
        let topped = doubleValue(first["topped_up_balance"])
        var parts: [String] = []
        if let total { parts.append(String(format: "总余额 %.2f %@", total, currency)) }
        if let topped, topped > 0 { parts.append(String(format: "充值 %.2f", topped)) }
        if let granted, granted > 0 { parts.append(String(format: "赠送 %.2f", granted)) }
        for entry in nonzero where entry.currency != currency {
            parts.append(String(format: "另有 %.2f %@", entry.total, entry.currency))
        }
        return OpenAIQuotaInfo(
            providerLabel: "DeepSeek",
            currency: currency,
            remainingBalance: total,
            totalUsed: nil,
            summaryText: parts.isEmpty ? "已查询" : parts.joined(separator: " · "),
            checkedAt: Date()
        )
    }

    static func decodeOpenRouterCredits(_ data: Data) throws -> OpenAIQuotaInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = root["data"] as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("OpenRouter 响应缺少 data")
        }
        if let total = doubleValue(inner["total_credits"]), let usage = doubleValue(inner["total_usage"]) {
            let remaining = max(0, total - usage)
            return OpenAIQuotaInfo(
                providerLabel: "OpenRouter",
                currency: "USD",
                remainingBalance: remaining,
                totalUsed: usage,
                summaryText: String(format: "剩余 %.2f USD（已用 %.2f / 总额 %.2f）", remaining, usage, total),
                checkedAt: Date()
            )
        }
        if let limitRem = doubleValue(inner["limit_remaining"]) {
            let usage = doubleValue(inner["usage"])
            return OpenAIQuotaInfo(
                providerLabel: "OpenRouter",
                currency: "USD",
                remainingBalance: limitRem,
                totalUsed: usage,
                summaryText: String(format: "Key 剩余 %.2f USD", limitRem),
                checkedAt: Date()
            )
        }
        throw OpenAIClientError.invalidResponse("OpenRouter 响应不含额度字段")
    }

    static func decodeSiliconFlowUserInfo(_ data: Data) throws -> OpenAIQuotaInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inner = root["data"] as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("硅基流动响应缺少 data")
        }
        let total = doubleValue(inner["totalBalance"]) ?? doubleValue(inner["balance"])
        guard let total else {
            throw OpenAIClientError.invalidResponse("硅基流动响应缺少 balance")
        }
        return OpenAIQuotaInfo(
            providerLabel: "硅基流动",
            currency: "CNY",
            remainingBalance: total,
            totalUsed: nil,
            summaryText: String(format: "总余额 %.2f CNY", total),
            checkedAt: Date()
        )
    }

    static func decodeBillingCreditGrants(_ data: Data) throws -> OpenAIQuotaInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let avail = doubleValue(root["total_available"]) else {
            throw OpenAIClientError.invalidResponse("credit_grants 缺少 total_available")
        }
        let used = doubleValue(root["total_used"])
        return OpenAIQuotaInfo(
            providerLabel: "兼容计费接口",
            currency: "USD",
            remainingBalance: avail,
            totalUsed: used,
            summaryText: String(format: "可用额度 %.2f USD", avail)
                + (used.map { String(format: "（已用 %.2f）", $0) } ?? ""),
            checkedAt: Date()
        )
    }

    static func decodeBillingSubscription(_ data: Data) throws -> OpenAIQuotaInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("subscription 非 JSON 对象")
        }
        // hard_limit 是额度上限、不是剩余额度，绝不能当余额显示；
        // 只认真正的 balance/remaining 字段，没有就 remainingBalance=nil 显示未知。
        let hard = doubleValue(root["hard_limit_usd"]) ?? doubleValue(root["system_hard_limit_usd"])
        let remaining = doubleValue(root["remaining_balance"])
            ?? doubleValue(root["remaining"])
            ?? doubleValue(root["available_balance"])
            ?? doubleValue(root["balance"])
        guard hard != nil || remaining != nil else {
            throw OpenAIClientError.invalidResponse("subscription 缺少额度字段")
        }
        let summary: String
        if let remaining, let hard {
            summary = String(format: "剩余 %.2f USD（配额上限 %.2f USD）", remaining, hard)
        } else if let remaining {
            summary = String(format: "剩余 %.2f USD", remaining)
        } else if let hard {
            summary = String(format: "余额未知（配额上限 %.2f USD，非剩余额度）", hard)
        } else {
            summary = "余额未知"
        }
        return OpenAIQuotaInfo(
            providerLabel: "兼容计费接口",
            currency: "USD",
            remainingBalance: remaining,
            totalUsed: nil,
            summaryText: summary,
            checkedAt: Date()
        )
    }

    private static func intValue(_ any: Any?) -> Int {
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String, let v = Int(s) { return v }
        return 0
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String, let v = Double(s) { return v }
        return nil
    }

    private static func extractAPIError(_ data: Data) -> String {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errObj = root["error"] as? [String: Any],
               let msg = errObj["message"] as? String, !msg.isEmpty {
                return SensitiveMasker.maskText(msg)
            }
            if let msg = root["message"] as? String, !msg.isEmpty {
                return SensitiveMasker.maskText(msg)
            }
        }
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SensitiveMasker.maskText(String(raw.prefix(200)))
    }
}
