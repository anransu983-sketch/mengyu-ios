import Foundation
import NetworkExtension
import WidgetKit

/// 主 App 侧 VPN 管理：装载/保存隧道配置、起停、状态观察。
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
            manager = managers.first { $0.protocolConfiguration is NETunnelProviderProtocol }
            status = manager?.connection.status ?? .invalid
        } catch {
            lastError = "读取 VPN 配置失败：\(error.localizedDescription)"
        }
    }

    func setEnabled(_ enabled: Bool) async {
        lastError = nil
        do {
            if enabled {
                let manager = try await ensureManager()
                try manager.connection.startVPNTunnel()
            } else {
                manager?.connection.stopVPNTunnel()
            }
        } catch {
            lastError = "VPN 操作失败：\(error.localizedDescription)"
            SharedState.appendLog("[app] VPN 操作失败：\(error.localizedDescription)")
        }
    }

    private func ensureManager() async throws -> NETunnelProviderManager {
        if let manager { return manager }
        let manager = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = SharedState.tunnelBundleID
        proto.serverAddress = "梦屿"
        manager.protocolConfiguration = proto
        manager.localizedDescription = "梦屿"
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        self.manager = manager
        return manager
    }
}
