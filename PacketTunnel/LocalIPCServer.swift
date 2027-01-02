import Darwin
import Foundation

/// 隧道扩展内的极简本地回环 IPC 服务：
/// - 严格只绑定 127.0.0.1（永不监听 0.0.0.0 / 局域网）
/// - 强制校验每次连接经 providerConfiguration 下发的随机 Bearer 令牌（令牌绝不进日志）
/// - 用于在 App Group 不可用且重签环境下 sendProviderMessage 回 nil 时，
///   由主 App 可靠拉取隧道状态、内核版本与内存日志快照。
final class LocalIPCServer {
    struct Snapshot {
        var status: String
        var coreVersion: String
        var log: String
    }

    private let requestedPort: UInt16
    private let secret: String
    private let snapshotProvider: () -> Snapshot
    private let queue = DispatchQueue(label: "com.suanran.mengyu.local-ipc", qos: .utility)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private(set) var boundPort: UInt16 = 0

    init(port: UInt16, secret: String, snapshotProvider: @escaping () -> Snapshot) {
        self.requestedPort = port
        self.secret = secret
        self.snapshotProvider = snapshotProvider
    }

    deinit {
        stop()
    }

    func start() throws {
        guard !secret.isEmpty else {
            throw NSError(
                domain: "MengYu", code: 30,
                userInfo: [NSLocalizedDescriptionKey: "本地 IPC 缺少鉴权令牌"])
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
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian) // 127.0.0.1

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
        guard listen(fd, 8) == 0 else {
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
        if oldFD >= 0 {
            _ = shutdown(oldFD, SHUT_RDWR)
        }

        queue.async { [weak self] in
            defer { close(fd) }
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
            // 只做 shutdown 唤醒阻塞中的 accept，由 acceptLoop 退出时统一 close(fd)，杜绝关后复用竞争。
            _ = shutdown(fd, SHUT_RDWR)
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
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 4096)
        var received = Data()
        while received.count < 4096 {
            let n = recv(fd, &buffer, buffer.count - received.count, 0)
            if n <= 0 { break }
            received.append(buffer, count: n)
            if received.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let requestText = String(data: received, encoding: .utf8) else {
            writeResponse(fd: fd, status: "400 Bad Request", body: Data())
            return
        }
        let lines = requestText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            writeResponse(fd: fd, status: "400 Bad Request", body: Data())
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            writeResponse(fd: fd, status: "405 Method Not Allowed", body: Data())
            return
        }
        let path = String(parts[1])

        // 校验 Authorization: Bearer <secret>
        var authHeader: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "authorization" {
                    authHeader = line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        guard let authHeader, constantTimeEquals(authHeader, "Bearer \(secret)") else {
            writeResponse(fd: fd, status: "403 Forbidden", body: Data())
            return
        }

        guard path == "/status" || path.hasPrefix("/status?") else {
            writeResponse(fd: fd, status: "404 Not Found", body: Data())
            return
        }

        let snap = snapshotProvider()
        let payload: [String: String] = [
            "status": snap.status,
            "coreVersion": snap.coreVersion,
            "log": snap.log,
            "channel": "loopback-ipc",
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        writeResponse(
            fd: fd,
            status: "200 OK",
            contentType: "application/json; charset=utf-8",
            body: body
        )
    }

    private func writeResponse(
        fd: Int32,
        status: String,
        contentType: String = "text/plain; charset=utf-8",
        body: Data
    ) {
        let header =
            "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "Cache-Control: no-store\r\n\r\n"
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
            userInfo: [NSLocalizedDescriptionKey: "LocalIPC \(op) 失败 (errno=\(code))"])
    }
}
