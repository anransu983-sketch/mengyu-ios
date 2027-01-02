import Foundation
import CryptoKit
import NetworkExtension

// MARK: - 模块与 MITM CA 存储（主 App）
//
// 模块文件存 Application Support/MengYu/modules/<id>.sgmodule，启用状态存 UserDefaults。
// CA 证书存文件，CA 私钥存 Keychain；连接时经 providerConfiguration 把
// 已启用模块全文 + CA 材料传给隧道扩展（与配置全文同一通道）。
// AI 助手写模块先落草稿（未启用），用户确认或明确要求自动化时才启用。

struct ModuleRemoteMeta: Codable, Equatable {
    var sourceURL: String
    var updatedAt: Date
    var lastError: String?
}

@MainActor
final class ModuleStore: ObservableObject {
    static let shared = ModuleStore()

    @Published private(set) var modules: [MengYuModule] = []
    @Published var mitmEnabled: Bool {
        didSet {
            UserDefaults.standard.set(mitmEnabled, forKey: Self.mitmEnabledKey)
            if mitmEnabled != oldValue {
                invalidatePayloadCache()
                markPendingReconnect()
            }
        }
    }
    @Published private(set) var enabledIDs: Set<String> = []
    @Published private(set) var caExists = false
    @Published private(set) var remoteMeta: [String: ModuleRemoteMeta] = [:]
    @Published private(set) var remoteNotice: String?
    @Published private(set) var updatingIDs: Set<String> = []
    /// CA 生成时间与指纹短码（确认换没换证书）。
    @Published private(set) var caGeneratedAt: Date?
    @Published private(set) var caFingerprint: String?
    /// 变更已保存但当前连接还没吃到（待重连生效）。
    @Published private(set) var pendingReconnect = false
    /// 当前连接是否已实际带 MITM 载荷生效（连接时由 TunnelManager 回报）。
    @Published private(set) var activeInCurrentConnection = false
    @Published private(set) var lastReloadAt: Date?
    /// 最近熔断状态（从隧道日志尾部读，扩展 fail-open 时可见）。
    @Published private(set) var circuitBreakerNotice: String?

    private static let mitmEnabledKey = "mengyu.mitm.enabled"
    private static let enabledIDsKey = "mengyu.modules.enabledIDs"
    private static let caKeyAccount = "mengyu.mitm.ca.privateKey"

    private init() {
        mitmEnabled = UserDefaults.standard.bool(forKey: Self.mitmEnabledKey)
        enabledIDs = Set(UserDefaults.standard.stringArray(forKey: Self.enabledIDsKey) ?? [])
        reload() // 后台解析，完成后自动检查远程更新（见 applyReload）
    }

    static var modulesDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("MengYu/modules", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var caCertificateURL: URL {
        modulesDirectory.deletingLastPathComponent().appendingPathComponent("mengyu-mitm-ca.cer")
    }

    private var reloadGeneration = 0
    private var didInitialRemoteCheck = false

    /// 重新读取真实状态：模块文件、启用表、改包开关、CA 文件与指纹、远程元数据。
    /// 模块页出现/App 回前台/VPN 状态变化/启停更新/CA 重生成后都调用。
    /// 重活（读隧道日志、逐个读模块文件并 parse、CA 指纹）在后台做，
    /// 只把结果回主线程整批赋值；generation 丢弃过期结果。
    func reload() {
        invalidatePayloadCache()
        reloadGeneration += 1
        let generation = reloadGeneration
        let modulesDir = Self.modulesDirectory
        let caURL = Self.caCertificateURL
        let metaURL = Self.remoteMetaURL
        Task.detached(priority: .utility) { [weak self] in
            let tail = SharedState.readLog().split(separator: "\n").suffix(200)
            let notice = tail.last {
                $0.contains("熔断开启") || $0.contains("熔断透传")
            }.map(String.init)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: modulesDir, includingPropertiesForKeys: nil)) ?? []
            let parsed = files
                .filter { $0.pathExtension == "sgmodule" }
                .compactMap { url -> MengYuModule? in
                    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                    return ModuleEngine.parse(
                        id: url.deletingPathExtension().lastPathComponent, text: text)
                }
                .sorted { $0.name < $1.name }
            let caFileExists = FileManager.default.fileExists(atPath: caURL.path)
            var caDate: Date?
            var caPrint: String?
            if caFileExists, let der = try? Data(contentsOf: caURL) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: caURL.path)
                caDate = attrs?[.modificationDate] as? Date
                caPrint = SHA256.hash(data: der).prefix(4)
                    .map { String(format: "%02X", $0) }.joined(separator: ":")
            }
            var meta: [String: ModuleRemoteMeta]?
            if let data = try? Data(contentsOf: metaURL),
               let decoded = try? JSONDecoder().decode(
                   [String: ModuleRemoteMeta].self, from: data) {
                meta = decoded
            }
            await self?.applyReload(
                generation: generation, notice: notice, modules: parsed,
                caFileExists: caFileExists, caDate: caDate, caPrint: caPrint, meta: meta)
        }
    }

    @MainActor
    private func applyReload(generation: Int, notice: String?,
                             modules parsed: [MengYuModule],
                             caFileExists: Bool, caDate: Date?,
                             caPrint: String?, meta: [String: ModuleRemoteMeta]?) {
        guard generation == reloadGeneration else { return }
        let newMitm = UserDefaults.standard.bool(forKey: Self.mitmEnabledKey)
        if newMitm != mitmEnabled { mitmEnabled = newMitm }
        let newEnabled = Set(UserDefaults.standard.stringArray(forKey: Self.enabledIDsKey) ?? [])
        if newEnabled != enabledIDs { enabledIDs = newEnabled }
        lastReloadAt = Date()
        if notice != circuitBreakerNotice { circuitBreakerNotice = notice }
        if parsed != modules { modules = parsed }
        let hasCA = caFileExists && KeychainStore.readData(account: Self.caKeyAccount) != nil
        if hasCA != caExists { caExists = hasCA }
        caGeneratedAt = hasCA ? caDate : nil
        caFingerprint = hasCA ? caPrint : nil
        if let meta, meta != remoteMeta { remoteMeta = meta }
        if !didInitialRemoteCheck {
            didInitialRemoteCheck = true
            // App 启动自动检查远程模块更新（失败保留旧版，页面提示）
            if !remoteMeta.isEmpty {
                Task { await self.checkRemoteUpdates() }
            }
        }
    }

    static var remoteMetaURL: URL {
        modulesDirectory.appendingPathComponent("remote-meta.json")
    }

    private func saveRemoteMeta() {
        if let data = try? JSONEncoder().encode(remoteMeta) {
            try? data.write(to: Self.remoteMetaURL, options: [.atomic])
        }
    }

    var enabledModules: [MengYuModule] {
        modules.filter { enabledIDs.contains($0.id) }
    }

    func setEnabled(_ id: String, enabled: Bool) {
        if enabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
        UserDefaults.standard.set(Array(enabledIDs), forKey: Self.enabledIDsKey)
        markPendingReconnect()
        reload()
    }

    /// 标记有变更待重连生效（当前连接仍是旧状态）。
    func markPendingReconnect() {
        pendingReconnect = true
        objectWillChange.send()
    }

    /// TunnelManager 连接时回报载荷是否实际下发；生效后清待重连与远程更新提示。
    func notePayloadActiveInConnection(_ active: Bool) {
        // 只记录载荷是否已下发；真正连上后才清待重连（连接失败不误清）。
        activeInCurrentConnection = active
        reload()
    }

    /// VPN 状态变化时刷新改包状态。
    /// connecting/reasserting 是连接途中，不能当断开处理：旧版把它们
    /// 算作未连接，连接前刚标记的「载荷已下发」被 connecting 事件清掉，
    /// 连上后待重连永远清不掉，状态行一直停在「待重连生效」。
    func noteVPNStatusChanged(status: NEVPNStatus) {
        switch status {
        case .connected:
            if activeInCurrentConnection {
                pendingReconnect = false
                remoteNotice = nil
            } else if !pendingReconnect, payloadMissingReason == nil {
                // App 重启时 VPN 已在连：无待重连变更则视为已生效。
                activeInCurrentConnection = true
                remoteNotice = nil
            }
        case .disconnected, .invalid:
            activeInCurrentConnection = false
        case .connecting, .reasserting, .disconnecting:
            break
        @unknown default:
            break
        }
        reload()
    }

    func clearRemoteNotice() { remoteNotice = nil }

    /// 改包状态文案：区分待重连生效与当前连接已生效。
    var mitmStatusText: String {
        if let reason = payloadMissingReason { return "未生效：\(reason)" }
        if activeInCurrentConnection && !pendingReconnect {
            return "当前连接已生效"
        }
        return "就绪，待重连生效"
    }

    private var cachedPayloadInfo: ModulePayloadCodec.Encoded?
    private var payloadCacheValid = false

    private func invalidatePayloadCache() {
        payloadCacheValid = false
        cachedPayloadInfo = nil
    }

    @discardableResult
    func saveModule(id: String, text: String) -> MengYuModule {
        let converted = ModuleEngine.convertEgernYAML(text) ?? text
        let safeID = id.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined(separator: "-")
        let finalID = safeID.isEmpty ? "module-\(Int(Date().timeIntervalSince1970))" : safeID
        let url = Self.modulesDirectory.appendingPathComponent("\(finalID).sgmodule")
        try? converted.write(to: url, atomically: true, encoding: .utf8)
        invalidatePayloadCache()
        markPendingReconnect()
        reload()
        return modules.first { $0.id == finalID }
            ?? ModuleEngine.parse(id: finalID, text: converted)
    }

    func deleteModule(_ id: String) {
        let url = Self.modulesDirectory.appendingPathComponent("\(id).sgmodule")
        try? FileManager.default.removeItem(at: url)
        remoteMeta.removeValue(forKey: id)
        saveRemoteMeta()
        setEnabled(id, enabled: false)
        invalidatePayloadCache()
        markPendingReconnect()
        reload()
    }

    // MARK: CA

    @discardableResult
    func generateCA() -> Bool {
        guard let material = CertificateFactory.makeCA() else { return false }
        let savedKey = KeychainStore.saveData(material.privateKeyData, account: Self.caKeyAccount)
        guard savedKey else { return false }
        do {
            try material.certificateDER.write(to: Self.caCertificateURL, options: [.atomic])
        } catch {
            return false
        }
        invalidatePayloadCache()
        markPendingReconnect()
        reload()
        return caExists
    }

    func caMaterial() -> CACertificateMaterial? {
        guard let der = try? Data(contentsOf: Self.caCertificateURL),
              let key = KeychainStore.readData(account: Self.caKeyAccount) else { return nil }
        return CACertificateMaterial(certificateDER: der, privateKeyData: key)
    }

    /// MITM 载荷缺失原因（给日志与模块页状态行，避免抓包 0 条无从排查）。
    var payloadMissingReason: String? {
        if !mitmEnabled { return "改包开关未开" }
        if !caExists { return "CA 未生成" }
        if enabledModules.isEmpty { return "没有已启用模块" }
        if enabledModules.allSatisfy({ $0.mitmHostnames.isEmpty }) {
            return "已启用模块没有 [MITM] 域名清单"
        }
        return nil
    }

    /// 载荷过大被丢弃时的提示（模块页与日志可见，连接本身不受影响）。
    @Published private(set) var payloadTooLargeNotice: String?

    func notePayloadTooLarge(_ notice: String?) {
        payloadTooLargeNotice = notice
    }

    /// 连接时传给扩展的 MITM 载荷（带缓存避免 SwiftUI body 每次击键重算 Keychain + zlib）。
    func extensionPayloadInfo() -> ModulePayloadCodec.Encoded? {
        guard payloadMissingReason == nil else {
            invalidatePayloadCache()
            return nil
        }
        if payloadCacheValid {
            return cachedPayloadInfo
        }
        guard let ca = caMaterial() else {
            invalidatePayloadCache()
            return nil
        }
        let encoded = ModulePayloadCodec.encode(
            caCert: ca.certificateDER, caKey: ca.privateKeyData,
            modules: enabledModules.map { (id: $0.id, text: $0.rawText) })
        cachedPayloadInfo = encoded
        payloadCacheValid = true
        return encoded
    }

    func extensionPayload() -> String? {
        extensionPayloadInfo()?.payload
    }

    /// 下载一个远程文件：先走梦屿本地 mihomo 代理（127.0.0.1:3080），失败再直连；用完立即释放临时 URLSession。
    private func downloadRemote(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("MengYu/0.8.2", forHTTPHeaderField: "User-Agent")

        let proxyConfig = URLSessionConfiguration.ephemeral
        proxyConfig.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 3080,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 3080,
        ]
        proxyConfig.timeoutIntervalForRequest = 20
        let proxySession = URLSession(configuration: proxyConfig)
        defer { proxySession.finishTasksAndInvalidate() }
        let sessions = [proxySession, URLSession.shared]
        var lastReason = "未知错误"
        for session in sessions {
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    lastReason = "HTTP \(http.statusCode)"
                    continue
                }
                if data.isEmpty {
                    lastReason = "空响应"
                    continue
                }
                return data
            } catch let error as URLError {
                lastReason = "网络错误 \(error.code.rawValue)"
            } catch {
                lastReason = error.localizedDescription
            }
        }
        throw NSError(domain: "MengYuModule", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "本地代理与直连均失败（\(lastReason)）"])
    }

    /// 下载模块全文（Egern YAML 先转换）并按 URL 去重内嵌远程脚本。
    private func fetchModuleText(
        from url: URL
    ) async throws -> (text: String, fetched: Int, failed: [String]) {
        let data = try await downloadRemote(url)
        guard var text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "MengYuModule", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "模块内容不是文本"])
        }
        if let converted = ModuleEngine.convertEgernYAML(text) {
            text = converted
        }
        let parsed = ModuleEngine.parse(id: "import", text: text)
        var fetched = 0
        var failed: [String] = []
        var downloadedByURL: [String: String] = [:]
        var embeddedNames: Set<String> = []
        for script in parsed.scripts where script.code.isEmpty {
            guard !embeddedNames.contains(script.name),
                  let path = script.scriptPath,
                  let scriptURL = URL(string: path) else { continue }
            if let cachedCode = downloadedByURL[path] {
                text += "\n[Script Code \(script.name)]\n" + cachedCode + "\n"
                embeddedNames.insert(script.name)
                fetched += 1
                continue
            }
            do {
                let scriptData = try await downloadRemote(scriptURL)
                if let code = String(data: scriptData, encoding: .utf8) {
                    downloadedByURL[path] = code
                    text += "\n[Script Code \(script.name)]\n" + code + "\n"
                    embeddedNames.insert(script.name)
                    fetched += 1
                } else {
                    failed.append("\(script.name)（非文本）")
                }
            } catch {
                failed.append("\(script.name)（\(error.localizedDescription)）")
            }
        }
        return (text, fetched, failed)
    }

    /// 从 URL 导入模块（Surge/Loon/Egern YAML）：记住源链接作远程模块，
    /// 保存为未启用；之后可手动/启动自动更新。
    func importFromURL(_ urlText: String) async -> String {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespaces)),
              url.scheme == "https" || url.scheme == "http" else {
            return "导入失败：链接无效"
        }
        do {
            let result = try await fetchModuleText(from: url)
            let id = url.deletingPathExtension().lastPathComponent
            let module = saveModule(
                id: id.isEmpty ? "imported-module" : id, text: result.text)
            remoteMeta[module.id] = ModuleRemoteMeta(
                sourceURL: url.absoluteString, updatedAt: Date(), lastError: nil)
            saveRemoteMeta()
            var message = "远程模块已导入（未启用）：\(module.name)，内嵌远程脚本 \(result.fetched) 个"
            if !result.failed.isEmpty {
                message += "，脚本下载失败：\(result.failed.joined(separator: ","))"
            }
            if !module.parseErrors.isEmpty {
                message += "，解析问题：\(module.parseErrors.joined(separator: "；"))"
            }
            message += "。启用后断开重连生效，之后可点更新或启动时自动更新。"
            return message
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
    }

    /// 更新一个远程模块：有变化才替换（启用状态不变）；若远程脚本下载不完整则绝不覆盖本地可用脚本。
    @discardableResult
    func updateRemoteModule(_ id: String) async -> String {
        guard let meta = remoteMeta[id],
              let url = URL(string: meta.sourceURL) else {
            return "不是远程模块"
        }
        updatingIDs.insert(id)
        defer { updatingIDs.remove(id) }
        do {
            let result = try await fetchModuleText(from: url)
            let currentModule = modules.first { $0.id == id }
            let currentHasEmbeddedCode = currentModule?.scripts.contains(where: { !$0.code.isEmpty }) == true
            if !result.failed.isEmpty && currentHasEmbeddedCode {
                let errMsg = "部分远程脚本下载失败（\(result.failed.joined(separator: ","))），保留本地旧版"
                remoteMeta[id] = ModuleRemoteMeta(
                    sourceURL: meta.sourceURL, updatedAt: meta.updatedAt, lastError: errMsg)
                saveRemoteMeta()
                return errMsg
            }
            let current = currentModule?.rawText
            remoteMeta[id] = ModuleRemoteMeta(
                sourceURL: meta.sourceURL, updatedAt: Date(),
                lastError: result.failed.isEmpty ? nil : result.failed.joined(separator: ","))
            saveRemoteMeta()
            if current == result.text {
                reload()
                return "已是最新，无变化"
            }
            let module = saveModule(id: id, text: result.text)
            markPendingReconnect()
            reload()
            var message = "远程模块已更新：\(module.name)，内嵌脚本 \(result.fetched) 个"
            if !result.failed.isEmpty {
                message += "，脚本下载失败：\(result.failed.joined(separator: ","))"
            }
            message += "。断开重连后生效。"
            return message
        } catch {
            remoteMeta[id] = ModuleRemoteMeta(
                sourceURL: meta.sourceURL, updatedAt: meta.updatedAt,
                lastError: error.localizedDescription)
            saveRemoteMeta()
            return "更新失败，保留旧版：\(error.localizedDescription)"
        }
    }

    /// 启动时自动检查全部远程模块。
    func checkRemoteUpdates() async {
        var notes: [String] = []
        for id in Array(remoteMeta.keys) {
            let message = await updateRemoteModule(id)
            if !message.contains("无变化") {
                notes.append(message)
            }
        }
        if !notes.isEmpty {
            remoteNotice = notes.joined(separator: "\n")
        }
    }

    static let youtubeModule = """
    #!name=YouTube 去广告（抓包与拦截）
    #!desc=MITM youtubei 接口抓包并拦截广告接口；QUIC 自动拦截回落 TCP。启用后断开重连，再打开 YouTube 让 AI 读抓包写改写脚本。
    [URL Rewrite]
    ^https://www\\.youtube\\.com/(pagead|pcs)/ - reject
    ^https://s\\.youtube\\.com/api/stats/ads - reject
    ^https://youtubei\\.googleapis\\.com/youtubei/v1/player/ad_break - reject-dict
    [MITM]
    hostname = %APPEND% youtubei.googleapis.com, www.youtube.com, m.youtube.com, music.youtube.com, s.youtube.com
    """

    static let exampleModule = """
    #!name=示例去广告模块
    #!desc=把 example.com 的开屏广告接口拒绝、信息流广告字段删除。改成目标 App 的真实域名后启用。
    [URL Rewrite]
    ^https://api\\.example\\.com/ad/splash - reject-dict
    [Body Rewrite]
    http-response ^https://api\\.example\\.com/feed json-del data.ads
    [MITM]
    hostname = %APPEND% api.example.com
    """
}
