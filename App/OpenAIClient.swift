import Foundation

/// 常见 OpenAI 兼容服务商预置模板（不含任何密钥）。
struct AIProviderPreset: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let baseURL: String
    let defaultModel: String

    static let all: [AIProviderPreset] = [
        AIProviderPreset(name: "OpenAI", baseURL: "https://api.openai.com/v1", defaultModel: "gpt-4o-mini"),
        AIProviderPreset(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", defaultModel: "deepseek-chat"),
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

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["role": role.rawValue]
        if let content {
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
        return obj
    }
}

struct OpenAICompletionReply: Equatable, Sendable {
    var content: String
    var toolCalls: [OpenAIToolCall]
    var finishReason: String
}

enum OpenAIClientError: LocalizedError {
    case invalidBaseURL
    case missingAPIKey
    case missingModel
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
        case .httpError(let code, let detail):
            return detail.isEmpty ? "接口返回 HTTP \(code)" : "接口返回 HTTP \(code)：\(detail)"
        case .invalidResponse(let detail):
            return "模型接口响应不可解析：\(detail)"
        }
    }
}

/// 纯 Foundation 的 OpenAI 兼容客户端（同时支持拉取 `/models` 与带 `tools` 的 `/chat/completions`）。
/// API Key 仅放在请求头，绝不写入日志。
enum OpenAIClient {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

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

    static func fetchModels(baseURL: String, apiKey: String) async throws -> [String] {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        guard let url = endpointURL(baseURL: baseURL, suffix: "models") else {
            throw OpenAIClientError.invalidBaseURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw OpenAIClientError.httpError(http.statusCode, extractAPIError(data))
        }
        return try decodeModelList(data)
    }

    static func chatCompletion(
        baseURL: String,
        apiKey: String,
        model: String,
        messages: [OpenAIChatMessage],
        tools: [[String: Any]]
    ) async throws -> OpenAICompletionReply {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIClientError.missingAPIKey
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw OpenAIClientError.missingModel
        }
        guard let url = endpointURL(baseURL: baseURL, suffix: "chat/completions") else {
            throw OpenAIClientError.invalidBaseURL
        }

        let bodyData = try buildChatRequestBody(model: cleanModel, messages: messages, tools: tools)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw OpenAIClientError.httpError(http.statusCode, extractAPIError(data))
        }
        return try decodeChatReply(data)
    }

    // MARK: - 纯函数编解码（供 selftest 直接覆盖）

    static func buildChatRequestBody(
        model: String,
        messages: [OpenAIChatMessage],
        tools: [[String: Any]]
    ) throws -> Data {
        var payload: [String: Any] = [
            "model": model,
            "messages": messages.map { $0.toJSONObject() },
            "temperature": 0.2,
        ]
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

    static func decodeChatReply(_ data: Data) throws -> OpenAICompletionReply {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw OpenAIClientError.invalidResponse("缺少 choices[0].message")
        }
        let finishReason = first["finish_reason"] as? String ?? ""
        let content: String
        if let text = message["content"] as? String {
            content = text
        } else if let parts = message["content"] as? [[String: Any]] {
            content = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        } else {
            content = ""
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
        return OpenAICompletionReply(content: content, toolCalls: toolCalls, finishReason: finishReason)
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
