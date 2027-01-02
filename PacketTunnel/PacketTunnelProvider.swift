import Darwin
import Foundation
import NetworkExtension
import os
import Clash

/// 梦屿隧道扩展（0.1.8 完整代理版）：
/// - 对齐上游 ProjectClash/Clash-Client 接入方式：
///   1. Clash 内核打包为共享动态框架 Frameworks/Clash.framework（非静态塞进扩展）
///   2. startTunnel 使用 async throws + 独立后台队列执行内核启动，不阻塞 NE 回调队列
///   3. ClashSetupOptions 对齐 ApplePacketTunnelRuntimePolicy（iosPacketTunnel、maxProcs=2、
///      不强设 memoryLimit 交由内核 armNEPacingForService 自动限流、basePath 用短路径确保
///      clash.sock <= 103 字节、persistentCacheDirectory 指向 Application Support）
///   4. OpenTun 优先按上游直读系统 utun fd（零拷贝、低内存），拿不到再兜底 PacketFlowBridge
///   5. 未预置 GeoData 时由 ConfigInjector 自动跳过会导致内核拒启的 Geo 规则
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let osLog = Logger(
        subsystem: "com.suanran.mengyu.tunnel", category: "tunnel")

    private var service: ClashBoxService?
    private var platform: PlatformInterface?
    private var bridge: PacketFlowBridge?
    private var ipcServer: LocalIPCServer?
    private var mitmProxy: MITMProxy?
    private var tsubasaManager: TsubasaSidecarManager?
    private var mitmEnabled = false
    private var mitmHostnames: [String] = []
    private var mitmModuleRules: [String] = []
    private var mitmURLRewritePatterns: [String] = []
    private let lock = NSLock()
    private let coreQueue = DispatchQueue(
        label: "com.suanran.mengyu.core-start", qos: .userInitiated)
    private var loopbackEnabled = SharedState.loopbackEnabled

    override init() {
        super.init()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        breadcrumb("[tunnel] init bundle=\(Bundle.main.bundleIdentifier ?? "?") version=\(version) (\(build))")
    }

    override func startTunnel(options: [String: NSObject]?) async throws {
        let providerConfig = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration
        let configBytes = (providerConfig?["configYAML"] as? String)?.utf8.count ?? -1
        let safeKeys = (providerConfig?.keys.sorted() ?? []).map { key -> String in
            if key == "ipcSecret" { return "ipcSecret(已脱敏)" }
            if key == "tsubasaPayload" { return "tsubasaPayload(已脱敏)" }
            return key
        }
        breadcrumb(
            "[tunnel] startTunnel 进入 bundle=\(Bundle.main.bundleIdentifier ?? "?") "
            + "providerConfiguration键=\(safeKeys) "
            + "配置字节=\(configBytes) AppGroup=\(SharedState.appGroupAvailable)")

        startLocalIPCIfConfigured(providerConfig)
        startMITMIfConfigured(providerConfig)
        startTsubasaSidecarsIfConfigured(providerConfig)

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                coreQueue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: NSError(
                            domain: "MengYu", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "隧道 provider 已释放"]))
                        return
                    }
                    do {
                        try self.startCore()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            SharedState.tunnelRunning = true
            breadcrumb("[tunnel] startTunnel 成功返回")
        } catch {
            let nsError = error as NSError
            breadcrumb(
                "[tunnel] 启动失败 \(nsError.domain) \(nsError.code)："
                + "\(error.localizedDescription)")
            SharedState.tunnelRunning = false
            cleanupAllSubsystems()
            throw error
        }
    }

    private func cleanupAllSubsystems() {
        stopLocalIPC()
        stopTsubasaSidecars()
        stopMITM()
        let (service, bridge) = lock.withLock { () -> (ClashBoxService?, PacketFlowBridge?) in
            let s = self.service
            let b = self.bridge
            self.service = nil
            self.bridge = nil
            self.platform = nil
            return (s, b)
        }
        if let service {
            do { try service.close() } catch {
                breadcrumb("[tunnel] 内核关闭报错：\(error.localizedDescription)")
            }
        }
        bridge?.stop()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        breadcrumb("[tunnel] stopTunnel reason=\(reason.rawValue)")
        cleanupAllSubsystems()
        SharedState.tunnelRunning = false
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        // 先释放 lock 再调 Go service.status()，消除与 service.start() -> openTun() 的 AB-BA 锁序死锁。
        let svc = lock.withLock { self.service }
        let status = svc?.status() ?? "stopped"
        let payload: [String: String] = [
            "status": status,
            "coreVersion": ClashVersion(),
            "log": TunnelLog.snapshot(),
            "channel": "provider-message",
        ]
        completionHandler?(try? JSONSerialization.data(withJSONObject: payload))
    }

    private func startLocalIPCIfConfigured(_ providerConfig: [String: Any]?) {
        stopLocalIPC()
        guard let secret = providerConfig?["ipcSecret"] as? String, !secret.isEmpty else {
            return
        }
        let portNum = (providerConfig?["ipcPort"] as? NSNumber)?.uint16Value ?? SharedState.ipcPort
        let server = LocalIPCServer(port: portNum, secret: secret) { [weak self] in
            let svc = self?.lock.withLock { self?.service }
            let status = svc?.status() ?? "starting"
            return LocalIPCServer.Snapshot(
                status: status,
                coreVersion: ClashVersion(),
                log: TunnelLog.snapshot()
            )
        }
        do {
            try server.start()
            lock.withLock { self.ipcServer = server }
            breadcrumb("[tunnel] 本地回环 IPC 已监听 127.0.0.1:\(server.boundPort)")
        } catch {
            breadcrumb("[tunnel] 本地回环 IPC 启动失败：\(error.localizedDescription)")
        }
    }

    private func stopLocalIPC() {
        let server = lock.withLock { () -> LocalIPCServer? in
            let s = self.ipcServer
            self.ipcServer = nil
            return s
        }
        server?.stop()
    }

    private func stopMITM() {
        let old = lock.withLock { () -> MITMProxy? in
            let p = self.mitmProxy
            self.mitmProxy = nil
            return p
        }
        old?.stop()
        mitmEnabled = false
        mitmHostnames = []
        mitmModuleRules = []
        mitmURLRewritePatterns = []
    }

    private func startMITMIfConfigured(_ providerConfig: [String: Any]?) {
        stopMITM()
        guard let payloadText = providerConfig?["mitmPayload"] as? String else {
            return
        }
        guard let decoded = ModulePayloadCodec.decode(payloadText) else {
            breadcrumb("[tunnel] MITM 模块载荷解码失败（\(payloadText.utf8.count) 字节），改包未启用，连接不受影响")
            return
        }
        let caCert = decoded.caCert
        let caKey = decoded.caKey
        // 扩展侧关闭 keepRawText，省去 ~1.1 MB 常驻脏内存（脚本代码已在内部按内容共享）。
        let modules = decoded.modules.map {
            ModuleEngine.parse(id: $0.id, text: $0.text, keepRawText: false)
        }
        guard !modules.isEmpty else {
            return
        }
        let proxy = MITMProxy(
            port: SharedState.mitmPort,
            config: MITMProxy.Configuration(
                modules: modules,
                ca: CACertificateMaterial(certificateDER: caCert, privateKeyData: caKey),
                upstreamPort: SharedState.httpPort))
        do {
            try proxy.start()
            lock.withLock { mitmProxy = proxy }
            mitmEnabled = true
            mitmHostnames = proxy.mitmHostnames
            mitmModuleRules = modules.flatMap { $0.rules }
            mitmURLRewritePatterns = modules.flatMap { $0.urlRewrites.map(\.pattern) }
            breadcrumb("[tunnel] MITM 改包代理已启动，模块 \(modules.map { $0.name }.joined(separator: ","))")
        } catch {
            mitmEnabled = false
            mitmHostnames = []
            mitmModuleRules = []
            mitmURLRewritePatterns = []
            breadcrumb("[tunnel] MITM 改包代理启动失败，降级直连内核代理：\(error.localizedDescription)")
        }
    }

    private func startTsubasaSidecarsIfConfigured(_ providerConfig: [String: Any]?) {
        stopTsubasaSidecars()
        guard let payloadText = providerConfig?["tsubasaPayload"] as? String,
              let nodes = TsubasaPayloadCodec.decode(payloadText),
              !nodes.isEmpty else {
            return
        }
        let manager = TsubasaSidecarManager()
        let count = manager.start(nodes: nodes) { [weak self] line in
            self?.breadcrumb(line)
        }
        lock.withLock { self.tsubasaManager = manager }
        breadcrumb("[tunnel] Tsubasa 旁路已启动 \(count)/\(nodes.count) 个节点：\(manager.activeNodeSummary)")
    }

    private func stopTsubasaSidecars() {
        let manager = lock.withLock { () -> TsubasaSidecarManager? in
            let m = self.tsubasaManager
            self.tsubasaManager = nil
            return m
        }
        manager?.stop()
    }

    // MARK: - 内核启动

    private func startCore() throws {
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
            breadcrumb("[tunnel] 无可用配置：providerConfiguration 无全文且 App Group 镜像为空")
            throw tunnelError("没有可用配置，请先在 App 内导入订阅或节点")
        }

        let report = ConfigInspect.inspect(userYAML)
        breadcrumb(
            "[tunnel] 配置 \(userYAML.utf8.count) 字节，\(report.summary)，"
            + "AppGroup=\(SharedState.appGroupAvailable)，回环=\(loopbackEnabled)")
        if let blocker = report.connectBlocker {
            breadcrumb("[tunnel] 预检拦截：\(blocker)")
            throw tunnelError(blocker)
        }

        // 路径策略：
        // - basePath 放 clash.sock，Darwin Unix socket 上限 103 字节；
        //   App Group 不可用时用 NSHomeDirectory()/tmp（~88 字节），避免 Documents/MengYu 超限。
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let baseURL = SharedState.containerURL ?? homeURL.appendingPathComponent("tmp", isDirectory: true)
        let workRoot = SharedState.containerURL ?? homeURL.appendingPathComponent("Library/Caches/MengYu", isDirectory: true)
        let working = workRoot.appendingPathComponent("working", isDirectory: true)
        let temp = workRoot.appendingPathComponent("temp", isDirectory: true)
        let persistentCache = homeURL.appendingPathComponent("Library/Application Support", isDirectory: true)
        for dir in [baseURL, working, temp, persistentCache] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let coreVer = ClashVersion()
        breadcrumb(
            "[tunnel] ClashVersion=\(coreVer) basePathLen=\(baseURL.path.utf8.count) "
            + "sockLen=\(baseURL.appendingPathComponent("clash.sock").path.utf8.count)")

        let options = ClashSetupOptions()
        options.runtimeProfile = "iosPacketTunnel"
        options.ipQueryMode = "config"
        options.tunIPv6Mode = "disabled"
        options.basePath = baseURL.path
        options.workingPath = working.path
        options.tempPath = temp.path
        options.persistentCacheDirectory = persistentCache.path
        options.timeZone = TimeZone.current.identifier
        options.logMaxLines = 1000
        // 对齐上游 ApplePacketTunnelRuntimePolicy：iOS 不强写 memoryLimit，
        // 交由 Clash 内置 armNEPacingForService 按 50MiB NE 预算自动设 GOMEMLIMIT，避免 GOGC=10 抖动；
        // maxProcs=2 降低 Go 并发栈与缓存占用。
        options.maxProcs = 2

        var error: NSError?
        breadcrumb("[tunnel] before ClashSetup")
        ClashSetup(options, &error)
        if let error {
            breadcrumb("[tunnel] ClashSetup 失败：\(error.localizedDescription)")
            throw error
        }
        breadcrumb("[tunnel] ClashSetup 成功")

        breadcrumb("[tunnel] before ClashNewService")
        let platform = PlatformInterface(provider: self)
        guard let service = ClashNewService(platform, &error) else {
            breadcrumb("[tunnel] ClashNewService 失败：\(error?.localizedDescription ?? "返回 nil")")
            throw error ?? tunnelError("ClashNewService 返回 nil")
        }
        breadcrumb("[tunnel] ClashNewService 成功")
        lock.withLock {
            self.platform = platform
            self.service = service
        }

        SharedState.coreVersion = coreVer
        let geodata = ConfigInjector.GeodataAvailability.detect(in: working)
        let controllerPort = (providerConfig?["controllerPort"] as? NSNumber)?.uint16Value ?? SharedState.controllerPort
        let controllerSecret = providerConfig?["ipcSecret"] as? String
        let controllerAddress = (controllerSecret?.isEmpty == false) ? "127.0.0.1:\(controllerPort)" : nil
        let yaml = ConfigInjector.inject(
            userYAML: userYAML,
            loopbackEnabled: loopbackEnabled,
            geodata: geodata,
            controllerAddress: controllerAddress,
            controllerSecret: controllerSecret,
            quicBlockHosts: mitmEnabled ? mitmHostnames : [],
            extraRules: mitmEnabled ? mitmModuleRules : []
        )
        if mitmEnabled {
            breadcrumb("[tunnel] MITM 域名已注入 QUIC/UDP 拦截规则：\(mitmHostnames.joined(separator: ","))")
        }
        breadcrumb(
            "[tunnel] before service.start 注入后 \(yaml.utf8.count) 字节 "
            + "controller=\(controllerAddress ?? "disabled") "
            + "geodata(ip=\(geodata.hasGeoIP),site=\(geodata.hasGeoSite),asn=\(geodata.hasASN))")
        do {
            try service.start(yaml)
        } catch {
            let nsError = error as NSError
            breadcrumb(
                "[tunnel] service.start 失败 \(nsError.domain) \(nsError.code)："
                + "\(error.localizedDescription)")
            throw error
        }
        breadcrumb("[tunnel] 内核已启动 status=\(service.status())")
    }

    // MARK: - OpenTun：下发网络设置并返回内核侧 fd

    func openTun(options: any ClashTunOptionsProtocol) throws -> Int32 {
        breadcrumb("[tunnel] OpenTun 回调到达")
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

        // 系统 HTTP/HTTPS 代理：MITM 开启时指向改包代理(3099，再转发内核 3080)，
        // 否则回环开启时指向隧道内本地入站（127.0.0.1:3080）。
        // 仅启用 MITM（回环关闭）时按 MITM 域名收窄 matchDomains，让无关 App 走纯 Go TUN，节省扩展线程与内存。
        var proxyMatchSummary = "off"
        if loopbackEnabled || mitmEnabled {
            let proxyPort = mitmEnabled ? Int(SharedState.mitmPort) : SharedState.httpPort
            let proxy = NEProxySettings()
            proxy.httpEnabled = true
            proxy.httpServer = NEProxyServer(
                address: "127.0.0.1", port: proxyPort)
            proxy.httpsEnabled = true
            proxy.httpsServer = NEProxyServer(
                address: "127.0.0.1", port: proxyPort)
            proxy.exceptionList = ["localhost", "127.0.0.1"]
            let domains = mitmEnabled
                ? ProxyMatchDomainBuilder.matchDomains(
                    mitmHostnames: mitmHostnames,
                    loopbackEnabled: loopbackEnabled,
                    urlRewritePatterns: mitmURLRewritePatterns)
                : [""]
            proxy.matchDomains = domains
            proxyMatchSummary = domains == [""] ? "ALL" : domains.joined(separator: ",")
            settings.proxySettings = proxy
        }

        breadcrumb(
            "[tunnel] OpenTun 参数 mtu=\(mtu) dns=\(dnsBox.value) "
            + "v4=\(v4Addresses) v6=\(v6Addresses.count) 回环=\(loopbackEnabled) proxyDomains=\(proxyMatchSummary)")

        // OpenTun 在 Go 协程线程同步回调，此时 startTunnel 正在 await，不会阻塞 NE 队列
        let semaphore = DispatchSemaphore(value: 0)
        var settingsError: Error?
        setTunnelNetworkSettings(settings) { error in
            settingsError = error
            semaphore.signal()
        }
        semaphore.wait()
        if let settingsError {
            let nsError = settingsError as NSError
            breadcrumb(
                "[tunnel] setTunnelNetworkSettings 失败 \(nsError.domain) "
                + "\(nsError.code)：\(settingsError.localizedDescription)")
            throw settingsError
        }
        breadcrumb("[tunnel] setTunnelNetworkSettings 成功")

        // 对齐上游 Clash-Client：优先直读系统 utun fd（零拷贝、无额外桥接缓冲内存），
        // 找不到 utun 时再兜底使用 PacketFlowBridge。
        if let directFD = Self.systemTunnelDescriptor() {
            lock.withLock {
                self.bridge?.stop()
                self.bridge = nil
            }
            breadcrumb("[tunnel] OpenTun 完成（直连 utun fd=\(directFD)）")
            return directFD
        }

        let bridge = PacketFlowBridge(
            packetFlow: packetFlow,
            logLine: { [weak self] line in self?.breadcrumb("[bridge] \(line)") }
        ) { [weak self] error in
            self?.breadcrumb("[bridge] 故障：\(error.localizedDescription)")
            self?.cancelTunnelWithError(error)
        }
        let fd = try bridge.start()
        lock.withLock {
            self.bridge?.stop()
            self.bridge = bridge
        }
        breadcrumb("[tunnel] OpenTun 完成（PacketFlowBridge fd=\(fd)）")
        return fd
    }

    /// 扫描进程已打开的描述符，找系统为 NEPacketTunnelProvider 创建的 utun 控制套接字。
    private static func systemTunnelDescriptor() -> Int32? {
        let controlProtocol: Int32 = 2     // SYSPROTO_CONTROL
        let interfaceNameOption: Int32 = 2 // UTUN_OPT_IFNAME
        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        for descriptor: Int32 in 0..<1024 {
            var length = socklen_t(name.count)
            guard getsockopt(descriptor, controlProtocol, interfaceNameOption, &name, &length) == 0 else {
                continue
            }
            if String(cString: name).hasPrefix("utun") {
                return descriptor
            }
        }
        return nil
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

    private func breadcrumb(_ message: String) {
        Self.osLog.notice("\(message, privacy: .public)")
        TunnelLog.log(message)
    }

    private func tunnelError(_ message: String) -> NSError {
        NSError(domain: "MengYu", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
