import Foundation
import Compression
import Darwin
import Security
import JavaScriptCore
import Network

// MARK: - MITM 改包代理（隧道扩展内）
//
// 位置：系统 HTTP/HTTPS 代理设置 -> 本代理(3099) -> mihomo 入站(3080) -> 节点/直连。
// - CONNECT 到 [MITM] 域名：用梦屿 CA 签发叶子证书做 TLS 终止（ALPN 只 offer http/1.1），
//   解密后逐请求转发上游，响应经模块 URL 重写/Body 改写/JS 脚本处理后回给 App。
// - CONNECT 到其他域名：原样隧道透传，不解密。
// - 明文 HTTP 代理请求：转发并可改写。
// 抓包记录写 TunnelLog（[mitm] 前缀，脱敏），AI 助手经 get_logs 读取后自动写模块迭代。
// 证书绑定的 App 会握手失败，日志会记录，模块里把该域名移出 MITM 清单即可恢复。

final class MITMProxy: @unchecked Sendable {
    struct Configuration: Sendable {
        var modules: [MengYuModule]
        var ca: CACertificateMaterial
        var upstreamPort: Int
    }

    private let config: Configuration
    private let port: UInt16
    private var listenFD: Int32 = -1
    private var running = false
    private let lock = NSLock()
    // 必须 static：实例信号量在连接处理中被 wait 扣减时，若 MITMProxy 先 deinit，
    // libdispatch 会因 Semaphore deallocated while in use 直接 SIGTRAP 杀掉整个隧道扩展
    //（0.8.1 崩溃报告定案，0.8.2 同代码未改）。
    private static let slots = DispatchSemaphore(value: 20)
    private static let slotsTotal = 20
    private static var connectCounter = 0
    private static var activeSlots = 0
    private static let connectCounterLock = NSLock()
    /// 上游缓冲抓取+脚本执行并发上限（持锁跨越 fetch → 脚本改写 → 写回客户端，严控内存内同时存在的整包数量）。
    private static let fetchSemaphore = DispatchSemaphore(value: 2)
    private var identityCache: [String: SecIdentity] = [:]
    private var identityOrder: [String] = []
    private static let maxCachedIdentities = 48
    private var sharedLeafKeyPair: (privateKey: SecKey, publicKey: SecKey)?
    /// fail-open 熔断（上游连续失败 5 次 → 该 host 透传 300 秒，冷却后自动重试）。
    static let circuitBreaker = MITMCircuitBreaker()
    private let identityLock = NSLock()

    init(port: UInt16, config: Configuration) {
        self.port = port
        self.config = config
    }

    var mitmHostnames: [String] {
        config.modules.flatMap { $0.mitmHostnames }
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MITMError.socket("socket 创建失败") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setNoSigPipe(fd)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            throw MITMError.socket("MITM 代理监听 127.0.0.1:\(port) 失败 errno=\(errno)")
        }
        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()
        TunnelLog.log("[mitm] 改包代理已监听 127.0.0.1:\(port)，模块 \(config.modules.count) 个，MITM 域名 \(mitmHostnames.joined(separator: ","))")
        // 脚本清单进日志：脚本没命中时先确认隧道侧到底加载了哪些
        // 脚本（名称/类型/binary/代码字节/pattern），不用靠猜。
        for module in config.modules {
            if module.scripts.isEmpty {
                TunnelLog.log("[mitm] 模块 \(module.name) 无脚本（改写 \(module.urlRewrites.count) 条）")
            }
            for script in module.scripts {
                TunnelLog.log(
                    "[mitm] 已加载脚本 \(script.name) type=\(script.type)"
                    + " binary=\(script.binaryBody) code=\(script.code.utf8.count)B"
                    + " argument=\((script.argument ?? "").utf8.count)B"
                    + " pattern=\(String(script.pattern.prefix(200)))")
            }
        }
        Thread.detachNewThread { [weak self] in
            // listenFD 由 acceptLoop 独占并在退出时 close，stop() 只 shutdown 唤醒，
            // 杜绝 close 后 fd 被新连接复用、旧 acceptLoop 误 accept 的竞态。
            defer { close(fd) }
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
        }
        UpstreamFetcher.reset()
        // 熔断状态随隧道停止清零，避免重启后旧 host 仍被透传/试探名额被占。
        Self.circuitBreaker.reset()
        ScriptRunner.resetVM()
    }

    private func acceptLoop(listenFD fd: Int32) {
        while true {
            lock.lock()
            let alive = running
            lock.unlock()
            guard alive else { return }
            // 先占名额再 accept：名额满时新连接留在 listen backlog 排队，
            // 而不是 accept 后阻塞 acceptLoop 让后续连接全部挂起（假断开）。
            Self.slots.wait()
            lock.lock(); let stillAlive = running; lock.unlock()
            guard stillAlive else { Self.slots.signal(); return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                Self.slots.signal()
                if alive { usleep(50_000) }
                continue
            }
            setNoSigPipe(client)
            Self.connectCounterLock.lock(); Self.activeSlots += 1; Self.connectCounterLock.unlock()
            Thread.detachNewThread { [weak self] in
                defer {
                    close(client)
                    Self.connectCounterLock.lock(); Self.activeSlots -= 1; Self.connectCounterLock.unlock()
                    Self.slots.signal()
                }
                autoreleasepool {
                    self?.handle(clientFD: client)
                }
            }
        }
    }

    // MARK: 连接处理

    private static func parseConnectTarget(_ target: String) -> (host: String, port: Int) {
        if target.hasPrefix("["), let closeBracket = target.firstIndex(of: "]") {
            let host = String(target[target.index(after: target.startIndex)..<closeBracket]).lowercased()
            let after = target[target.index(after: closeBracket)...]
            if after.hasPrefix(":"), let p = Int(after.dropFirst()) {
                return (host, p)
            }
            return (host, 443)
        }
        if let lastColon = target.lastIndex(of: ":"),
           let p = Int(target[target.index(after: lastColon)...]) {
            return (String(target[..<lastColon]).lowercased(), p)
        }
        return (target.lowercased(), 443)
    }

    private func handle(clientFD: Int32) {
        setTimeout(clientFD, seconds: 30)
        let reader = SocketReader(fd: clientFD)
        guard let headerBlock = reader.readHeaderBlock(),
              let request = HTTPMessage.parse(headerBlock) else { return }

        if request.method == "CONNECT" {
            let parsed = Self.parseConnectTarget(request.target)
            let host = parsed.host
            // 采样日志（每 20 条记 1 条）：假断开定案用，看 CONNECT 量与名额占用。
            Self.connectCounterLock.lock()
            Self.connectCounter += 1
            let connectSeq = Self.connectCounter
            let slotsUsed = Self.activeSlots
            Self.connectCounterLock.unlock()
            if connectSeq % 20 == 1 {
                TunnelLog.log("[mitm] CONNECT #\(connectSeq) host=\(host) slots占用=\(slotsUsed)/\(Self.slotsTotal)")
            }
            let targetPort = parsed.port
            if ModuleEngine.hostnameMatches(host, patterns: mitmHostnames),
               Self.circuitBreaker.shouldBypass(host: host) {
                TunnelLog.logDeduped(
                    key: "breaker-bypass|\(host)",
                    "[mitm] 熔断透传 host=\(host)（冷却期内不解密，先保证能用）")
                handlePassthrough(
                    clientFD: clientFD, reader: reader,
                    connectTarget: request.target)
            } else if ModuleEngine.hostnameMatches(host, patterns: mitmHostnames) {
                handleMITM(clientFD: clientFD, reader: reader, host: host, port: targetPort)
            } else {
                handlePassthrough(
                    clientFD: clientFD, reader: reader,
                    connectTarget: request.target)
            }
        } else {
            handlePlainHTTP(clientFD: clientFD, reader: reader, request: request)
        }
    }

    private func handlePassthrough(clientFD: Int32, reader: SocketReader, connectTarget: String) {
        guard let upstream = connectUpstreamProxy() else { return }
        defer { close(upstream) }
        let connectRequest = "CONNECT \(connectTarget) HTTP/1.1\r\nHost: \(connectTarget)\r\n\r\n"
        guard sendAll(upstream, Data(connectRequest.utf8)) else { return }
        let upstreamReader = SocketReader(fd: upstream)
        guard let response = upstreamReader.readHeaderBlock(),
              ConnectResponse.statusCode(headerBlock: response) == 200 else {
            TunnelLog.log("[mitm] 透传上游 CONNECT 失败 target=\(connectTarget)")
            return
        }
        guard sendAll(clientFD, Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        else { return }
        if !upstreamReader.buffered.isEmpty {
            _ = sendAll(clientFD, upstreamReader.buffered)
        }
        if !reader.buffered.isEmpty {
            _ = sendAll(upstream, reader.buffered)
        }
        splice(clientFD, upstream)
    }

    private func handlePlainHTTP(clientFD: Int32, reader: SocketReader, request: HTTPMessage) {
        var url = request.target
        switch ModuleEngine.urlAction(for: url, modules: config.modules) {
        case .reject:
            _ = sendAll(clientFD, HTTPMessage.simpleResponse(status: 404, body: Data()))
            logCapture(method: request.method, url: url, status: 404, bytes: 0, applied: ["url-reject"])
            return
        case .rejectDict:
            _ = sendAll(clientFD, HTTPMessage.simpleResponse(status: 200, body: Data("{}".utf8), contentType: "application/json"))
            logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-dict"])
            return
        case .rejectArray:
            _ = sendAll(clientFD, HTTPMessage.simpleResponse(status: 200, body: Data("[]".utf8), contentType: "application/json"))
            logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-array"])
            return
        case .redirect(let location):
            _ = sendAll(clientFD, HTTPMessage.redirectResponse(location: location))
            logCapture(method: request.method, url: url, status: 302, bytes: 0, applied: ["url-redirect"])
            return
        case .pass:
            break
        }
        guard let upstream = connectUpstreamProxy() else { return }
        defer { close(upstream) }
        var forwarded = request
        forwarded.headers.removeAll { $0.name.lowercased() == "accept-encoding" }
        forwarded.headers.append(("Accept-Encoding", "identity"))
        var body = reader.readBody(headers: request.headers, isRequest: true)
        let requestApplied = applyRequestScripts(
            url: url, method: request.method,
            headers: &forwarded.headers, body: &body, newURL: &url)
        if url != request.target {
            forwarded.target = url
            forwarded.startLine = "\(request.method) \(url) HTTP/1.1"
        }
        if !requestApplied.isEmpty {
            TunnelLog.log("[mitm] 请求脚本改写 \(SensitiveMasker.maskText(url)) [\(requestApplied.joined(separator: ","))]")
        }
        // 与 MITM 改写路径一致：转发前删逐跳头，Content-Length 由 serialized 按实际 body 重算，
        // 避免脚本改 body 后旧长度不一致、或 Connection/Transfer-Encoding 引发上游复用错位。
        forwarded.headers.removeAll {
            ["content-length", "transfer-encoding", "connection"]
                .contains($0.name.lowercased())
        }
        guard sendAll(upstream, forwarded.serialized(body: body, isResponse: false)) else { return }
        let upstreamReader = SocketReader(fd: upstream)
        guard let responseBlock = upstreamReader.readHeaderBlock(),
              var response = HTTPMessage.parse(responseBlock) else { return }
        var responseBody = upstreamReader.readBody(headers: response.headers, isRequest: false)
        let applied = rewriteResponse(
            url: url, requestMethod: request.method, requestHeaders: forwarded.headers,
            response: &response, body: &responseBody)
        // 同上：删逐跳头后按实际 body 重算 Content-Length；本路径单请求后即关连接，
        // 明示 Connection: close 防客户端误以为可复用。
        response.headers.removeAll {
            ["content-length", "transfer-encoding", "connection"]
                .contains($0.name.lowercased())
        }
        response.headers.append(("Connection", "close"))
        _ = sendAll(clientFD, response.serialized(body: responseBody, isResponse: true))
        logCapture(method: request.method, url: url, status: response.statusCode,
                   bytes: responseBody.count, applied: applied, sampleBody: responseBody,
                   contentType: response.header("content-type") ?? "")
    }

    /// MSG_PEEK 窥探 ClientHello 的 ALPN 列表（不消费数据），握手失败时定位原因。
    static func peekClientHelloALPN(fd: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buffer, buffer.count, Int32(MSG_PEEK))
        guard n > 43 else { return "未知" }
        let bytes = Array(buffer[..<n])
        // TLS record(5) + handshake(4) + version(2) + random(32)
        var i = 5 + 4 + 2 + 32
        func u8() -> Int? {
            guard i < bytes.count else { return nil }
            defer { i += 1 }
            return Int(bytes[i])
        }
        func u16() -> Int? {
            guard i + 1 < bytes.count else { return nil }
            defer { i += 2 }
            return Int(bytes[i]) << 8 | Int(bytes[i + 1])
        }
        guard let sessionLength = u8() else { return "未知" }
        i += sessionLength
        guard let cipherLength = u16() else { return "未知" }
        i += cipherLength
        guard let compressionLength = u8() else { return "未知" }
        i += compressionLength
        guard let extensionsLength = u16() else { return "无扩展" }
        let extensionsEnd = min(bytes.count, i + extensionsLength)
        while i + 4 <= extensionsEnd {
            guard let type = u16(), let length = u16() else { break }
            let valueStart = i
            if type == 16 {  // ALPN
                var j = valueStart + 2
                var protocols: [String] = []
                while j < valueStart + length {
                    let protoLength = Int(bytes[j])
                    j += 1
                    guard j + protoLength <= bytes.count else { break }
                    protocols.append(String(
                        bytes: bytes[j..<(j + protoLength)], encoding: .utf8) ?? "?")
                    j += protoLength
                }
                return protocols.isEmpty ? "空" : protocols.joined(separator: ",")
            }
            i = valueStart + length
        }
        return "无ALPN"
    }

    /// 判断 URL 是否命中任何响应脚本或 Body Rewrite；未命中（如 videoplayback 视频流）走流式透传，绝不整包缓冲。
    private func needsResponseRewrite(url: String) -> Bool {
        for module in config.modules {
            for script in module.scripts where script.type == "http-response" {
                if ModuleEngine.regexMatches(script.pattern, url) {
                    return true
                }
            }
            for br in module.bodyRewrites {
                if ModuleEngine.regexMatches(br.pattern, url) {
                    return true
                }
            }
        }
        return false
    }

    private func handleMITM(clientFD: Int32, reader: SocketReader, host: String, port: Int) {
        guard let identity = leafIdentity(for: host) else {
            TunnelLog.log("[mitm] \(host) 叶子证书签发失败，连接关闭")
            return
        }
        guard sendAll(clientFD, Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        else { return }
        let offeredALPN = Self.peekClientHelloALPN(fd: clientFD)
        let tls = TLSConnection(fd: clientFD, isServer: true)
        let caCertificate = SecCertificateCreateWithData(
            nil, config.ca.certificateDER as CFData)
        guard tls.startServer(identity: identity, chain: caCertificate) else {
            TunnelLog.logDeduped(
                key: "tls-handshake|\(host)",
                "[mitm] \(host) TLS 握手失败 server=true（客户端→MITM 方向），客户端 ALPN=\(offeredALPN)（h2-only 说明客户端不接受 http/1.1 降级；含 http/1.1 则查 CA 信任，勿凭此断言证书绑定）")
            tls.close()
            return
        }
        defer { tls.close() }
        // 注意：绝不把 CONNECT 阶段误预读的明文/密文塞进解密后的 TLSReader
        let tlsReader = TLSReader(tls: tls, initial: Data())
        while true {
            let shouldContinue: Bool = autoreleasepool {
                guard let headerBlock = tlsReader.readHeaderBlock(),
                      var request = HTTPMessage.parse(headerBlock) else { return false }
                let path = request.target
                let portSuffix = (port == 443) ? "" : ":\(port)"
                var url = "https://\(host)\(portSuffix)\(path)"
                var requestBody = tlsReader.readBody(headers: request.headers, isRequest: true)
                let clientClose = (request.header("connection") ?? "")
                    .lowercased().contains("close")

                switch ModuleEngine.urlAction(for: url, modules: config.modules) {
                case .reject:
                    _ = tls.write(HTTPMessage.simpleResponse(status: 404, body: Data()))
                    logCapture(method: request.method, url: url, status: 404, bytes: 0, applied: ["url-reject"])
                    return !clientClose
                case .rejectDict:
                    _ = tls.write(HTTPMessage.simpleResponse(status: 200, body: Data("{}".utf8), contentType: "application/json"))
                    logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-dict"])
                    return !clientClose
                case .rejectArray:
                    _ = tls.write(HTTPMessage.simpleResponse(status: 200, body: Data("[]".utf8), contentType: "application/json"))
                    logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-array"])
                    return !clientClose
                case .redirect(let location):
                    _ = tls.write(HTTPMessage.redirectResponse(location: location))
                    logCapture(method: request.method, url: url, status: 302, bytes: 0, applied: ["url-redirect"])
                    return !clientClose
                case .pass:
                    break
                }

                let requestApplied = applyRequestScripts(
                    url: url, method: request.method,
                    headers: &request.headers, body: &requestBody,
                    newURL: &url)
                if !requestApplied.isEmpty {
                    TunnelLog.log("[mitm] 请求脚本改写 \(SensitiveMasker.maskText(url)) [\(requestApplied.joined(separator: ","))]")
                    if let comps = URLComponents(string: url) {
                        var target = comps.path.isEmpty ? "/" : comps.path
                        if let query = comps.query { target += "?\(query)" }
                        request.target = target
                        request.startLine = "\(request.method) \(target) HTTP/1.1"
                        if let newHost = comps.host, newHost != host {
                            request.headers.removeAll { $0.name.lowercased() == "host" }
                            request.headers.append(("Host", newHost))
                        }
                    }
                }

                let originalRequestHeaders = request.headers
                // 上游：URLSession 经 mihomo 入站 HTTP CONNECT 代理发 HTTPS。
                request.headers.removeAll {
                    ["accept-encoding", "proxy-connection", "connection",
                     "host", "content-length", "transfer-encoding"]
                        .contains($0.name.lowercased())
                }

                // 未命中任何响应脚本/Body 改写（例如 videoplayback 大视频分片）：直接流式透传，不整包进内存。
                if !needsResponseRewrite(url: url) {
                    let pathOnly = url.split(separator: "?", maxSplits: 1).first
                        .map(String.init) ?? url
                    TunnelLog.logDeduped(
                        key: "resp-stream|\(pathOnly)",
                        "[mitm] 流式透传 \(pathOnly)（无响应脚本命中，不整包缓冲）")
                    let streamOutcome = UpstreamFetcher.stream(
                        url: url, method: request.method,
                        headers: request.headers, body: requestBody,
                        proxyPort: config.upstreamPort,
                        onResponse: { httpResp in
                            var head = "HTTP/1.1 \(httpResp.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: httpResp.statusCode))\r\n"
                            for (k, v) in httpResp.allHeaderFields {
                                let name = String(describing: k)
                                let lower = name.lowercased()
                                if lower == "content-encoding" || lower == "transfer-encoding"
                                    || lower == "connection" || lower == "content-length" {
                                    continue
                                }
                                head += "\(name): \(String(describing: v))\r\n"
                            }
                            let noBodyStatus = (100...199).contains(httpResp.statusCode)
                                || httpResp.statusCode == 204 || httpResp.statusCode == 304
                                || request.method.uppercased() == "HEAD"
                            if noBodyStatus {
                                head += "Connection: \(clientClose ? "close" : "keep-alive")\r\n\r\n"
                            } else {
                                head += "Transfer-Encoding: chunked\r\nConnection: \(clientClose ? "close" : "keep-alive")\r\n\r\n"
                            }
                            return tls.write(Data(head.utf8))
                        },
                        onChunk: { chunk in
                            guard !chunk.isEmpty else { return true }
                            return tls.writeChunk(chunk)
                        },
                        onFinish: { httpResp in
                            let noBodyStatus = (100...199).contains(httpResp.statusCode)
                                || httpResp.statusCode == 204 || httpResp.statusCode == 304
                                || request.method.uppercased() == "HEAD"
                            if noBodyStatus { return true }
                            return tls.write(Data("0\r\n\r\n".utf8))
                        }
                    )
                    if !streamOutcome.succeeded {
                        if !streamOutcome.headersSent {
                            TunnelLog.logDeduped(
                                key: "upstream-fail|\(host)",
                                "[mitm] \(host) 上游流式 HTTPS 失败 server=false")
                            if let notice = Self.circuitBreaker.recordFailure(host: host) {
                                TunnelLog.log(notice)
                            }
                        }
                        return false
                    }
                    Self.circuitBreaker.recordSuccess(host: host)
                    return !clientClose
                }

                // 持锁跨越 fetch → rewriteResponse → tls.write，避免多条大响应体堆积在 ScriptRunner 锁前冲爆 50 MiB。
                Self.fetchSemaphore.wait()
                defer { Self.fetchSemaphore.signal() }
                guard let fetched = UpstreamFetcher.fetch(
                    url: url, method: request.method,
                    headers: request.headers, body: requestBody,
                    proxyPort: config.upstreamPort) else {
                    TunnelLog.logDeduped(
                        key: "upstream-fail|\(host)",
                        "[mitm] \(host) 上游 HTTPS 请求失败 server=false（MITM→上游方向，已重试 1 次仍失败）")
                    if let notice = Self.circuitBreaker.recordFailure(host: host) {
                        TunnelLog.log(notice)
                    }
                    return false
                }
                Self.circuitBreaker.recordSuccess(host: host)
                var response = fetched.message
                var responseBody = fetched.body

                let applied = rewriteResponse(
                    url: url, requestMethod: request.method,
                    requestHeaders: originalRequestHeaders,
                    response: &response, body: &responseBody)
                response.headers.removeAll {
                    ["content-encoding", "transfer-encoding", "connection", "content-length"]
                        .contains($0.name.lowercased())
                }
                response.headers.append(("Connection", clientClose ? "close" : "keep-alive"))
                // 响应头与响应体分段直写，避免把数 MB protobuf 再整体拷贝一遍。
                let headerBytes = response.serializedHeaderBlock(
                    bodyLength: responseBody.count, isResponse: true)
                guard tls.write(headerBytes),
                      (responseBody.isEmpty || tls.write(responseBody)) else { return false }
                logCapture(method: request.method, url: url, status: response.statusCode,
                           bytes: responseBody.count, applied: applied,
                           sampleBody: responseBody,
                           contentType: response.header("content-type") ?? "")
                return !clientClose
            }
            if !shouldContinue { return }
        }
    }

    // MARK: 改写与脚本

    /// 转发前运行 http-request 脚本，可改 URL/请求头/请求体；失败保留原请求。
    private func applyRequestScripts(
        url: String, method: String,
        headers: inout [(name: String, value: String)],
        body: inout Data, newURL: UnsafeMutablePointer<String>? = nil
    ) -> [String] {
        var applied: [String] = []
        var currentURL = url
        for module in config.modules {
            for script in module.scripts
            where script.kind == "request" && !script.code.isEmpty
                && ModuleEngine.regexMatches(script.pattern, currentURL) {
                // 请求体若是 gzip，脚本解 protobuf 会失败（首字节 0x1f = wire type 7）
                let isGzip = headers.contains { header in
                    header.name.lowercased() == "content-encoding"
                        && header.value.lowercased().split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .contains("gzip")
                }
                if isGzip, !body.isEmpty {
                    if let plain = Self.gunzip(body) {
                        body = plain
                        headers.removeAll { $0.name.lowercased() == "content-encoding" }
                    } else {
                        // 解压失败或超 8MB 上限：放弃本脚本改写，gzip 原文原样转发（fail-open），
                        // 不拿压缩字节硬跑脚本以免改坏请求。
                        TunnelLog.log("[mitm] 请求体 gzip 解压失败或超限 \(body.count)B，跳过脚本 \(script.name) 走原文")
                        continue
                    }
                }
                if let result = ScriptRunner.runRequest(
                    script: script, url: currentURL, method: method,
                    headers: headers, body: body) {
                    currentURL = result.url
                    headers = result.headers
                    body = result.body
                    applied.append("\(module.name) req-script \(script.name)")
                } else {
                    TunnelLog.log("[mitm] 请求脚本 \(script.name) 执行失败或未调用 $done，保留原请求")
                }
            }
        }
        newURL?.pointee = currentURL
        return applied
    }

    /// 解压/脚本输出上限 8MB（与 readBody 的 maxBodyBytes 一致），超限放弃改写走原文。
    private static let maxDecodedBytes = 8 * 1024 * 1024

    /// 去掉 gzip 头尾后按 raw deflate 流式解压（不支持多成员）。
    /// 输出超 maxDecodedBytes 立即放弃返回 nil——不用 NSData.decompressed 全量分配，
    /// 防高压缩比请求体（zip bomb）在检查大小前就冲爆扩展内存。
    private static func gunzip(_ data: Data) -> Data? {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 0x04 != 0 {
            guard i + 2 <= b.count else { return nil }
            i += 2 + Int(b[i]) + Int(b[i + 1]) * 256
        }
        for bit in [UInt8(0x08), 0x10] where flags & bit != 0 {
            while i < b.count && b[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 0x02 != 0 { i += 2 }
        guard i <= b.count - 8 else { return nil }
        let deflate = Array(b[i..<(b.count - 8)])
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil)
        guard compression_stream_init(
            &stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }
        var output = Data()
        var outBuffer = [UInt8](repeating: 0, count: 64 * 1024)
        var status = COMPRESSION_STATUS_OK
        deflate.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else {
                status = COMPRESSION_STATUS_ERROR
                return
            }
            stream.src_ptr = srcBase
            stream.src_size = src.count
            while status == COMPRESSION_STATUS_OK {
                let produced: Int = outBuffer.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return 0 }
                    stream.dst_ptr = dstBase
                    stream.dst_size = dst.count
                    status = compression_stream_process(
                        &stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    return dst.count - stream.dst_size
                }
                if produced > 0 {
                    // 先查上限再 append，output 峰值不超过上限 + 一片输出缓冲。
                    guard output.count + produced <= maxDecodedBytes else {
                        TunnelLog.log("[mitm] gzip 解压输出超 \(maxDecodedBytes / 1024 / 1024)MB 上限，放弃改写走原文（压缩体 \(data.count)B）")
                        status = COMPRESSION_STATUS_ERROR
                        return
                    }
                    output.append(contentsOf: outBuffer[..<produced])
                }
                if status == COMPRESSION_STATUS_OK && produced == 0 {
                    // 输入已喂完仍未 END 且无产出：数据截断/损坏，避免死循环。
                    status = COMPRESSION_STATUS_ERROR
                }
            }
        }
        guard status == COMPRESSION_STATUS_END else { return nil }
        return output
    }

    private func rewriteResponse(
        url: String,
        requestMethod: String,
        requestHeaders: [(name: String, value: String)],
        response: inout HTTPMessage,
        body: inout Data
    ) -> [String] {
        var applied: [String] = []
        let contentType = (response.header("content-type") ?? "").lowercased()
        let responseScripts = config.modules.flatMap { $0.scripts }
            .filter { $0.type == "http-response" }
        let matchedScripts = responseScripts.filter {
            ModuleEngine.regexMatches($0.pattern, url)
        }
        if matchedScripts.isEmpty {
            let pathOnly = url.split(separator: "?", maxSplits: 1).first
                .map(String.init) ?? url
            TunnelLog.logDeduped(
                key: "resp-script-nomatch|\(pathOnly)",
                "[mitm] 无响应脚本命中 \(pathOnly)"
                + "（已加载响应脚本 \(responseScripts.count) 个）")
        }

        func applyScriptOutcome(
            _ outcome: ScriptRunner.ResponseOutcome,
            moduleName: String,
            scriptName: String
        ) {
            var changed = false
            if let newBody = outcome.body, newBody != body {
                body = newBody
                changed = true
            }
            if let newStatus = outcome.status, newStatus > 0, newStatus != response.statusCode {
                response.statusCode = newStatus
                response.startLine = "HTTP/1.1 \(newStatus) \(HTTPURLResponse.localizedString(forStatusCode: newStatus))"
                changed = true
            }
            if let newHeaders = outcome.headers {
                response.headers = newHeaders
                changed = true
            }
            if changed {
                applied.append("\(moduleName) script \(scriptName)")
            }
        }

        // 1) binary-body-mode 响应脚本：不看 content-type，protobuf 也跑。
        for module in config.modules {
            for script in module.scripts
            where script.type == "http-response" && script.binaryBody
                && ModuleEngine.regexMatches(script.pattern, url) {
                guard !script.code.isEmpty else {
                    TunnelLog.logDeduped(
                        key: "resp-script-empty|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中但没有内嵌代码（远程脚本下载失败），跳过")
                    continue
                }
                guard body.count <= 4 * 1024 * 1024 else {
                    TunnelLog.logDeduped(
                        key: "resp-script-large|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 跳过：响应体 \(body.count)B 超过 4MB 上限")
                    continue
                }
                TunnelLog.logDeduped(
                    key: "resp-script-hit|\(script.name)",
                    "[mitm] 响应脚本 \(script.name) 命中 content-type=\(contentType) \(body.count)B binary=true")
                if let outcome = ScriptRunner.runBinary(
                    script: script, url: url,
                    requestMethod: requestMethod,
                    requestHeaders: requestHeaders,
                    status: response.statusCode,
                    headers: response.headers, body: body) {
                    applyScriptOutcome(outcome, moduleName: module.name, scriptName: script.name)
                } else {
                    TunnelLog.log("[mitm] 二进制脚本 \(script.name) 执行失败或未调用 $done，保留原响应")
                }
            }
        }

        // 2) Body Rewrite：只对文本响应（二进制 content-type 直接跳过，
        // 避免对几百 KB protobuf 做整包 UTF-8 转换尝试）。
        let binaryContentType = contentType.contains("protobuf")
            || contentType.contains("octet-stream")
            || contentType.contains("yt-ump")
            || contentType.hasPrefix("video/")
            || contentType.hasPrefix("audio/")
            || contentType.hasPrefix("image/")
        if !binaryContentType, body.count <= 2 * 1024 * 1024,
           let text = String(data: body, encoding: .utf8) {
            let result = ModuleEngine.applyBodyRewrites(
                url: url, body: text, modules: config.modules)
            if !result.applied.isEmpty {
                body = Data(result.body.utf8)
                applied += result.applied
            }
        }

        // 3) 普通 http-response 脚本：文本响应走文本模式；命中二进制响应
        //    （如 youtubei protobuf）时自动按 binary 模式执行。
        for module in config.modules {
            for script in module.scripts
            where script.type == "http-response" && !script.binaryBody
                && ModuleEngine.regexMatches(script.pattern, url) {
                guard !script.code.isEmpty else {
                    TunnelLog.logDeduped(
                        key: "resp-script-empty|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中但没有内嵌代码（远程脚本下载失败），跳过")
                    continue
                }
                guard body.count <= 4 * 1024 * 1024 else {
                    TunnelLog.logDeduped(
                        key: "resp-script-large|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 跳过：响应体 \(body.count)B 超过 4MB 上限")
                    continue
                }
                if !binaryContentType, body.count <= 2 * 1024 * 1024,
                   let text = String(data: body, encoding: .utf8) {
                    TunnelLog.logDeduped(
                        key: "resp-script-hit|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中 content-type=\(contentType) \(body.count)B binary=false")
                    if let outcome = ScriptRunner.run(
                        script: script, url: url,
                        requestMethod: requestMethod,
                        requestHeaders: requestHeaders,
                        status: response.statusCode,
                        headers: response.headers, body: text) {
                        applyScriptOutcome(outcome, moduleName: module.name, scriptName: script.name)
                    } else {
                        TunnelLog.log("[mitm] 脚本 \(script.name) 执行失败或未调用 $done，保留原响应")
                    }
                } else {
                    TunnelLog.logDeduped(
                        key: "resp-script-hit|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中 content-type=\(contentType) \(body.count)B binary=auto（二进制响应自动按 binary 执行）")
                    if let outcome = ScriptRunner.runBinary(
                        script: script, url: url,
                        requestMethod: requestMethod,
                        requestHeaders: requestHeaders,
                        status: response.statusCode,
                        headers: response.headers, body: body) {
                        applyScriptOutcome(outcome, moduleName: module.name, scriptName: script.name)
                    } else {
                        TunnelLog.log("[mitm] 脚本 \(script.name) 执行失败或未调用 $done，保留原响应")
                    }
                }
            }
        }
        return applied
    }

    private func logCapture(
        method: String, url: String, status: Int, bytes: Int,
        applied: [String], sampleBody: Data? = nil, contentType: String = ""
    ) {
        var line = "[mitm] \(method) \(SensitiveMasker.maskText(url)) -> \(status) \(bytes)B"
        if !applied.isEmpty {
            line += " 改写[\(applied.joined(separator: ","))]"
        }
        // 给 agent 写模块用的响应样本：文本给脱敏样本，二进制/非 JSON 给
        // protobuf 直方图 + hex 前缀（不被 content-type 变体挡住）。
        if let sampleBody {
            line += CaptureSample.describe(body: sampleBody, contentType: contentType)
        }
        TunnelLog.log(line)
    }

    /// 顶层 protobuf 字段直方图（字段号:次数/总字节），供 AI 判断广告字段位置。
    static func protobufFieldHistogram(_ data: Data) -> String {
        CaptureSample.protobufFieldHistogram(data)
    }

    // MARK: 叶子证书

    /// 若 host 命中通配 MITM 规则（如 *.googlevideo.com），统一签一张通配叶子证书复用，
    /// 避免数百个 CDN 子域名塞爆 Keychain 与 identityCache。
    private func certSubject(for host: String) -> String {
        let lower = host.lowercased()
        let parts = lower.split(separator: ".")
        if parts.count >= 3 {
            let parent = parts.dropFirst().joined(separator: ".")
            let wildcard = "*.\(parent)"
            if mitmHostnames.contains(where: { $0.lowercased() == wildcard }) {
                return wildcard
            }
        }
        return lower
    }

    private func leafIdentity(for host: String) -> SecIdentity? {
        let subject = certSubject(for: host)
        identityLock.lock()
        defer { identityLock.unlock() }
        if let cached = identityCache[subject] {
            return cached
        }
        if sharedLeafKeyPair == nil {
            sharedLeafKeyPair = CertificateFactory.generateECKeyPair()
        }
        guard let leaf = CertificateFactory.makeLeaf(
            host: subject, ca: config.ca, sharedKeyPair: sharedLeafKeyPair),
              let identity = CertificateFactory.identity(
                certificateDER: leaf.certificateDER,
                privateKey: leaf.privateKey,
                label: "mengyu-mitm-\(subject)") else { return nil }
        if identityCache.count >= Self.maxCachedIdentities, let oldest = identityOrder.first {
            identityOrder.removeFirst()
            identityCache.removeValue(forKey: oldest)
        }
        identityCache[subject] = identity
        identityOrder.append(subject)
        return identity
    }

    // MARK: 套接字工具

    private func connectUpstreamProxy() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        setNoSigPipe(fd)
        setTimeout(fd, seconds: 30)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(config.upstreamPort).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    /// 单线程 poll 双向转发，避免每条透传连接额外拉起 2 条系统线程和 64KB 缓冲。
    /// 空闲超时 300 秒：双向均无数据活动达上限则关闭两端，防僵尸连接长期占用 slots 名额；
    /// 任一方向有数据即刷新计时，长连接（WebSocket 等）不受影响。
    private func splice(_ a: Int32, _ b: Int32) {
        let idleTimeoutSeconds: TimeInterval = 300
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var aClosed = false
        var bClosed = false
        var lastActivity = Date()
        while !aClosed || !bClosed {
            var pfds: [pollfd] = []
            if !aClosed { pfds.append(pollfd(fd: a, events: Int16(POLLIN), revents: 0)) }
            if !bClosed { pfds.append(pollfd(fd: b, events: Int16(POLLIN), revents: 0)) }
            let rc = pfds.withUnsafeMutableBufferPointer { ptr -> Int32 in
                guard let base = ptr.baseAddress else { return -1 }
                return poll(base, nfds_t(ptr.count), 30_000)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 {
                if Date().timeIntervalSince(lastActivity) >= idleTimeoutSeconds {
                    shutdown(a, SHUT_RDWR)
                    shutdown(b, SHUT_RDWR)
                    return
                }
                continue
            }
            for pfd in pfds {
                if pfd.revents == 0 { continue }
                let from = pfd.fd
                let to = (from == a) ? b : a
                let n = recv(from, &buffer, buffer.count, 0)
                if n <= 0 {
                    if from == a { aClosed = true } else { bClosed = true }
                    shutdown(to, SHUT_WR)
                    continue
                }
                lastActivity = Date()
                var sent = 0
                let ok = buffer.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    while sent < n {
                        let m = send(to, base.advanced(by: sent), n - sent, 0)
                        if m <= 0 { return false }
                        sent += m
                    }
                    return true
                }
                if !ok {
                    return
                }
            }
        }
    }
}

enum MITMError: LocalizedError {
    case socket(String)
    var errorDescription: String? {
        switch self { case .socket(let m): return m }
    }
}

func setNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

func setTimeout(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

@discardableResult
func sendAll(_ fd: Int32, _ data: Data) -> Bool {
    var sent = 0
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return data.isEmpty }
        while sent < data.count {
            let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
}

// MARK: - HTTP 报文

struct HTTPMessage {
    var startLine: String
    var method: String = ""
    var target: String = ""
    var statusCode: Int = 0
    var headers: [(name: String, value: String)] = []

    func header(_ name: String) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    static func parse(_ block: String) -> HTTPMessage? {
        let lines = block.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { return nil }
        var message = HTTPMessage(startLine: first)
        let parts = first.split(separator: " ", maxSplits: 2).map(String.init)
        if first.hasPrefix("HTTP/") {
            message.statusCode = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        } else if parts.count >= 2 {
            message.method = parts[0]
            message.target = parts[1]
        }
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            message.headers.append((name, value))
        }
        return message
    }

    func serializedHeaderBlock(bodyLength: Int, isResponse: Bool = false) -> Data {
        var out = startLine + "\r\n"
        var hasLength = false
        for header in headers {
            if header.name.lowercased() == "content-length" { hasLength = true }
            if header.name.lowercased() == "transfer-encoding" { continue }
            out += "\(header.name): \(header.value)\r\n"
        }
        let noBodyStatus = isResponse && ((100...199).contains(statusCode) || statusCode == 204 || statusCode == 304)
        if !hasLength && !noBodyStatus && (isResponse || bodyLength > 0) {
            out += "Content-Length: \(bodyLength)\r\n"
        }
        out += "\r\n"
        return Data(out.utf8)
    }

    func serialized(body: Data, isResponse: Bool = false) -> Data {
        let headerBytes = serializedHeaderBlock(bodyLength: body.count, isResponse: isResponse)
        if body.isEmpty { return headerBytes }
        var result = Data(capacity: headerBytes.count + body.count)
        result.append(headerBytes)
        result.append(body)
        return result
    }

    static func simpleResponse(status: Int, body: Data, contentType: String = "text/plain") -> Data {
        let reason = status == 404 ? "Not Found" : "OK"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
        return Data(head.utf8) + body
    }

    static func redirectResponse(location: String) -> Data {
        Data("HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n".utf8)
    }
}

protocol ByteReader: AnyObject {
    var buffered: Data { get set }
    func readMore() -> Bool
}

extension ByteReader {
    func readHeaderBlock() -> String? {
        let delimiter = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffered.range(of: delimiter) {
                let head = buffered[..<range.lowerBound]
                buffered = Data(buffered[range.upperBound...])
                return String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1)
            }
            if buffered.count > 64 * 1024 { return nil }
            if !readMore() {
                return buffered.isEmpty ? nil : (String(data: buffered, encoding: .utf8) ?? String(data: buffered, encoding: .isoLatin1))
            }
        }
    }

    func readExact(_ count: Int) -> Data {
        while buffered.count < count {
            if !readMore() { break }
        }
        let take = min(count, buffered.count)
        let out = Data(buffered.prefix(take))
        buffered = Data(buffered.dropFirst(take))
        return out
    }

    func readLine() -> String? {
        // chunk-size / trailer 行上限 8KB：超限视为协议异常返回 nil 断开，
        // 防止对端不发 CRLF 无限灌数据把 buffered 撑爆扩展内存。
        let maxLineBytes = 8 * 1024
        let delimiter = Data("\r\n".utf8)
        while true {
            if let range = buffered.range(of: delimiter) {
                let line = buffered[..<range.lowerBound]
                guard line.count <= maxLineBytes else { return nil }
                buffered = Data(buffered[range.upperBound...])
                return String(data: line, encoding: .utf8) ?? String(data: line, encoding: .isoLatin1)
            }
            if buffered.count > maxLineBytes { return nil }
            if !readMore() { return nil }
        }
    }

    func readBody(headers: [(name: String, value: String)], isRequest: Bool = false) -> Data {
        let dict = Dictionary(headers.map { ($0.name.lowercased(), $0.value) },
                              uniquingKeysWith: { first, _ in first })
        // 请求体上限 1MB、响应 8MB：请求侧不在 fetchSemaphore 闸门内，
        // 20 条连接并发读请求体时 8MB×20 会顶爆 NE 50MB；超限部分丢弃保流对齐。
        let maxBodyBytes = isRequest ? 1 * 1024 * 1024 : 8 * 1024 * 1024
        if (dict["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            var body = Data()
            while let rawLine = readLine() {
                let sizeToken = rawLine.split(separator: ";", maxSplits: 1).first
                    .map(String.init) ?? rawLine
                guard let size = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16),
                      size >= 0 else { break }
                if size == 0 {
                    // 消费可选 trailer 直到空行
                    while let trailer = readLine(), !trailer.isEmpty {}
                    break
                }
                // 分段读单个 chunk：size 由对端声明、不可信，整块 readExact(size)
                // 会把任意大的 chunk 全量缓冲进内存。32KB 一片消费，
                // body 达上限后只丢弃不保存（仍读完保流对齐）。
                var remaining = size
                var chunkComplete = true
                while remaining > 0 {
                    let piece = readExact(min(remaining, 32 * 1024))
                    if piece.isEmpty {
                        chunkComplete = false
                        break
                    }
                    remaining -= piece.count
                    if body.count < maxBodyBytes {
                        let allow = min(piece.count, maxBodyBytes - body.count)
                        body.append(piece.prefix(allow))
                    }
                }
                _ = readExact(2) // CRLF
                if !chunkComplete { break }
            }
            return body
        }
        if let lengthText = dict["content-length"]?.trimmingCharacters(in: .whitespaces),
           let length = Int(lengthText), length >= 0 {
            if length == 0 { return Data() }
            if length <= maxBodyBytes {
                return readExact(length)
            }
            let captured = readExact(maxBodyBytes)
            // 消费剩余字节防止 keep-alive 流错位
            var remaining = length - captured.count
            while remaining > 0 {
                let skip = readExact(min(remaining, 32 * 1024))
                if skip.isEmpty { break }
                remaining -= skip.count
            }
            return captured
        }
        // RFC 9112：HTTP 请求无 Content-Length 且无 Transfer-Encoding 时，消息体长度为 0，严禁读到 EOF！
        if isRequest {
            return Data()
        }
        // 响应无长度：读到连接关闭
        var body = buffered
        buffered = Data()
        while readMore() {
            if body.count < maxBodyBytes {
                body.append(buffered.prefix(maxBodyBytes - body.count))
            }
            buffered = Data()
            if body.count >= maxBodyBytes { break }
        }
        return body
    }
}

final class SocketReader: ByteReader {
    let fd: Int32
    var buffered: Data = Data()
    init(fd: Int32) { self.fd = fd }
    func readMore() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { return false }
        buffered.append(contentsOf: buffer[..<n])
        return true
    }
}

final class TLSReader: ByteReader {
    let tls: TLSConnection
    var buffered: Data
    init(tls: TLSConnection, initial: Data = Data()) {
        self.tls = tls
        self.buffered = initial
    }
    func readMore() -> Bool {
        guard let data = tls.read(max: 32 * 1024), !data.isEmpty else { return false }
        buffered.append(data)
        return true
    }
}

// MARK: - SecureTransport 封装
//
// 新版 SDK 的 Swift 接口已移除 SecureTransport 声明，但 Security 框架二进制里
// 符号仍在（系统兼容保留）。用 @_silgen_name 直接声明 C 函数调用；
// MITM 默认关闭，只有用户开启改包时才会走到这里。

typealias SSLContextRef = UnsafeMutableRawPointer
typealias SSLReadFunc = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeMutablePointer<Int>) -> OSStatus
typealias SSLWriteFunc = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutablePointer<Int>) -> OSStatus

@_silgen_name("SSLCreateContext")
func stSSLCreateContext(_ allocator: UnsafeRawPointer?, _ side: Int32, _ type: Int32) -> SSLContextRef?
@_silgen_name("SSLSetIOFuncs")
@discardableResult
func stSSLSetIOFuncs(_ ctx: SSLContextRef, _ read: SSLReadFunc, _ write: SSLWriteFunc) -> OSStatus
@_silgen_name("SSLSetConnection")
@discardableResult
func stSSLSetConnection(_ ctx: SSLContextRef, _ connection: UnsafeMutableRawPointer) -> OSStatus
@_silgen_name("SSLSetCertificate")
@discardableResult
func stSSLSetCertificate(_ ctx: SSLContextRef, _ certs: CFArray) -> OSStatus
@_silgen_name("SSLSetALPNProtocols")
@discardableResult
func stSSLSetALPNProtocols(_ ctx: SSLContextRef, _ protocols: CFArray) -> OSStatus
@_silgen_name("SSLSetPeerDomainName")
@discardableResult
func stSSLSetPeerDomainName(_ ctx: SSLContextRef, _ name: UnsafePointer<CChar>, _ length: Int) -> OSStatus
@_silgen_name("SSLHandshake")
func stSSLHandshake(_ ctx: SSLContextRef) -> OSStatus
@_silgen_name("SSLRead")
func stSSLRead(_ ctx: SSLContextRef, _ data: UnsafeMutableRawPointer, _ length: Int, _ processed: UnsafeMutablePointer<Int>) -> OSStatus
@_silgen_name("SSLWrite")
func stSSLWrite(_ ctx: SSLContextRef, _ data: UnsafeRawPointer, _ length: Int, _ processed: UnsafeMutablePointer<Int>) -> OSStatus
@_silgen_name("SSLClose")
@discardableResult
func stSSLClose(_ ctx: SSLContextRef) -> OSStatus
@_silgen_name("CFRelease")
func stCFRelease(_ cf: UnsafeRawPointer)

private let errSSLWouldBlock: OSStatus = -9843
private let errSSLClosed: OSStatus = -9806
private let errSSLClosedGraceful: OSStatus = -9805

final class TLSConnection: @unchecked Sendable {
    private let fd: Int32
    private let isServer: Bool
    private let ioLock = NSLock()
    private var context: SSLContextRef?
    private var retainedSelf: Unmanaged<TLSConnection>?
    private var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    var lastIOErrno: Int32 = 0

    init(fd: Int32, isServer: Bool) {
        self.fd = fd
        self.isServer = isServer
    }

    deinit {
        if let context {
            stSSLClose(context)
            stCFRelease(context)
            self.context = nil
        }
    }

    func startServer(identity: SecIdentity, chain: SecCertificate? = nil) -> Bool {
        // kSSLServerSide = 0, kSSLStreamType = 0
        guard let ctx = stSSLCreateContext(nil, 0, 0) else { return false }
        ioLock.lock()
        context = ctx
        ioLock.unlock()
        var certificates: [Any] = [identity]
        if let chain { certificates.append(chain) }
        stSSLSetCertificate(ctx, certificates as CFArray)
        stSSLSetALPNProtocols(ctx, ["http/1.1"] as CFArray)
        return handshake(ctx)
    }

    func startClient(host: String) -> Bool {
        // kSSLClientSide = 1
        guard let ctx = stSSLCreateContext(nil, 1, 0) else { return false }
        ioLock.lock()
        context = ctx
        ioLock.unlock()
        host.withCString { cString in
            _ = stSSLSetPeerDomainName(ctx, cString, host.utf8.count)
        }
        stSSLSetALPNProtocols(ctx, ["http/1.1"] as CFArray)
        return handshake(ctx)
    }

    private func handshake(_ ctx: SSLContextRef) -> Bool {
        retainedSelf = Unmanaged.passRetained(self)
        stSSLSetConnection(ctx, retainedSelf!.toOpaque())
        stSSLSetIOFuncs(ctx, { connection, data, length in
            let conn = Unmanaged<TLSConnection>.fromOpaque(connection).takeUnretainedValue()
            let requested = length.pointee
            let n = recv(conn.fd, data, requested, 0)
            if n > 0 {
                length.pointee = n
                return n == requested ? errSecSuccess : errSSLWouldBlock
            }
            length.pointee = 0
            if n == 0 { return errSSLClosedGraceful }
            let code = errno
            conn.lastIOErrno = code
            if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
                return errSSLWouldBlock
            }
            return errSSLClosed
        }, { connection, data, length in
            let conn = Unmanaged<TLSConnection>.fromOpaque(connection).takeUnretainedValue()
            let requested = length.pointee
            let n = send(conn.fd, data, requested, 0)
            if n > 0 {
                length.pointee = n
                return n == requested ? errSecSuccess : errSSLWouldBlock
            }
            length.pointee = 0
            let code = errno
            conn.lastIOErrno = code
            if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
                return errSSLWouldBlock
            }
            return errSSLClosed
        })
        var status: OSStatus = errSSLWouldBlock
        var attempts = 0
        let deadline = Date().addingTimeInterval(35)
        while status == errSSLWouldBlock && Date() < deadline {
            status = stSSLHandshake(ctx)
            attempts += 1
            if status == errSSLWouldBlock {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLOUT), revents: 0)
                _ = poll(&pfd, 1, 1000)
            }
        }
        if status != errSecSuccess {
            TunnelLog.logDeduped(
                key: "tls-status|\(status)|\(isServer)",
                "[mitm] TLS 握手状态码 \(status) server=\(isServer) attempts=\(attempts) ioErrno=\(lastIOErrno)（server=false 为上游方向，server=true 为客户端方向）")
        }
        return status == errSecSuccess
    }

    func read(max: Int) -> Data? {
        let cap = min(max, readBuffer.count)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            var processed = 0
            let status: OSStatus
            let out: Data?
            ioLock.lock()
            guard let ctx = context else {
                ioLock.unlock()
                return nil
            }
            status = stSSLRead(ctx, &readBuffer, cap, &processed)
            out = processed > 0 ? Data(readBuffer[..<processed]) : nil
            ioLock.unlock()
            if let out { return out }
            if status == errSSLWouldBlock {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = poll(&pfd, 1, 1000)
                if rc < 0 && errno != EINTR { return nil }
                if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return nil }
                continue
            }
            return nil
        }
        return nil
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        if data.isEmpty { return true }
        var sent = 0
        let deadline = Date().addingTimeInterval(15)
        while sent < data.count {
            if Date() >= deadline { return false }
            var processed = 0
            let status: OSStatus
            ioLock.lock()
            guard let ctx = context else {
                ioLock.unlock()
                return false
            }
            status = data.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return errSecSuccess }
                return stSSLWrite(ctx, base.advanced(by: sent),
                                  data.count - sent, &processed)
            }
            ioLock.unlock()
            if processed > 0 { sent += processed }
            if status != errSecSuccess && status != errSSLWouldBlock {
                return sent == data.count
            }
            if processed == 0 && status == errSSLWouldBlock {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let rc = poll(&pfd, 1, 100)
                if rc < 0 && errno != EINTR { return false }
                if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
            }
        }
        return true
    }

    /// 零拷贝写 HTTP/1.1 chunked 帧（不把几十 KB 的 chunk 再整份复制到新 Data）。
    @discardableResult
    func writeChunk(_ chunk: Data) -> Bool {
        guard !chunk.isEmpty else { return true }
        let header = Data("\(String(chunk.count, radix: 16))\r\n".utf8)
        let trailer = Data("\r\n".utf8)
        return write(header) && write(chunk) && write(trailer)
    }

    func close() {
        ioLock.lock()
        if let ctx = context {
            self.context = nil
            stSSLClose(ctx)
            stCFRelease(ctx)
        }
        let retained = retainedSelf
        retainedSelf = nil
        ioLock.unlock()
        retained?.release()
    }
}


// MARK: - 上游 HTTPS（串行代理回调 URLSession 池 + mihomo CONNECT 代理，支持流式透传与受限缓冲）

enum UpstreamFetcher {
    struct Result {
        var message: HTTPMessage
        var body: Data
    }

    struct StreamOutcome {
        var succeeded: Bool
        var headersSent: Bool
    }

    private final class TaskState {
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var finished = false
        var response: HTTPURLResponse?
        var error: Error?
        // 缓冲模式（命中脚本/Body 改写，上限 3 MiB 严控 50 MiB 扩展峰值）
        var buffer = Data()
        let bufferCap: Int
        var bufferTruncated = false
        // 流式透传模式（未命中脚本：直接把分片写回客户端 TLS，绝不整包进内存）
        let isStreaming: Bool
        var headersSent = false
        var streamWriteFailed = false
        let onResponse: ((HTTPURLResponse) -> Bool)?
        let onChunk: ((Data) -> Bool)?
        let onFinish: ((HTTPURLResponse) -> Bool)?

        init(bufferCap: Int = 3 * 1024 * 1024) {
            self.bufferCap = bufferCap
            self.isStreaming = false
            self.onResponse = nil
            self.onChunk = nil
            self.onFinish = nil
        }

        init(
            onResponse: @escaping (HTTPURLResponse) -> Bool,
            onChunk: @escaping (Data) -> Bool,
            onFinish: @escaping (HTTPURLResponse) -> Bool
        ) {
            self.bufferCap = 0
            self.isStreaming = true
            self.onResponse = onResponse
            self.onChunk = onChunk
            self.onFinish = onFinish
        }

        func finish(error: Error?) {
            lock.lock()
            if !finished {
                finished = true
                self.error = error
                semaphore.signal()
            }
            lock.unlock()
        }
    }

    private final class MultiplexDelegate: NSObject, URLSessionDataDelegate {
        private let lock = NSLock()
        private var states: [Int: TaskState] = [:]

        func register(_ state: TaskState, for taskID: Int) {
            lock.lock()
            states[taskID] = state
            lock.unlock()
        }

        private func state(for taskID: Int) -> TaskState? {
            lock.lock()
            defer { lock.unlock() }
            return states[taskID]
        }

        func remove(for taskID: Int) -> TaskState? {
            lock.lock()
            defer { lock.unlock() }
            return states.removeValue(forKey: taskID)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let state = state(for: dataTask.taskIdentifier) else {
                completionHandler(.cancel)
                return
            }
            let http = response as? HTTPURLResponse
            state.response = http
            if state.isStreaming, let http, let onResponse = state.onResponse {
                let ok = onResponse(http)
                state.headersSent = ok
                if !ok {
                    state.streamWriteFailed = true
                    completionHandler(.cancel)
                    return
                }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            autoreleasepool {
                guard let state = state(for: dataTask.taskIdentifier) else { return }
                if state.isStreaming {
                    guard !state.streamWriteFailed, let onChunk = state.onChunk else { return }
                    if !onChunk(data) {
                        state.streamWriteFailed = true
                        dataTask.cancel()
                    }
                } else if state.buffer.count < state.bufferCap {
                    let remain = state.bufferCap - state.buffer.count
                    if data.count <= remain {
                        state.buffer.append(data)
                    } else {
                        state.buffer.append(data.prefix(remain))
                        state.bufferTruncated = true
                        dataTask.cancel()
                    }
                } else {
                    state.bufferTruncated = true
                    dataTask.cancel()
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            // 3xx 原样回给 App，不跟随
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            autoreleasepool {
                guard let state = remove(for: task.taskIdentifier) else { return }
                if state.isStreaming, error == nil, !state.streamWriteFailed,
                   let http = state.response, let onFinish = state.onFinish {
                    if !onFinish(http) {
                        state.streamWriteFailed = true
                    }
                }
                state.finish(error: error)
            }
        }
    }

    private struct PoolEntry {
        let session: URLSession
        let delegate: MultiplexDelegate
    }

    private static let poolLock = NSLock()
    private static var fetchPool: [Int: PoolEntry] = [:]
    private static var streamPools: [Int: [PoolEntry]] = [:]
    private static var streamShardCursor: Int = 0
    private static let streamShardCount = 3

    private static func makeSerialSession(
        proxyPort: Int,
        label: String,
        resourceTimeout: TimeInterval
    ) -> PoolEntry? {
        guard let port = NWEndpoint.Port(rawValue: UInt16(proxyPort)) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        proxy.allowFailover = false
        let config = URLSessionConfiguration.ephemeral
        config.proxyConfigurations = [proxy]
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = resourceTimeout
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        let delegate = MultiplexDelegate()
        // 关键：URLSession delegateQueue 必须串行（maxConcurrentOperationCount = 1）！
        // 并发 delegateQueue 会导致同一 task 的 didReceive data 多线程乱序并发回调，
        // 进而引发 Data 内存损坏和 SecureTransport SSLWrite 并发崩溃（EXC_BAD_ACCESS）。
        let queue = OperationQueue()
        queue.name = label
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
        return PoolEntry(session: session, delegate: delegate)
    }

    private static func fetchSession(for proxyPort: Int) -> PoolEntry? {
        poolLock.lock()
        defer { poolLock.unlock() }
        if let existing = fetchPool[proxyPort] { return existing }
        guard let entry = makeSerialSession(
            proxyPort: proxyPort,
            label: "mengyu.mitm.fetch.\(proxyPort)",
            resourceTimeout: 60) else { return nil }
        fetchPool[proxyPort] = entry
        return entry
    }

    private static func streamSession(for proxyPort: Int) -> PoolEntry? {
        poolLock.lock()
        defer { poolLock.unlock() }
        if let list = streamPools[proxyPort], !list.isEmpty {
            let idx = streamShardCursor % list.count
            streamShardCursor &+= 1
            return list[idx]
        }
        var created: [PoolEntry] = []
        for idx in 0..<streamShardCount {
            if let entry = makeSerialSession(
                proxyPort: proxyPort,
                label: "mengyu.mitm.stream.\(proxyPort).\(idx)",
                resourceTimeout: 120) {
                created.append(entry)
            }
        }
        guard !created.isEmpty else { return nil }
        streamPools[proxyPort] = created
        let idx = streamShardCursor % created.count
        streamShardCursor &+= 1
        return created[idx]
    }

    static func reset() {
        poolLock.lock()
        let fEntries = Array(fetchPool.values)
        let sEntries = streamPools.values.flatMap { $0 }
        fetchPool.removeAll()
        streamPools.removeAll()
        poolLock.unlock()
        for entry in fEntries + sEntries {
            entry.session.invalidateAndCancel()
        }
    }

    private static func makeRequest(
        target: URL, method: String,
        headers: [(name: String, value: String)], body: Data
    ) -> URLRequest {
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.timeoutInterval = 25
        for header in headers {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        let upper = method.uppercased()
        if !body.isEmpty && upper != "GET" && upper != "HEAD" {
            request.httpBody = body
        }
        return request
    }

    /// 流式透传（用于未命中任何响应脚本/Body 改写的请求，如 videoplayback 视频分片）。
    static func stream(
        url: String, method: String,
        headers: [(name: String, value: String)],
        body: Data, proxyPort: Int,
        onResponse: @escaping (HTTPURLResponse) -> Bool,
        onChunk: @escaping (Data) -> Bool,
        onFinish: @escaping (HTTPURLResponse) -> Bool
    ) -> StreamOutcome {
        guard let target = URL(string: url),
              let entry = streamSession(for: proxyPort) else {
            return StreamOutcome(succeeded: false, headersSent: false)
        }
        let request = makeRequest(target: target, method: method, headers: headers, body: body)
        let state = TaskState(onResponse: onResponse, onChunk: onChunk, onFinish: onFinish)
        let task = entry.session.dataTask(with: request)
        entry.delegate.register(state, for: task.taskIdentifier)
        task.resume()
        let wait = state.semaphore.wait(timeout: .now() + 125)
        if wait == .timedOut {
            task.cancel()
            _ = entry.delegate.remove(for: task.taskIdentifier)
            return StreamOutcome(succeeded: false, headersSent: state.headersSent)
        }
        let ok = state.error == nil && !state.streamWriteFailed && state.response != nil
        return StreamOutcome(succeeded: ok, headersSent: state.headersSent)
    }

    /// 上游失败自动重试一次再报失败，日志带重试次数与最终结果（用于命中响应改写/脚本的请求）。
    static func fetch(url: String, method: String,
                      headers: [(name: String, value: String)],
                      body: Data, proxyPort: Int) -> Result? {
        for attempt in 1...2 {
            if let result = fetchOnce(
                url: url, method: method, headers: headers,
                body: body, proxyPort: proxyPort, attempt: attempt) {
                if attempt > 1 {
                    TunnelLog.log("[mitm] 上游重试成功 host=\(URL(string: url)?.host ?? "?") 第 \(attempt) 次")
                }
                return result
            }
            if attempt == 1 {
                TunnelLog.logDeduped(
                    key: "upstream-retry|\(URL(string: url)?.host ?? "?")",
                    "[mitm] 上游第 1 次失败，自动重试 1 次 host=\(URL(string: url)?.host ?? "?")")
            }
        }
        TunnelLog.logDeduped(
            key: "upstream-final-fail|\(URL(string: url)?.host ?? "?")",
            "[mitm] 上游重试后仍失败 host=\(URL(string: url)?.host ?? "?")（共尝试 2 次）")
        return nil
    }

    private static func fetchOnce(url: String, method: String,
                      headers: [(name: String, value: String)],
                      body: Data, proxyPort: Int, attempt: Int) -> Result? {
        guard let target = URL(string: url),
              let entry = fetchSession(for: proxyPort) else {
            TunnelLog.log("[mitm] 上游 URL 无效")
            return nil
        }
        let request = makeRequest(target: target, method: method, headers: headers, body: body)
        let state = TaskState(bufferCap: 3 * 1024 * 1024)
        let task = entry.session.dataTask(with: request)
        entry.delegate.register(state, for: task.taskIdentifier)
        task.resume()
        let wait = state.semaphore.wait(timeout: .now() + 65)
        if wait == .timedOut {
            task.cancel()
            _ = entry.delegate.remove(for: task.taskIdentifier)
            TunnelLog.log("[mitm] 上游 HTTPS 超时 host=\(target.host ?? "?")")
            return nil
        }
        if state.bufferTruncated {
            TunnelLog.logDeduped(
                key: "upstream-trunc|\(target.host ?? "?")",
                "[mitm] 上游响应体超过 3 MiB 缓冲上限 host=\(target.host ?? "?")，已中止防冲爆内存")
            return nil
        }
        if let error = state.error {
            let nsError = error as NSError
            TunnelLog.log("[mitm] 上游 HTTPS 失败 host=\(target.host ?? "?") domain=\(nsError.domain) code=\(nsError.code)")
            return nil
        }
        guard let http = state.response else {
            TunnelLog.log("[mitm] 上游 HTTPS 无响应 host=\(target.host ?? "?")")
            return nil
        }
        var message = HTTPMessage(
            startLine: "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))")
        message.statusCode = http.statusCode
        for (name, value) in http.allHeaderFields {
            message.headers.append(
                (name: String(describing: name),
                 value: String(describing: value)))
        }
        return Result(message: message, body: state.buffer)
    }
}

// MARK: - 进程物理内存监控（与 iOS 50 MiB Jetsam 口径一致）

enum ProcessMemory {
    /// 返回当前扩展进程真实物理内存占用（phys_footprint，MiB）。
    static func footprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}

// MARK: - JS 脚本（Surge 子集：$request/$response/$done）

enum ScriptRunner {
    struct ResponseOutcome {
        var body: Data?
        var status: Int?
        var headers: [(name: String, value: String)]?
    }

    /// 脚本串行执行：共享单个 JSVirtualMachine + 每次执行出作用域后立刻 JSGarbageCollect，
    /// 并叠加 50 MiB Jetsam 软/硬内存保护阀，彻底消除新建多份 JSC 堆冲爆扩展内存的问题。
    private static let executionLock = NSLock()
    private static var sharedVM: JSVirtualMachine?
    private static var gcAnchorContext: JSContext?
    private static var runCount: Int = 0
    private static var persistentStore: [String: String] = [:]
    /// 脚本输出 body 上限 8MB：超限放弃改写保留原文（fail-open），防脚本产出巨型 body 冲爆内存。
    private static let maxScriptOutputBytes = 8 * 1024 * 1024
    private static let maxStoreKeys = 64
    private static let maxStoreValueBytes = 16 * 1024
    private static let maxStoreTotalBytes = 256 * 1024

    private static let softGCThresholdMiB: Double = 33.0
    private static let recycleVMThresholdMiB: Double = 36.0
    private static let hardSkipThresholdMiB: Double = 41.0

    static func resetVM() {
        // stop() 路径调用：脚本可能正持锁执行，绝不阻塞等待。
        // 拿不到锁直接跳过——VM 由 withManagedContext 的内存水位/累计次数回收逻辑兜底，
        // persistentStore 留到下次成功 reset 清理，不影响隧道停止。
        guard executionLock.try() else {
            TunnelLog.log("[mitm] resetVM 跳过：脚本执行中未拿到锁，不阻塞 stop")
            return
        }
        autoreleasepool {
            gcAnchorContext = nil
            sharedVM = nil
            persistentStore.removeAll()
        }
        executionLock.unlock()
    }

    /// 在受内存水位保护的共享 JSVirtualMachine 上执行单次独立 JSContext，
    /// 退出 autoreleasepool 后立刻对共享 VM 执行同步 GC 回收死上下文与外部 TypedArray 缓冲。
    private static func withManagedContext<T>(
        scriptName: String,
        body: (JSContext) -> T?
    ) -> T? {
        executionLock.lock()
        defer { executionLock.unlock() }

        let beforeMiB = ProcessMemory.footprintMiB()
        if beforeMiB >= softGCThresholdMiB {
            if let ctxRef = gcAnchorContext?.jsGlobalContextRef {
                JSGarbageCollect(ctxRef)
            }
            if ProcessMemory.footprintMiB() >= recycleVMThresholdMiB {
                autoreleasepool {
                    gcAnchorContext = nil
                    sharedVM = nil
                }
            }
        }

        let currentMiB = ProcessMemory.footprintMiB()
        if currentMiB >= hardSkipThresholdMiB {
            autoreleasepool {
                gcAnchorContext = nil
                sharedVM = nil
            }
            TunnelLog.logDeduped(
                key: "mem-guard|\(scriptName)",
                String(format: "[mitm] 内存保护 footprint=%.1fMiB，跳过脚本 %@ 保活隧道",
                       currentMiB, scriptName))
            return nil
        }

        if sharedVM == nil {
            let newVM: JSVirtualMachine? = JSVirtualMachine()
            guard let vm = newVM else { return nil }
            let newAnchor: JSContext? = JSContext(virtualMachine: vm)
            guard let anchor = newAnchor else { return nil }
            sharedVM = vm
            gcAnchorContext = anchor
        }
        guard let vm = sharedVM else { return nil }

        let outcome: T? = autoreleasepool {
            let newCtx: JSContext? = JSContext(virtualMachine: vm)
            guard let context = newCtx else { return nil }
            defer { cleanupContext(context) }
            return body(context)
        }

        runCount &+= 1
        if let ctxRef = gcAnchorContext?.jsGlobalContextRef {
            JSGarbageCollect(ctxRef)
        }
        let afterMiB = ProcessMemory.footprintMiB()
        if afterMiB >= recycleVMThresholdMiB || (runCount % 60 == 0 && afterMiB >= 28.0) {
            autoreleasepool {
                gcAnchorContext = nil
                sharedVM = nil
            }
        }
        if runCount == 1 || runCount % 15 == 0 || afterMiB >= 30.0 {
            TunnelLog.logDeduped(
                key: afterMiB >= 30.0 ? "mem-high" : "mem-stat|\(runCount)",
                String(format: "[mitm] 内存状态 footprint=%.1fMiB 脚本累计=%d次", afterMiB, runCount))
        }
        return outcome
    }

    private static func readStore(_ key: String) -> String? {
        persistentStore[key]
    }

    private static func writeStore(_ value: String, forKey key: String) -> Bool {
        guard !key.isEmpty, value.utf8.count <= maxStoreValueBytes else { return false }
        if persistentStore[key] == nil && persistentStore.count >= maxStoreKeys {
            return false
        }
        let oldSize = persistentStore[key]?.utf8.count ?? 0
        let total = persistentStore.values.reduce(0) { $0 + $1.utf8.count }
        guard total - oldSize + value.utf8.count <= maxStoreTotalBytes else { return false }
        persistentStore[key] = value
        return true
    }

    /// 注入 console（回传隧道日志）、atob/btoa、TextEncoder/TextDecoder/URLSearchParams、延迟 setTimeout 与异常日志。
    private static func installEnvironment(
        context: JSContext, scriptName: String, scriptType: String
    ) {
        context.exceptionHandler = { _, exception in
            TunnelLog.log("[mitm] 脚本 \(scriptName) 异常：\(exception?.toString() ?? "?")")
        }
        let nativeLog: @convention(block) (String) -> Void = { message in
            TunnelLog.log("[mitm] 脚本 \(scriptName) console: \(SensitiveMasker.maskText(String(message.prefix(500))))")
        }
        let storeRead: @convention(block) (String) -> Any? = { key in
            readStore(key)
        }
        let storeWrite: @convention(block) (String, String) -> Bool = { val, key in
            writeStore(val, forKey: key)
        }
        context.setObject(nativeLog, forKeyedSubscript: "__mengyuLog" as NSString)
        context.setObject(storeRead, forKeyedSubscript: "__mengyuStoreRead" as NSString)
        context.setObject(storeWrite, forKeyedSubscript: "__mengyuStoreWrite" as NSString)
        context.setObject(scriptName, forKeyedSubscript: "__mengyuScriptName" as NSString)
        context.setObject(scriptType, forKeyedSubscript: "__mengyuScriptType" as NSString)
        context.evaluateScript("""
        var console = {
          log: function() {
            var parts = [];
            for (var i = 0; i < arguments.length; i++) {
              var a = arguments[i];
              try {
                parts.push(typeof a === 'string' ? a : JSON.stringify(a));
              } catch (e) { parts.push(String(a)); }
            }
            __mengyuLog(parts.join(' ').slice(0, 1000));
          }
        };
        console.info = console.log;
        console.warn = console.log;
        console.error = console.log;
        console.debug = console.log;
        var atob = function(s) {
          var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=';
          var out = ''; var buffer = 0; var bits = 0;
          for (var i = 0; i < s.length; i++) {
            var v = chars.indexOf(s[i]); if (v < 0 || v === 64) continue;
            buffer = (buffer << 6) | v; bits += 6;
            if (bits >= 8) { bits -= 8; out += String.fromCharCode((buffer >> bits) & 0xFF); }
          }
          return out;
        };
        var btoa = function(s) {
          var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
          var out = '';
          for (var i = 0; i < s.length; i += 3) {
            var a = s.charCodeAt(i), b = i + 1 < s.length ? s.charCodeAt(i + 1) : 0,
                c = i + 2 < s.length ? s.charCodeAt(i + 2) : 0;
            out += chars[a >> 2] + chars[((a & 3) << 4) | (b >> 4)]
              + (i + 1 < s.length ? chars[((b & 15) << 2) | (c >> 6)] : '=')
              + (i + 2 < s.length ? chars[c & 63] : '=');
          }
          return out;
        };
        var TextEncoder = function() {};
        TextEncoder.prototype.encode = function(str) {
          str = String(str == null ? '' : str);
          var bytes = [];
          for (var i = 0; i < str.length; i++) {
            var c = str.charCodeAt(i);
            if (c < 0x80) bytes.push(c);
            else if (c < 0x800) { bytes.push(0xC0 | (c >> 6), 0x80 | (c & 0x3F)); }
            else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < str.length) {
              var c2 = str.charCodeAt(++i);
              var cp = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
              bytes.push(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
                         0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F));
            } else {
              bytes.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
            }
          }
          return new Uint8Array(bytes);
        };
        TextEncoder.prototype.encodeInto = function(str, dest) {
          var encoded = this.encode(str);
          var n = Math.min(encoded.length, dest.length);
          dest.set(encoded.subarray(0, n));
          return { read: String(str).length, written: n };
        };
        var TextDecoder = function(label) { this.encoding = (label || 'utf-8').toLowerCase(); };
        TextDecoder.prototype.decode = function(input) {
          if (input == null) return '';
          var bytes;
          if (input instanceof Uint8Array) bytes = input;
          else if (typeof ArrayBuffer !== 'undefined' && input instanceof ArrayBuffer) bytes = new Uint8Array(input);
          else if (ArrayBuffer.isView && ArrayBuffer.isView(input)) bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
          else bytes = new Uint8Array(input);
          var out = ''; var i = 0;
          while (i < bytes.length) {
            var b = bytes[i];
            if (b < 0x80) { out += String.fromCharCode(b); i++; }
            else if ((b & 0xE0) === 0xC0 && i + 1 < bytes.length) {
              out += String.fromCharCode(((b & 0x1F) << 6) | (bytes[i+1] & 0x3F)); i += 2;
            } else if ((b & 0xF0) === 0xE0 && i + 2 < bytes.length) {
              out += String.fromCharCode(((b & 0x0F) << 12) | ((bytes[i+1] & 0x3F) << 6) | (bytes[i+2] & 0x3F)); i += 3;
            } else if ((b & 0xF8) === 0xF0 && i + 3 < bytes.length) {
              var cp = ((b & 0x07) << 18) | ((bytes[i+1] & 0x3F) << 12) | ((bytes[i+2] & 0x3F) << 6) | (bytes[i+3] & 0x3F);
              cp -= 0x10000;
              out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF)); i += 4;
            } else { out += '\\uFFFD'; i++; }
          }
          return out;
        };
        var URLSearchParams = function(init) {
          this._pairs = [];
          if (typeof init === 'string') {
            var q = init.charAt(0) === '?' ? init.slice(1) : init;
            if (q) q.split('&').forEach(function(part) {
              var idx = part.indexOf('=');
              var k = idx < 0 ? part : part.slice(0, idx);
              var v = idx < 0 ? '' : part.slice(idx + 1);
              this._pairs.push([decodeURIComponent(k.replace(/\\+/g, ' ')),
                                decodeURIComponent(v.replace(/\\+/g, ' '))]);
            }, this);
          } else if (init && typeof init === 'object') {
            for (var k in init) this._pairs.push([k, String(init[k])]);
          }
        };
        URLSearchParams.prototype.get = function(k) {
          for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
          return null;
        };
        URLSearchParams.prototype.has = function(k) { return this.get(k) !== null; };
        URLSearchParams.prototype.set = function(k, v) {
          this.delete(k); this._pairs.push([k, String(v)]);
        };
        URLSearchParams.prototype.append = function(k, v) { this._pairs.push([k, String(v)]); };
        URLSearchParams.prototype.delete = function(k) {
          this._pairs = this._pairs.filter(function(p) { return p[0] !== k; });
        };
        URLSearchParams.prototype.toString = function() {
          return this._pairs.map(function(p) {
            return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
          }).join('&');
        };
        // 延迟定时器：delay <= 0 立即执行；delay > 0 先排队，仅当脚本同步执行完未调 $done 时才补跑，
        // 防止 `setTimeout(() => $done({}), 5000)` 这类超时保护提前短路同步脚本。
        var __mengyuTimers = [];
        var __mengyuNextTimerId = 1;
        var setTimeout = function(fn, delay) {
          var id = __mengyuNextTimerId++;
          if (typeof fn !== 'function') return id;
          var args = Array.prototype.slice.call(arguments, 2);
          if (!delay || delay <= 0) {
            try { fn.apply(null, args); } catch (e) { console.error(String(e)); }
          } else {
            __mengyuTimers.push({ id: id, fn: fn, args: args, cleared: false });
          }
          return id;
        };
        var clearTimeout = function(id) {
          for (var i = 0; i < __mengyuTimers.length; i++) {
            if (__mengyuTimers[i].id === id) __mengyuTimers[i].cleared = true;
          }
        };
        var setInterval = setTimeout;
        var clearInterval = clearTimeout;
        var __mengyuFlushTimers = function() {
          for (var i = 0; i < __mengyuTimers.length; i++) {
            var t = __mengyuTimers[i];
            if (!t.cleared) {
              try { t.fn.apply(null, t.args); } catch (e) { console.error(String(e)); }
            }
          }
        };
        var $environment = { 'surge-version': 'MengYu', 'surge-build': 'MengYu' };
        var $script = { name: __mengyuScriptName, type: __mengyuScriptType };
        var $persistentStore = {
          read: function(k) {
            if (typeof k !== 'string' || !k) return null;
            var v = __mengyuStoreRead(k);
            return (v === undefined || v === null) ? null : String(v);
          },
          write: function(v, k) {
            if (typeof k !== 'string' || !k) return false;
            return !!__mengyuStoreWrite(String(v == null ? '' : v), k);
          }
        };
        var $notification = { post: function() {} };
        var __mengyuBytesFromBase64 = function(b64) {
          var s = atob(b64);
          var a = new Uint8Array(s.length);
          for (var i = 0; i < s.length; i++) a[i] = s.charCodeAt(i);
          return a;
        };
        """)
    }

    private static func cleanupContext(_ context: JSContext) {
        context.exceptionHandler = nil
        for key in ["$done", "$request", "$response", "$argument", "$environment",
                    "$script", "$persistentStore", "$notification", "console",
                    "setTimeout", "clearTimeout", "setInterval", "clearInterval",
                    "__mengyuTimers", "__mengyuFlushTimers", "__mengyuLog",
                    "__mengyuStoreRead", "__mengyuStoreWrite", "__mengyuLazyBase64",
                    "__mengyuBodyBytes", "__mengyuDoneBody", "__mengyuBody",
                    "__mengyuHeaders", "__mengyuReqHeaders", "__mengyuURL",
                    "__mengyuMethod", "__mengyuReqMethod", "__mengyuStatus",
                    "__mengyuScriptName", "__mengyuScriptType", "__mengyuBytesFromBase64"] {
            context.setObject(nil, forKeyedSubscript: key as NSString)
        }
    }

    /// Data 直达 JS Uint8Array（TypedArray C 接口），空数据直接建 0 字节视图不走 malloc。
    private static func uint8ArrayValue(
        _ data: Data, context: JSContext
    ) -> JSValue? {
        guard let ctxRef = context.jsGlobalContextRef else { return nil }
        let count = data.count
        if count == 0 {
            var exception: JSValueRef?
            guard let emptyObj = JSObjectMakeTypedArray(
                ctxRef, kJSTypedArrayTypeUint8Array, 0, &exception),
                  exception == nil else { return nil }
            return JSValue(jsValueRef: emptyObj, in: context)
        }
        guard let buffer = malloc(count) else { return nil }
        data.copyBytes(
            to: buffer.assumingMemoryBound(to: UInt8.self), count: count)
        var exception: JSValueRef?
        let object = JSObjectMakeTypedArrayWithBytesNoCopy(
            ctxRef,
            kJSTypedArrayTypeUint8Array,
            buffer, count,
            { pointer, _ in free(pointer) },
            nil, &exception)
        guard let object else {
            // object 为 nil 时 JSC 未接管 buffer，手动释放。
            free(buffer)
            return nil
        }
        // object 非 nil 时 buffer 所有权已转 JSC（deallocator 负责 free），
        // 即使 exception 非 nil 也绝不能再 free，否则 GC 时 double-free 崩溃。
        if exception != nil { return nil }
        return JSValue(jsValueRef: object, in: context)
    }

    /// 直接通过 JSC TypedArray C API 零 Base64 读取 JS Uint8Array / TypedArray / ArrayBuffer 字节。
    private static func extractRawTypedBytes(_ value: JSValue, context: JSContext) -> Data? {
        guard let ctxRef = context.jsGlobalContextRef,
              let valRef = value.jsValueRef else { return nil }
        var ex: JSValueRef?
        let taType = JSValueGetTypedArrayType(ctxRef, valRef, &ex)
        guard ex == nil, taType != kJSTypedArrayTypeNone else { return nil }
        guard let objRef = JSValueToObject(ctxRef, valRef, &ex), ex == nil else { return nil }
        if taType == kJSTypedArrayTypeArrayBuffer {
            let len = JSObjectGetArrayBufferByteLength(ctxRef, objRef, &ex)
            guard ex == nil, len >= 0 else { return nil }
            // 拷贝前按声明长度拦截超限输出，不先把巨型 buffer 复制进 Swift Data。
            guard len <= maxScriptOutputBytes else {
                TunnelLog.log("[mitm] 脚本输出 \(len)B 超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
                return nil
            }
            if len == 0 { return Data() }
            guard let ptr = JSObjectGetArrayBufferBytesPtr(ctxRef, objRef, &ex), ex == nil else { return nil }
            return Data(bytes: ptr, count: len)
        }
        let byteLen = JSObjectGetTypedArrayByteLength(ctxRef, objRef, &ex)
        guard ex == nil, byteLen >= 0 else { return nil }
        guard byteLen <= maxScriptOutputBytes else {
            TunnelLog.log("[mitm] 脚本输出 \(byteLen)B 超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
            return nil
        }
        if byteLen == 0 { return Data() }
        let byteOffset = JSObjectGetTypedArrayByteOffset(ctxRef, objRef, &ex)
        guard ex == nil, byteOffset >= 0,
              let basePtr = JSObjectGetTypedArrayBytesPtr(ctxRef, objRef, &ex), ex == nil else { return nil }
        return Data(bytes: basePtr.advanced(by: byteOffset), count: byteLen)
    }

    /// $done 的 body 兼容四种写法：bodyBase64 字符串、body 字符串、
    /// body Uint8Array/ArrayBuffer（Surge binary-body-mode 标准，直读内存零 Base64）、body 数组。
    private static func doneBodyData(
        _ value: JSValue?, context: JSContext,
        originalBase64: () -> String,
        bodyBase64WasAccessed: Bool,
        textInput: Bool
    ) -> Data? {
        guard let value, value.isObject else { return nil }
        // 若脚本直接改写了 bodyBase64（不触发惰性 getter，仅检测对象自有字符串值变化）
        if let hasOwnB64 = context.evaluateScript("(function(o){return o && Object.prototype.hasOwnProperty.call(o,'bodyBase64') && typeof o.bodyBase64==='string';})")?.call(withArguments: [value]),
           hasOwnB64.toBool(),
           let b64 = value.objectForKeyedSubscript("bodyBase64"),
           b64.isString, let text = b64.toString() {
            let orig = bodyBase64WasAccessed ? originalBase64() : nil
            if orig == nil || text != orig {
                // 解码前按 base64 长度估算拦截，避免先分配超限 Data。
                guard text.utf8.count <= (maxScriptOutputBytes / 3 + 1) * 4 else {
                    TunnelLog.log("[mitm] 脚本输出 bodyBase64 超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
                    return nil
                }
                if let decoded = Data(base64Encoded: text) {
                    return decoded
                }
            }
        }
        guard let body = value.objectForKeyedSubscript("body"),
              !body.isUndefined, !body.isNull else { return nil }
        if body.isString, let text = body.toString() {
            // 每字符至少产出 1 字节：字符数已超限则不必再转 Data（精确上限由出口兜底校验）。
            guard text.count <= maxScriptOutputBytes else {
                TunnelLog.log("[mitm] 脚本输出字符串超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
                return nil
            }
            return textInput ? Data(text.utf8) : dataFromJSString(text)
        }
        if let rawBytes = extractRawTypedBytes(body, context: context) {
            return rawBytes
        }
        // 回退处理普通 JS Array / Array-like 对象：转为 Uint8Array 后走 C API 零 Base64 读取
        context.setObject(body, forKeyedSubscript: "__mengyuDoneBody" as NSString)
        if let converted = context.evaluateScript("""
        (function() {
          var b = __mengyuDoneBody;
          if (Array.isArray(b) || (b && typeof b === 'object' && typeof b.length === 'number')) {
            return new Uint8Array(b);
          }
          return null;
        })()
        """), !converted.isNull, !converted.isUndefined {
            return extractRawTypedBytes(converted, context: context)
        }
        return nil
    }

    private static func parseResponsePayload(
        _ rawDoneValue: JSValue?,
        context: JSContext,
        originalBase64: () -> String,
        bodyBase64WasAccessed: Bool,
        textInput: Bool
    ) -> ResponseOutcome {
        guard let rawDoneValue, rawDoneValue.isObject else {
            return ResponseOutcome()
        }
        // 兼容 Egern / QX `$done({ response: { status, headers, body } })` 嵌套写法
        let target: JSValue
        if let nested = rawDoneValue.objectForKeyedSubscript("response"),
           nested.isObject && !nested.isNull && !nested.isUndefined {
            target = nested
        } else {
            target = rawDoneValue
        }
        var outcome = ResponseOutcome()
        outcome.body = doneBodyData(
            target, context: context,
            originalBase64: originalBase64,
            bodyBase64WasAccessed: bodyBase64WasAccessed,
            textInput: textInput)
        if let outBody = outcome.body, outBody.count > maxScriptOutputBytes {
            TunnelLog.log("[mitm] 脚本输出 \(outBody.count)B 超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
            outcome.body = nil
        }
        if let statusVal = target.objectForKeyedSubscript("status"),
           !statusVal.isUndefined && !statusVal.isNull {
            if statusVal.isNumber {
                let code = Int(statusVal.toInt32())
                if (100...599).contains(code) { outcome.status = code }
            } else if statusVal.isString, let str = statusVal.toString() {
                // 兼容 "HTTP/1.1 200 OK" 或 "200"
                let parts = str.split(separator: " ")
                if let code = parts.compactMap({ Int($0) }).first(where: { (100...599).contains($0) }) {
                    outcome.status = code
                }
            }
        }
        if let headersVal = target.objectForKeyedSubscript("headers"),
           headersVal.isObject && !headersVal.isNull && !headersVal.isUndefined,
           let dict = headersVal.toDictionary() as? [String: Any] {
            outcome.headers = dict.map { (name: $0.key, value: String(describing: $0.value)) }
        }
        return outcome
    }

    /// JS 二进制字符串（每字符一个字节）按 Latin-1 还原，避免 UTF-8 编码撑大。
    private static func dataFromJSString(_ text: String) -> Data {
        let scalars = text.unicodeScalars
        if scalars.contains(where: { $0.value > 127 }),
           scalars.allSatisfy({ $0.value <= 255 }) {
            return Data(scalars.map { UInt8($0.value) })
        }
        return Data(text.utf8)
    }

    private static func headerDict(
        _ headers: [(name: String, value: String)]
    ) -> [String: String] {
        Dictionary(headers.map { ($0.name, $0.value) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// 文本响应脚本：$response.body 字符串 + 惰性 bodyBase64；$request 传入真实请求头与方法。
    static func run(
        script: ModuleScript, url: String,
        requestMethod: String = "GET",
        requestHeaders: [(name: String, value: String)] = [],
        status: Int,
        headers: [(name: String, value: String)], body: String
    ) -> ResponseOutcome? {
        guard script.code.count <= 2_000_000 else { return nil }
        return withManagedContext(scriptName: script.name) { context in
            installEnvironment(context: context, scriptName: script.name, scriptType: script.type)
            var doneCalled = false
            var doneValue: JSValue?
            var cachedBase64: String?
            var b64Accessed = false
            defer { doneValue = nil }
            let done: @convention(block) (JSValue?) -> Void = { value in
                doneCalled = true
                doneValue = value
            }
            let lazyBase64: @convention(block) () -> String = {
                b64Accessed = true
                if let cachedBase64 { return cachedBase64 }
                let encoded = Data(body.utf8).base64EncodedString()
                cachedBase64 = encoded
                return encoded
            }
            context.setObject(done, forKeyedSubscript: "$done" as NSString)
            context.setObject(lazyBase64, forKeyedSubscript: "__mengyuLazyBase64" as NSString)
            context.setObject(script.argument ?? "",
                              forKeyedSubscript: "$argument" as NSString)
            context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
            context.setObject(requestMethod, forKeyedSubscript: "__mengyuReqMethod" as NSString)
            context.setObject(headerDict(requestHeaders),
                              forKeyedSubscript: "__mengyuReqHeaders" as NSString)
            context.setObject(headerDict(headers),
                              forKeyedSubscript: "__mengyuHeaders" as NSString)
            context.setObject(body, forKeyedSubscript: "__mengyuBody" as NSString)
            context.setObject(status,
                              forKeyedSubscript: "__mengyuStatus" as NSString)
            context.evaluateScript("""
            var $request = { url: __mengyuURL, method: __mengyuReqMethod, headers: __mengyuReqHeaders };
            var $response = { status: __mengyuStatus, headers: __mengyuHeaders, body: __mengyuBody };
            Object.defineProperty($response, 'bodyBase64', {
              configurable: true, enumerable: true,
              get: function() { return __mengyuLazyBase64(); },
              set: function(v) { Object.defineProperty(this, 'bodyBase64', { value: v, writable: true, enumerable: true, configurable: true }); }
            });
            """)
            context.evaluateScript(script.code)
            if !doneCalled {
                context.evaluateScript("__mengyuFlushTimers();")
            }
            guard doneCalled else { return nil }
            return parseResponsePayload(
                doneValue, context: context,
                originalBase64: { cachedBase64 ?? Data(body.utf8).base64EncodedString() },
                bodyBase64WasAccessed: b64Accessed,
                textInput: true)
        }
    }

    /// 二进制响应脚本（Surge binary-body-mode）：$response.body 为零 Base64 直达的 Uint8Array，
    /// bodyBase64 仅在脚本真正读取时惰性计算；$request 传入真实请求头与方法。
    static func runBinary(
        script: ModuleScript, url: String,
        requestMethod: String = "POST",
        requestHeaders: [(name: String, value: String)] = [],
        status: Int,
        headers: [(name: String, value: String)], body: Data
    ) -> ResponseOutcome? {
        guard script.code.count <= 2_000_000 else { return nil }
        return withManagedContext(scriptName: script.name) { context in
            installEnvironment(context: context, scriptName: script.name, scriptType: script.type)
            var doneCalled = false
            var doneValue: JSValue?
            var cachedBase64: String?
            var b64Accessed = false
            defer { doneValue = nil }
            let done: @convention(block) (JSValue?) -> Void = { value in
                doneCalled = true
                doneValue = value
            }
            let lazyBase64: @convention(block) () -> String = {
                b64Accessed = true
                if let cachedBase64 { return cachedBase64 }
                let encoded = body.base64EncodedString()
                cachedBase64 = encoded
                return encoded
            }
            context.setObject(done, forKeyedSubscript: "$done" as NSString)
            context.setObject(lazyBase64, forKeyedSubscript: "__mengyuLazyBase64" as NSString)
            context.setObject(script.argument ?? "",
                              forKeyedSubscript: "$argument" as NSString)
            context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
            context.setObject(requestMethod, forKeyedSubscript: "__mengyuReqMethod" as NSString)
            context.setObject(headerDict(requestHeaders),
                              forKeyedSubscript: "__mengyuReqHeaders" as NSString)
            context.setObject(headerDict(headers),
                              forKeyedSubscript: "__mengyuHeaders" as NSString)
            context.setObject(status,
                              forKeyedSubscript: "__mengyuStatus" as NSString)
            if let bytes = Self.uint8ArrayValue(body, context: context) {
                context.setObject(bytes,
                                  forKeyedSubscript: "__mengyuBodyBytes" as NSString)
            }
            context.evaluateScript("""
            var $request = { url: __mengyuURL, method: __mengyuReqMethod, headers: __mengyuReqHeaders };
            var $response = {
              status: __mengyuStatus, headers: __mengyuHeaders,
              body: (typeof __mengyuBodyBytes !== 'undefined')
                ? __mengyuBodyBytes
                : __mengyuBytesFromBase64(__mengyuLazyBase64())
            };
            Object.defineProperty($response, 'bodyBase64', {
              configurable: true, enumerable: true,
              get: function() { return __mengyuLazyBase64(); },
              set: function(v) { Object.defineProperty(this, 'bodyBase64', { value: v, writable: true, enumerable: true, configurable: true }); }
            });
            """)
            context.evaluateScript(script.code)
            if !doneCalled {
                context.evaluateScript("__mengyuFlushTimers();")
            }
            guard doneCalled else { return nil }
            return parseResponsePayload(
                doneValue, context: context,
                originalBase64: { cachedBase64 ?? body.base64EncodedString() },
                bodyBase64WasAccessed: b64Accessed,
                textInput: false)
        }
    }

    /// http-request 脚本：$request{url,method,headers,body,bodyBase64} 进，
    /// $done({url,headers,body,bodyBase64}) 出；二进制请求直达 Uint8Array 零 Base64。
    static func runRequest(
        script: ModuleScript, url: String, method: String,
        headers: [(name: String, value: String)], body: Data
    ) -> (url: String, headers: [(name: String, value: String)], body: Data)? {
        guard script.code.count <= 2_000_000 else { return nil }
        return withManagedContext(scriptName: script.name) { context in
            installEnvironment(context: context, scriptName: script.name, scriptType: script.type)
            var doneCalled = false
            var doneValue: JSValue?
            var cachedBase64: String?
            var b64Accessed = false
            defer { doneValue = nil }
            let done: @convention(block) (JSValue?) -> Void = { value in
                doneCalled = true
                doneValue = value
            }
            let lazyBase64: @convention(block) () -> String = {
                b64Accessed = true
                if let cachedBase64 { return cachedBase64 }
                let encoded = body.base64EncodedString()
                cachedBase64 = encoded
                return encoded
            }
            context.setObject(done, forKeyedSubscript: "$done" as NSString)
            context.setObject(lazyBase64, forKeyedSubscript: "__mengyuLazyBase64" as NSString)
            context.setObject(script.argument ?? "",
                              forKeyedSubscript: "$argument" as NSString)
            context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
            context.setObject(method,
                              forKeyedSubscript: "__mengyuMethod" as NSString)
            context.setObject(headerDict(headers),
                              forKeyedSubscript: "__mengyuHeaders" as NSString)
            let textBody = script.binaryBody
                ? nil : String(data: body, encoding: .utf8)
            if let text = textBody {
                context.setObject(text,
                                  forKeyedSubscript: "__mengyuBody" as NSString)
            } else if let bytes = Self.uint8ArrayValue(body, context: context) {
                context.setObject(bytes,
                                  forKeyedSubscript: "__mengyuBodyBytes" as NSString)
            }
            context.evaluateScript("""
            var $request = {
              url: __mengyuURL, method: __mengyuMethod, headers: __mengyuHeaders,
              body: (typeof __mengyuBody !== 'undefined')
                ? __mengyuBody
                : ((typeof __mengyuBodyBytes !== 'undefined')
                    ? __mengyuBodyBytes
                    : __mengyuBytesFromBase64(__mengyuLazyBase64()))
            };
            Object.defineProperty($request, 'bodyBase64', {
              configurable: true, enumerable: true,
              get: function() { return __mengyuLazyBase64(); },
              set: function(v) { Object.defineProperty(this, 'bodyBase64', { value: v, writable: true, enumerable: true, configurable: true }); }
            });
            """)
            context.evaluateScript(script.code)
            if !doneCalled {
                context.evaluateScript("__mengyuFlushTimers();")
            }
            guard doneCalled else { return nil }
            var resultURL = url
            var resultHeaders = headers
            var resultBody = body
            if let value = doneValue, value.isObject {
                if let urlValue = value.objectForKeyedSubscript("url"),
                   urlValue.isString, let text = urlValue.toString(),
                   !text.isEmpty {
                    resultURL = text
                }
                if let headersValue = value.objectForKeyedSubscript("headers"),
                   headersValue.isObject && !headersValue.isNull && !headersValue.isUndefined,
                   let dict = headersValue.toDictionary() as? [String: Any] {
                    resultHeaders = dict.map {
                        (name: $0.key, value: String(describing: $0.value))
                    }
                }
                if let data = doneBodyData(
                    value, context: context,
                    originalBase64: { cachedBase64 ?? body.base64EncodedString() },
                    bodyBase64WasAccessed: b64Accessed,
                    textInput: textBody != nil) {
                    if data.count > maxScriptOutputBytes {
                        TunnelLog.log("[mitm] 请求脚本 \(script.name) 输出 \(data.count)B 超 \(maxScriptOutputBytes / 1024 / 1024)MB 上限，放弃改写保留原文")
                    } else {
                        resultBody = data
                    }
                }
            }
            return (resultURL, resultHeaders, resultBody)
        }
    }
}

