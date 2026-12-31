import Foundation
import NetworkExtension
import os

/// 梦屿隧道扩展（0.1.6 最小隧道隔离版）：
/// 完全不链接、不启动 mihomo 内核，startTunnel 仅下发最简 NEPacketTunnelNetworkSettings
/// 并 completionHandler(nil)，全程写 os_log + 内存环形日志面包屑，用于单变量验证扩展进程
/// 在当前 UDID 签名与权益下能否正常存活并响应 sendProviderMessage。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let osLog = Logger(
        subsystem: "com.suanran.mengyu.tunnel", category: "minimal")

    override init() {
        super.init()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let msg = "[minimal] init bundle=\(Bundle.main.bundleIdentifier ?? "?") version=\(version) (\(build))"
        Self.osLog.notice("\(msg, privacy: .public)")
        TunnelLog.log(msg)
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration
        let configBytes = (providerConfig?["configYAML"] as? String)?.utf8.count ?? -1
        let startMsg =
            "[minimal] startTunnel 进入 bundle=\(Bundle.main.bundleIdentifier ?? "?") "
            + "providerConfiguration键=\(providerConfig?.keys.sorted() ?? []) "
            + "配置字节=\(configBytes) AppGroup=\(SharedState.appGroupAvailable)"
        Self.osLog.notice("\(startMsg, privacy: .public)")
        TunnelLog.log(startMsg)

        // 最简网络设置：只配 198.18.0.1/24 与局部测试路由，不劫持默认路由，避免测试时断网
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = 1400
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "198.18.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4

        let preMsg = "[minimal] 调用 setTunnelNetworkSettings(198.18.0.1/24, mtu=1400)"
        Self.osLog.notice("\(preMsg, privacy: .public)")
        TunnelLog.log(preMsg)

        setTunnelNetworkSettings(settings) { error in
            if let error {
                let nsError = error as NSError
                let errMsg =
                    "[minimal] setTunnelNetworkSettings 失败 \(nsError.domain) "
                    + "\(nsError.code)：\(error.localizedDescription)"
                Self.osLog.error("\(errMsg, privacy: .public)")
                TunnelLog.log(errMsg)
                SharedState.tunnelRunning = false
                completionHandler(error)
                return
            }
            SharedState.tunnelRunning = true
            SharedState.coreVersion = "0.1.6-minimal(未启内核)"
            let okMsg = "[minimal] setTunnelNetworkSettings 成功，即将 completionHandler(nil)"
            Self.osLog.notice("\(okMsg, privacy: .public)")
            TunnelLog.log(okMsg)
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        let msg = "[minimal] stopTunnel reason=\(reason.rawValue)"
        Self.osLog.notice("\(msg, privacy: .public)")
        TunnelLog.log(msg)
        SharedState.tunnelRunning = false
        completionHandler()
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        let msg = "[minimal] handleAppMessage 收到主 App 请求"
        Self.osLog.notice("\(msg, privacy: .public)")
        TunnelLog.log(msg)
        let payload: [String: String] = [
            "status": "minimal-ok",
            "coreVersion": "0.1.6-minimal(未启内核)",
            "log": TunnelLog.snapshot(),
        ]
        completionHandler?(try? JSONSerialization.data(withJSONObject: payload))
    }
}
