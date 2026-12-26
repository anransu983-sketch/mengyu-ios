import Foundation
import NetworkExtension
import WidgetKit
import Clash

/// 梦屿隧道扩展：启动 mihomo 内核（ProjectClash/Clash 的 Clash.xcframework），
/// 内核经 OpenTun 回调索要 utun 描述符，本类负责下发 NEPacketTunnelNetworkSettings
/// 并用 PacketFlowBridge（Clash-Adapter，GPL-3，源码随仓）在 packetFlow 与内核 fd 间转发。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var service: ClashBoxService?
    private var platform: PlatformInterface?
    private var bridge: PacketFlowBridge?
    private let lock = NSLock()
    /// 本次连接的回环开关：providerConfiguration 优先，App Group 兜底。
    private var loopbackEnabled = SharedState.loopbackEnabled

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // 第一行就记：扩展到底有没有被系统拉起来，看这行在不在回传日志里
        let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration
        let configBytes = (providerConfig?["configYAML"] as? String)?.utf8.count ?? -1
        TunnelLog.log(
            "[tunnel] startTunnel bundle=\(Bundle.main.bundleIdentifier ?? "?") "
            + "内核=\(ClashVersion()) providerConfiguration键="
            + "\(providerConfig?.keys.sorted() ?? []) 配置字节=\(configBytes) "
            + "AppGroup=\(SharedState.appGroupAvailable)")
        do {
            try startCore()
            SharedState.tunnelRunning = true
            WidgetCenter.shared.reloadAllTimelines()
            TunnelLog.log("[tunnel] startTunnel 成功，completionHandler(nil)")
            completionHandler(nil)
        } catch {
            let nsError = error as NSError
            TunnelLog.log(
                "[tunnel] 启动失败 \(nsError.domain) \(nsError.code)："
                + "\(error.localizedDescription)，completionHandler(error) 回传")
            SharedState.tunnelRunning = false
            completionHandler(error)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        TunnelLog.log("[tunnel] stopTunnel reason=\(reason.rawValue)")
        lock.lock()
        let service = self.service
        let bridge = self.bridge
        self.service = nil
        self.bridge = nil
        lock.unlock()
        if let service {
            do { try service.close() } catch {
                TunnelLog.log("[tunnel] 内核关闭报错：\(error.localizedDescription)")
            }
        }
        bridge?.stop()
        SharedState.tunnelRunning = false
        WidgetCenter.shared.reloadAllTimelines()
        completionHandler()
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        // 主 App 拉状态+日志（不依赖 App Group 的唯一通道）
        let status = service?.status() ?? "stopped"
        let payload: [String: String] = [
            "status": status,
            "coreVersion": ClashVersion(),
            "log": TunnelLog.snapshot(),
        ]
        completionHandler?(try? JSONSerialization.data(withJSONObject: payload))
    }

    // MARK: - 内核启动

    private func startCore() throws {
        // 配置通道：providerConfiguration 全文优先（App Group 缺失也能连），
        // App Group 镜像文件兜底。
        let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration
        if let loopback = providerConfig?["loopbackEnabled"] as? NSNumber {
            loopbackEnabled = loopback.boolValue
        } else {
            loopbackEnabled = SharedState.loopbackEnabled
        }
        var userYAML = providerConfig?["configYAML"] as? String
        if userYAML?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            if let configURL = SharedState.configFileURL {
                userYAML = try? String(contentsOf: configURL, encoding: .utf8)
            }
        }
        guard let userYAML,
              !userYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            TunnelLog.log("[tunnel] 无可用配置：providerConfiguration 无全文且 App Group 镜像为空")
            throw tunnelError("没有可用配置，请先在 App 内导入订阅或节点")
        }
        // 工作目录：App Group 优先，没有就用扩展自己的沙盒
        let container = SharedState.containerURL ?? SharedState.sandboxDirectory
        let report = ConfigInspect.inspect(userYAML)
        TunnelLog.log(
            "[tunnel] 配置 \(userYAML.utf8.count) 字节，\(report.summary)，"
            + "AppGroup=\(SharedState.appGroupAvailable)，回环=\(loopbackEnabled)，"
            + "工作目录=\(SharedState.containerURL == nil ? "扩展沙盒" : "AppGroup")")
        if let blocker = report.connectBlocker {
            TunnelLog.log("[tunnel] 预检拦截：\(blocker)")
            throw tunnelError(blocker)
        }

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
        var error: NSError?
        ClashSetup(options, &error)
        if let error {
            TunnelLog.log("[tunnel] ClashSetup 失败：\(error.localizedDescription)")
            throw error
        }
        TunnelLog.log("[tunnel] ClashSetup 成功，内存上限 40MB")

        let platform = PlatformInterface(provider: self)
        guard let service = ClashNewService(platform, &error) else {
            TunnelLog.log(
                "[tunnel] ClashNewService 失败：\(error?.localizedDescription ?? "返回 nil")")
            throw error ?? tunnelError("ClashNewService 返回 nil")
        }
        TunnelLog.log("[tunnel] ClashNewService 成功")
        lock.lock()
        self.platform = platform
        self.service = service
        lock.unlock()

        SharedState.coreVersion = ClashVersion()
        let yaml = ConfigInjector.inject(
            userYAML: userYAML,
            loopbackEnabled: loopbackEnabled
        )
        TunnelLog.log("[tunnel] 内核 \(ClashVersion()) 启动，注入后配置 \(yaml.utf8.count) 字节")
        do {
            try service.start(yaml)
        } catch {
            let nsError = error as NSError
            TunnelLog.log(
                "[tunnel] 内核 start 失败 \(nsError.domain) \(nsError.code)："
                + "\(error.localizedDescription)")
            throw error
        }
        TunnelLog.log("[tunnel] 内核已启动 status=\(service.status())")
    }

    // MARK: - OpenTun：下发网络设置并返回内核侧 fd

    func openTun(options: any ClashTunOptionsProtocol) throws -> Int32 {
        TunnelLog.log("[tunnel] OpenTun 回调到达")
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let mtu = options.getMTU()
        if (1280...9000).contains(Int(mtu)) {
            settings.mtu = NSNumber(value: mtu)
        }

        let dnsBox = try options.getDNSServerAddress()
        if !dnsBox.value.isEmpty {
            let dns = NEDNSSettings(servers: [dnsBox.value])
            dns.matchDomains = [""]
            dns.matchDomainsNoSearch = true
            settings.dnsSettings = dns
        }

        // IPv4
        var v4Addresses: [String] = []
        var v4Masks: [String] = []
        if let iterator = options.getInet4Address() {
            while iterator.hasNext() {
                guard let prefix = iterator.next() else { break }
                v4Addresses.append(prefix.address())
                v4Masks.append(prefix.mask())
            }
        }
        if !v4Addresses.isEmpty {
            let ipv4 = NEIPv4Settings(addresses: v4Addresses, subnetMasks: v4Masks)
            var included = collectV4Routes(options.getInet4RouteAddress())
            if included.isEmpty {
                included = [NEIPv4Route.default()]
            }
            if loopbackEnabled {
                // 回流地址路由进隧道，供 BariStore 等回环场景使用
                included.append(NEIPv4Route(
                    destinationAddress: SharedState.loopbackAddress,
                    subnetMask: "255.255.255.255"))
            }
            ipv4.includedRoutes = included
            ipv4.excludedRoutes = collectV4Routes(options.getInet4RouteExcludeAddress())
            settings.ipv4Settings = ipv4
        }

        // IPv6（0.1 配置注入 ipv6: false，通常为空；内核给出地址时照单下发）
        var v6Addresses: [String] = []
        var v6Prefixes: [NSNumber] = []
        if let iterator = options.getInet6Address() {
            while iterator.hasNext() {
                guard let prefix = iterator.next() else { break }
                v6Addresses.append(prefix.address())
                v6Prefixes.append(NSNumber(value: prefix.prefix()))
            }
        }
        if !v6Addresses.isEmpty {
            let ipv6 = NEIPv6Settings(addresses: v6Addresses, networkPrefixLengths: v6Prefixes)
            var included = collectV6Routes(options.getInet6RouteAddress())
            if included.isEmpty {
                included = [NEIPv6Route.default()]
            }
            ipv6.includedRoutes = included
            ipv6.excludedRoutes = collectV6Routes(options.getInet6RouteExcludeAddress())
            settings.ipv6Settings = ipv6
        }

        // 本地回环：系统 HTTP/HTTPS 代理指向隧道内本地入站（127.0.0.1:3080）
        if loopbackEnabled {
            let proxy = NEProxySettings()
            proxy.httpEnabled = true
            proxy.httpServer = NEProxyServer(
                address: "127.0.0.1", port: SharedState.httpPort)
            proxy.httpsEnabled = true
            proxy.httpsServer = NEProxyServer(
                address: "127.0.0.1", port: SharedState.httpPort)
            proxy.exceptionList = ["localhost", "127.0.0.1"]
            proxy.matchDomains = [""]
            settings.proxySettings = proxy
        }

        TunnelLog.log(
            "[tunnel] OpenTun 参数 mtu=\(mtu) dns=\(dnsBox.value.isEmpty ? "无" : "有") "
            + "v4地址=\(v4Addresses.count) v6地址=\(v6Addresses.count) 回环=\(loopbackEnabled)")
        // OpenTun 在内核线程同步回调，必须阻塞等设置生效
        let semaphore = DispatchSemaphore(value: 0)
        var settingsError: Error?
        setTunnelNetworkSettings(settings) { error in
            settingsError = error
            semaphore.signal()
        }
        semaphore.wait()
        if let settingsError {
            let nsError = settingsError as NSError
            TunnelLog.log(
                "[tunnel] setTunnelNetworkSettings 失败 \(nsError.domain) "
                + "\(nsError.code)：\(settingsError.localizedDescription)")
            throw settingsError
        }
        TunnelLog.log("[tunnel] setTunnelNetworkSettings 成功")

        let bridge = PacketFlowBridge(
            packetFlow: packetFlow,
            logLine: { TunnelLog.log("[bridge] \($0)") }
        ) { [weak self] error in
            TunnelLog.log("[bridge] 故障：\(error.localizedDescription)")
            self?.cancelTunnelWithError(error)
        }
        let fd = try bridge.start()
        lock.lock()
        self.bridge = bridge
        lock.unlock()
        TunnelLog.log("[tunnel] OpenTun 完成 fd=\(fd)")
        return fd
    }

    private func collectV4Routes(
        _ iterator: (any ClashRoutePrefixIteratorProtocol)?
    ) -> [NEIPv4Route] {
        guard let iterator else { return [] }
        var routes: [NEIPv4Route] = []
        while iterator.hasNext() {
            guard let prefix = iterator.next() else { break }
            routes.append(NEIPv4Route(
                destinationAddress: prefix.address(),
                subnetMask: prefix.mask()))
        }
        return routes
    }

    private func collectV6Routes(
        _ iterator: (any ClashRoutePrefixIteratorProtocol)?
    ) -> [NEIPv6Route] {
        guard let iterator else { return [] }
        var routes: [NEIPv6Route] = []
        while iterator.hasNext() {
            guard let prefix = iterator.next() else { break }
            routes.append(NEIPv6Route(
                destinationAddress: prefix.address(),
                networkPrefixLength: NSNumber(value: prefix.prefix())))
        }
        return routes
    }

    private func tunnelError(_ message: String) -> NSError {
        NSError(domain: "MengYu", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
