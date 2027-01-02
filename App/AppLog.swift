import Foundation

/// App 内持久日志：存主 App 沙盒，不依赖 App Group。
/// 导入每一步、连接操作都记；订阅地址只记 host，节点凭据一律不记。
/// 写入走串行后台队列，调用方（含主线程）永不被文件 I/O 阻塞；
/// read/clear 同队列同步执行，保证读到已排队写入的内容。
enum AppLog {
    private static let queue = DispatchQueue(label: "mengyu.applog", qos: .utility)
    private static let maxBytes = 512 * 1024
    /// formatter 只在 queue 上使用，复用一份（ISO8601DateFormatter 非线程安全）。
    private static let formatter = ISO8601DateFormatter()
    /// fileURL 只算一次：SharedState.sandboxDirectory 每次访问都做 createDirectory。
    private static let cachedFileURL =
        SharedState.sandboxDirectory.appendingPathComponent("app.log")

    static var fileURL: URL { cachedFileURL }

    static func log(_ line: String) {
        queue.async {
            let entry = "[\(formatter.string(from: Date()))] \(line)\n"
            if let handle = try? FileHandle(forWritingTo: cachedFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(entry.utf8))
            } else {
                try? Data(entry.utf8).write(to: cachedFileURL)
            }
            // 判大小只看文件属性，不读全文；确需截断时才读
            let attrs = try? FileManager.default.attributesOfItem(atPath: cachedFileURL.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            if size > maxBytes, let data = try? Data(contentsOf: cachedFileURL) {
                var tail = data.suffix(maxBytes / 2)
                // 丢弃截断点后的不完整首行，避免切碎 UTF-8 多字节字符
                if let newline = tail.firstIndex(of: 0x0A) {
                    tail = tail[tail.index(after: newline)...]
                } else {
                    while let first = tail.first, first & 0xC0 == 0x80 { tail = tail.dropFirst() }
                }
                try? Data(tail).write(to: cachedFileURL)
            }
            // App Group 可用时同步一份到共享日志，隧道页能看到全貌
            if SharedState.appGroupAvailable {
                SharedState.appendLog(line)
            }
        }
    }

    static func read() -> String {
        queue.sync { (try? String(contentsOf: cachedFileURL, encoding: .utf8)) ?? "" }
    }

    static func clear() {
        queue.sync { try? FileManager.default.removeItem(at: cachedFileURL) }
    }
}
