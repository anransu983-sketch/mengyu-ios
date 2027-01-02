import Foundation
import os

/// 隧道扩展日志：内存环形缓冲 + os_log + 共享文件（App Group 可用时）。
///
/// App Group 缺失时扩展写的文件在自己沙盒里，主 App 读不到——这正是
/// 0.1.3「隧道日志为空」的原因。0.1.4 起主 App 用 sendProviderMessage
/// 向扩展拉 snapshot()，不依赖 App Group。
enum TunnelLog {
    private static let lock = NSLock()
    private static var ring: [String] = []
    private static let maxLines = 400
    private static let dateFormatter = ISO8601DateFormatter()
    private static let logger = Logger(
        subsystem: "com.suanran.mengyu.tunnel", category: "tunnel")

    static func log(_ line: String) {
        lock.lock()
        let stamp = dateFormatter.string(from: Date())
        let entry = "[\(stamp)] \(line)"
        ring.append(entry)
        if ring.count > maxLines { ring.removeFirst(ring.count - maxLines) }
        lock.unlock()
        logger.log("\(line, privacy: .public)")
        // App Group 可用时同步落共享文件；不可用时写扩展沙盒（主 App 读不到，仅留痕）
        SharedState.appendLog(line)
    }

    private static let deduper = FailureLogDeduper()

    /// 同类失败去重限频（60 秒窗口合并计数），不刷屏淹没有效行。
    static func logDeduped(key: String, _ line: String) {
        if let out = deduper.line(key: key, message: line) {
            log(out)
        }
    }

    static func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return ring.joined(separator: "\n")
    }
}
