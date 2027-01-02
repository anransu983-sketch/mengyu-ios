import Darwin
import Foundation

enum MCPBindScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case loopbackOnly
    case lanAndTailscale

    var id: String { rawValue }

    var title: String {
        switch self {
        case .loopbackOnly: return "仅本机 (127.0.0.1)"
        case .lanAndTailscale: return "Tailscale / 局域网 (0.0.0.0)"
        }
    }

    var bindAddress: String {
        switch self {
        case .loopbackOnly: return "127.0.0.1"
        case .lanAndTailscale: return "0.0.0.0"
        }
    }
}

/// 主流 MCP 客户端预设：为反重力、GPT/Codex/ChatGPT、Claude、Muse、内置 AI 助手生成精确配置。
enum MCPClientPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case antigravity
    case gpt
    case claude
    case muse
    case builtinAI

    var id: String { rawValue }

    var title: String {
        switch self {
        case .antigravity: return "反重力 (Antigravity)"
        case .gpt: return "GPT / Codex / ChatGPT"
        case .claude: return "Claude (Code / Desktop)"
        case .muse: return "Muse"
        case .builtinAI: return "内置 AI 助手"
        }
    }

    var shortTitle: String {
        switch self {
        case .antigravity: return "反重力"
        case .gpt: return "GPT"
        case .claude: return "Claude"
        case .muse: return "Muse"
        case .builtinAI: return "内置助手"
        }
    }

    var configPathHint: String {
        switch self {
        case .antigravity:
            return "~/.gemini/config/mcp_config.json（支持 Streamable HTTP serverUrl + headers，亦支持 SSE /sse）"
        case .gpt:
            return "Codex CLI: ~/.codex/config.toml；ChatGPT 开发者连接器直接填下方 Streamable HTTP 或 SSE URL"
        case .claude:
            return "Claude Code: .mcp.json 或 claude mcp add；Claude Desktop: 远程连接器或 mcp-remote"
        case .muse:
            return "Muse Code / Muse AI: MCP 配置文件（支持 Streamable HTTP /mcp 与兼容 SSE /sse）"
        case .builtinAI:
            return "梦屿内置 AI 助手直连本地工具注册表，并可在本页下方挂载外部 MCP 服务（Streamable HTTP / SSE）"
        }
    }

    func renderSnippet(endpointURL: String, sseURL: String, token: String, includeSecret: Bool) -> String {
        let bearer = includeSecret ? token : "<替换为梦屿MCP令牌>"
        switch self {
        case .antigravity:
            return """
            {
              "mcpServers": {
                "mengyu": {
                  "serverUrl": "\(endpointURL)",
                  "headers": {
                    "Authorization": "Bearer \(bearer)"
                  }
                }
              }
            }
            """
        case .gpt:
            return """
            # OpenAI Codex CLI (~/.codex/config.toml)
            [mcp_servers.mengyu]
            enabled = true
            url = "\(endpointURL)"

            [mcp_servers.mengyu.http_headers]
            Authorization = "Bearer \(bearer)"

            # ChatGPT 自定义 MCP 连接器（若界面不支持自定义 Header，可使用查询令牌）：
            # Streamable HTTP: \(endpointURL)?token=\(bearer)
            # 兼容 SSE 端点: \(sseURL)?token=\(bearer)
            """
        case .claude:
            return """
            {
              "mcpServers": {
                "mengyu": {
                  "type": "http",
                  "url": "\(endpointURL)",
                  "headers": {
                    "Authorization": "Bearer \(bearer)"
                  }
                }
              }
            }
            """
        case .muse:
            return """
            {
              "mcpServers": {
                "mengyu": {
                  "type": "http",
                  "url": "\(endpointURL)",
                  "sseUrl": "\(sseURL)",
                  "headers": {
                    "Authorization": "Bearer \(bearer)"
                  }
                }
              }
            }
            """
        case .builtinAI:
            return """
            {
              "mode": "embedded-and-mcp-client",
              "localEndpoint": "\(endpointURL)",
              "sseEndpoint": "\(sseURL)",
              "note": "梦屿内置 AI 助手默认已启用全部只读与受控写工具；也可在 MCP 页添加外部 MCP 服务端供内置助手直接调用。"
            }
            """
        }
    }

    func cliCommandHint(endpointURL: String, token: String, includeSecret: Bool) -> String? {
        let bearer = includeSecret ? token : "<替换为梦屿MCP令牌>"
        switch self {
        case .antigravity:
            return "agy mcp add --type http mengyu \(endpointURL)"
        case .claude:
            return "claude mcp add --transport http mengyu \(endpointURL) --header \"Authorization: Bearer \(bearer)\""
        case .gpt:
            return "codex mcp add mengyu --url \(endpointURL)"
        case .muse, .builtinAI:
            return nil
        }
    }
}

/// MCP 鉴权判定（纯逻辑可测）。
/// 「Tailnet 免令牌」默认关；开启后仅 tailnet 地址段（100.64.0.0/10）可不带 Bearer，
/// 靠 tailnet 私有网络与 ACL 兜底；局域网其他地址与本机行为不变，仍须令牌。
/// 兼容多种客户端凭据传递方式：Authorization: Bearer（大小写不敏感）、X-API-Key、X-MCP-Token、
/// 以及无法设置自定义请求头的客户端使用的 ?token= / ?api_key= 查询参数。
enum MCPAuthPolicy {
    static func isLoopback(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip.hasPrefix("127.")
    }

    static func isTailnet(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    static func extractBearerToken(from authorization: String?) -> String? {
        guard let authorization else { return nil }
        let trimmed = authorization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 7 else { return nil }
        let prefix = trimmed.prefix(7).lowercased()
        guard prefix == "bearer " else { return nil }
        let token = trimmed.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : String(token)
    }

    static func extractToken(headers: [String: String], queryParams: [String: String]) -> String? {
        if let bearer = extractBearerToken(from: headers["authorization"]) {
            return bearer
        }
        if let apiKey = headers["x-api-key"]?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            return apiKey
        }
        if let mcpToken = headers["x-mcp-token"]?.trimmingCharacters(in: .whitespacesAndNewlines), !mcpToken.isEmpty {
            return mcpToken
        }
        if let qToken = (queryParams["token"] ?? queryParams["api_key"] ?? queryParams["access_token"])?
            .trimmingCharacters(in: .whitespacesAndNewlines), !qToken.isEmpty {
            return qToken
        }
        return nil
    }

    static func isAuthorized(
        peerIP: String, authorization: String?, expectedToken: String,
        tailnetTokenlessEnabled: Bool, bindScope: MCPBindScope
    ) -> Bool {
        if tailnetTokenlessEnabled, bindScope == .lanAndTailscale,
           isTailnet(peerIP), !isLoopback(peerIP) {
            return true
        }
        guard !expectedToken.isEmpty else { return false }
        guard let token = extractBearerToken(from: authorization) else { return false }
        return constantTimeEquals(token, expectedToken)
    }

    static func isAuthorizedRequest(
        peerIP: String,
        headers: [String: String],
        queryParams: [String: String],
        expectedToken: String,
        tailnetTokenlessEnabled: Bool,
        bindScope: MCPBindScope,
        localIsTailscaleUtun: Bool = true
    ) -> Bool {
        if tailnetTokenlessEnabled, bindScope == .lanAndTailscale,
           localIsTailscaleUtun, isTailnet(peerIP), !isLoopback(peerIP) {
            return true
        }
        guard !expectedToken.isEmpty else { return false }
        guard let provided = extractToken(headers: headers, queryParams: queryParams) else {
            return false
        }
        return constantTimeEquals(provided, expectedToken)
    }
}

struct MCPDetectedAddress: Identifiable, Equatable, Sendable {
    var id: String { "\(interface)-\(ip)" }
    var interface: String
    var ip: String
    var label: String
    var isTailscale: Bool
}

/// 梦屿主 App 内的双协议标准 MCP 服务端（JSON-RPC 2.0）：
/// - 同时兼容 Streamable HTTP（POST/GET/DELETE `/mcp` 与 `/`）及旧版 HTTP+SSE（GET `/sse` + POST `/messages`）
/// - 兼容反重力 (Antigravity)、GPT / Codex / ChatGPT、Claude (Code / Desktop)、Muse 与内置 AI 助手
/// - 支持协议版本协商（2025-11-25 / 2025-06-18 / 2025-03-26 / 2024-11-05）、`Mcp-Session-Id` 会话、
///   `Transfer-Encoding: chunked`、`Expect: 100-continue`、JSON-RPC 批处理、全响应 CORS、
///   以及 `tools/*`、`resources/*`、`prompts/*`、`ping`、`logging/setLevel`、`completion/complete`
/// - 跑在主 App 进程内，完全不占 PacketTunnel 扩展内存
/// - 强制校验 Keychain 中的令牌（常数时间比较，拒绝空令牌；Tailnet 免令牌按 MCPAuthPolicy 显式开启）
final class MCPServer: @unchecked Sendable {
    static let protocolVersion = "2025-03-26"
    static let supportedProtocolVersions: [String] = [
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]
    static let serverName = "mengyu-ios"
    static let serverVersion = "0.8.1"
    static let maxRequestBodyBytes = 4 * 1024 * 1024

    private struct SessionState {
        var id: String
        var protocolVersion: String
        var createdAt: Date
        var lastSeenAt: Date
    }

    private final class SSEConnection: @unchecked Sendable {
        let id: String
        let fd: Int32
        private let writeLock = NSLock()
        private var closed = false
        private var fdClosed = false

        init(id: String, fd: Int32) {
            self.id = id
            self.fd = fd
        }

        @discardableResult
        func sendRaw(_ data: Data) -> Bool {
            writeLock.lock()
            defer { writeLock.unlock() }
            guard !closed, !fdClosed else { return false }
            var ok = true
            data.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var sent = 0
                while sent < data.count {
                    let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
                    if n <= 0 {
                        ok = false
                        break
                    }
                    sent += n
                }
            }
            if !ok { closed = true }
            return ok
        }

        @discardableResult
        func sendEvent(name: String, data: String) -> Bool {
            var payload = "event: \(name)\n"
            for line in data.split(separator: "\n", omittingEmptySubsequences: false) {
                payload += "data: \(line)\n"
            }
            payload += "\n"
            return sendRaw(Data(payload.utf8))
        }

        @discardableResult
        func sendComment(_ comment: String) -> Bool {
            sendRaw(Data(": \(comment)\n\n".utf8))
        }

        func markClosed() {
            writeLock.lock()
            closed = true
            let shouldShutdown = !fdClosed
            writeLock.unlock()
            if shouldShutdown {
                _ = shutdown(fd, SHUT_RDWR)
            }
        }

        /// 在 writeLock 保护下标记关闭并真正 close(fd)，杜绝写线程向已关闭/被内核复用的 fd 写入。
        func closeSocket() {
            writeLock.lock()
            closed = true
            if !fdClosed {
                fdClosed = true
                _ = shutdown(fd, SHUT_RDWR)
                close(fd)
            }
            writeLock.unlock()
        }
    }

    private let requestedPort: UInt16
    private let bindScope: MCPBindScope
    private let tokenProvider: @Sendable () -> String
    private let tailnetTokenlessProvider: @Sendable () -> Bool
    /// 最近远程（非本机）连接回调：来源 IP。
    var onRemoteConnection: (@Sendable (String) -> Void)?
    private let registry: AgentToolRegistry
    private let acceptQueue = DispatchQueue(label: "com.suanran.mengyu.mcp.accept", qos: .utility)
    private let workerQueue = DispatchQueue(
        label: "com.suanran.mengyu.mcp.worker", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private(set) var boundPort: UInt16 = 0
    private var sessions: [String: SessionState] = [:]
    private var sseClients: [String: SSEConnection] = [:]
    /// accept 循环非主动停止而退出时回调（供上层自动恢复）。
    var onUnexpectedExit: (@Sendable () -> Void)?

    init(
        port: UInt16,
        bindScope: MCPBindScope,
        tokenProvider: @escaping @Sendable () -> String,
        tailnetTokenlessProvider: @escaping @Sendable () -> Bool = { false },
        registry: AgentToolRegistry
    ) {
        self.requestedPort = port
        self.bindScope = bindScope
        self.tokenProvider = tokenProvider
        self.tailnetTokenlessProvider = tailnetTokenlessProvider
        self.registry = registry
    }

    deinit {
        stop()
    }

    func start() throws {
        guard !tokenProvider().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "MengYuMCP", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "MCP 访问令牌为空，拒绝启动服务"])
        }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw posixError("socket")
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = requestedPort.bigEndian
        let ipv4Host: UInt32 = (bindScope == .loopbackOnly) ? 0x7F000001 : 0x00000000
        addr.sin_addr = in_addr(s_addr: ipv4Host.bigEndian)

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK else {
            let err = posixError("bind")
            close(fd)
            throw err
        }
        guard listen(fd, 32) == 0 else {
            let err = posixError("listen")
            close(fd)
            throw err
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &boundLen)
            }
        }
        boundPort = UInt16(bigEndian: bound.sin_port)

        stateLock.lock()
        let oldFD = listenFD
        listenFD = fd
        running = true
        stateLock.unlock()
        if oldFD >= 0 { _ = shutdown(oldFD, SHUT_RDWR) }

        acceptQueue.async { [weak self] in
            guard let self else {
                close(fd)
                return
            }
            self.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        let activeSSE = Array(sseClients.values)
        sseClients.removeAll()
        sessions.removeAll()
        stateLock.unlock()
        for conn in activeSSE {
            conn.markClosed()
        }
        if fd >= 0 {
            // acceptLoop 退出时 defer close(listenFD)，这里只 shutdown 唤醒阻塞中的 accept()
            _ = shutdown(fd, SHUT_RDWR)
        }
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func acceptLoop(listenFD: Int32) {
        defer { close(listenFD) }
        while isRunning() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            workerQueue.async { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                self.handleClient(fd: clientFD)
            }
        }
        if isRunning() {
            // 非主动 stop 的退出（监听被系统回收等），通知上层自愈
            stateLock.lock()
            running = false
            if self.listenFD == listenFD { self.listenFD = -1 }
            stateLock.unlock()
            onUnexpectedExit?()
        }
    }

    static func peerIP(fd: Int32) -> String {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getpeername(fd, sa, &len) == 0
            }
        }
        guard ok else { return "" }
        let ip = UInt32(bigEndian: addr.sin_addr.s_addr)
        return "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    static func localIP(fd: Int32) -> String {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else { return "" }
        let ip = UInt32(bigEndian: addr.sin_addr.s_addr)
        return "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    /// 校验该 TCP 连接是否真的落在本地 `utun*` Tailscale 网卡上，避免蜂窝/ISP CGNAT (100.64/10) 绕过鉴权。
    private static func isLocalSocketOnTailscaleUtun(fd: Int32) -> Bool {
        let local = localIP(fd: fd)
        guard isTailscaleIPv4(local) else { return false }
        return detectReachableAddresses().contains { $0.isTailscale && $0.ip == local }
    }

    private static var corsHeaders: [String: String] {
        [
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, Accept, Authorization, X-API-Key, X-MCP-Token, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID",
            "Access-Control-Expose-Headers": "Mcp-Session-Id, MCP-Protocol-Version",
        ]
    }

    private func handleClient(fd: Int32) {
        var ownsFD = true
        defer {
            if ownsFD { close(fd) }
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let parsed = readHTTPRequest(fd: fd)
        let request: HTTPRequest
        switch parsed {
        case .eof:
            return
        case .payloadTooLarge:
            writeResponse(
                fd: fd,
                status: "413 Payload Too Large",
                body: Data("{\"error\":\"payload_too_large\"}".utf8)
            )
            return
        case .malformed:
            writeResponse(
                fd: fd,
                status: "400 Bad Request",
                body: Data("{\"error\":\"invalid request\"}".utf8)
            )
            return
        case .ok(let req):
            request = req
        }

        // CORS 预检（支持 Web / Electron / 反重力 / ChatGPT / Claude / Muse）
        if request.method == "OPTIONS" {
            writeResponse(fd: fd, status: "204 No Content", body: Data())
            return
        }

        let cleanPath = request.cleanPath

        // 防止 Claude / Antigravity / ChatGPT 在发现未配置 OAuth 时陷入重定向循环
        if request.method == "GET" && cleanPath.hasPrefix("/.well-known/oauth-") {
            writeResponse(
                fd: fd,
                status: "404 Not Found",
                body: Data("{\"error\":\"oauth_not_configured\",\"auth\":\"bearer\"}".utf8)
            )
            return
        }

        // 鉴权：默认所有非 OPTIONS 请求须令牌（Bearer / X-API-Key / X-MCP-Token / ?token=）；
        // 「Tailnet 免令牌」开启后仅当对端与本地均落在 utun* Tailscale 地址段才可免，防止运营商 CGNAT 绕过。
        let peerIP = Self.peerIP(fd: fd)
        if !peerIP.isEmpty && !MCPAuthPolicy.isLoopback(peerIP) {
            onRemoteConnection?(peerIP)
        }
        let expectedToken = tokenProvider()
        let tailnetTokenless = tailnetTokenlessProvider()
        let onTailscaleUtun = tailnetTokenless && bindScope == .lanAndTailscale && MCPAuthPolicy.isTailnet(peerIP)
            ? Self.isLocalSocketOnTailscaleUtun(fd: fd)
            : false
        let authorized = MCPAuthPolicy.isAuthorizedRequest(
            peerIP: peerIP,
            headers: request.headers,
            queryParams: request.queryParams,
            expectedToken: expectedToken,
            tailnetTokenlessEnabled: tailnetTokenless,
            bindScope: bindScope,
            localIsTailscaleUtun: onTailscaleUtun
        )
        guard authorized else {
            writeResponse(
                fd: fd,
                status: "401 Unauthorized",
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"mengyu-mcp\""],
                body: Data("{\"error\":\"unauthorized\"}".utf8)
            )
            return
        }

        // GET /health
        if request.method == "GET" && cleanPath == "/health" {
            let (sessionCount, sseCount) = stateLock.withLock { (sessions.count, sseClients.count) }
            let health: [String: Any] = [
                "ok": true,
                "server": Self.serverName,
                "version": Self.serverVersion,
                "protocolVersion": Self.protocolVersion,
                "supportedProtocolVersions": Self.supportedProtocolVersions,
                "transports": ["streamable-http", "sse"],
                "endpoints": [
                    "streamableHttp": "/mcp",
                    "sse": "/sse",
                    "messages": "/messages",
                ],
                "activeSessions": sessionCount,
                "activeSSEStreams": sseCount,
                "toolCount": registry.availableDefinitions(caller: .mcp).count,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: health)) ?? Data("{}".utf8)
            writeResponse(fd: fd, status: "200 OK", body: data)
            return
        }

        // 兼容旧版 MCP HTTP+SSE 传输（2024-11-05）：GET /sse
        if request.method == "GET" && cleanPath == "/sse" {
            ownsFD = false
            handleLegacySSEStream(fd: fd, request: request)
            return
        }

        // 兼容旧版 MCP HTTP+SSE 传输：POST /messages?sessionId=...
        if request.method == "POST" && (cleanPath == "/messages" || cleanPath == "/message") {
            handleLegacySSEPost(fd: fd, request: request)
            return
        }

        // Streamable HTTP 端点：/mcp 与 /
        guard cleanPath == "/mcp" || cleanPath == "/" else {
            writeResponse(fd: fd, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            return
        }

        if request.method == "DELETE" {
            if let sid = request.headers["mcp-session-id"], !sid.isEmpty {
                removeSession(sid)
            }
            writeResponse(fd: fd, status: "200 OK", body: Data("{\"ok\":true}".utf8))
            return
        }

        if request.method == "GET" {
            let accept = (request.headers["accept"] ?? "").lowercased()
            if accept.contains("text/event-stream") {
                ownsFD = false
                handleStreamableGETSSE(fd: fd, request: request)
                return
            }
            if cleanPath == "/" {
                let info: [String: Any] = [
                    "server": Self.serverName,
                    "version": Self.serverVersion,
                    "protocolVersion": Self.protocolVersion,
                    "endpoints": ["mcp": "/mcp", "sse": "/sse", "health": "/health"],
                ]
                let data = (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8)
                writeResponse(fd: fd, status: "200 OK", body: data)
                return
            }
            writeResponse(
                fd: fd,
                status: "405 Method Not Allowed",
                extraHeaders: ["Allow": "GET, POST, DELETE, OPTIONS"],
                body: Data("{\"error\":\"method_not_allowed\"}".utf8)
            )
            return
        }

        guard request.method == "POST" else {
            writeResponse(
                fd: fd,
                status: "405 Method Not Allowed",
                extraHeaders: ["Allow": "GET, POST, DELETE, OPTIONS"],
                body: Data("{\"error\":\"method_not_allowed\"}".utf8)
            )
            return
        }

        handleStreamablePOST(fd: fd, request: request)
    }

    // MARK: - Streamable HTTP (2025-03-26 / 2025-06-18 / 2025-11-25)

    private func handleStreamablePOST(fd: Int32, request: HTTPRequest) {
        guard let parsedJSON = try? JSONSerialization.jsonObject(with: request.body) else {
            let err = jsonRPCErrorData(id: nil, code: -32700, message: "Invalid JSON-RPC 2.0 request")
            writeResponse(fd: fd, status: "400 Bad Request", body: err)
            return
        }

        var sessionID = request.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        var negotiatedVersion = request.headers["mcp-protocol-version"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accept = (request.headers["accept"] ?? "").lowercased()
        let wantsSSEOnly = accept.contains("text/event-stream")
            && !accept.contains("application/json")
            && !accept.contains("*/*")

        if let batch = parsedJSON as? [[String: Any]] {
            guard !batch.isEmpty else {
                let err = jsonRPCErrorData(id: nil, code: -32600, message: "Empty JSON-RPC batch")
                writeResponse(fd: fd, status: "400 Bad Request", body: err)
                return
            }
            var responses: [[String: Any]] = []
            for item in batch {
                let outcome = processSingleJSONRPC(item, incomingSessionID: sessionID)
                if let sid = outcome.sessionID { sessionID = sid }
                if let ver = outcome.protocolVersion { negotiatedVersion = ver }
                if let responseObj = outcome.response {
                    responses.append(responseObj)
                }
            }
            var extra: [String: String] = [:]
            if let sessionID, !sessionID.isEmpty { extra["Mcp-Session-Id"] = sessionID }
            if let negotiatedVersion, !negotiatedVersion.isEmpty { extra["MCP-Protocol-Version"] = negotiatedVersion }
            if responses.isEmpty {
                writeResponse(fd: fd, status: "202 Accepted", extraHeaders: extra, body: Data())
                return
            }
            let body = (try? JSONSerialization.data(withJSONObject: responses)) ?? Data("[]".utf8)
            writeRPCResponse(fd: fd, extraHeaders: extra, jsonBody: body, asSSE: wantsSSEOnly)
            return
        }

        guard let jsonObj = parsedJSON as? [String: Any] else {
            let err = jsonRPCErrorData(id: nil, code: -32600, message: "Invalid JSON-RPC 2.0 request")
            writeResponse(fd: fd, status: "400 Bad Request", body: err)
            return
        }

        let outcome = processSingleJSONRPC(jsonObj, incomingSessionID: sessionID)
        var extra: [String: String] = [:]
        let effectiveSID = outcome.sessionID ?? sessionID
        if let effectiveSID, !effectiveSID.isEmpty {
            extra["Mcp-Session-Id"] = effectiveSID
        }
        let effectiveVer = outcome.protocolVersion ?? negotiatedVersion ?? Self.protocolVersion
        extra["MCP-Protocol-Version"] = effectiveVer

        guard let responseObj = outcome.response else {
            writeResponse(fd: fd, status: "202 Accepted", extraHeaders: extra, body: Data())
            return
        }
        let body = (try? JSONSerialization.data(withJSONObject: responseObj)) ?? Data("{}".utf8)
        writeRPCResponse(fd: fd, extraHeaders: extra, jsonBody: body, asSSE: wantsSSEOnly)
    }

    private func writeRPCResponse(
        fd: Int32,
        extraHeaders: [String: String],
        jsonBody: Data,
        asSSE: Bool
    ) {
        if asSSE {
            let jsonText = String(data: jsonBody, encoding: .utf8) ?? "{}"
            let sseBody = Data("event: message\ndata: \(jsonText)\n\n".utf8)
            writeResponse(
                fd: fd,
                status: "200 OK",
                contentType: "text/event-stream; charset=utf-8",
                extraHeaders: extraHeaders,
                body: sseBody
            )
        } else {
            writeResponse(
                fd: fd,
                status: "200 OK",
                extraHeaders: extraHeaders,
                body: jsonBody
            )
        }
    }

    // MARK: - Streamable GET SSE & Legacy HTTP+SSE (2024-11-05)

    private func handleStreamableGETSSE(fd: Int32, request: HTTPRequest) {
        let trimmedSID = request.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = (trimmedSID?.isEmpty == false ? trimmedSID : nil) ?? UUID().uuidString.lowercased()
        var extra: [String: String] = [
            "Mcp-Session-Id": sid,
            "MCP-Protocol-Version": Self.protocolVersion,
        ]
        if let ver = sessionProtocolVersion(sid) {
            extra["MCP-Protocol-Version"] = ver
        }
        serveSSELoop(fd: fd, sessionID: sid, extraHeaders: extra) { conn in
            conn.sendComment("mengyu-mcp stream ready")
        }
    }

    private func handleLegacySSEStream(fd: Int32, request: HTTPRequest) {
        let sid = UUID().uuidString.lowercased()
        var endpoint = "/messages?sessionId=\(sid)"
        if let qToken = request.queryParams["token"] ?? request.queryParams["api_key"] ?? request.queryParams["access_token"],
           !qToken.isEmpty,
           let encoded = qToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            endpoint += "&token=\(encoded)"
        }
        serveSSELoop(fd: fd, sessionID: sid, extraHeaders: ["Mcp-Session-Id": sid]) { conn in
            conn.sendEvent(name: "endpoint", data: endpoint)
        }
    }

    private func serveSSELoop(
        fd: Int32,
        sessionID: String,
        extraHeaders: [String: String],
        onOpen: (SSEConnection) -> Bool
    ) {
        // SSE 长连接关闭读超时，写超时保持 10s
        var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
        var sndTimeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

        var header = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: text/event-stream; charset=utf-8\r\n"
            + "Cache-Control: no-cache, no-transform\r\n"
            + "Connection: keep-alive\r\n"
            + "X-Accel-Buffering: no\r\n"
        for (k, v) in Self.corsHeaders {
            header += "\(k): \(v)\r\n"
        }
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"

        let conn = SSEConnection(id: sessionID, fd: fd)
        defer {
            stateLock.lock()
            if sseClients[sessionID] === conn {
                sseClients.removeValue(forKey: sessionID)
            }
            stateLock.unlock()
            // 先从 sseClients 摘除再在 writeLock 下 close(fd)，杜绝并发写向复用 FD 串写
            conn.closeSocket()
        }
        guard conn.sendRaw(Data(header.utf8)) else { return }

        stateLock.lock()
        sseClients[sessionID] = conn
        stateLock.unlock()

        guard onOpen(conn) else { return }

        // 用 poll 检测对端断开，每 15 秒发送 SSE 心跳注释保持链路活跃
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var drainBuf = [UInt8](repeating: 0, count: 64)
        while isRunning() {
            pfd.revents = 0
            let rc = poll(&pfd, 1, 15_000)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 {
                if !conn.sendComment("keepalive") { break }
                continue
            }
            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = recv(fd, &drainBuf, drainBuf.count, MSG_DONTWAIT)
                if n <= 0 { break }
            }
        }
    }

    private func handleLegacySSEPost(fd: Int32, request: HTTPRequest) {
        let sid = (request.queryParams["sessionId"] ?? request.queryParams["session_id"] ?? request.headers["mcp-session-id"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sseConn: SSEConnection? = stateLock.withLock {
            if !sid.isEmpty {
                // 明确指定 sessionId 但已断开/不匹配时，绝不误投给其他客户端
                return sseClients[sid]
            }
            if sseClients.count == 1 { return sseClients.values.first }
            return nil
        }

        guard let parsedJSON = try? JSONSerialization.jsonObject(with: request.body) else {
            let err = jsonRPCErrorData(id: nil, code: -32700, message: "Invalid JSON-RPC 2.0 request")
            writeResponse(fd: fd, status: "400 Bad Request", body: err)
            return
        }

        let items: [[String: Any]]
        if let single = parsedJSON as? [String: Any] {
            items = [single]
        } else if let batch = parsedJSON as? [[String: Any]] {
            items = batch
        } else {
            let err = jsonRPCErrorData(id: nil, code: -32600, message: "Invalid JSON-RPC 2.0 request")
            writeResponse(fd: fd, status: "400 Bad Request", body: err)
            return
        }

        var responses: [[String: Any]] = []
        for item in items {
            let outcome = processSingleJSONRPC(item, incomingSessionID: sid.isEmpty ? nil : sid)
            if let resp = outcome.response {
                responses.append(resp)
            }
        }

        if let sseConn {
            for resp in responses {
                if let data = try? JSONSerialization.data(withJSONObject: resp),
                   let text = String(data: data, encoding: .utf8) {
                    _ = sseConn.sendEvent(name: "message", data: text)
                }
            }
            writeResponse(fd: fd, status: "202 Accepted", body: Data("Accepted".utf8))
            return
        }

        // 若无活动 SSE 连接，退回直接返回 JSON 响应以兼容混合客户端
        if responses.isEmpty {
            writeResponse(fd: fd, status: "202 Accepted", body: Data())
        } else if responses.count == 1, let data = try? JSONSerialization.data(withJSONObject: responses[0]) {
            writeResponse(fd: fd, status: "200 OK", body: data)
        } else {
            let data = (try? JSONSerialization.data(withJSONObject: responses)) ?? Data("[]".utf8)
            writeResponse(fd: fd, status: "200 OK", body: data)
        }
    }

    // MARK: - JSON-RPC 2.0 分发（覆盖 tools / resources / prompts / ping / logging / completion）

    private struct RPCOutcome {
        var response: [String: Any]?
        var sessionID: String?
        var protocolVersion: String?
    }

    private func processSingleJSONRPC(_ jsonObj: [String: Any], incomingSessionID: String?) -> RPCOutcome {
        guard let method = jsonObj["method"] as? String, !method.isEmpty else {
            return RPCOutcome(
                response: jsonRPCErrorObject(id: jsonObj["id"], code: -32600, message: "Missing JSON-RPC method")
            )
        }

        let reqID = jsonObj["id"]
        let hasID = reqID != nil && !(reqID is NSNull)
        let params = jsonObj["params"] as? [String: Any] ?? [:]

        // JSON-RPC 通知（无 id 或 notifications/*）不返回响应体
        if !hasID || method.hasPrefix("notifications/") {
            if let incomingSessionID, !incomingSessionID.isEmpty {
                touchSession(incomingSessionID)
            }
            return RPCOutcome(response: nil, sessionID: incomingSessionID)
        }

        if let incomingSessionID, !incomingSessionID.isEmpty {
            touchSession(incomingSessionID)
        }

        switch method {
        case "initialize":
            let requestedVersion = (params["protocolVersion"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let negotiated = Self.negotiateProtocolVersion(requestedVersion)
            let sid = registerSession(preferredID: incomingSessionID, protocolVersion: negotiated)
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false],
                    "prompts": ["listChanged": false],
                    "logging": [:],
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "title": "梦屿 MengYu iOS 代理",
                    "version": Self.serverVersion,
                ],
                "instructions": "梦屿 MengYu iOS 代理 MCP 服务端：支持读取连接状态、节点延迟、规则命中、DNS、抓包与日志，以及提交受控写提案（需用户在手机端预览并确认后生效）。敏感令牌与订阅链接默认脱敏。",
            ]
            return RPCOutcome(
                response: jsonRPCResultObject(id: reqID, result: result),
                sessionID: sid,
                protocolVersion: negotiated
            )

        case "ping":
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: [:]))

        case "tools/list":
            let tools = registry.availableDefinitions(caller: .mcp).map { $0.mcpDescriptor() }
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: ["tools": tools]))

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return RPCOutcome(
                    response: jsonRPCErrorObject(id: reqID, code: -32602, message: "Missing tool name")
                )
            }
            let toolArgs = Self.parseToolArguments(params["arguments"])
            let result = executeToolSynchronously(name: toolName, arguments: toolArgs)
            let mcpPayload: [String: Any] = [
                "content": [
                    [
                        "type": "text",
                        "text": result.text,
                    ],
                ],
                "isError": result.isError,
            ]
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: mcpPayload))

        case "resources/list":
            let resources = availableResources()
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: ["resources": resources]))

        case "resources/templates/list":
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: ["resourceTemplates": []]))

        case "resources/read":
            guard let uri = params["uri"] as? String, !uri.isEmpty else {
                return RPCOutcome(
                    response: jsonRPCErrorObject(id: reqID, code: -32602, message: "Missing resource uri")
                )
            }
            let readResult = readResourceSynchronously(uri: uri)
            if let errorMsg = readResult.error {
                return RPCOutcome(
                    response: jsonRPCErrorObject(id: reqID, code: -32002, message: errorMsg)
                )
            }
            let payload: [String: Any] = [
                "contents": [
                    [
                        "uri": uri,
                        "mimeType": readResult.mimeType,
                        "text": readResult.text,
                    ],
                ],
            ]
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: payload))

        case "prompts/list":
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: ["prompts": Self.promptDescriptors]))

        case "prompts/get":
            guard let name = params["name"] as? String, !name.isEmpty else {
                return RPCOutcome(
                    response: jsonRPCErrorObject(id: reqID, code: -32602, message: "Missing prompt name")
                )
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            guard let prompt = Self.buildPrompt(name: name, arguments: args) else {
                return RPCOutcome(
                    response: jsonRPCErrorObject(id: reqID, code: -32602, message: "Unknown prompt: \(name)")
                )
            }
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: prompt))

        case "logging/setLevel":
            return RPCOutcome(response: jsonRPCResultObject(id: reqID, result: [:]))

        case "completion/complete":
            return RPCOutcome(
                response: jsonRPCResultObject(
                    id: reqID,
                    result: ["completion": ["values": [], "hasMore": false]]
                )
            )

        default:
            return RPCOutcome(
                response: jsonRPCErrorObject(id: reqID, code: -32601, message: "Method not found: \(method)")
            )
        }
    }

    static func negotiateProtocolVersion(_ requested: String) -> String {
        if supportedProtocolVersions.contains(requested) {
            return requested
        }
        return protocolVersion
    }

    static func parseToolArguments(_ raw: Any?) -> [String: Any] {
        if let dict = raw as? [String: Any] {
            return dict
        }
        if let text = raw as? String,
           let data = text.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        return [:]
    }

    // MARK: - MCP Resources & Prompts

    private func availableResources() -> [[String: Any]] {
        let defs = Set(registry.availableDefinitions(caller: .mcp).map(\.name))
        var list: [[String: Any]] = []
        if defs.contains("get_connection_status") {
            list.append([
                "uri": "mengyu://status",
                "name": "VPN 连接与内核状态",
                "description": "当前 VPN 连接状态、模式、内核版本与启用配置摘要",
                "mimeType": "application/json",
            ])
        }
        if defs.contains("get_profiles_summary") {
            list.append([
                "uri": "mengyu://profiles",
                "name": "配置档案摘要",
                "description": "所有已保存配置的名称、节点数与来源域名（已脱敏）",
                "mimeType": "application/json",
            ])
        }
        if defs.contains("list_modules") {
            list.append([
                "uri": "mengyu://modules",
                "name": "改包模块与 MITM 状态",
                "description": "已安装的改包模块、MITM 开关与 CA 状态",
                "mimeType": "application/json",
            ])
        }
        if defs.contains("get_logs") {
            list.append([
                "uri": "mengyu://logs/app",
                "name": "最近运行日志",
                "description": "主 App 与隧道扩展最近 60 行日志（已脱敏）",
                "mimeType": "application/json",
            ])
        }
        return list
    }

    private func readResourceSynchronously(uri: String) -> (text: String, mimeType: String, error: String?) {
        let mapping: (tool: String, args: [String: Any])?
        switch uri {
        case "mengyu://status":
            mapping = ("get_connection_status", [:])
        case "mengyu://profiles":
            mapping = ("get_profiles_summary", [:])
        case "mengyu://modules":
            mapping = ("list_modules", [:])
        case "mengyu://logs/app":
            mapping = ("get_logs", ["source": "both", "max_lines": 60])
        default:
            mapping = nil
        }
        guard let mapping else {
            return ("", "application/json", "Resource not found: \(uri)")
        }
        let result = executeToolSynchronously(name: mapping.tool, arguments: mapping.args)
        if result.isError {
            return ("", "application/json", result.text)
        }
        return (result.text, "application/json", nil)
    }

    private static let promptDescriptors: [[String: Any]] = [
        [
            "name": "diagnose_network",
            "description": "排查梦屿当前连接状态、节点延迟、规则命中与 DNS 解析",
            "arguments": [
                [
                    "name": "domain",
                    "description": "可选：重点排查的目标域名",
                    "required": false,
                ],
            ],
        ],
        [
            "name": "audit_ad_traffic",
            "description": "分析当前活跃连接中的广告/追踪域名，生成受控 REJECT 规则提案",
            "arguments": [],
        ],
        [
            "name": "inspect_tsubasa",
            "description": "检查当前配置中的 Tsubasa 协议节点、旁路 SOCKS5 映射与日志状态",
            "arguments": [],
        ],
    ]

    private static func buildPrompt(name: String, arguments: [String: Any]) -> [String: Any]? {
        switch name {
        case "diagnose_network":
            let domain = (arguments["domain"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = domain.isEmpty ? "" : "，并重点用 match_rule 与 explain_dns 排查域名 \(domain)"
            return [
                "description": "梦屿网络连接与分流诊断",
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            "type": "text",
                            "text": "请调用 get_connection_status、get_proxy_groups、get_traffic_stats 与 get_logs 全面诊断当前梦屿连接状态\(suffix)，先给结论再列证据与下一步建议。",
                        ],
                    ],
                ],
            ]
        case "audit_ad_traffic":
            return [
                "description": "活跃连接广告流量排查",
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            "type": "text",
                            "text": "请调用 analyze_ad_traffic 与 list_modules 分析当前广告和追踪域名，给出分流拦截建议；如需写入规则，通过 propose_add_rules 提交待确认提案。",
                        ],
                    ],
                ],
            ]
        case "inspect_tsubasa":
            return [
                "description": "Tsubasa 协议节点与旁路通道排查",
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            "type": "text",
                            "text": "请调用 get_tsubasa_status、get_connection_status 与 get_logs(source=tunnel) 检查当前配置中的 Tsubasa 节点配置、旁路 SOCKS5 状态和握手日志。",
                        ],
                    ],
                ],
            ]
        default:
            return nil
        }
    }

    // MARK: - 会话状态管理

    private func registerSession(preferredID: String?, protocolVersion: String) -> String {
        let now = Date()
        let sid = (preferredID?.isEmpty == false) ? preferredID! : UUID().uuidString.lowercased()
        stateLock.lock()
        // 清理超过 24 小时未活跃的旧会话，防止无界增长
        if sessions.count > 64 {
            let cutoff = now.addingTimeInterval(-86_400)
            sessions = sessions.filter { $0.value.lastSeenAt >= cutoff }
        }
        sessions[sid] = SessionState(
            id: sid, protocolVersion: protocolVersion, createdAt: now, lastSeenAt: now
        )
        stateLock.unlock()
        return sid
    }

    private func touchSession(_ id: String) {
        stateLock.lock()
        if var s = sessions[id] {
            s.lastSeenAt = Date()
            sessions[id] = s
        }
        stateLock.unlock()
    }

    private func sessionProtocolVersion(_ id: String) -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessions[id]?.protocolVersion
    }

    private func removeSession(_ id: String) {
        let sseConn: SSEConnection? = stateLock.withLock {
            sessions.removeValue(forKey: id)
            return sseClients.removeValue(forKey: id)
        }
        sseConn?.markClosed()
    }

    private func executeToolSynchronously(
        name: String,
        arguments: [String: Any]
    ) -> AgentToolCallResult {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let reg = registry
        let task = Task {
            box.result = await reg.callTool(name: name, arguments: arguments, caller: .mcp)
            sem.signal()
        }
        if sem.wait(timeout: .now() + 30) == .timedOut {
            task.cancel()
            return AgentToolCallResult(isError: true, text: "工具调用超时（30 秒）", permissionDenied: false)
        }
        return box.result ?? AgentToolCallResult(isError: true, text: "工具调用无返回", permissionDenied: false)
    }

    // MARK: - HTTP 解析（支持 Content-Length、Transfer-Encoding: chunked、Expect: 100-continue）与响应

    private struct HTTPRequest {
        var method: String
        var path: String
        var cleanPath: String
        var queryParams: [String: String]
        var headers: [String: String]
        var body: Data
    }

    private enum HTTPReadResult {
        case ok(HTTPRequest)
        case eof
        case malformed
        case payloadTooLarge
    }

    private func readHTTPRequest(fd: Int32) -> HTTPReadResult {
        let maxHeaderBytes = 32_768
        let separator = Data("\r\n\r\n".utf8)
        var raw = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var headerEndRange: Range<Data.Index>?

        while raw.count < maxHeaderBytes {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 {
                if raw.isEmpty { return .eof }
                break
            }
            raw.append(chunk, count: n)
            if let range = raw.range(of: separator) {
                headerEndRange = range
                break
            }
        }

        guard let headerRange = headerEndRange ?? raw.range(of: separator) else {
            return raw.isEmpty ? .eof : .malformed
        }
        let headerData = raw[..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return .malformed }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .malformed }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return .malformed }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        let (cleanPath, queryParams) = Self.parsePathAndQuery(path)

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if let existing = headers[k], !existing.isEmpty {
                    headers[k] = existing + ", " + v
                } else {
                    headers[k] = v
                }
            }
        }

        if let expect = headers["expect"]?.lowercased(), expect.contains("100-continue") {
            let cont = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
            _ = cont.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return -1 }
                return send(fd, base, cont.count, 0)
            }
        }

        let initialBody = Data(raw[headerRange.upperBound...])
        let transferEncoding = (headers["transfer-encoding"] ?? "").lowercased()
        let body: Data
        if transferEncoding.contains("chunked") {
            switch readChunkedBody(fd: fd, initial: initialBody, maxBytes: Self.maxRequestBodyBytes) {
            case .ok(let decoded):
                body = decoded
            case .tooLarge:
                return .payloadTooLarge
            case .malformed:
                return .malformed
            }
        } else if let clText = headers["content-length"], let contentLength = Int(clText), contentLength >= 0 {
            if contentLength > Self.maxRequestBodyBytes {
                return .payloadTooLarge
            }
            var buf = initialBody
            while buf.count < contentLength {
                let remaining = min(chunk.count, contentLength - buf.count)
                let n = recv(fd, &chunk, remaining, 0)
                if n <= 0 { break }
                buf.append(chunk, count: n)
            }
            body = buf.count > contentLength ? Data(buf.prefix(contentLength)) : buf
        } else {
            body = initialBody
        }

        return .ok(
            HTTPRequest(
                method: method,
                path: path,
                cleanPath: cleanPath,
                queryParams: queryParams,
                headers: headers,
                body: body
            )
        )
    }

    private enum ChunkedReadResult {
        case ok(Data)
        case tooLarge
        case malformed
    }

    private func readChunkedBody(fd: Int32, initial: Data, maxBytes: Int) -> ChunkedReadResult {
        var buffer = initial
        var cursor = buffer.startIndex
        var decoded = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let crlf = Data("\r\n".utf8)

        func ensureBytes(_ needed: Int) -> Bool {
            while buffer.distance(from: cursor, to: buffer.endIndex) < needed {
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return false }
                buffer.append(chunk, count: n)
                if buffer.count > maxBytes + 65_536 { return false }
            }
            return true
        }

        func readLine() -> String? {
            while true {
                if let range = buffer.range(of: crlf, options: [], in: cursor..<buffer.endIndex) {
                    let lineData = buffer[cursor..<range.lowerBound]
                    cursor = range.upperBound
                    return String(data: lineData, encoding: .utf8)
                }
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return nil }
                buffer.append(chunk, count: n)
                if buffer.count > maxBytes + 65_536 { return nil }
            }
        }

        while true {
            guard let sizeLine = readLine() else { return .malformed }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexPart.isEmpty, hexPart.count <= 16,
                  let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else { return .malformed }
            if chunkSize == 0 {
                // 跳过尾部 trailers 直至空行（容忍客户端直接关闭）
                while let trailer = readLine(), !trailer.isEmpty {}
                return .ok(decoded)
            }
            if chunkSize > maxBytes - decoded.count {
                return .tooLarge
            }
            guard ensureBytes(chunkSize + 2) else { return .malformed }
            let endIdx = buffer.index(cursor, offsetBy: chunkSize)
            decoded.append(buffer[cursor..<endIdx])
            cursor = buffer.index(endIdx, offsetBy: 2)
        }
    }

    static func parsePathAndQuery(_ rawPath: String) -> (cleanPath: String, query: [String: String]) {
        let parts = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let clean = String(parts[0])
        var params: [String: String] = [:]
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let rawKey = kv.first, !rawKey.isEmpty else { continue }
                let k = String(rawKey).removingPercentEncoding ?? String(rawKey)
                let rawVal = kv.count > 1 ? String(kv[1]).replacingOccurrences(of: "+", with: " ") : ""
                let v = rawVal.removingPercentEncoding ?? rawVal
                params[k] = v
            }
        }
        return (clean, params)
    }

    private func writeResponse(
        fd: Int32,
        status: String,
        contentType: String = "application/json; charset=utf-8",
        extraHeaders: [String: String] = [:],
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        if !body.isEmpty {
            header += "Content-Type: \(contentType)\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "Cache-Control: no-store\r\n"
        for (k, v) in Self.corsHeaders where extraHeaders[k] == nil {
            header += "\(k): \(v)\r\n"
        }
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var raw = Data(header.utf8)
        raw.append(body)
        raw.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func jsonRPCResultObject(id: Any?, result: Any) -> [String: Any] {
        var obj: [String: Any] = ["jsonrpc": "2.0", "result": result]
        obj["id"] = id ?? NSNull()
        return obj
    }

    private func jsonRPCErrorObject(id: Any?, code: Int, message: String) -> [String: Any] {
        var obj: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message],
        ]
        obj["id"] = id ?? NSNull()
        return obj
    }

    private func jsonRPCErrorData(id: Any?, code: Int, message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: jsonRPCErrorObject(id: id, code: code, message: message)))
            ?? Data("{}".utf8)
    }

    private func posixError(_ op: String) -> NSError {
        let code = errno
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "MCP \(op) 失败 (errno=\(code))"])
    }

    // MARK: - 网络地址探测（识别 Tailscale utun 100.64.0.0/10 与 Wi-Fi 局域网地址）

    static func detectReachableAddresses() -> [MCPDetectedAddress] {
        var list: [MCPDetectedAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return list }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var seen: Set<String> = []
        while let current = cursor {
            let entry = current.pointee
            defer { cursor = entry.ifa_next }
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                addr, socklen_t(addr.pointee.sa_len),
                &host, socklen_t(host.count),
                nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let ip = String(cString: host)
            // 跳过 mihomo FakeIP 198.18.x.x 与回流地址 10.7.0.1
            if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") || ip == SharedState.loopbackAddress {
                continue
            }
            guard seen.insert(ip).inserted else { continue }
            // 仅将 utun* 网卡上的 100.64.0.0/10 识别为 Tailscale，防止蜂窝 pdp_ip* CGNAT 被误标
            let isTS = name.hasPrefix("utun") && isTailscaleIPv4(ip)
            let label: String
            if isTS {
                label = "Tailscale (\(name))"
            } else if name.hasPrefix("en") {
                label = "Wi-Fi 局域网 (\(name))"
            } else if name.hasPrefix("pdp_ip") {
                label = "蜂窝网络 (\(name))"
            } else {
                label = "接口 \(name)"
            }
            list.append(MCPDetectedAddress(interface: name, ip: ip, label: label, isTailscale: isTS))
        }
        return list.sorted { a, b in
            if a.isTailscale != b.isTailscale { return a.isTailscale }
            let aWiFi = a.interface.hasPrefix("en")
            let bWiFi = b.interface.hasPrefix("en")
            if aWiFi != bWiFi { return aWiFi }
            return a.interface < b.interface
        }
    }

    static func isTailscaleIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }

    /// 本地自检：向运行中的 MCP 端点发真实 `initialize` + `notifications/initialized` + `tools/list` + `resources/list` + `prompts/list` + `DELETE`。
    static func runLocalSelfCheck(port: UInt16, token: String) async throws -> Int {
        guard let url = URL(string: "http://127.0.0.1:\(port)/mcp") else {
            throw ClashAPIError.invalidURL
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var sessionID: String?

        func postRPC(_ payload: [String: Any], expectAccepted: Bool = false) async throws -> [String: Any] {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let sessionID {
                req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
                    sessionID = sid
                }
                if expectAccepted {
                    if http.statusCode != 202 && http.statusCode != 200 {
                        throw ClashAPIError.httpStatus(http.statusCode, "MCP 通知自检失败")
                    }
                    return [:]
                }
                if http.statusCode != 200 {
                    throw ClashAPIError.httpStatus(http.statusCode, "MCP 自检失败")
                }
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ClashAPIError.invalidPayload("MCP 返回非 JSON")
            }
            return obj
        }

        let initResp = try await postRPC([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [:],
                "clientInfo": ["name": "mengyu-selfcheck", "version": Self.serverVersion],
            ],
        ])
        guard initResp["result"] != nil else {
            throw ClashAPIError.invalidPayload("initialize 未返回 result")
        }

        _ = try await postRPC([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ], expectAccepted: true)

        let listResp = try await postRPC([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
        ])
        guard let result = listResp["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            throw ClashAPIError.invalidPayload("tools/list 未返回 tools 数组")
        }

        _ = try await postRPC([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "resources/list",
        ])
        _ = try await postRPC([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "prompts/list",
        ])

        if let sessionID {
            var del = URLRequest(url: url)
            del.httpMethod = "DELETE"
            del.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            del.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            _ = try? await session.data(for: del)
        }
        return tools.count
    }
}

private final class ResultBox: @unchecked Sendable {
    var result: AgentToolCallResult?
}
