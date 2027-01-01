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

/// MCP 鉴权判定（纯逻辑可测）。
/// 「Tailnet 免令牌」默认关；开启后仅 tailnet 地址段（100.64.0.0/10）可不带 Bearer，
/// 靠 tailnet 私有网络与 ACL 兜底；局域网其他地址与本机行为不变，仍须令牌。
enum MCPAuthPolicy {
    static func isLoopback(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip.hasPrefix("127.")
    }

    static func isTailnet(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func isAuthorized(
        peerIP: String, authorization: String?, expectedToken: String,
        tailnetTokenlessEnabled: Bool, bindScope: MCPBindScope
    ) -> Bool {
        if tailnetTokenlessEnabled, bindScope == .lanAndTailscale,
           isTailnet(peerIP), !isLoopback(peerIP) {
            return true
        }
        guard let authorization, !expectedToken.isEmpty else { return false }
        return authorization == "Bearer \(expectedToken)"
    }
}

struct MCPDetectedAddress: Identifiable, Equatable, Sendable {
    var id: String { "\(interface)-\(ip)" }
    var interface: String
    var ip: String
    var label: String
    var isTailscale: Bool
}

/// 梦屿主 App 内的标准 Streamable HTTP MCP 服务端（JSON-RPC 2.0，兼容 Claude Code / Codex / Antigravity）：
/// - 跑在主 App 进程内，完全不占 PacketTunnel 扩展内存
/// - 强制校验 Keychain 中的 Bearer 令牌（常数时间比较，拒绝空令牌）
/// - 工具清单与调用统一委托给共用 AgentToolRegistry，严格遵循细粒度权限与敏感数据脱敏。
final class MCPServer: @unchecked Sendable {
    static let protocolVersion = "2025-03-26"
    static let serverName = "mengyu-ios"
    static let serverVersion = "0.6.2"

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
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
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
        guard listen(fd, 16) == 0 else {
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
        if oldFD >= 0 { close(oldFD) }

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        stateLock.unlock()
        if fd >= 0 {
            _ = shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func acceptLoop(listenFD: Int32) {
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
                self?.handleClient(fd: clientFD)
            }
        }
        if isRunning() {
            // 非主动 stop 的退出（监听被系统回收等），通知上层自愈
            stateLock.lock()
            running = false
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

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readHTTPRequest(fd: fd) else {
            writeResponse(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"invalid request\"}".utf8))
            return
        }

        // CORS 预检（支持本地浏览器/客户端）
        if request.method == "OPTIONS" {
            writeResponse(
                fd: fd,
                status: "204 No Content",
                extraHeaders: [
                    "Access-Control-Allow-Origin": "*",
                    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                    "Access-Control-Allow-Headers": "Content-Type, Authorization, Mcp-Session-Id, MCP-Protocol-Version",
                ],
                body: Data()
            )
            return
        }

        // 鉴权：默认所有非 OPTIONS 请求须 Bearer 令牌；「Tailnet 免令牌」开启后
        // 仅 tailnet 地址段可免（见 MCPAuthPolicy），本机与局域网行为不变。
        let peerIP = Self.peerIP(fd: fd)
        if !MCPAuthPolicy.isLoopback(peerIP) {
            onRemoteConnection?(peerIP)
        }
        let expectedToken = tokenProvider()
        let authorized = MCPAuthPolicy.isAuthorized(
            peerIP: peerIP, authorization: request.headers["authorization"],
            expectedToken: expectedToken,
            tailnetTokenlessEnabled: tailnetTokenlessProvider(),
            bindScope: bindScope)
            || (request.headers["authorization"].map {
                !expectedToken.isEmpty && constantTimeEquals($0, "Bearer \(expectedToken)")
            } ?? false)
        guard authorized else {
            writeResponse(
                fd: fd,
                status: "401 Unauthorized",
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"mengyu-mcp\""],
                body: Data("{\"error\":\"unauthorized\"}".utf8)
            )
            return
        }

        let cleanPath = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path

        if request.method == "GET" && cleanPath == "/health" {
            let health: [String: Any] = [
                "ok": true,
                "server": Self.serverName,
                "version": Self.serverVersion,
                "protocolVersion": Self.protocolVersion,
                "toolCount": registry.availableDefinitions().count,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: health)) ?? Data("{}".utf8)
            writeResponse(fd: fd, status: "200 OK", body: data)
            return
        }

        guard request.method == "POST" && (cleanPath == "/mcp" || cleanPath == "/") else {
            writeResponse(fd: fd, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            return
        }

        guard let jsonObj = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let method = jsonObj["method"] as? String else {
            let err = jsonRPCError(id: nil, code: -32700, message: "Invalid JSON-RPC 2.0 request")
            writeResponse(fd: fd, status: "400 Bad Request", body: err)
            return
        }

        let reqID = jsonObj["id"]
        let params = jsonObj["params"] as? [String: Any] ?? [:]

        // JSON-RPC 通知（无 id）
        if method.hasPrefix("notifications/") || (reqID == nil && method == "notifications/initialized") {
            writeResponse(fd: fd, status: "202 Accepted", body: Data())
            return
        }

        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [
                    "tools": ["listChanged": false],
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "version": Self.serverVersion,
                ],
            ]
            writeResponse(fd: fd, status: "200 OK", body: jsonRPCResult(id: reqID, result: result))

        case "ping":
            writeResponse(fd: fd, status: "200 OK", body: jsonRPCResult(id: reqID, result: [:]))

        case "tools/list":
            let tools = registry.availableDefinitions().map { $0.mcpDescriptor() }
            writeResponse(
                fd: fd,
                status: "200 OK",
                body: jsonRPCResult(id: reqID, result: ["tools": tools])
            )

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                writeResponse(
                    fd: fd,
                    status: "200 OK",
                    body: jsonRPCError(id: reqID, code: -32602, message: "Missing tool name")
                )
                return
            }
            let toolArgs = params["arguments"] as? [String: Any] ?? [:]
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
            writeResponse(
                fd: fd,
                status: "200 OK",
                body: jsonRPCResult(id: reqID, result: mcpPayload)
            )

        default:
            writeResponse(
                fd: fd,
                status: "200 OK",
                body: jsonRPCError(id: reqID, code: -32601, message: "Method not found: \(method)")
            )
        }
    }

    private func executeToolSynchronously(
        name: String,
        arguments: [String: Any]
    ) -> AgentToolCallResult {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let reg = registry
        Task {
            box.result = await reg.callTool(name: name, arguments: arguments, caller: .mcp)
            sem.signal()
        }
        if sem.wait(timeout: .now() + 20) == .timedOut {
            return AgentToolCallResult(isError: true, text: "工具调用超时（20 秒）", permissionDenied: false)
        }
        return box.result ?? AgentToolCallResult(isError: true, text: "工具调用无返回", permissionDenied: false)
    }

    // MARK: - HTTP 解析与响应

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private func readHTTPRequest(fd: Int32) -> HTTPRequest? {
        let maxTotal = 262_144
        let separator = Data("\r\n\r\n".utf8)
        var raw = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var headerEndRange: Range<Data.Index>?

        while raw.count < maxTotal {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            raw.append(chunk, count: n)
            if headerEndRange == nil, let range = raw.range(of: separator) {
                headerEndRange = range
                break
            }
        }

        guard let headerRange = headerEndRange ?? raw.range(of: separator) else { return nil }
        let headerData = raw[..<headerRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLength = min(maxTotal, max(0, Int(headers["content-length"] ?? "0") ?? 0))
        var body = Data(raw[headerRange.upperBound...])
        while body.count < contentLength {
            let remaining = min(chunk.count, contentLength - body.count)
            let n = recv(fd, &chunk, remaining, 0)
            if n <= 0 { break }
            body.append(chunk, count: n)
        }
        if body.count > contentLength && contentLength > 0 {
            body = body.prefix(contentLength)
        }
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func writeResponse(
        fd: Int32,
        status: String,
        extraHeaders: [String: String] = [:],
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "Cache-Control: no-store\r\n"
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

    private func jsonRPCResult(id: Any?, result: Any) -> Data {
        var obj: [String: Any] = ["jsonrpc": "2.0", "result": result]
        obj["id"] = id ?? NSNull()
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func jsonRPCError(id: Any?, code: Int, message: String) -> Data {
        var obj: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message],
        ]
        obj["id"] = id ?? NSNull()
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private func posixError(_ op: String) -> NSError {
        let code = errno
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "MCP \(op) 失败 (errno=\(code))"])
    }

    // MARK: - 网络地址探测（识别 Tailscale 100.64.0.0/10 与 Wi-Fi 局域网地址）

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
            let isTS = isTailscaleIPv4(ip)
            let label: String
            if isTS {
                label = "Tailscale (\(name))"
            } else if name.hasPrefix("en") {
                label = "Wi-Fi 局域网 (\(name))"
            } else {
                label = "接口 \(name)"
            }
            list.append(MCPDetectedAddress(interface: name, ip: ip, label: label, isTailscale: isTS))
        }
        return list.sorted { a, b in
            if a.isTailscale != b.isTailscale { return a.isTailscale }
            return a.interface < b.interface
        }
    }

    static func isTailscaleIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }

    /// 本地自检：向运行中的 MCP 端点发真实 `initialize` + `tools/list` 请求。
    static func runLocalSelfCheck(port: UInt16, token: String) async throws -> Int {
        guard let url = URL(string: "http://127.0.0.1:\(port)/mcp") else {
            throw ClashAPIError.invalidURL
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func postRPC(_ payload: [String: Any]) async throws -> [String: Any] {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                throw ClashAPIError.httpStatus(http.statusCode, "MCP 自检失败")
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
                "clientInfo": ["name": "mengyu-selfcheck", "version": "1.0"],
            ],
        ])
        guard initResp["result"] != nil else {
            throw ClashAPIError.invalidPayload("initialize 未返回 result")
        }

        let listResp = try await postRPC([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
        ])
        guard let result = listResp["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            throw ClashAPIError.invalidPayload("tools/list 未返回 tools 数组")
        }
        return tools.count
    }
}

private final class ResultBox: @unchecked Sendable {
    var result: AgentToolCallResult?
}
