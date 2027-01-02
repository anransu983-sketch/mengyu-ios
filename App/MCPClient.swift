import Foundation

/// 外部 MCP 服务端传输模式（供梦屿内置 AI 助手以 MCP Client 身份连接外部工具服务）。
enum ExternalMCPTransport: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case streamableHTTP
    case sse

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动协商 (HTTP / SSE)"
        case .streamableHTTP: return "Streamable HTTP"
        case .sse: return "兼容 SSE"
        }
    }
}

/// 外部 MCP 服务端暴露的单个工具定义（持久化缓存用于离线展示与内置助手路由）。
struct ExternalMCPToolDescriptor: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(serverID)::\(name)" }
    var serverID: String
    var serverName: String
    var name: String
    var description: String
    var inputSchemaJSON: String

    /// OpenAI / Claude / Gemini 兼容的函数名（仅字母数字下划线连字符，上限 64 字符）。
    var qualifiedToolName: String {
        let s = Self.sanitizeIdentifier(serverID, maxLen: 16)
        let t = Self.sanitizeIdentifier(name, maxLen: 40)
        return "mcp__\(s)__\(t)"
    }

    func openAIDescriptor() -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": [:]]
        if let data = inputSchemaJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            schema = parsed
            if schema["type"] == nil { schema["type"] = "object" }
            if schema["properties"] == nil { schema["properties"] = [:] }
        }
        let desc = "[\(serverName) MCP] \(description.isEmpty ? name : description)"
        return [
            "type": "function",
            "function": [
                "name": qualifiedToolName,
                "description": desc,
                "parameters": schema,
            ],
        ]
    }

    private static func sanitizeIdentifier(_ raw: String, maxLen: Int) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        var out = ""
        for scalar in raw.unicodeScalars {
            out.append(allowed.contains(scalar) ? Character(scalar) : "_")
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let base = trimmed.isEmpty ? "tool" : trimmed
        return String(base.prefix(maxLen))
    }
}

/// 外部 MCP 服务端元数据（鉴权令牌单独存 Keychain，绝不进此结构体）。
struct ExternalMCPServerConfig: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var url: String
    var transport: ExternalMCPTransport
    var enabled: Bool
    var cachedTools: [ExternalMCPToolDescriptor]
    var lastError: String?
    var lastCheckedAt: Date?

    init(
        id: String = "ext_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased(),
        name: String,
        url: String,
        transport: ExternalMCPTransport = .auto,
        enabled: Bool = true,
        cachedTools: [ExternalMCPToolDescriptor] = [],
        lastError: String? = nil,
        lastCheckedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.transport = transport
        self.enabled = enabled
        self.cachedTools = cachedTools
        self.lastError = lastError
        self.lastCheckedAt = lastCheckedAt
    }
}

enum MCPClientError: LocalizedError {
    case invalidURL
    case httpStatus(Int, String)
    case invalidResponse(String)
    case rpcError(Int, String)
    case sseEndpointMissing

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "MCP 服务端 URL 无效（须以 http:// 或 https:// 开头）"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "MCP 服务端返回 HTTP \(code)" : "MCP 服务端返回 HTTP \(code)：\(detail)"
        case .invalidResponse(let msg):
            return "MCP 响应解析失败：\(msg)"
        case .rpcError(let code, let msg):
            return "MCP RPC 错误 (\(code))：\(msg)"
        case .sseEndpointMissing:
            return "SSE 流未返回 endpoint 事件"
        }
    }
}

/// 纯 Foundation 的标准 MCP 客户端（支持 Streamable HTTP 与旧版 HTTP+SSE），
/// 让梦屿内置 AI 助手不仅能调用梦屿本地工具，也能挂载并调用外部 MCP 服务。
enum MCPClient {
    static let clientName = "mengyu-ai-assistant"
    static let clientVersion = MCPServer.serverVersion

    private static func makeSession(for url: URL, timeout: TimeInterval = 20) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 2, 30)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let host = (url.host ?? "").lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasPrefix("100.") {
            config.connectionProxyDictionary = [:]
        }
        return URLSession(configuration: config)
    }

    static func discoverTools(
        urlString: String,
        transport: ExternalMCPTransport = .auto,
        bearerToken: String? = nil,
        serverID: String,
        serverName: String
    ) async throws -> [ExternalMCPToolDescriptor] {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            throw MCPClientError.invalidURL
        }

        let order = resolveTransportOrder(url: url, transport: transport)
        var lastError: Error = MCPClientError.invalidURL
        for mode in order {
            do {
                let rawTools: [[String: Any]]
                switch mode {
                case .streamableHTTP:
                    rawTools = try await discoverViaStreamableHTTP(url: url, token: bearerToken)
                case .sse:
                    rawTools = try await discoverViaLegacySSE(url: url, token: bearerToken)
                case .auto:
                    rawTools = try await discoverViaStreamableHTTP(url: url, token: bearerToken)
                }
                return rawTools.compactMap { item in
                    guard let name = item["name"] as? String, !name.isEmpty else { return nil }
                    let desc = (item["description"] as? String) ?? ""
                    let schemaObj = item["inputSchema"] ?? ["type": "object", "properties": [:]]
                    let schemaData = try? JSONSerialization.data(withJSONObject: schemaObj)
                    let schemaJSON = schemaData.flatMap { String(data: $0, encoding: .utf8) }
                        ?? #"{"type":"object","properties":{}}"#
                    return ExternalMCPToolDescriptor(
                        serverID: serverID,
                        serverName: serverName,
                        name: name,
                        description: desc,
                        inputSchemaJSON: schemaJSON
                    )
                }
            } catch {
                lastError = error
                if !shouldRetryNextTransport(for: error) {
                    throw error
                }
            }
        }
        throw lastError
    }

    static func callTool(
        urlString: String,
        transport: ExternalMCPTransport = .auto,
        bearerToken: String? = nil,
        toolName: String,
        arguments: [String: Any]
    ) async throws -> (text: String, isError: Bool) {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            throw MCPClientError.invalidURL
        }

        let order = resolveTransportOrder(url: url, transport: transport)
        var lastError: Error = MCPClientError.invalidURL
        for mode in order {
            do {
                let resultObj: [String: Any]
                switch mode {
                case .streamableHTTP, .auto:
                    resultObj = try await callViaStreamableHTTP(
                        url: url, token: bearerToken, toolName: toolName, arguments: arguments)
                case .sse:
                    resultObj = try await callViaLegacySSE(
                        url: url, token: bearerToken, toolName: toolName, arguments: arguments)
                }
                return extractToolCallResult(resultObj)
            } catch {
                lastError = error
                if !shouldRetryNextTransport(for: error) {
                    throw error
                }
            }
        }
        throw lastError
    }

    static func shouldRetryNextTransport(for error: Error) -> Bool {
        if case MCPClientError.rpcError = error {
            return false
        }
        if case MCPClientError.httpStatus(let code, _) = error, code == 401 || code == 403 {
            return false
        }
        return true
    }

    private static func resolveTransportOrder(
        url: URL,
        transport: ExternalMCPTransport
    ) -> [ExternalMCPTransport] {
        switch transport {
        case .streamableHTTP: return [.streamableHTTP]
        case .sse: return [.sse]
        case .auto:
            if url.path.lowercased().hasSuffix("/sse") {
                return [.sse, .streamableHTTP]
            }
            return [.streamableHTTP, .sse]
        }
    }

    // MARK: - Streamable HTTP 实现

    private static func discoverViaStreamableHTTP(url: URL, token: String?) async throws -> [[String: Any]] {
        let session = makeSession(for: url)
        defer { session.invalidateAndCancel() }
        let sid = try await initStreamableSession(session: session, url: url, token: token)
        defer {
            if let sid {
                Task { await closeStreamableSession(url: url, token: token, sessionID: sid) }
            }
        }
        let resp = try await postStreamableRPC(
            session: session,
            url: url,
            token: token,
            sessionID: sid,
            payload: ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]
        )
        guard let result = resp["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            throw MCPClientError.invalidResponse("tools/list 缺少 tools 数组")
        }
        return tools
    }

    private static func callViaStreamableHTTP(
        url: URL,
        token: String?,
        toolName: String,
        arguments: [String: Any]
    ) async throws -> [String: Any] {
        let session = makeSession(for: url, timeout: 30)
        defer { session.invalidateAndCancel() }
        let sid = try await initStreamableSession(session: session, url: url, token: token)
        defer {
            if let sid {
                Task { await closeStreamableSession(url: url, token: token, sessionID: sid) }
            }
        }
        let resp = try await postStreamableRPC(
            session: session,
            url: url,
            token: token,
            sessionID: sid,
            payload: [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": ["name": toolName, "arguments": arguments],
            ]
        )
        guard let result = resp["result"] as? [String: Any] else {
            throw MCPClientError.invalidResponse("tools/call 缺少 result")
        }
        return result
    }

    private static func initStreamableSession(
        session: URLSession,
        url: URL,
        token: String?
    ) async throws -> String? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": MCPServer.protocolVersion,
                "capabilities": [:],
                "clientInfo": ["name": clientName, "version": clientVersion],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        let sid = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id")
        _ = try decodeRPCResponse(data: data, response: resp, expectedID: 1)

        // 发送 notifications/initialized（容忍 200/202/204）
        var noteReq = URLRequest(url: url)
        noteReq.httpMethod = "POST"
        noteReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        noteReq.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            noteReq.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        if let sid, !sid.isEmpty {
            noteReq.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
        }
        noteReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ])
        _ = try? await session.data(for: noteReq)
        return sid
    }

    private static func postStreamableRPC(
        session: URLSession,
        url: URL,
        token: String?,
        sessionID: String?,
        payload: [String: Any]
    ) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        if let sessionID, !sessionID.isEmpty {
            req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await session.data(for: req)
        let expectedID = (payload["id"] as? NSNumber)?.intValue
        return try decodeRPCResponse(data: data, response: resp, expectedID: expectedID)
    }

    private static func closeStreamableSession(url: URL, token: String?, sessionID: String) async {
        let session = makeSession(for: url, timeout: 4)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            req.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await session.data(for: req)
    }

    // MARK: - Legacy HTTP+SSE (2024-11-05) 实现

    private static func discoverViaLegacySSE(url: URL, token: String?) async throws -> [[String: Any]] {
        let result = try await runLegacySSERoundTrip(
            sseURL: url,
            token: token,
            method: "tools/list",
            params: [:]
        )
        guard let tools = result["tools"] as? [[String: Any]] else {
            throw MCPClientError.invalidResponse("SSE tools/list 缺少 tools 数组")
        }
        return tools
    }

    private static func callViaLegacySSE(
        url: URL,
        token: String?,
        toolName: String,
        arguments: [String: Any]
    ) async throws -> [String: Any] {
        try await runLegacySSERoundTrip(
            sseURL: url,
            token: token,
            method: "tools/call",
            params: ["name": toolName, "arguments": arguments]
        )
    }

    private static func runLegacySSERoundTrip(
        sseURL: URL,
        token: String?,
        method: String,
        params: [String: Any]
    ) async throws -> [String: Any] {
        let session = makeSession(for: sseURL, timeout: 25)
        defer { session.invalidateAndCancel() }

        var sseReq = URLRequest(url: sseURL)
        sseReq.httpMethod = "GET"
        sseReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sseReq.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }

        let (bytes, response) = try await session.bytes(for: sseReq)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MCPClientError.httpStatus(http.statusCode, "SSE 连接失败")
        }

        var byteIterator = bytes.makeAsyncIterator()

        // URLSession.AsyncBytes.lines 会跳过空行导致无法识别 SSE 事件分隔符（\n\n），
        // 改为逐字节切分换行符以确保空行立即触发事件投递。
        func nextLine() async throws -> String? {
            var lineBytes: [UInt8] = []
            while let byte = try await byteIterator.next() {
                if byte == 0x0A { // '\n'
                    if lineBytes.last == 0x0D { _ = lineBytes.popLast() }
                    return String(decoding: lineBytes, as: UTF8.self)
                }
                lineBytes.append(byte)
            }
            if !lineBytes.isEmpty {
                if lineBytes.last == 0x0D { _ = lineBytes.popLast() }
                return String(decoding: lineBytes, as: UTF8.self)
            }
            return nil
        }

        func nextEvent() async throws -> (event: String, data: String)? {
            var currentEvent = "message"
            var dataLines: [String] = []
            while let line = try await nextLine() {
                if line.isEmpty {
                    if !dataLines.isEmpty {
                        return (currentEvent, dataLines.joined(separator: "\n"))
                    }
                    currentEvent = "message"
                    continue
                }
                if line.hasPrefix(":") { continue }
                if line.hasPrefix("event:") {
                    currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            }
            if !dataLines.isEmpty {
                return (currentEvent, dataLines.joined(separator: "\n"))
            }
            return nil
        }

        var postURL: URL?
        for _ in 0..<8 {
            guard let ev = try await nextEvent() else { break }
            if ev.event == "endpoint", let resolved = URL(string: ev.data, relativeTo: sseURL)?.absoluteURL {
                postURL = resolved
                break
            }
        }
        guard let messageURL = postURL else {
            throw MCPClientError.sseEndpointMissing
        }

        func sendPost(_ payload: [String: Any]) async throws {
            var req = URLRequest(url: messageURL)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                req.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (_, r) = try await session.data(for: req)
            if let http = r as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw MCPClientError.httpStatus(http.statusCode, "SSE POST 失败")
            }
        }

        func waitResponse(forID targetID: Int) async throws -> [String: Any] {
            for _ in 0..<32 {
                guard let ev = try await nextEvent() else { break }
                guard ev.event == "message" || ev.event.isEmpty,
                      let data = ev.data.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                let idMatch = (obj["id"] as? NSNumber)?.intValue == targetID
                if idMatch {
                    if let err = obj["error"] as? [String: Any] {
                        let code = (err["code"] as? NSNumber)?.intValue ?? -1
                        let msg = (err["message"] as? String) ?? "unknown error"
                        throw MCPClientError.rpcError(code, msg)
                    }
                    guard let result = obj["result"] as? [String: Any] else {
                        throw MCPClientError.invalidResponse("SSE 响应缺少 result")
                    }
                    return result
                }
            }
            throw MCPClientError.invalidResponse("等待 SSE 响应超时")
        }

        try await sendPost([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": clientName, "version": clientVersion],
            ],
        ])
        _ = try await waitResponse(forID: 1)

        try? await sendPost(["jsonrpc": "2.0", "method": "notifications/initialized"])

        try await sendPost([
            "jsonrpc": "2.0",
            "id": 2,
            "method": method,
            "params": params,
        ])
        return try await waitResponse(forID: 2)
    }

    // MARK: - 响应解码辅助

    static func decodeRPCResponse(data: Data, response: URLResponse, expectedID: Int? = nil) throws -> [String: Any] {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let preview = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw MCPClientError.httpStatus(http.statusCode, preview)
        }
        let parsed: [String: Any]?
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parsed = obj
        } else {
            parsed = parseSSEFirstJSONMessage(from: data, expectedID: expectedID)
        }
        guard let obj = parsed else {
            throw MCPClientError.invalidResponse("返回体既非 JSON 也非 SSE message")
        }
        if let err = obj["error"] as? [String: Any] {
            let code = (err["code"] as? NSNumber)?.intValue ?? -1
            let msg = (err["message"] as? String) ?? "unknown error"
            throw MCPClientError.rpcError(code, msg)
        }
        return obj
    }

    static func parseSSEFirstJSONMessage(from data: Data, expectedID: Int? = nil) -> [String: Any]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var candidates: [[String: Any]] = []
        var dataLines: [String] = []
        func flushEvent() {
            guard !dataLines.isEmpty else { return }
            let joined = dataLines.joined(separator: "\n")
            dataLines.removeAll()
            if let d = joined.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                candidates.append(obj)
            }
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty {
                flushEvent()
                continue
            }
            if line.hasPrefix("data:") {
                dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
            }
        }
        flushEvent()

        if let expectedID,
           let matched = candidates.first(where: { ($0["id"] as? NSNumber)?.intValue == expectedID }) {
            return matched
        }
        if let responseObj = candidates.first(where: { $0["result"] != nil || $0["error"] != nil }) {
            return responseObj
        }
        return candidates.first
    }

    static func extractToolCallResult(_ resultObj: [String: Any]) -> (text: String, isError: Bool) {
        let isError = (resultObj["isError"] as? Bool) ?? false
        if let contents = resultObj["content"] as? [[String: Any]] {
            let texts = contents.compactMap { item -> String? in
                if let t = item["text"] as? String { return t }
                if let uri = item["uri"] as? String { return uri }
                return nil
            }
            if !texts.isEmpty {
                return (texts.joined(separator: "\n"), isError)
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: resultObj),
           let raw = String(data: data, encoding: .utf8) {
            return (raw, isError)
        }
        return ("{}", isError)
    }
}
