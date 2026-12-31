import Foundation

// MARK: - 模块与 MITM CA 存储（主 App）
//
// 模块文件存 Application Support/MengYu/modules/<id>.sgmodule，启用状态存 UserDefaults。
// CA 证书存文件，CA 私钥存 Keychain；连接时经 providerConfiguration 把
// 已启用模块全文 + CA 材料传给隧道扩展（与配置全文同一通道）。
// AI 助手写模块先落草稿（未启用），用户确认或明确要求自动化时才启用。

@MainActor
final class ModuleStore: ObservableObject {
    static let shared = ModuleStore()

    @Published private(set) var modules: [MengYuModule] = []
    @Published var mitmEnabled: Bool {
        didSet { UserDefaults.standard.set(mitmEnabled, forKey: Self.mitmEnabledKey) }
    }
    @Published private(set) var enabledIDs: Set<String> = []
    @Published private(set) var caExists = false

    private static let mitmEnabledKey = "mengyu.mitm.enabled"
    private static let enabledIDsKey = "mengyu.modules.enabledIDs"
    private static let caKeyAccount = "mengyu.mitm.ca.privateKey"

    private init() {
        mitmEnabled = UserDefaults.standard.bool(forKey: Self.mitmEnabledKey)
        enabledIDs = Set(UserDefaults.standard.stringArray(forKey: Self.enabledIDsKey) ?? [])
        reload()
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

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.modulesDirectory, includingPropertiesForKeys: nil)) ?? []
        modules = files
            .filter { $0.pathExtension == "sgmodule" }
            .compactMap { url -> MengYuModule? in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return ModuleEngine.parse(
                    id: url.deletingPathExtension().lastPathComponent, text: text)
            }
            .sorted { $0.name < $1.name }
        caExists = FileManager.default.fileExists(atPath: Self.caCertificateURL.path)
            && KeychainStore.readData(account: Self.caKeyAccount) != nil
    }

    var enabledModules: [MengYuModule] {
        modules.filter { enabledIDs.contains($0.id) }
    }

    func setEnabled(_ id: String, enabled: Bool) {
        if enabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
        UserDefaults.standard.set(Array(enabledIDs), forKey: Self.enabledIDsKey)
        objectWillChange.send()
    }

    @discardableResult
    func saveModule(id: String, text: String) -> MengYuModule {
        let safeID = id.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined(separator: "-")
        let finalID = safeID.isEmpty ? "module-\(Int(Date().timeIntervalSince1970))" : safeID
        let url = Self.modulesDirectory.appendingPathComponent("\(finalID).sgmodule")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        reload()
        return modules.first { $0.id == finalID }
            ?? ModuleEngine.parse(id: finalID, text: text)
    }

    func deleteModule(_ id: String) {
        let url = Self.modulesDirectory.appendingPathComponent("\(id).sgmodule")
        try? FileManager.default.removeItem(at: url)
        setEnabled(id, enabled: false)
        reload()
    }

    // MARK: CA

    @discardableResult
    func generateCA() -> Bool {
        guard let material = CertificateFactory.makeCA() else { return false }
        do {
            try material.certificateDER.write(to: Self.caCertificateURL, options: [.atomic])
        } catch {
            return false
        }
        KeychainStore.saveData(material.privateKeyData, account: Self.caKeyAccount)
        reload()
        return caExists
    }

    func caMaterial() -> CACertificateMaterial? {
        guard let der = try? Data(contentsOf: Self.caCertificateURL),
              let key = KeychainStore.readData(account: Self.caKeyAccount) else { return nil }
        return CACertificateMaterial(certificateDER: der, privateKeyData: key)
    }

    /// 连接时传给扩展的 MITM 载荷（JSON 字符串）；未启用或无 CA/无启用模块时 nil。
    func extensionPayload() -> String? {
        guard mitmEnabled, let ca = caMaterial(), !enabledModules.isEmpty else { return nil }
        let payload: [String: Any] = [
            "caCert": ca.certificateDER.base64EncodedString(),
            "caKey": ca.privateKeyData.base64EncodedString(),
            "modules": enabledModules.map { ["id": $0.id, "text": $0.rawText] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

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
