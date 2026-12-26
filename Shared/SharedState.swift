import Foundation

/// App / 隧道扩展 / 小组件三方共享状态，走 App Group。
enum SharedState {
    static let appGroupID = "group.com.suanran.mengyu"
    static let tunnelBundleID = "com.suanran.mengyu.tunnel"

    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroupID) }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var configFileURL: URL? { containerURL?.appendingPathComponent("config.yaml") }
    static var logFileURL: URL? { containerURL?.appendingPathComponent("tunnel.log") }

    // MARK: - 配置与开关（主 App 写，扩展读）

    static var configName: String {
        get { defaults?.string(forKey: "configName") ?? "" }
        set { defaults?.set(newValue, forKey: "configName") }
    }

    static var loopbackEnabled: Bool {
        get { defaults?.object(forKey: "loopbackEnabled") as? Bool ?? true }
        set { defaults?.set(newValue, forKey: "loopbackEnabled") }
    }

    static let httpPort = 3080
    static let socksPort = 3090
    static let loopbackAddress = "10.7.0.1"

    // MARK: - 运行状态（扩展写，主 App 与小组件读）

    static var tunnelRunning: Bool {
        get { defaults?.bool(forKey: "tunnelRunning") ?? false }
        set { defaults?.set(newValue, forKey: "tunnelRunning") }
    }

    static var coreVersion: String {
        get { defaults?.string(forKey: "coreVersion") ?? "" }
        set { defaults?.set(newValue, forKey: "coreVersion") }
    }

    // MARK: - 共享日志

    private static let logLock = NSLock()
    private static let maxLogBytes = 512 * 1024

    static func appendLog(_ line: String) {
        guard let url = logFileURL else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)\n"
        logLock.lock()
        defer { logLock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(entry.utf8))
        } else {
            try? Data(entry.utf8).write(to: url)
        }
        // 超限截断，保留后半
        if let data = try? Data(contentsOf: url), data.count > maxLogBytes {
            try? data.suffix(maxLogBytes / 2).write(to: url)
        }
    }

    static func readLog() -> String {
        guard let url = logFileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }

    static func clearLog() {
        if let url = logFileURL { try? FileManager.default.removeItem(at: url) }
    }
}
