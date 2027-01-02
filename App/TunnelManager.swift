import Foundation
import NetworkExtension
import Security
import WidgetKit

/// 主 App 侧 VPN 管理：装载/保存隧道配置、起停、状态观察、首连瞬断单次重试、失败原因与日志抓取。
///
/// 0.1.2 起连接时把配置全文 + 名称 + 回环开关经 providerConfiguration
/// 传给隧道扩展，App Group 缺失也能连接；App Group 镜像只是兜底通道。
///
/// 0.1.10：
/// - 覆盖安装后首连常因系统残留旧扩展会话缓存 0 秒弹回 NEVPNConnectionErrorDomain 12，
///   识别 2.5 秒内首连错误 12 瞬断后自动等待 0.6 秒重载偏好并最多重试一次（绝不死循环）；
/// - 重签环境下 sendProviderMessage 可能被系统直接回 nil，新增 127.0.0.1 本地回环 IPC
///   自动兜底通道（每次连接经 providerConfiguration 下发随机 Bearer 令牌，令牌绝不进日志），
///   确保无 App Group 时也能稳定回传隧道日志与内核版本。
@MainActor
final class TunnelManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var connectedDate: Date?
    @Published var coreVersion: String = SharedState.coreVersion
    @Published var isRetryingStaleSession = false
    @Published var lastError: String?
    /// 连接前预检拦截提示（ContentView 弹窗展示）。
    @Published var alertMessage: String?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    /// 本次连接尝试的标记：区分「用户主动断开」与「连接失败弹回」。
    private var connectAttemptAt: Date?
    private var sawConnecting = false
    private var userStopped = false
    /// 连接操作代数：防止 Argon2id 异步派生期间用户取消或连点连接引发重入竞态。
    private var connectGeneration: UInt64 = 0
    /// 覆盖装后首连瞬断自动重试门闩：每次用户主动点击连接最多自动重试 1 次。
    private var staleSessionRetryUsed = false
    /// 本地回环 IPC 与内核控制器鉴权令牌与端口（仅存内存与系统受保护的 providerConfiguration，绝不打日志）。
    private var ipcSecret: String?
    private var ipcPort: UInt16 = SharedState.ipcPort
    private var controllerPort: UInt16 = SharedState.controllerPort

    var controllerEndpoint: ClashControllerEndpoint? {
        guard let secret = ipcSecret, !secret.isEmpty else { return nil }
        return ClashControllerEndpoint(port: controllerPort, secret: secret)
    }

    /// 运行时发现的隧道扩展 bundle ID（读不到时回退写死值）。
    private(set) lazy var extensionBundleID: String = Self.discoverExtensionBundleID()

    /// 绕过系统 HTTP 代理的本地回环 URLSession（确保 127.0.0.1 直连扩展，不被 NEProxySettings 劫持）。
    private static let loopbackSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        return URLSession(configuration: config)
    }()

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

    var isOn: Bool {
        isRetryingStaleSession || status == .connected || status == .connecting || status == .reasserting
    }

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
            let isActuallyConnected = (status == .connected)
            if SharedState.tunnelRunning != isActuallyConnected {
                SharedState.tunnelRunning = isActuallyConnected
                WidgetCenter.shared.reloadAllTimelines()
            }
            ModuleStore.shared.noteVPNStatusChanged(status: status)
            connectedDate = status == .connected ? manager?.connection.connectedDate : nil
            syncIPCConfigFromManager()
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
            if status == .connected {
                scheduleExtensionLogFetch(after: 0.5, reason: "启动已连接")
            }
        } catch {
            lastError = "读取 VPN 配置失败：\(ConfigStore.friendlyErrorText(error))"
            AppLog.log("[连接] 读取 VPN 配置失败：\(Self.describe(error))")
        }
    }

    private func syncIPCConfigFromManager() {
        let cfg = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        if let secret = cfg?["ipcSecret"] as? String, !secret.isEmpty {
            ipcSecret = secret
        }
        if let port = (cfg?["ipcPort"] as? NSNumber)?.uint16Value, port > 0 {
            ipcPort = port
        }
        if let cPort = (cfg?["controllerPort"] as? NSNumber)?.uint16Value, cPort > 0 {
            controllerPort = cPort
        }
    }

    // MARK: - 起停

    func setEnabled(_ enabled: Bool, configYAML: String?, configName: String, loopback: Bool) async {
        lastError = nil
        if !enabled {
            connectGeneration &+= 1
            userStopped = true
            isRetryingStaleSession = false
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
        // 临时规则注入 rules 头部优先匹配（真实生效，日志只记条数）
        let injectedYAML = StatsLogic.injectTempRules(
            yaml: configYAML, rules: TempRuleStore.shared.rules)
        if TempRuleStore.shared.rules.contains(where: { $0.enabled }) {
            AppLog.log("[临时规则] 已注入 \(TempRuleStore.shared.rules.filter(\.enabled).count) 条")
        }
        // 连接前预检：格式不对/没节点直接弹窗，不让内核静默死
        let report = ConfigInspect.inspect(injectedYAML)
        AppLog.log("[连接] 配置预检：\(report.summary)")
        if let blocker = report.connectBlocker {
            lastError = blocker
            alertMessage = blocker
            AppLog.log("[连接] 预检拦截：\(blocker)")
            return
        }
        connectGeneration &+= 1
        let expectedGen = connectGeneration
        userStopped = false
        sawConnecting = false
        staleSessionRetryUsed = false
        isRetryingStaleSession = false
        connectAttemptAt = Date()
        AppLog.log(
            "[连接] 开始连接「\(configName)」配置 \(injectedYAML.utf8.count) 字节，"
            + "回环=\(loopback)，扩展=\(extensionBundleID)")
        do {
            let manager = try await ensureManager(
                configYAML: injectedYAML,
                configName: configName,
                loopback: loopback,
                expectedGeneration: expectedGen)
            guard !userStopped, connectGeneration == expectedGen else {
                AppLog.log("[连接] 连接流程已被取消或取代，跳过 startVPNTunnel")
                return
            }
            AppLog.log(
                "[连接] 偏好就绪 isEnabled=\(manager.isEnabled) "
                + "状态=\(Self.statusName(manager.connection.status))，调用 startVPNTunnel")
            try manager.connection.startVPNTunnel()
            AppLog.log("[连接] startVPNTunnel 已调用")
            scheduleExtensionLogFetch(after: 4, reason: "连接后")
        } catch is CancellationError {
            AppLog.log("[连接] 连接准备阶段已取消")
        } catch {
            lastError = "VPN 操作失败：\(Self.friendlyVPNError(error))"
            AppLog.log("[连接] VPN 操作失败：\(Self.describe(error))")
            connectAttemptAt = nil
            await fetchDisconnectErrorAndExtensionLog(attemptDuration: nil)
        }
    }

    private func ensureManager(
        configYAML: String,
        configName: String,
        loopback: Bool,
        expectedGeneration: UInt64
    ) async throws -> NETunnelProviderManager {
        if manager == nil { await load() }
        guard !userStopped, connectGeneration == expectedGeneration else { throw CancellationError() }
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        let secret = Self.generateSessionSecret()
        ipcSecret = secret
        ipcPort = SharedState.ipcPort
        controllerPort = SharedState.controllerPort

        proto.providerBundleIdentifier = extensionBundleID
        proto.serverAddress = "梦屿"
        var providerConfig: [String: Any] = [
            "configYAML": configYAML,
            "configName": configName,
            "loopbackEnabled": NSNumber(value: loopback),
            "ipcSecret": secret,
            "ipcPort": NSNumber(value: SharedState.ipcPort),
            "controllerPort": NSNumber(value: SharedState.controllerPort),
        ]
        if let info = ModuleStore.shared.extensionPayloadInfo() {
            if ModulePayloadCodec.shouldIncludePayload(
                configBytes: configYAML.utf8.count, payloadBytes: info.encodedBytes) {
                providerConfig["mitmPayload"] = info.payload
                ModuleStore.shared.notePayloadTooLarge(nil)
                ModuleStore.shared.notePayloadActiveInConnection(true)
                AppLog.log(
                    "[连接] MITM 改包已启用，模块载荷原始 \(info.rawBytes) 字节"
                    + "，去重省 \(info.dedupSavedBytes) 字节"
                    + "，压缩后 \(info.encodedBytes) 字节")
            } else {
                // 超限兜底：丢改包载荷保连接，绝不丢配置 YAML。
                let notice = "模块载荷过大（压缩后 \(info.encodedBytes) 字节，"
                    + "原始 \(info.rawBytes) 字节），改包未启用，连接不受影响"
                ModuleStore.shared.notePayloadTooLarge(notice)
                ModuleStore.shared.notePayloadActiveInConnection(false)
                AppLog.log("[连接] \(notice)")
            }
        } else if let reason = ModuleStore.shared.payloadMissingReason {
            ModuleStore.shared.notePayloadActiveInConnection(false)
            AppLog.log("[连接] MITM 改包未启用：\(reason)")
        }
        // Tsubasa 协议 PSK 在主 App 预派生（Argon2id 需 64 MiB，避免扩展 50 MiB jetsam 杀进程）
        let tsubasaNodes = await Task.detached(priority: .userInitiated) {
            TsubasaPayloadCodec.buildPayload(from: configYAML, basePort: SharedState.tsubasaBasePort)
        }.value
        guard !userStopped, connectGeneration == expectedGeneration else { throw CancellationError() }
        var encodedTsubasaPayload: String?
        if !tsubasaNodes.isEmpty, let encodedTsubasa = TsubasaPayloadCodec.encode(tsubasaNodes) {
            encodedTsubasaPayload = encodedTsubasa
            providerConfig["tsubasaPayload"] = encodedTsubasa
            AppLog.log("[连接] Tsubasa 旁路已准备 \(tsubasaNodes.count) 个节点（PSK 已在主 App 预派生，端口 \(SharedState.tsubasaBasePort)+）")
        }
        proto.providerConfiguration = providerConfig
        manager.protocolConfiguration = proto
        manager.localizedDescription = "梦屿"
        manager.isEnabled = true
        do {
            try await manager.saveToPreferences()
            AppLog.log("[连接] saveToPreferences 成功（带配置全文 \(configYAML.utf8.count) 字节）")
        } catch {
            // 保存失败先丢 MITM 载荷重试，配置 YAML 必须保留；
            // 只有配置本身超限才退回镜像通道（扩展读 App Group 镜像）。
            AppLog.log(
                "[连接] 带全文保存 VPN 偏好失败（\(Self.describe(error))），"
                + "丢弃模块载荷保配置重试")
            if providerConfig.removeValue(forKey: "mitmPayload") != nil {
                let notice = "模块载荷过大，改包未启用，连接不受影响"
                ModuleStore.shared.notePayloadTooLarge(notice)
                ModuleStore.shared.notePayloadActiveInConnection(false)
                AppLog.log("[连接] \(notice)")
            }
            proto.providerConfiguration = providerConfig
            manager.protocolConfiguration = proto
            do {
                try await manager.saveToPreferences()
                AppLog.log("[连接] saveToPreferences 成功（无模块载荷，配置全文保留）")
            } catch {
                AppLog.log(
                    "[连接] 无载荷保存仍失败（\(Self.describe(error))），退回镜像通道")
                var mirrorConfig: [String: Any] = [
                    "configName": configName,
                    "loopbackEnabled": NSNumber(value: loopback),
                    "ipcSecret": secret,
                    "ipcPort": NSNumber(value: SharedState.ipcPort),
                    "controllerPort": NSNumber(value: SharedState.controllerPort),
                ]
                if let encodedTsubasaPayload {
                    mirrorConfig["tsubasaPayload"] = encodedTsubasaPayload
                }
                proto.providerConfiguration = mirrorConfig
                manager.protocolConfiguration = proto
                try await manager.saveToPreferences()
                AppLog.log("[连接] saveToPreferences 成功（镜像通道，无全文）")
            }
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
        guard let manager, connection === manager.connection else {
            AppLog.log("[连接] 忽略非当前 manager 的 VPN 状态变化：\(Self.statusName(connection.status))")
            return
        }
        status = connection.status
        if connection.status == .connected {
            SharedState.tunnelRunning = true
        } else if connection.status == .disconnected || connection.status == .invalid {
            SharedState.tunnelRunning = false
        }
        ModuleStore.shared.noteVPNStatusChanged(status: connection.status)
        connectedDate = connection.status == .connected ? (connection.connectedDate ?? Date()) : nil
        AppLog.log("[连接] 状态变化：\(Self.statusName(connection.status))")
        WidgetCenter.shared.reloadAllTimelines()
        switch connection.status {
        case .connecting, .reasserting:
            sawConnecting = true
        case .connected:
            isRetryingStaleSession = false
            connectAttemptAt = nil
            lastError = nil
            AppLog.log("[连接] 已连接")
            scheduleExtensionLogFetch(after: 1.5, reason: "已连接")
        case .disconnected, .invalid:
            let attemptStartedAt = connectAttemptAt
            connectAttemptAt = nil
            if let attemptStartedAt, !userStopped {
                let elapsed = Date().timeIntervalSince(attemptStartedAt)
                AppLog.log(
                    "[连接] 连接尝试失败弹回（见过 connecting=\(sawConnecting)，耗时 \(String(format: "%.2f", elapsed))s），抓取失败原因")
                Task { await fetchDisconnectErrorAndExtensionLog(attemptDuration: elapsed) }
            }
        default:
            break
        }
    }

    /// 断开/失败后：抓取断开原因；若符合「覆盖装后首连 2.5 秒内错误 12 瞬断」特征则自动重试 1 次。
    func fetchDisconnectErrorAndExtensionLog(attemptDuration: TimeInterval?) async {
        var disconnectError: Error?
        if let connection = manager?.connection {
            disconnectError = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
                connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
            }
            if let error = disconnectError {
                AppLog.log("[连接] 断开原因：\(Self.describe(error))")
            } else {
                AppLog.log("[连接] 断开原因：系统未提供（fetchLastDisconnectError 为空）")
            }
        } else {
            AppLog.log("[连接] 无 manager，抓不到断开原因")
        }

        if let attemptDuration,
           let nsError = disconnectError as NSError?,
           nsError.domain == "NEVPNConnectionErrorDomain",
           nsError.code == 12,
           attemptDuration < 2.5,
           !staleSessionRetryUsed,
           !userStopped,
           let manager {
            staleSessionRetryUsed = true
            isRetryingStaleSession = true
            AppLog.log(
                "[连接] 检测到首连瞬断（错误 12，耗时 \(String(format: "%.2f", attemptDuration))s，"
                + "多为覆盖装后系统旧扩展会话缓存），0.6 秒后自动重载偏好并重试一次")
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !userStopped, status != .connected, status != .connecting else {
                isRetryingStaleSession = false
                return
            }
            do {
                try await manager.loadFromPreferences()
                if !manager.isEnabled {
                    manager.isEnabled = true
                    try await manager.saveToPreferences()
                    try await manager.loadFromPreferences()
                }
                sawConnecting = false
                connectAttemptAt = Date()
                try manager.connection.startVPNTunnel()
                AppLog.log("[连接] 自动重试 startVPNTunnel 已调用")
                scheduleExtensionLogFetch(after: 3, reason: "自动重试后")
                return
            } catch {
                isRetryingStaleSession = false
                connectAttemptAt = nil
                AppLog.log("[连接] 自动重试失败：\(Self.describe(error))")
                lastError = "连接失败（自动重试仍失败）：\(Self.friendlyVPNError(error))"
                await fetchExtensionLog(reason: "重试失败后")
                return
            }
        }

        isRetryingStaleSession = false
        if let error = disconnectError {
            if !userStopped {
                lastError = "连接失败：\(Self.friendlyVPNError(error))"
            }
        } else if !userStopped, lastError == nil {
            lastError = "连接失败，系统没给原因；看日志页 App 段最后一截，或把日志发给开发者"
        }
        await fetchExtensionLog(reason: "失败后")
    }

    private func scheduleExtensionLogFetch(after seconds: TimeInterval, reason: String) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await fetchExtensionLog(reason: reason)
        }
    }

    /// 优先用 sendProviderMessage，若系统返回 nil/失败则自动切 127.0.0.1 本地回环 IPC 通道拉状态+日志。
    func fetchExtensionLog(reason: String) async {
        // 通道 1：NETunnelProviderSession.sendProviderMessage
        if let session = manager?.connection as? NETunnelProviderSession {
            do {
                let data = try await Self.sendMessage(session, payload: Data("log".utf8))
                if let data,
                   let object = try? JSONSerialization.jsonObject(with: data),
                   let dict = object as? [String: Any] {
                    applyExtensionPayload(dict, reason: reason, defaultChannel: "provider-message")
                    return
                }
                if let data {
                    AppLog.log("[隧道回传] sendProviderMessage 回了不可解析数据（\(reason)，\(data.count) 字节），尝试本地回环通道")
                } else {
                    AppLog.log("[隧道回传] sendProviderMessage 回了 nil（\(reason)），尝试本地回环通道")
                }
            } catch {
                AppLog.log("[隧道回传] sendProviderMessage 异常（\(reason)）：\(Self.describe(error))，尝试本地回环通道")
            }
        }

        // 通道 2：本地回环 HTTP IPC（127.0.0.1:<ipcPort>/status，Bearer 鉴权）
        if let dict = await fetchViaLoopbackIPC(reason: reason) {
            applyExtensionPayload(dict, reason: reason, defaultChannel: "loopback-ipc")
            return
        }
        AppLog.log("[隧道回传] 两条通道均未拿到扩展日志（\(reason)，当前状态=\(Self.statusName(status))）")
    }

    private func fetchViaLoopbackIPC(reason: String) async -> [String: Any]? {
        if ipcSecret == nil {
            syncIPCConfigFromManager()
        }
        guard let secret = ipcSecret, !secret.isEmpty else {
            AppLog.log("[隧道回传] 本地回环通道无会话令牌（\(reason)）")
            return nil
        }
        guard let url = URL(string: "http://127.0.0.1:\(ipcPort)/status") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await Self.loopbackSession.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                AppLog.log("[隧道回传] 本地回环通道 HTTP \(http.statusCode)（\(reason)）")
                return nil
            }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any] else {
                AppLog.log("[隧道回传] 本地回环通道返回不可解析 JSON（\(reason)，\(data.count) 字节）")
                return nil
            }
            return dict
        } catch {
            AppLog.log("[隧道回传] 本地回环通道不可达（\(reason)）：\(Self.describe(error))")
            return nil
        }
    }

    private func applyExtensionPayload(_ dict: [String: Any], reason: String, defaultChannel: String) {
        let status = dict["status"] as? String ?? "?"
        let core = dict["coreVersion"] as? String ?? "?"
        let log = dict["log"] as? String ?? ""
        let channel = dict["channel"] as? String ?? defaultChannel
        if !core.isEmpty, core != "?" {
            coreVersion = core
            SharedState.coreVersion = core
        }
        AppLog.log(
            "[隧道回传] 扩展响应（\(reason)，通道=\(channel)）"
            + "status=\(status) 内核=\(core) 日志 \(log.count) 字")
        if !log.isEmpty {
            let file = SharedState.sandboxLogURL
            let stamp = ISO8601DateFormatter().string(from: Date())
            let header = "[\(stamp)] [隧道回传 \(reason) 通道=\(channel) status=\(status) 内核=\(core)]\n"
            try? Data((header + log + "\n").utf8).write(to: file, options: .atomic)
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
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
                if gate.claim() {
                    continuation.resume(throwing: NSError(
                        domain: "MengYu", code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "等扩展响应超时（2.5 秒）"]))
                }
            }
        }
    }

    nonisolated private static func generateSessionSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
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
