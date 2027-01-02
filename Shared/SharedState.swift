import Foundation

/// App / 隧道扩展 / 小组件三方共享状态。
///
/// App Group 是首选通道，但签名工具/描述文件可能没给 application-groups 权益，
/// 容器会直接不可用。0.1.2 起 App Group 缺失不能阻断导入和连接：
/// - 配置主存储在主 App 沙盒（Documents/MengYu），App Group 只作最佳努力镜像；
/// - 连接时配置全文经 NETunnelProviderProtocol.providerConfiguration 传给扩展；
/// - 日志写 App Group，写不了就写各自沙盒（此时隧道日志主 App 看不到，属降级）。
enum SharedState {
    static let appGroupID = "group.com.suanran.mengyu"
    static let tunnelBundleID = "com.suanran.mengyu.tunnel"

    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroupID) }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// App Group 容器是否真的可用（签名权益缺失时为 false）。
    static var appGroupAvailable: Bool { containerURL != nil }

    /// App Group 探测诊断（脱敏，可进日志/诊断复制）：
    /// 证书的 application-groups 若是固定 ID 列表且不含 group.com.suanran.mengyu，
    /// containerURL 为 nil、suite 即使能读写也不跨进程共享。
    static var appGroupDiagnostic: String {
        let container = containerURL == nil ? "nil" : "可用"
        var suite = "nil"
        if let defaults {
            let probeKey = "mengyuGroupProbe"
            defaults.set("1", forKey: probeKey)
            suite = defaults.string(forKey: probeKey) == "1" ? "可读写(不证明跨进程共享)" : "读写失败"
        }
        return "AppGroup[\(appGroupID)] container=\(container) suite=\(suite)"
    }

    /// App Group 里的配置镜像（扩展兜底读取用，可能为 nil）。
    static var configFileURL: URL? { containerURL?.appendingPathComponent("config.yaml") }
    static var logFileURL: URL? { containerURL?.appendingPathComponent("tunnel.log") }

    // MARK: - 沙盒兜底（每个进程自己的容器，永远可写）

    static var sandboxDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = documents.appendingPathComponent("MengYu", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var sandboxConfigURL: URL { sandboxDirectory.appendingPathComponent("config.yaml") }
    static var sandboxConfigNameURL: URL { sandboxDirectory.appendingPathComponent("config-name.txt") }
    static var sandboxLogURL: URL { sandboxDirectory.appendingPathComponent("tunnel.log") }

    // MARK: - 配置与开关（主 App 写，扩展读）

    static var configName: String {
        get {
            if let name = defaults?.string(forKey: "configName"), !name.isEmpty { return name }
            if let name = UserDefaults.standard.string(forKey: "configName"), !name.isEmpty {
                return name
            }
            return (try? String(contentsOf: sandboxConfigNameURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        set {
            defaults?.set(newValue, forKey: "configName")
            UserDefaults.standard.set(newValue, forKey: "configName")
            try? newValue.write(to: sandboxConfigNameURL, atomically: true, encoding: .utf8)
        }
    }

    static var loopbackEnabled: Bool {
        get {
            if let value = defaults?.object(forKey: "loopbackEnabled") as? Bool { return value }
            if let value = UserDefaults.standard.object(forKey: "loopbackEnabled") as? Bool {
                return value
            }
            return true
        }
        set {
            defaults?.set(newValue, forKey: "loopbackEnabled")
            UserDefaults.standard.set(newValue, forKey: "loopbackEnabled")
        }
    }

    static let httpPort = 3080
    static let socksPort = 3090
    static let ipcPort: UInt16 = 3091
    static let controllerPort: UInt16 = 3092
    static let mitmPort: UInt16 = 3099
    static let tsubasaBasePort: UInt16 = 3100
    static let loopbackAddress = "10.7.0.1"

    // MARK: - 运行状态（扩展写，主 App 与小组件读）

    static var tunnelRunning: Bool {
        get { defaults?.bool(forKey: "tunnelRunning") ?? false }
        set { defaults?.set(newValue, forKey: "tunnelRunning") }
    }

    static var coreVersion: String {
        get {
            if let value = defaults?.string(forKey: "coreVersion"), !value.isEmpty { return value }
            return UserDefaults.standard.string(forKey: "coreVersion") ?? ""
        }
        set {
            defaults?.set(newValue, forKey: "coreVersion")
            UserDefaults.standard.set(newValue, forKey: "coreVersion")
        }
    }

    // MARK: - 日志（App Group 优先，沙盒兜底）

    private static let logLock = NSLock()
    private static let maxLogBytes = 512 * 1024

    private static var writableLogURL: URL { logFileURL ?? sandboxLogURL }

    static func appendLog(_ line: String) {
        let url = writableLogURL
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
        // App Group 日志与本进程沙盒回传日志都读，优先展示有效内容
        var parts: [String] = []
        if let url = logFileURL,
           let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            parts.append(text)
        }
        if logFileURL == nil,
           let text = try? String(contentsOf: sandboxLogURL, encoding: .utf8), !text.isEmpty {
            parts.append(text)
        }
        return parts.joined(separator: "\n")
    }

    static func clearLog() {
        if let url = logFileURL { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: sandboxLogURL)
    }
}
