import Foundation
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
    private let slots = DispatchSemaphore(value: 24)
    private var identityCache: [String: SecIdentity] = [:]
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
            self?.acceptLoop()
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
            close(fd)
        }
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let fd = listenFD
            let alive = running
            lock.unlock()
            guard alive, fd >= 0 else { return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                if alive { usleep(50_000) }
                continue
            }
            slots.wait()
            Thread.detachNewThread { [weak self] in
                defer { self?.slots.signal() }
                self?.handle(clientFD: client)
                close(client)
            }
        }
    }

    // MARK: 连接处理

    private func handle(clientFD: Int32) {
        setTimeout(clientFD, seconds: 30)
        let reader = SocketReader(fd: clientFD)
        guard let headerBlock = reader.readHeaderBlock(),
              let request = HTTPMessage.parse(headerBlock) else { return }

        if request.method == "CONNECT" {
            let hostPort = request.target.split(separator: ":")
            let host = String(hostPort.first ?? "").lowercased()
            let targetPort = hostPort.count > 1 ? Int(hostPort[1]) ?? 443 : 443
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
        var body = reader.readBody(headers: request.headers)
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
        guard sendAll(upstream, forwarded.serialized(body: body)) else { return }
        let upstreamReader = SocketReader(fd: upstream)
        guard let responseBlock = upstreamReader.readHeaderBlock(),
              var response = HTTPMessage.parse(responseBlock) else { return }
        var responseBody = upstreamReader.readBody(headers: response.headers)
        let applied = rewriteResponse(url: url, response: &response, body: &responseBody)
        _ = sendAll(clientFD, response.serialized(body: responseBody))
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
        let tlsReader = TLSReader(tls: tls, initial: reader.buffered)
        while let headerBlock = tlsReader.readHeaderBlock(),
              var request = HTTPMessage.parse(headerBlock) {
            let path = request.target
            var url = "https://\(host)\(path)"
            var requestBody = tlsReader.readBody(headers: request.headers)
            switch ModuleEngine.urlAction(for: url, modules: config.modules) {
            case .reject:
                _ = tls.write(HTTPMessage.simpleResponse(status: 404, body: Data()))
                logCapture(method: request.method, url: url, status: 404, bytes: 0, applied: ["url-reject"])
                continue
            case .rejectDict:
                _ = tls.write(HTTPMessage.simpleResponse(status: 200, body: Data("{}".utf8), contentType: "application/json"))
                logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-dict"])
                continue
            case .rejectArray:
                _ = tls.write(HTTPMessage.simpleResponse(status: 200, body: Data("[]".utf8), contentType: "application/json"))
                logCapture(method: request.method, url: url, status: 200, bytes: 2, applied: ["url-reject-array"])
                continue
            case .redirect(let location):
                _ = tls.write(HTTPMessage.redirectResponse(location: location))
                logCapture(method: request.method, url: url, status: 302, bytes: 0, applied: ["url-redirect"])
                continue
            case .pass:
                break
            }

            let requestApplied = applyRequestScripts(
                url: url, method: request.method,
                headers: &request.headers, body: &requestBody,
                newURL: &url)
            if !requestApplied.isEmpty {
                TunnelLog.log("[mitm] 请求脚本改写 \(SensitiveMasker.maskText(url)) [\(requestApplied.joined(separator: ","))]")
                // URL 被改时同步请求行 path（host 变化只更新 Host 头，上游仍连原 host）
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

            // 上游：URLSession 经 mihomo 入站 HTTP CONNECT 代理发 HTTPS。
            // SecureTransport 客户端在扩展内对 Google 等站点握手即被断（-9806），
            // 改用系统现代 TLS 栈；分流仍由 mihomo 按 CONNECT 目标决定。
            request.headers.removeAll {
                ["accept-encoding", "proxy-connection", "connection",
                 "host", "content-length"]
                    .contains($0.name.lowercased())
            }
            Self.fetchSemaphore.wait()
            let fetchedResult = UpstreamFetcher.fetch(
                url: url, method: request.method,
                headers: request.headers, body: requestBody,
                proxyPort: config.upstreamPort)
            Self.fetchSemaphore.signal()
            guard let fetched = fetchedResult else {
                TunnelLog.logDeduped(
                    key: "upstream-fail|\(host)",
                    "[mitm] \(host) 上游 HTTPS 请求失败 server=false（MITM→上游方向，已重试 1 次仍失败）")
                if let notice = Self.circuitBreaker.recordFailure(host: host) {
                    TunnelLog.log(notice)
                }
                return
            }
            Self.circuitBreaker.recordSuccess(host: host)
            var response = fetched.message
            var responseBody = fetched.body

            let applied = rewriteResponse(url: url, response: &response, body: &responseBody)
            response.headers.removeAll {
                ["content-encoding", "transfer-encoding", "connection", "content-length"]
                    .contains($0.name.lowercased())
            }
            let clientClose = (request.header("connection") ?? "")
                .lowercased().contains("close")
            response.headers.append(("Connection", clientClose ? "close" : "keep-alive"))
            guard tls.write(response.serialized(body: responseBody)) else { return }
            logCapture(method: request.method, url: url, status: response.statusCode,
                       bytes: responseBody.count, applied: applied,
                       sampleBody: responseBody,
                       contentType: response.header("content-type") ?? "")
            if clientClose { return }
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
                if headers.contains(where: {
                    $0.name.lowercased() == "content-encoding"
                        && $0.value.lowercased() == "gzip" }) {
                    if let plain = Self.gunzip(body) {
                        body = plain
                        headers.removeAll { $0.name.lowercased() == "content-encoding" }
                    } else {
                        TunnelLog.log("[mitm] 请求体 gzip 解压失败 \(body.count)B")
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

    /// 去掉 gzip 头尾后按 raw deflate 解压（不支持多成员）。
    private static func gunzip(_ data: Data) -> Data? {
        let b = [UInt8](data)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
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
        guard i < b.count - 8 else { return nil }
        let deflate = Data(b[i..<(b.count - 8)]) as NSData
        return (try? deflate.decompressed(using: .zlib)) as Data?
    }

    private func rewriteResponse(
        url: String, response: inout HTTPMessage, body: inout Data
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
                if let scripted = ScriptRunner.runBinary(
                    script: script, url: url,
                    status: response.statusCode,
                    headers: response.headers, body: body) {
                    if scripted != body {
                        body = scripted
                        applied.append("\(module.name) script \(script.name)")
                    }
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
        //    （如 youtubei protobuf）时自动按 binary 模式执行，不再因
        //    content-type 不是文本就静默跳过——探针脚本没写
        //    binary-body-mode 也能跑，console.log 会进隧道日志。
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
                if let text = String(data: body, encoding: .utf8),
                   body.count <= 2 * 1024 * 1024 {
                    TunnelLog.logDeduped(
                        key: "resp-script-hit|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中 content-type=\(contentType) \(body.count)B binary=false")
                    if let scripted = ScriptRunner.run(
                        script: script, url: url,
                        status: response.statusCode,
                        headers: response.headers, body: text) {
                        if scripted != text {
                            body = Data(scripted.utf8)
                            applied.append("\(module.name) script \(script.name)")
                        }
                    } else {
                        TunnelLog.log("[mitm] 脚本 \(script.name) 执行失败或未调用 $done，保留原响应")
                    }
                } else {
                    TunnelLog.logDeduped(
                        key: "resp-script-hit|\(script.name)",
                        "[mitm] 响应脚本 \(script.name) 命中 content-type=\(contentType) \(body.count)B binary=auto（二进制响应自动按 binary 执行）")
                    if let scripted = ScriptRunner.runBinary(
                        script: script, url: url,
                        status: response.statusCode,
                        headers: response.headers, body: body) {
                        if scripted != body {
                            body = scripted
                            applied.append("\(module.name) script \(script.name)")
                        }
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
        var stats: [Int: (count: Int, bytes: Int)] = [:]
        var index = data.startIndex
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index = data.index(after: index)
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        var guardCount = 0
        while index < data.endIndex, guardCount < 100_000 {
            guardCount += 1
            let fieldStart = index
            guard let tag = readVarint(), tag > 0 else { break }
            let field = Int(tag >> 3)
            let wire = Int(tag & 0x07)
            switch wire {
            case 0:
                guard readVarint() != nil else { return histogramText(stats) }
            case 1:
                guard data.distance(from: index, to: data.endIndex) >= 8 else {
                    return histogramText(stats)
                }
                index = data.index(index, offsetBy: 8)
            case 2:
                guard let length = readVarint(),
                      length <= UInt64(data.distance(from: index, to: data.endIndex))
                else { return histogramText(stats) }
                index = data.index(index, offsetBy: Int(length))
            case 5:
                guard data.distance(from: index, to: data.endIndex) >= 4 else {
                    return histogramText(stats)
                }
                index = data.index(index, offsetBy: 4)
            default:
                return histogramText(stats)
            }
            let size = data.distance(from: fieldStart, to: index)
            var entry = stats[field] ?? (0, 0)
            entry.count += 1
            entry.bytes += size
            stats[field] = entry
        }
        return histogramText(stats)
    }

    private static func histogramText(_ stats: [Int: (count: Int, bytes: Int)]) -> String {
        stats.keys.sorted().prefix(40)
            .map { "\($0):x\(stats[$0]!.count)/\(stats[$0]!.bytes)B" }
            .joined(separator: ",")
    }

    // MARK: 叶子证书

    private func leafIdentity(for host: String) -> SecIdentity? {
        identityLock.lock()
        if let cached = identityCache[host] {
            identityLock.unlock()
            return cached
        }
        identityLock.unlock()
        guard let leaf = CertificateFactory.makeLeaf(host: host, ca: config.ca),
              let identity = CertificateFactory.identity(
                certificateDER: leaf.certificateDER,
                privateKey: leaf.privateKey,
                label: "mengyu-mitm-\(host)") else { return nil }
        identityLock.lock()
        identityCache[host] = identity
        identityLock.unlock()
        return identity
    }

    // MARK: 套接字工具

    private func connectUpstreamProxy() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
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

    private func splice(_ a: Int32, _ b: Int32) {
        let group = DispatchGroup()
        for (from, to) in [(a, b), (b, a)] {
            group.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 32 * 1024)
                while true {
                    let n = recv(from, &buffer, buffer.count, 0)
                    if n <= 0 { break }
                    var sent = 0
                    while sent < n {
                        let m = send(to, Array(buffer[sent..<n]), n - sent, 0)
                        if m <= 0 { break }
                        sent += m
                    }
                    if sent < n { break }
                }
                shutdown(to, SHUT_WR)
                group.leave()
            }
        }
        group.wait()
    }
}

enum MITMError: LocalizedError {
    case socket(String)
    var errorDescription: String? {
        switch self { case .socket(let m): return m }
    }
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

    func serialized(body: Data) -> Data {
        var out = startLine + "\r\n"
        var hasLength = false
        for header in headers {
            if header.name.lowercased() == "content-length" { hasLength = true }
            if header.name.lowercased() == "transfer-encoding" { continue }
            out += "\(header.name): \(header.value)\r\n"
        }
        if !hasLength && !body.isEmpty {
            out += "Content-Length: \(body.count)\r\n"
        }
        out += "\r\n"
        return Data(out.utf8) + body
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
                return String(data: head, encoding: .utf8)
            }
            if buffered.count > 64 * 1024 { return nil }
            if !readMore() {
                return buffered.isEmpty ? nil : String(data: buffered, encoding: .utf8)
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
        let delimiter = Data("\r\n".utf8)
        while true {
            if let range = buffered.range(of: delimiter) {
                let line = buffered[..<range.lowerBound]
                buffered = Data(buffered[range.upperBound...])
                return String(data: line, encoding: .utf8)
            }
            if !readMore() { return nil }
        }
    }

    func readBody(headers: [(name: String, value: String)]) -> Data {
        let dict = Dictionary(headers.map { ($0.name.lowercased(), $0.value) },
                              uniquingKeysWith: { first, _ in first })
        if (dict["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            var body = Data()
            while let line = readLine(),
                  let size = Int(line.trimmingCharacters(in: .whitespaces), radix: 16) {
                if size == 0 {
                    _ = readLine()
                    break
                }
                body.append(readExact(size))
                _ = readExact(2)
                if body.count > 8 * 1024 * 1024 { break }
            }
            return body
        }
        if let lengthText = dict["content-length"], let length = Int(lengthText) {
            return readExact(min(length, 8 * 1024 * 1024))
        }
        // 无长度：读到连接关闭（上游已要求 Connection: close）
        var body = buffered
        buffered = Data()
        while readMore() {
            body.append(buffered)
            buffered = Data()
            if body.count > 8 * 1024 * 1024 { break }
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

private let errSSLWouldBlock: OSStatus = -9843
private let errSSLClosed: OSStatus = -9806
private let errSSLClosedGraceful: OSStatus = -9805

final class TLSConnection: @unchecked Sendable {
    private let fd: Int32
    private let isServer: Bool
    private var context: SSLContextRef?
    private var retainedSelf: Unmanaged<TLSConnection>?
    var lastIOErrno: Int32 = 0

    init(fd: Int32, isServer: Bool) {
        self.fd = fd
        self.isServer = isServer
    }

    func startServer(identity: SecIdentity, chain: SecCertificate? = nil) -> Bool {
        // kSSLServerSide = 0, kSSLStreamType = 0
        guard let ctx = stSSLCreateContext(nil, 0, 0) else { return false }
        context = ctx
        var certificates: [Any] = [identity]
        if let chain { certificates.append(chain) }
        stSSLSetCertificate(ctx, certificates as CFArray)
        stSSLSetALPNProtocols(ctx, ["http/1.1"] as CFArray)
        return handshake(ctx)
    }

    func startClient(host: String) -> Bool {
        // kSSLClientSide = 1
        guard let ctx = stSSLCreateContext(nil, 1, 0) else { return false }
        context = ctx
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
        guard let context else { return nil }
        var buffer = [UInt8](repeating: 0, count: max)
        var processed = 0
        _ = stSSLRead(context, &buffer, max, &processed)
        if processed > 0 {
            return Data(buffer[..<processed])
        }
        return nil
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        guard let context else { return false }
        var sent = 0
        while sent < data.count {
            var processed = 0
            let status = data.withUnsafeBytes { raw -> OSStatus in
                stSSLWrite(context, raw.baseAddress!.advanced(by: sent),
                           data.count - sent, &processed)
            }
            if processed > 0 { sent += processed }
            if status != errSecSuccess && status != errSSLWouldBlock {
                return sent == data.count
            }
            if processed == 0 && status == errSSLWouldBlock {
                usleep(10_000)
            }
        }
        return true
    }

    func close() {
        if let context {
            stSSLClose(context)
            self.context = nil
        }
        retainedSelf?.release()
        retainedSelf = nil
    }
}


// MARK: - 上游 HTTPS（URLSession + mihomo CONNECT 代理）

enum UpstreamFetcher {
    struct Result {
        var message: HTTPMessage
        var body: Data
    }

    private final class Delegate: NSObject, URLSessionDataDelegate {
        var data = Data()
        var response: HTTPURLResponse?
        var error: Error?
        let semaphore = DispatchSemaphore(value: 0)
        private var finished = false
        private let lock = NSLock()
        let cap = 16 * 1024 * 1024

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            self.response = response as? HTTPURLResponse
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            if self.data.count < cap {
                self.data.append(data.prefix(cap - self.data.count))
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
            lock.lock()
            if !finished {
                finished = true
                self.error = error
                semaphore.signal()
            }
            lock.unlock()
        }
    }

    /// 上游失败自动重试一次再报失败，日志带重试次数与最终结果。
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
              let port = NWEndpoint.Port(rawValue: UInt16(proxyPort)) else {
            TunnelLog.log("[mitm] 上游 URL 无效")
            return nil
        }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        proxy.allowFailover = false
        let config = URLSessionConfiguration.ephemeral
        config.proxyConfigurations = [proxy]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false

        var request = URLRequest(url: target)
        request.httpMethod = method
        request.timeoutInterval = 30
        for header in headers {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if !body.isEmpty {
            request.httpBody = body
        }
        let delegate = Delegate()
        let session = URLSession(configuration: config, delegate: delegate,
                                 delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        let wait = delegate.semaphore.wait(timeout: .now() + 65)
        if wait == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            TunnelLog.log("[mitm] 上游 HTTPS 超时 host=\(target.host ?? "?")")
            return nil
        }
        session.finishTasksAndInvalidate()
        if let error = delegate.error {
            let nsError = error as NSError
            TunnelLog.log("[mitm] 上游 HTTPS 失败 host=\(target.host ?? "?") domain=\(nsError.domain) code=\(nsError.code)")
            return nil
        }
        guard let http = delegate.response else {
            TunnelLog.log("[mitm] 上游 HTTPS 无响应 host=\(target.host ?? "?")")
            return nil
        }
        var message = HTTPMessage(
            startLine: "HTTP/1.1 \(http.statusCode) OK")
        message.statusCode = http.statusCode
        for (name, value) in http.allHeaderFields {
            message.headers.append(
                (name: String(describing: name),
                 value: String(describing: value)))
        }
        return Result(message: message, body: delegate.data)
    }
}

// MARK: - JS 脚本（Surge 子集：$request/$response/$done）

enum ScriptRunner {
    /// 脚本串行执行：130KB 级脚本 + JSContext 并发跑会把扩展内存
    /// 顶过系统 50MiB 上限被杀，表现为 VPN 老是断开（2027-01-02 真机）。
    private static let executionLock = NSLock()

    /// 注入 console（回传隧道日志）、atob/btoa 与异常日志。
    /// JSContext 默认没有 console，脚本里 console.log 会抛错或无声消失，
    /// 探针脚本靠它回传——必须桥到 TunnelLog，AI 读日志才看得到。
    private static func installEnvironment(
        context: JSContext, scriptName: String
    ) {
        context.exceptionHandler = { _, exception in
            TunnelLog.log("[mitm] 脚本 \(scriptName) 异常：\(exception?.toString() ?? "?")")
        }
        let nativeLog: @convention(block) (String) -> Void = { message in
            TunnelLog.log("[mitm] 脚本 \(scriptName) console: \(SensitiveMasker.maskText(String(message.prefix(500))))")
        }
        context.setObject(nativeLog,
                          forKeyedSubscript: "__mengyuLog" as NSString)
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
        // JavaScriptCore 缺 TextEncoder/TextDecoder/URLSearchParams/setTimeout，
        // 现成 Surge/Egern 脚本（如 youtube.single.response）会直接抛
        // ReferenceError: Can't find variable: TextEncoder（2027-01-02 真机日志）。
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
        // 无 runloop：定时器同步执行，避免 ReferenceError 与 $done 悬空。
        var setTimeout = function(fn) {
          if (typeof fn === 'function') {
            var args = Array.prototype.slice.call(arguments, 2);
            try { fn.apply(null, args); } catch (e) { console.error(String(e)); }
          }
          return 0;
        };
        var clearTimeout = function() {};
        var setInterval = setTimeout;
        var clearInterval = clearTimeout;
        var $environment = { 'surge-version': 'MengYu', 'surge-build': 'MengYu' };
        var $script = { name: '', type: '' };
        var $persistentStore = {
          read: function() { return null; },
          write: function() { return true; }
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

    /// Data 直达 JS Uint8Array（TypedArray C 接口），省掉
    /// base64 字符串 + JS 逐字节解码的几份拷贝。
    private static func uint8ArrayValue(
        _ data: Data, context: JSContext
    ) -> JSValue? {
        let count = data.count
        guard let buffer = malloc(max(count, 1)) else { return nil }
        if count > 0 {
            data.copyBytes(
                to: buffer.assumingMemoryBound(to: UInt8.self), count: count)
        }
        var exception: JSValueRef?
        let object = JSObjectMakeTypedArrayWithBytesNoCopy(
            context.jsGlobalContextRef,
            kJSTypedArrayTypeUint8Array,
            buffer, count,
            { pointer, _ in free(pointer) },
            nil, &exception)
        guard let object else {
            free(buffer)
            return nil
        }
        return JSValue(jsValueRef: object, in: context)
    }

    /// $done 的 body 兼容四种写法：bodyBase64 字符串、body 字符串、
    /// body Uint8Array/ArrayBuffer（Surge binary-body-mode 标准）、body 数组。
    private static func doneBodyData(
        _ value: JSValue?, context: JSContext,
        originalBase64: String, textInput: Bool
    ) -> Data? {
        guard let value, value.isObject else { return nil }
        if let b64 = value.objectForKeyedSubscript("bodyBase64"),
           b64.isString, let text = b64.toString(),
           // $done($response) 会带回原始 bodyBase64，只有被脚本改过才采用
           text != originalBase64,
           let decoded = Data(base64Encoded: text) {
            return decoded
        }
        guard let body = value.objectForKeyedSubscript("body"),
              !body.isUndefined, !body.isNull else { return nil }
        if body.isString, let text = body.toString() {
            return textInput ? Data(text.utf8) : dataFromJSString(text)
        }
        context.setObject(body,
                          forKeyedSubscript: "__mengyuDoneBody" as NSString)
        let result = context.evaluateScript("""
        (function() {
          var b = __mengyuDoneBody;
          var bytes = null;
          if (b instanceof Uint8Array) bytes = b;
          else if (typeof ArrayBuffer !== 'undefined' && b instanceof ArrayBuffer) {
            bytes = new Uint8Array(b);
          } else if (Array.isArray(b)) bytes = new Uint8Array(b);
          else if (b && typeof b === 'object' && typeof b.length === 'number') {
            bytes = new Uint8Array(b);
          }
          if (!bytes) return null;
          var s = '';
          for (var i = 0; i < bytes.length; i += 8192) {
            s += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
          }
          return btoa(s);
        })()
        """)
        guard let result, result.isString, let text = result.toString() else {
            return nil
        }
        return Data(base64Encoded: text)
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

    /// 文本响应脚本：$response.body 字符串 + bodyBase64；
    /// $done({}) 或 $done() 表示保持原响应（成功，不是失败）。
    static func run(
        script: ModuleScript, url: String, status: Int,
        headers: [(name: String, value: String)], body: String
    ) -> String? {
        executionLock.lock()
        defer { executionLock.unlock() }
        guard script.code.count <= 2_000_000,
              let context = JSContext() else { return nil }
        installEnvironment(context: context, scriptName: script.name)
        var doneCalled = false
        var doneValue: JSValue?
        // JSValue 强引用 JSContext，而 context 又持有下面的 $done 闭包：
        // 不清空就成环，每次执行都泄漏整个 JSContext（含脚本）。
        defer { doneValue = nil }
        let done: @convention(block) (JSValue?) -> Void = { value in
            doneCalled = true
            doneValue = value
        }
        context.setObject(done, forKeyedSubscript: "$done" as NSString)
        context.setObject(script.argument ?? "",
                          forKeyedSubscript: "$argument" as NSString)
        context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
        context.setObject(headerDict(headers),
                          forKeyedSubscript: "__mengyuHeaders" as NSString)
        context.setObject(body, forKeyedSubscript: "__mengyuBody" as NSString)
        context.setObject(Data(body.utf8).base64EncodedString(),
                          forKeyedSubscript: "__mengyuBodyBase64" as NSString)
        context.setObject(status,
                          forKeyedSubscript: "__mengyuStatus" as NSString)
        context.evaluateScript("""
        var $request = { url: __mengyuURL, method: 'GET', headers: __mengyuHeaders };
        var $response = {
          status: __mengyuStatus, headers: __mengyuHeaders,
          body: __mengyuBody, bodyBase64: __mengyuBodyBase64
        };
        """)
        context.evaluateScript(script.code)
        guard doneCalled else { return nil }
        guard let data = doneBodyData(
            doneValue, context: context,
            originalBase64: Data(body.utf8).base64EncodedString(),
            textInput: true) else {
            return body
        }
        return String(data: data, encoding: .utf8) ?? body
    }

    /// 二进制响应脚本（Surge binary-body-mode）：$response.body 是
    /// Uint8Array，同时保留 bodyBase64；$done 可回 Uint8Array、
    /// bodyBase64 或二进制字符串；$done({}) 保持原响应。
    static func runBinary(
        script: ModuleScript, url: String, status: Int,
        headers: [(name: String, value: String)], body: Data
    ) -> Data? {
        executionLock.lock()
        defer { executionLock.unlock() }
        guard script.code.count <= 2_000_000,
              let context = JSContext() else { return nil }
        installEnvironment(context: context, scriptName: script.name)
        var doneCalled = false
        var doneValue: JSValue?
        // JSValue 强引用 JSContext，而 context 又持有下面的 $done 闭包：
        // 不清空就成环，每次执行都泄漏整个 JSContext（含脚本）。
        defer { doneValue = nil }
        let done: @convention(block) (JSValue?) -> Void = { value in
            doneCalled = true
            doneValue = value
        }
        context.setObject(done, forKeyedSubscript: "$done" as NSString)
        context.setObject(script.argument ?? "",
                          forKeyedSubscript: "$argument" as NSString)
        context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
        context.setObject(headerDict(headers),
                          forKeyedSubscript: "__mengyuHeaders" as NSString)
        context.setObject(body.base64EncodedString(),
                          forKeyedSubscript: "__mengyuBodyBase64" as NSString)
        context.setObject(status,
                          forKeyedSubscript: "__mengyuStatus" as NSString)
        if let bytes = Self.uint8ArrayValue(body, context: context) {
            context.setObject(bytes,
                              forKeyedSubscript: "__mengyuBodyBytes" as NSString)
        }
        context.evaluateScript("""
        var $request = { url: __mengyuURL, method: 'POST', headers: __mengyuHeaders };
        var $response = {
          status: __mengyuStatus, headers: __mengyuHeaders,
          bodyBase64: __mengyuBodyBase64,
          body: (typeof __mengyuBodyBytes !== 'undefined')
            ? __mengyuBodyBytes
            : __mengyuBytesFromBase64(__mengyuBodyBase64)
        };
        """)
        context.evaluateScript(script.code)
        guard doneCalled else { return nil }
        return doneBodyData(
            doneValue, context: context,
            originalBase64: body.base64EncodedString(),
            textInput: false) ?? body
    }

    /// http-request 脚本：$request{url,method,headers,body,bodyBase64} 进，
    /// $done({url,headers,body,bodyBase64}) 出；未给的字段保持原样。
    static func runRequest(
        script: ModuleScript, url: String, method: String,
        headers: [(name: String, value: String)], body: Data
    ) -> (url: String, headers: [(name: String, value: String)], body: Data)? {
        executionLock.lock()
        defer { executionLock.unlock() }
        guard script.code.count <= 2_000_000,
              let context = JSContext() else { return nil }
        installEnvironment(context: context, scriptName: script.name)
        var doneCalled = false
        var doneValue: JSValue?
        // JSValue 强引用 JSContext，而 context 又持有下面的 $done 闭包：
        // 不清空就成环，每次执行都泄漏整个 JSContext（含脚本）。
        defer { doneValue = nil }
        let done: @convention(block) (JSValue?) -> Void = { value in
            doneCalled = true
            doneValue = value
        }
        context.setObject(done, forKeyedSubscript: "$done" as NSString)
        context.setObject(script.argument ?? "",
                          forKeyedSubscript: "$argument" as NSString)
        context.setObject(url, forKeyedSubscript: "__mengyuURL" as NSString)
        context.setObject(method,
                          forKeyedSubscript: "__mengyuMethod" as NSString)
        context.setObject(headerDict(headers),
                          forKeyedSubscript: "__mengyuHeaders" as NSString)
        context.setObject(body.base64EncodedString(),
                          forKeyedSubscript: "__mengyuBodyBase64" as NSString)
        let textBody = script.binaryBody
            ? nil : String(data: body, encoding: .utf8)
        if let text = textBody {
            context.setObject(text,
                              forKeyedSubscript: "__mengyuBody" as NSString)
        }
        context.evaluateScript("""
        var $request = {
          url: __mengyuURL, method: __mengyuMethod, headers: __mengyuHeaders,
          bodyBase64: __mengyuBodyBase64,
          body: (typeof __mengyuBody !== 'undefined')
            ? __mengyuBody
            : __mengyuBytesFromBase64(__mengyuBodyBase64)
        };
        """)
        context.evaluateScript(script.code)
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
               headersValue.isObject,
               let dict = headersValue.toDictionary() as? [String: Any] {
                resultHeaders = dict.map {
                    (name: $0.key, value: String(describing: $0.value))
                }
            }
            if let data = doneBodyData(
                value, context: context,
                originalBase64: body.base64EncodedString(),
                textInput: textBody != nil) {
                resultBody = data
            }
        }
        return (resultURL, resultHeaders, resultBody)
    }
}
