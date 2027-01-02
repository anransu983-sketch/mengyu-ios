import Foundation

/// App 内持久日志：存主 App 沙盒，不依赖 App Group。
/// 导入每一步、连接操作都记；订阅地址只记 host，节点凭据一律不记。
enum AppLog {
    private static let lock = NSLock()
    private static let maxBytes = 512 * 1024

    static var fileURL: URL {
        SharedState.sandboxDirectory.appendingPathComponent("app.log")
    }

    static func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)\n"
        lock.lock()
        defer { lock.unlock() }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(entry.utf8))
        } else {
            try? Data(entry.utf8).write(to: fileURL)
        }
        // 判大小只看文件属性，不读全文；确需截断时才读
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        if size > maxBytes, let data = try? Data(contentsOf: fileURL) {
            var tail = data.suffix(maxBytes / 2)
            // 丢弃截断点后的不完整首行，避免切碎 UTF-8 多字节字符
            if let newline = tail.firstIndex(of: 0x0A) {
                tail = tail[tail.index(after: newline)...]
            } else {
                while let first = tail.first, first & 0xC0 == 0x80 { tail = tail.dropFirst() }
            }
            try? Data(tail).write(to: fileURL)
        }
        // App Group 可用时同步一份到共享日志，隧道页能看到全貌
        if SharedState.appGroupAvailable {
            SharedState.appendLog(line)
        }
    }

    static func read() -> String {
        (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
