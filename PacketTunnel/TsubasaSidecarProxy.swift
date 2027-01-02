import Darwin
import Foundation

/// 单个 Tsubasa 节点的本地回环 SOCKS5 旁路代理（仅绑 127.0.0.1）：
/// - 供上游 mihomo 内核以标准 `type: socks5` 出站接入（零修改 Clash.xcframework）
/// - 支持 SOCKS5 TCP CONNECT（IPv4 / 域名 / IPv6）与 UDP ASSOCIATE
/// - 按需懒建立 Tsubasa v2 会话，多条流共享会话，断线自动重连。
final class TsubasaSidecarServer: @unchecked Sendable {
    let node: TsubasaSidecarNode
    private let logLine: @Sendable (String) -> Void
    private let stateLock = NSLock()
    private let clientLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private(set) var boundPort: UInt16 = 0
    private var activeClient: TsubasaClient?
    private let acceptQueue = DispatchQueue(label: "com.suanran.mengyu.tsubasa.socks.accept", qos: .utility)
    private let workerQueue = DispatchQueue(
        label: "com.suanran.mengyu.tsubasa.socks.worker", qos: .userInitiated, attributes: .concurrent)

    init(node: TsubasaSidecarNode, logLine: @escaping @Sendable (String) -> Void) {
        self.node = node
        self.logLine = logLine
    }

    deinit {
        stop()
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "Tsubasa 旁路 socket 创建失败"])
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = node.localPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)

        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "Tsubasa 旁路监听 127.0.0.1:\(node.localPort) 失败 (errno=\(err))"])
        }
        guard listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "Tsubasa 旁路 listen 失败 (errno=\(err))"])
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &boundLen)
            }
        }
        boundPort = UInt16(bigEndian: bound.sin_port)

        stateLock.withLock {
            self.listenFD = fd
            self.running = true
        }
        acceptQueue.async { [weak self] in
            defer { Darwin.close(fd) }
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        let fd: Int32 = stateLock.withLock {
            running = false
            let f = listenFD
            listenFD = -1
            return f
        }
        if fd >= 0 {
            // 只做 shutdown 唤醒 accept，由 acceptLoop 退出时统一 close(fd)，杜绝关后复用竞争
            _ = shutdown(fd, SHUT_RDWR)
        }
        let client: TsubasaClient? = clientLock.withLock {
            let c = activeClient
            activeClient = nil
            return c
        }
        client?.close()
    }

    private func isRunning() -> Bool {
        stateLock.withLock { running }
    }

    private let tcpSlots = DispatchSemaphore(value: 24)
    private let dialLock = NSLock()

    private func ensureClient() throws -> TsubasaClient {
        guard isRunning() else {
            throw TsubasaClientError.sessionClosed
        }
        if let existing = clientLock.withLock({ activeClient }), existing.isConnected {
            return existing
        }
        // 串行拨号但不长时间持有 clientLock，避免阻塞 stop()
        dialLock.lock()
        defer { dialLock.unlock() }
        guard isRunning() else {
            throw TsubasaClientError.sessionClosed
        }
        if let existing = clientLock.withLock({ activeClient }), existing.isConnected {
            return existing
        }
        let stale = clientLock.withLock { () -> TsubasaClient? in
            let old = activeClient
            activeClient = nil
            return old
        }
        stale?.close()
        let fresh = TsubasaClient(node: node, logLine: logLine)
        try fresh.connect()
        guard isRunning() else {
            fresh.close()
            throw TsubasaClientError.sessionClosed
        }
        clientLock.withLock {
            activeClient = fresh
        }
        return fresh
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
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleSOCKS5Client(fd: clientFD)
            }
        }
    }

    // MARK: - RFC 1928 SOCKS5 协议处理

    private func handleSOCKS5Client(fd: Int32) {
        defer { Darwin.close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 1. 方法协商
        guard let greeting = readExact(fd: fd, count: 2), greeting[0] == 0x05 else { return }
        let nMethods = Int(greeting[1])
        guard nMethods > 0, let methods = readExact(fd: fd, count: nMethods) else { return }
        guard methods.contains(0x00) else {
            _ = writeAll(fd: fd, data: Data([0x05, 0xFF]))
            return
        }
        guard writeAll(fd: fd, data: Data([0x05, 0x00])) else { return }

        // 2. 请求解析：VER(1) CMD(1) RSV(1) ATYP(1) DST.ADDR DST.PORT(2)
        guard let reqHead = readExact(fd: fd, count: 4), reqHead[0] == 0x05 else { return }
        let cmd = reqHead[1]
        let atyp = reqHead[3]
        // RFC 1928 §4: UDP ASSOCIATE (0x03) 允许 DST.ADDR=0.0.0.0, DST.PORT=0
        guard let target = readSOCKS5Address(fd: fd, atyp: atyp, allowZeroPort: cmd == 0x03) else {
            sendSOCKS5Reply(fd: fd, rep: 0x08) // address type not supported
            return
        }

        switch cmd {
        case 0x01: // CONNECT (TCP)
            handleTCPConnect(fd: fd, host: target.host, port: target.port)
        case 0x03: // UDP ASSOCIATE
            handleUDPAssociate(controlFD: fd)
        default:
            sendSOCKS5Reply(fd: fd, rep: 0x07) // command not supported
        }
    }

    private func handleTCPConnect(fd: Int32, host: String, port: UInt16) {
        tcpSlots.wait()
        defer { tcpSlots.signal() }

        let stream: TsubasaStream
        do {
            let client = try ensureClient()
            stream = try client.openTCPStream(host: host, port: port)
        } catch {
            logLine("[tsubasa:\(node.name)] CONNECT \(host):\(port) 失败：\(error.localizedDescription)")
            sendSOCKS5Reply(fd: fd, rep: 0x05)
            return
        }

        sendSOCKS5Reply(fd: fd, rep: 0x00, bindIP: [127, 0, 0, 1], bindPort: boundPort)

        var zeroTV = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))

        let group = DispatchGroup()
        // 下行独立线程（不挤占 GCD 线程池上限）；读超时时继续保活长连接，不 60s 强断。
        group.enter()
        Thread.detachNewThread { [weak self] in
            defer {
                _ = shutdown(fd, SHUT_WR)
                group.leave()
            }
            while self?.isRunning() == true {
                do {
                    let data = try stream.read(maxBytes: 16384, timeout: 15)
                    if data.isEmpty { break }
                    if !Self.writeAllStatic(fd: fd, data: data) {
                        stream.close()
                        break
                    }
                } catch TsubasaClientError.timeout {
                    if !stream.isAlive { break }
                    continue
                } catch {
                    break
                }
            }
        }

        // 上行：SOCKS5 TCP -> TsubasaStream
        var buf = [UInt8](repeating: 0, count: 16384)
        while isRunning() {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            do {
                try stream.write(Data(buf[0..<n]))
            } catch {
                stream.close()
                break
            }
        }
        stream.closeWrite()
        // 等待下行线程完全退出后再关闭 stream 与 fd，既不误杀长响应半关闭，也杜绝关后 FD 复用写入。
        group.wait()
        stream.close()
    }

    private func handleUDPAssociate(controlFD: Int32) {
        let udpFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard udpFD >= 0 else {
            sendSOCKS5Reply(fd: controlFD, rep: 0x01)
            return
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(udpFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOK else {
            Darwin.close(udpFD)
            sendSOCKS5Reply(fd: controlFD, rep: 0x01)
            return
        }
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(udpFD, sa, &boundLen)
            }
        }
        let udpPort = UInt16(bigEndian: bound.sin_port)
        sendSOCKS5Reply(fd: controlFD, rep: 0x00, bindIP: [127, 0, 0, 1], bindPort: udpPort)

        let flowsLock = NSLock()
        var udpFlows: [String: TsubasaStream] = [:]
        var stopped = false
        let udpGroup = DispatchGroup()
        defer {
            let active = flowsLock.withLock { () -> [TsubasaStream] in
                stopped = true
                let list = Array(udpFlows.values)
                udpFlows.removeAll()
                return list
            }
            for s in active { s.close() }
            // 等所有 UDP 回包线程退出后再 close(udpFD)，防止关后复用 FD 串写
            udpGroup.wait()
            Darwin.close(udpFD)
        }

        // 同时轮询 TCP 控制连接关闭与 UDP 报到达
        var buf = [UInt8](repeating: 0, count: 65535)
        var pfds = [
            pollfd(fd: controlFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: udpFD, events: Int16(POLLIN), revents: 0),
        ]
        while isRunning() {
            pfds[0].revents = 0
            pfds[1].revents = 0
            let rc = poll(&pfds, 2, 1000)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }
            if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                var probe: UInt8 = 0
                if recv(controlFD, &probe, 1, MSG_DONTWAIT) <= 0 { break }
            }
            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                var peerAddr = sockaddr_in()
                var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(udpFD, &buf, buf.count, 0, sa, &peerLen)
                    }
                }
                guard n > 4 else { continue }
                let raw = Data(buf[0..<n])
                guard let parsed = Self.parseSOCKS5UDPPacket(raw) else { continue }
                let key = "\(parsed.host):\(parsed.port)"
                let stream: TsubasaStream?
                if let existing = flowsLock.withLock({ udpFlows[key] }), existing.isAlive {
                    stream = existing
                } else if let client = try? ensureClient(),
                          let created = try? client.openUDPStream(host: parsed.host, port: parsed.port) {
                    flowsLock.withLock { udpFlows[key] = created }
                    stream = created
                    let targetHost = parsed.host
                    let targetPort = parsed.port
                    let capturedPeer = peerAddr
                    udpGroup.enter()
                    Thread.detachNewThread {
                        defer {
                            flowsLock.withLock {
                                if udpFlows[key] === created {
                                    udpFlows.removeValue(forKey: key)
                                }
                            }
                            created.close()
                            udpGroup.leave()
                        }
                        while !flowsLock.withLock({ stopped }) {
                            guard let resp = try? created.readDatagram(timeout: 30) else { break }
                            let wrapped = Self.encodeSOCKS5UDPPacket(host: targetHost, port: targetPort, payload: resp)
                            var dest = capturedPeer
                            _ = wrapped.withUnsafeBytes { ptr in
                                withUnsafePointer(to: &dest) { addrPtr in
                                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                        sendto(udpFD, ptr.baseAddress, wrapped.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                                    }
                                }
                            }
                        }
                    }
                } else {
                    stream = nil
                }
                try? stream?.sendDatagram(parsed.payload)
            }
        }
    }

    // MARK: - SOCKS5 编解码辅助

    private func readSOCKS5Address(fd: Int32, atyp: UInt8, allowZeroPort: Bool = false) -> (host: String, port: UInt16)? {
        let host: String
        switch atyp {
        case 0x01: // IPv4
            guard let b = readExact(fd: fd, count: 4) else { return nil }
            host = "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
        case 0x03: // Domain
            guard let lenBuf = readExact(fd: fd, count: 1) else { return nil }
            let len = Int(lenBuf[0])
            guard len > 0, let nameBuf = readExact(fd: fd, count: len),
                  let domain = String(data: nameBuf, encoding: .utf8) else { return nil }
            host = domain
        case 0x04: // IPv6
            guard let b = readExact(fd: fd, count: 16) else { return nil }
            var addr6 = in6_addr()
            withUnsafeMutableBytes(of: &addr6) { $0.copyBytes(from: b) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else { return nil }
            host = String(cString: buf)
        default:
            return nil
        }
        guard let portBuf = readExact(fd: fd, count: 2) else { return nil }
        let port = (UInt16(portBuf[0]) << 8) | UInt16(portBuf[1])
        if !allowZeroPort {
            guard port > 0 else { return nil }
        }
        return (host, port)
    }

    private func sendSOCKS5Reply(fd: Int32, rep: UInt8, bindIP: [UInt8] = [0, 0, 0, 0], bindPort: UInt16 = 0) {
        let reply: [UInt8] = [
            0x05, rep, 0x00, 0x01,
            bindIP[0], bindIP[1], bindIP[2], bindIP[3],
            UInt8(bindPort >> 8), UInt8(bindPort & 0xFF),
        ]
        _ = writeAll(fd: fd, data: Data(reply))
    }

    static func parseSOCKS5UDPPacket(_ data: Data) -> (host: String, port: UInt16, payload: Data)? {
        let pkt = Data(data)
        guard pkt.count >= 7, pkt[2] == 0x00 else { return nil } // FRAG=0 only
        let atyp = pkt[3]
        var offset = 4
        let host: String
        switch atyp {
        case 0x01:
            guard pkt.count >= offset + 4 + 2 else { return nil }
            host = "\(pkt[offset]).\(pkt[offset + 1]).\(pkt[offset + 2]).\(pkt[offset + 3])"
            offset += 4
        case 0x03:
            guard pkt.count >= offset + 1 else { return nil }
            let len = Int(pkt[offset])
            offset += 1
            guard len > 0, pkt.count >= offset + len + 2,
                  let domain = String(data: pkt[offset..<(offset + len)], encoding: .utf8) else { return nil }
            host = domain
            offset += len
        case 0x04:
            guard pkt.count >= offset + 16 + 2 else { return nil }
            var addr6 = in6_addr()
            withUnsafeMutableBytes(of: &addr6) { $0.copyBytes(from: pkt[offset..<(offset + 16)]) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else { return nil }
            host = String(cString: buf)
            offset += 16
        default:
            return nil
        }
        let port = (UInt16(pkt[offset]) << 8) | UInt16(pkt[offset + 1])
        offset += 2
        return (host, port, Data(pkt[offset...]))
    }

    static func encodeSOCKS5UDPPacket(host: String, port: UInt16, payload: Data) -> Data {
        var out = Data([0x00, 0x00, 0x00])
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            out.append(0x01)
            withUnsafeBytes(of: &v4) { out.append(contentsOf: $0) }
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            out.append(0x04)
            withUnsafeBytes(of: &v6) { out.append(contentsOf: $0) }
        } else {
            let nameBytes = Data(host.utf8.prefix(255))
            out.append(0x03)
            out.append(UInt8(nameBytes.count))
            out.append(nameBytes)
        }
        out.append(UInt8(port >> 8))
        out.append(UInt8(port & 0xFF))
        out.append(payload)
        return out
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        var got = 0
        let ok = out.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            while got < count {
                let n = recv(fd, base.advanced(by: got), count - got, 0)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? out : nil
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        Self.writeAllStatic(fd: fd, data: data)
    }

    private static func writeAllStatic(fd: Int32, data: Data) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            while sent < data.count {
                let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// 管理当前隧道连接的所有 Tsubasa 旁路 SOCKS5 节点实例。
final class TsubasaSidecarManager: @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [TsubasaSidecarServer] = []

    var activeNodeSummary: String {
        lock.withLock {
            servers.map { "\($0.node.name)->127.0.0.1:\($0.boundPort)" }.joined(separator: ", ")
        }
    }

    func start(nodes: [TsubasaSidecarNode], logLine: @escaping @Sendable (String) -> Void) -> Int {
        stop()
        var started: [TsubasaSidecarServer] = []
        for node in nodes {
            let srv = TsubasaSidecarServer(node: node, logLine: logLine)
            do {
                try srv.start()
                started.append(srv)
                logLine("[tsubasa] 旁路 SOCKS5 已就绪：\(node.name) -> 127.0.0.1:\(srv.boundPort) -> \(node.server):\(node.port)")
            } catch {
                logLine("[tsubasa] 节点「\(node.name)」旁路启动失败：\(error.localizedDescription)")
            }
        }
        lock.withLock { servers = started }
        return started.count
    }

    func stop() {
        let list: [TsubasaSidecarServer] = lock.withLock {
            let copy = servers
            servers = []
            return copy
        }
        for srv in list {
            srv.stop()
        }
    }
}
