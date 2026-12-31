import Foundation
import NetworkExtension
import WidgetKit

/// 主 App 侧 VPN 管理：装载/保存隧道配置、起停、状态观察、失败原因抓取。
///
/// 0.1.2 起连接时把配置全文 + 名称 + 回环开关经 providerConfiguration
/// 传给隧道扩展，App Group 缺失也能连接；App Group 镜像只是兜底通道。
///
/// 0.1.4：连接失败不再静默——
/// - providerBundleIdentifier 运行时从 PlugIns 里的实际 appex 读，不写死
///   （签名工具可能改 bundle ID，写死会导致扩展拉不起来且无日志）；
/// - NEVPNStatusDidChange 全状态记日志，断开后 fetchLastDisconnectError
///   记日志并在主页红色显示中文原因；
/// - 连接后/失败后 sendProviderMessage 向扩展拉日志，扩展没跑起来
///   明确记「扩展无响应」；
/// - 连接前配置预检（ConfigInspect），格式不对/没节点弹窗明示。
@MainActor
final class TunnelManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var connectedDate: Date?
    @Published var lastError: String?
    /// 连接前预检拦截提示（ContentView 弹窗展示）。
    @Published var alertMessage: String?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    /// 本次连接尝试的标记：区分「用户主动断开」与「连接失败弹回」。
    private var connectAttemptAt: Date?
    private var sawConnecting = false
    private var userStopped = false

    /// 运行时发现的隧道扩展 bundle ID（读不到时回退写死值）。
    private(set) lazy var extensionBundleID: String = Self.discoverExtensionBundleID()

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let connection = note.object as? NEVPNConnection else { return }
            Task { @MainActor in
                self?.handleStatusChange(connection)
            }
        }
        Task { await load() }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var isOn: Bool { status == .connected || status == .connecting || status == .reasserting }

    // MARK: - 扩展 bundle ID 发现

    /// 扫主 App PlugIns 里的 appex，找 packet-tunnel 扩展的实际 bundle ID。
    nonisolated static func discoverExtensionBundleID() -> String {
        let fallback = SharedState.tunnelBundleID
        guard let plugIns = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: plugIns, includingPropertiesForKeys: nil) else {
            AppLog.log("[连接] PlugIns 目录读不到，扩展 bundle ID 回退 \(fallback)")
            return fallback
        }
        var found: [String] = []
        var tunnelID: String?
        for appex in items where appex.pathExtension == "appex" {
            guard let bundle = Bundle(url: appex),
                  let bundleID = bundle.bundleIdentifier else { continue }
            let point = (bundle.infoDictionary?["NSExtension"] as? [String: Any])?[
                "NSExtensionPointIdentifier"] as? String ?? "?"
            found.append("\(bundleID)(\(point))")
            if point == "com.apple.networkextension.packet-tunnel" {
                tunnelID = bundleID
            }
        }
        AppLog.log(
            "[连接] App bundle=\(Bundle.main.bundleIdentifier ?? "?")，"
            + "PlugIns=[\(found.joined(separator: ", "))]，"
            + "选用扩展=\(tunnelID ?? fallback)")
        return tunnelID ?? fallback
    }

    // MARK: - 装载

    func load() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let wanted = extensionBundleID
            manager = managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == wanted
            } ?? managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == SharedState.tunnelBundleID
            }
            status = manager?.connection.status ?? .invalid
            connectedDate = status == .connected ? manager?.connection.connectedDate : nil
            let existing = managers.map {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier ?? "?"
            }
            AppLog.log(
                "[连接] 已有 VPN 配置 \(managers.count) 份 \(existing)，"
                + "状态=\(Self.statusName(status))")
            if let proto = manager?.protocolConfiguration as? NETunnelProviderProtocol,
               proto.providerBundleIdentifier != wanted {
                AppLog.log(
                    "[连接] 注意：已有配置的扩展 ID=\(proto.providerBundleIdentifier ?? "nil")"
                    + " 与实际 appex=\(wanted) 不一致，连接时将改写")
            }
        } catch {
            lastError = "读取 VPN 配置失败：\(ConfigStore.friendlyErrorText(error))"
            AppLog.log("[连接] 读取 VPN 配置失败：\(Self.describe(error))")
        }
    }

    // MARK: - 起停

    func setEnabled(_ enabled: Bool, configYAML: String?, configName: String, loopback: Bool) async {
        lastError = nil
        if !enabled {
            userStopped = true
            connectAttemptAt = nil
            AppLog.log("[连接] 用户断开")
            manager?.connection.stopVPNTunnel()
            return
        }
        guard let configYAML,
              !configYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastError = "没有可用配置，先导入订阅或节点"
            alertMessage = lastError
            return
        }
        // 连接前预检：格式不对/没节点直接弹窗，不让内核静默死
        let report = ConfigInspect.inspect(configYAML)
        AppLog.log("[连接] 配置预检：\(report.summary)")
        if let blocker = report.connectBlocker {
            lastError = blocker
            alertMessage = blocker
            AppLog.log("[连接] 预检拦截：\(blocker)")
            return
        }
        userStopped = false
        sawConnecting = false
        connectAttemptAt = Date()
        AppLog.log(
            "[连接] 开始连接「\(configName)」配置 \(configYAML.utf8.count) 字节，"
            + "回环=\(loopback)，扩展=\(extensionBundleID)")
        do {
            let manager = try await ensureManager(
                configYAML: configYAML, configName: configName, loopback: loopback)
            AppLog.log(
                "[连接] 偏好就绪 isEnabled=\(manager.isEnabled) "
                + "状态=\(Self.statusName(manager.connection.status))，调用 startVPNTunnel")
            try manager.connection.startVPNTunnel()
            AppLog.log("[连接] startVPNTunnel 已调用")
            scheduleExtensionLogFetch(after: 4, reason: "连接后")
        } catch {
            lastError = "VPN 操作失败：\(Self.friendlyVPNError(error))"
            AppLog.log("[连接] VPN 操作失败：\(Self.describe(error))")
            connectAttemptAt = nil
            await fetchDisconnectErrorAndExtensionLog()
        }
    }

    private func ensureManager(
        configYAML: String, configName: String, loopback: Bool
    ) async throws -> NETunnelProviderManager {
        if manager == nil { await load() }
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = extensionBundleID
        proto.serverAddress = "梦屿"
        proto.providerConfiguration = [
            "configYAML": configYAML,
            "configName": configName,
            "loopbackEnabled": NSNumber(value: loopback),
        ]
        manager.protocolConfiguration = proto
        manager.localizedDescription = "梦屿"
        manager.isEnabled = true
        do {
            try await manager.saveToPreferences()
            AppLog.log("[连接] saveToPreferences 成功（带配置全文 \(configYAML.utf8.count) 字节）")
        } catch {
            // 配置太大时 providerConfiguration 可能超偏好上限：
            // 退回只传名称/开关，扩展读 App Group 镜像配置。
            AppLog.log(
                "[连接] 带全文保存 VPN 偏好失败（\(Self.describe(error))），退回镜像通道")
            proto.providerConfiguration = [
                "configName": configName,
                "loopbackEnabled": NSNumber(value: loopback),
            ]
            manager.protocolConfiguration = proto
            try await manager.saveToPreferences()
            AppLog.log("[连接] saveToPreferences 成功（镜像通道，无全文）")
        }
        do {
            try await manager.loadFromPreferences()
            AppLog.log("[连接] loadFromPreferences 成功")
        } catch {
            AppLog.log("[连接] loadFromPreferences 失败：\(Self.describe(error))")
            throw error
        }
        self.manager = manager
        return manager
    }

    // MARK: - 状态与失败原因

    private func handleStatusChange(_ connection: NEVPNConnection) {
        if let manager, connection !== manager.connection {
            AppLog.log("[连接] 其他 VPN 状态变化：\(Self.statusName(connection.status))")
            return
        }
        status = connection.status
        connectedDate = connection.status == .connected ? (connection.connectedDate ?? Date()) : nil
        AppLog.log("[连接] 状态变化：\(Self.statusName(connection.status))")
        WidgetCenter.shared.reloadAllTimelines()
        switch connection.status {
        case .connecting, .reasserting:
            sawConnecting = true
        case .connected:
            connectAttemptAt = nil
            AppLog.log("[连接] 已连接")
            scheduleExtensionLogFetch(after: 2, reason: "已连接")
        case .disconnected, .invalid:
            let wasAttempt = connectAttemptAt != nil
            connectAttemptAt = nil
            if wasAttempt, !userStopped {
                AppLog.log(
                    "[连接] 连接尝试失败弹回（见过 connecting=\(sawConnecting)），抓取失败原因")
                Task { await fetchDisconnectErrorAndExtensionLog() }
            }
        default:
            break
        }
    }

    /// 断开/失败后：fetchLastDisconnectError + 向扩展拉日志，两样都记。
    func fetchDisconnectErrorAndExtensionLog() async {
        if let connection = manager?.connection {
            let error = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
                connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
            }
            if let error {
                AppLog.log("[连接] 断开原因：\(Self.describe(error))")
                if !userStopped {
                    lastError = "连接失败：\(Self.friendlyVPNError(error))"
                }
            } else {
                AppLog.log("[连接] 断开原因：系统未提供（fetchLastDisconnectError 为空）")
                if !userStopped, lastError == nil {
                    lastError = "连接失败，系统没给原因；看日志页 App 段最后一截，或把日志发给开发者"
                }
            }
        } else {
            AppLog.log("[连接] 无 manager，抓不到断开原因")
        }
        await fetchExtensionLog(reason: "失败后")
    }

    private func scheduleExtensionLogFetch(after seconds: TimeInterval, reason: String) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await fetchExtensionLog(reason: reason)
        }
    }

    /// sendProviderMessage 向扩展要状态+日志；扩展没跑起来明确记无响应。
    /// 拉到的隧道日志写入沙盒 tunnel.log，日志页「隧道」段能看到。
    func fetchExtensionLog(reason: String) async {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            AppLog.log("[隧道回传] 无隧道会话（\(reason)），扩展无响应")
            return
        }
        do {
            let data = try await Self.sendMessage(session, payload: Data("log".utf8))
            guard let data else {
                AppLog.log("[隧道回传] 扩展回了 nil（\(reason)）")
                return
            }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any] else {
                AppLog.log("[隧道回传] 扩展回了不可解析响应（\(reason)，\(data.count) 字节）")
                return
            }
            let status = dict["status"] as? String ?? "?"
            let core = dict["coreVersion"] as? String ?? "?"
            let log = dict["log"] as? String ?? ""
            AppLog.log("[隧道回传] 扩展响应（\(reason)）status=\(status) 内核=\(core) 日志 \(log.count) 字")
            if !log.isEmpty {
                let file = SharedState.sandboxLogURL
                let stamp = ISO8601DateFormatter().string(from: Date())
                let block = "\n[\(stamp)] [隧道回传 \(reason)]\n\(log)\n"
                if let handle = try? FileHandle(forWritingTo: file) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data(block.utf8))
                } else {
                    try? Data(block.utf8).write(to: file)
                }
            }
        } catch {
            AppLog.log(
                "[隧道回传] 扩展无响应（\(reason)）：\(Self.describe(error))。"
                + "扩展进程可能没拉起来（bundle ID/权益/签名）或已崩溃退出")
        }
    }

    /// sendProviderMessage 带超时：扩展死了回调可能永远不来。
    nonisolated private static func sendMessage(
        _ session: NETunnelProviderSession, payload: Data
    ) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeGate()
            do {
                try session.sendProviderMessage(payload) { data in
                    if gate.claim() { continuation.resume(returning: data) }
                }
            } catch {
                if gate.claim() { continuation.resume(throwing: error) }
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if gate.claim() {
                    continuation.resume(throwing: NSError(
                        domain: "MengYu", code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "等扩展响应超时（5 秒）"]))
                }
            }
        }
    }

    // MARK: - 文案

    nonisolated static func statusName(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: return "invalid(无效)"
        case .disconnected: return "disconnected(未连接)"
        case .connecting: return "connecting(连接中)"
        case .connected: return "connected(已连接)"
        case .reasserting: return "reasserting(重连中)"
        case .disconnecting: return "disconnecting(断开中)"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)：\(error.localizedDescription)"
    }

    /// VPN 错误中文化：NEVPNError 常见码 + 扩展回传的中文原样保留。
    nonisolated static func friendlyVPNError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NEVPNErrorDomain {
            switch NEVPNError.Code(rawValue: nsError.code) {
            case .configurationInvalid:
                return "VPN 配置无效，多半扩展 bundle ID 对不上或签名权益缺失（看日志里 PlugIns 一行）"
            case .configurationDisabled:
                return "VPN 配置被禁用，去系统设置「VPN 与设备管理」里启用梦屿后重试"
            case .connectionFailed:
                return "隧道连接失败，扩展可能启动即退出（看日志「隧道回传」与断开原因）"
            case .configurationStale:
                return "VPN 配置已过期，重新点连接会自动重建"
            case .configurationReadWriteFailed:
                return "VPN 配置读写失败，重启手机或删掉系统设置里的梦屿 VPN 配置后重试"
            case .configurationUnknown:
                return "VPN 配置状态未知（错误码 \(nsError.code)），看日志"
            default:
                return "VPN 错误（\(nsError.code)），看日志"
            }
        }
        // 扩展自己抛的中文错误（domain=MengYu 等）原样给用户
        let description = error.localizedDescription
        if description.range(of: #"[\u4e00-\u9fff]"#, options: .regularExpression) != nil {
            return description
        }
        return ConfigStore.friendlyErrorText(error)
    }
}

/// continuation 只 resume 一次的门闩。
private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
