import Foundation
import NetworkExtension
import os
import Clash

/// 梦屿隧道扩展（0.1.7 二分定位版）：
/// 链接 Clash.xcframework，按序执行 ClashVersion → ClashSetup → ClashNewService，
/// 每步前后写 os_log + 内存日志面包屑，暂不调用 service.start(yaml)，
/// 最后下发最简 NEPacketTunnelNetworkSettings 并 completionHandler(nil)，
/// 用来判定 0.1.5 崩溃是在「内核加载/Setup/NewService」还是在「service.start/OpenTun」。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let osLog = Logger(
        subsystem: "com.suanran.mengyu.tunnel", category: "bisect")

    private var service: ClashBoxService?
    private var platform: PlatformInterface?
    private let lock = NSLock()

    override init() {
        super.init()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        breadcrumb("[0.1.7] init bundle=\(Bundle.main.bundleIdentifier ?? "?") version=\(version) (\(build))")
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration
        let configBytes = (providerConfig?["configYAML"] as? String)?.utf8.count ?? -1
        breadcrumb(
            "[0.1.7] step 0: startTunnel 进入 bundle=\(Bundle.main.bundleIdentifier ?? "?") "
            + "providerConfiguration键=\(providerConfig?.keys.sorted() ?? []) "
            + "配置字节=\(configBytes) AppGroup=\(SharedState.appGroupAvailable)")

        do {
            try prepareCoreWithoutStart()
        } catch {
            let nsError = error as NSError
            breadcrumb(
                "[0.1.7] prepareCore 抛错 \(nsError.domain) \(nsError.code)："
                + "\(error.localizedDescription)")
            SharedState.tunnelRunning = false
            completionHandler(error)
            return
        }

        // 不调 service.start(yaml)，先下发最简网络设置验证进程存活
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = 1400
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "198.18.0.0", subnetMask: "255.255.255.0")
        ]
        settings.ipv4Settings = ipv4

        breadcrumb("[0.1.7] step 4: 调用 setTunnelNetworkSettings(198.18.0.1/24)")
        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error {
                let nsError = error as NSError
                self?.breadcrumb(
                    "[0.1.7] step 4 失败 \(nsError.domain) \(nsError.code)："
                    + "\(error.localizedDescription)")
                SharedState.tunnelRunning = false
                completionHandler(error)
                return
            }
            SharedState.tunnelRunning = true
            self?.breadcrumb("[0.1.7] step 4 成功，即将 completionHandler(nil)")
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        breadcrumb("[0.1.7] stopTunnel reason=\(reason.rawValue)")
        lock.lock()
        let service = self.service
        self.service = nil
        self.platform = nil
        lock.unlock()
        if let service {
            do { try service.close() } catch {
                breadcrumb("[0.1.7] service.close 报错：\(error.localizedDescription)")
            }
        }
        SharedState.tunnelRunning = false
        completionHandler()
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        breadcrumb("[0.1.7] handleAppMessage 收到主 App 请求")
        let status = service?.status() ?? "prepared-no-start"
        let payload: [String: String] = [
            "status": status,
            "coreVersion": ClashVersion(),
            "log": TunnelLog.snapshot(),
        ]
        completionHandler?(try? JSONSerialization.data(withJSONObject: payload))
    }

    // MARK: - 逐步加回内核：ClashVersion → ClashSetup → ClashNewService（暂不 start）

    private func prepareCoreWithoutStart() throws {
        breadcrumb("[0.1.7] step 1: before ClashVersion()")
        let coreVer = ClashVersion()
        breadcrumb("[0.1.7] step 1 ok: ClashVersion=\(coreVer)")

        let container = SharedState.containerURL ?? SharedState.sandboxDirectory
        let working = container.appendingPathComponent("working", isDirectory: true)
        let temp = container.appendingPathComponent("temp", isDirectory: true)
        for dir in [working, temp] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let options = ClashSetupOptions()
        options.basePath = container.path
        options.workingPath = working.path
        options.tempPath = temp.path
        options.timeZone = TimeZone.current.identifier
        options.logMaxLines = 1000
        options.memoryLimit = 40 * 1024 * 1024

        breadcrumb(
            "[0.1.7] step 2: before ClashSetup(basePathLen=\(container.path.utf8.count), "
            + "memLimit=40MB)")
        var error: NSError?
        ClashSetup(options, &error)
        if let error {
            breadcrumb("[0.1.7] step 2 fail: ClashSetup=\(error.localizedDescription)")
            throw error
        }
        breadcrumb("[0.1.7] step 2 ok: ClashSetup 成功")

        breadcrumb("[0.1.7] step 3: before ClashNewService")
        let platform = PlatformInterface(provider: self)
        guard let service = ClashNewService(platform, &error) else {
            let msg = error?.localizedDescription ?? "返回 nil"
            breadcrumb("[0.1.7] step 3 fail: ClashNewService=\(msg)")
            throw error ?? tunnelError("ClashNewService 返回 nil")
        }
        breadcrumb("[0.1.7] step 3 ok: ClashNewService 成功 status=\(service.status())")

        lock.lock()
        self.platform = platform
        self.service = service
        lock.unlock()
        SharedState.coreVersion = coreVer
    }

    // PlatformInterface.openTun 引用保留，本版未调 service.start 不会触发
    func openTun(options: any ClashTunOptionsProtocol) throws -> Int32 {
        breadcrumb("[0.1.7] 意外触发 openTun")
        throw tunnelError("0.1.7 二分版未启用 service.start")
    }

    private func breadcrumb(_ message: String) {
        Self.osLog.notice("\(message, privacy: .public)")
        TunnelLog.log(message)
    }

    private func tunnelError(_ message: String) -> NSError {
        NSError(domain: "MengYu", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
