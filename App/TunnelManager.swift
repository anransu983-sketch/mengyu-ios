import Foundation
import NetworkExtension
import WidgetKit

/// 主 App 侧 VPN 管理：装载/保存隧道配置、起停、状态观察。
///
/// 0.1.2 起连接时把配置全文 + 名称 + 回环开关经 providerConfiguration
/// 传给隧道扩展，App Group 缺失也能连接；App Group 镜像只是兜底通道。
@MainActor
final class TunnelManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var lastError: String?

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let connection = note.object as? NEVPNConnection else { return }
            Task { @MainActor in
                self?.status = connection.status
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        Task { await load() }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var isOn: Bool { status == .connected || status == .connecting || status == .reasserting }

    func load() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == SharedState.tunnelBundleID
            }
            status = manager?.connection.status ?? .invalid
        } catch {
            lastError = "读取 VPN 配置失败：\(ConfigStore.friendlyErrorText(error))"
            AppLog.log("[连接] 读取 VPN 配置失败：\(error.localizedDescription)")
        }
    }

    func setEnabled(_ enabled: Bool, configYAML: String?, configName: String, loopback: Bool) async {
        lastError = nil
        do {
            if enabled {
                guard let configYAML,
                      !configYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    lastError = "没有可用配置，先导入订阅或节点"
                    return
                }
                AppLog.log("[连接] 开始连接「\(configName)」配置 \(configYAML.utf8.count) 字节，回环=\(loopback)")
                let manager = try await ensureManager(
                    configYAML: configYAML, configName: configName, loopback: loopback)
                try manager.connection.startVPNTunnel()
                AppLog.log("[连接] startVPNTunnel 已调用")
            } else {
                manager?.connection.stopVPNTunnel()
            }
        } catch {
            lastError = "VPN 操作失败：\(ConfigStore.friendlyErrorText(error))"
            AppLog.log("[连接] VPN 操作失败：\(error.localizedDescription)")
        }
    }

    private func ensureManager(
        configYAML: String, configName: String, loopback: Bool
    ) async throws -> NETunnelProviderManager {
        if manager == nil { await load() }
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = SharedState.tunnelBundleID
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
        } catch {
            // 配置太大时 providerConfiguration 可能超偏好上限：
            // 退回只传名称/开关，扩展读 App Group 镜像配置。
            AppLog.log(
                "[连接] 带全文保存 VPN 偏好失败（\(error.localizedDescription)），退回镜像通道")
            proto.providerConfiguration = [
                "configName": configName,
                "loopbackEnabled": NSNumber(value: loopback),
            ]
            manager.protocolConfiguration = proto
            try await manager.saveToPreferences()
        }
        try await manager.loadFromPreferences()
        self.manager = manager
        return manager
    }
}
