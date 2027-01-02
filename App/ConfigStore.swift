import Foundation

/// 单份已保存配置的元数据（正文独立存 `profiles/<id>.yaml`，避免索引文件膨胀）。
struct ConfigProfile: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    /// 订阅来源地址（仅本地沙盒保存用于一键更新；日志与诊断严禁打印完整地址或 token，仅记 host）。
    var sourceURL: String?
    var updatedAt: Date
    var byteCount: Int
    var nodeCount: Int
    var groupCount: Int
    var fileName: String

    var sourceHost: String? {
        guard let sourceURL, let url = URL(string: sourceURL) else { return nil }
        return url.host
    }
}

struct ProfileCatalog: Codable, Equatable {
    var activeID: String?
    var profiles: [ConfigProfile]
}

/// 纯 Foundation 多配置仓库（可注入临时目录供 CI selftest 独立验证）。
struct ProfileRepository {
    let directory: URL

    init(directory: URL = SharedState.sandboxDirectory.appendingPathComponent("profiles", isDirectory: true)) {
        self.directory = directory
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    func fileURL(for profile: ConfigProfile) -> URL {
        directory.appendingPathComponent(profile.fileName)
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func loadCatalog() -> ProfileCatalog {
        guard let data = try? Data(contentsOf: indexURL) else {
            return ProfileCatalog(activeID: nil, profiles: [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var catalog = try? decoder.decode(ProfileCatalog.self, from: data) else {
            return ProfileCatalog(activeID: nil, profiles: [])
        }
        // 清理已丢失正文的孤立条目
        catalog.profiles = catalog.profiles.filter {
            FileManager.default.fileExists(atPath: fileURL(for: $0).path)
        }
        if let activeID = catalog.activeID,
           !catalog.profiles.contains(where: { $0.id == activeID }) {
            catalog.activeID = catalog.profiles.first?.id
        }
        return catalog
    }

    func saveCatalog(_ catalog: ProfileCatalog) throws {
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(catalog)
        try data.write(to: indexURL, options: .atomic)
    }

    func readYAML(for profile: ConfigProfile) -> String? {
        try? String(contentsOf: fileURL(for: profile), encoding: .utf8)
    }

    func migrateLegacyIfNeeded(legacyYAML: String?, legacyName: String) -> ProfileCatalog {
        var catalog = loadCatalog()
        if !catalog.profiles.isEmpty { return catalog }
        guard let legacyYAML,
              !legacyYAML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return catalog
        }
        let name = legacyName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let (_, updated) = try? addProfile(
            name: name.isEmpty ? "默认配置" : name,
            yaml: legacyYAML,
            sourceURL: nil,
            activate: true
        ) {
            catalog = updated
        }
        return catalog
    }

    func addProfile(
        name: String,
        yaml: String,
        sourceURL: String?,
        activate: Bool = true
    ) throws -> (ConfigProfile, ProfileCatalog) {
        try ensureDirectory()
        var catalog = loadCatalog()
        let id = UUID().uuidString.lowercased()
        let cleanName = uniqueName(desired: name, existing: catalog.profiles.map(\.name))
        let report = ConfigInspect.inspect(yaml)
        let profile = ConfigProfile(
            id: id,
            name: cleanName,
            sourceURL: normalizeSourceURL(sourceURL),
            updatedAt: Date(),
            byteCount: yaml.utf8.count,
            nodeCount: report.proxyCount ?? 0,
            groupCount: report.groupCount,
            fileName: "\(id).yaml"
        )
        try yaml.write(to: fileURL(for: profile), atomically: true, encoding: .utf8)
        catalog.profiles.insert(profile, at: 0)
        if activate || catalog.activeID == nil {
            catalog.activeID = profile.id
        }
        try saveCatalog(catalog)
        return (profile, catalog)
    }

    func updateProfile(
        id: String,
        name: String,
        yaml: String,
        sourceURL: String?
    ) throws -> (ConfigProfile, ProfileCatalog) {
        try ensureDirectory()
        var catalog = loadCatalog()
        guard let index = catalog.profiles.firstIndex(where: { $0.id == id }) else {
            throw NSError(
                domain: "MengYu", code: 20,
                userInfo: [NSLocalizedDescriptionKey: "找不到要保存的配置，可能已被删除"])
        }
        let otherNames = catalog.profiles.enumerated().compactMap { $0.offset == index ? nil : $0.element.name }
        let cleanName = uniqueName(desired: name, existing: otherNames)
        let report = ConfigInspect.inspect(yaml)
        var profile = catalog.profiles[index]
        profile.name = cleanName
        profile.sourceURL = normalizeSourceURL(sourceURL)
        profile.updatedAt = Date()
        profile.byteCount = yaml.utf8.count
        profile.nodeCount = report.proxyCount ?? 0
        profile.groupCount = report.groupCount
        try yaml.write(to: fileURL(for: profile), atomically: true, encoding: .utf8)
        catalog.profiles[index] = profile
        try saveCatalog(catalog)
        return (profile, catalog)
    }

    func selectProfile(id: String) throws -> (ConfigProfile, ProfileCatalog) {
        var catalog = loadCatalog()
        guard let profile = catalog.profiles.first(where: { $0.id == id }) else {
            throw NSError(
                domain: "MengYu", code: 21,
                userInfo: [NSLocalizedDescriptionKey: "找不到该配置"])
        }
        catalog.activeID = profile.id
        try saveCatalog(catalog)
        return (profile, catalog)
    }

    func deleteProfile(id: String) throws -> ProfileCatalog {
        var catalog = loadCatalog()
        if let index = catalog.profiles.firstIndex(where: { $0.id == id }) {
            let removed = catalog.profiles.remove(at: index)
            try? FileManager.default.removeItem(at: fileURL(for: removed))
        }
        if catalog.activeID == id {
            catalog.activeID = catalog.profiles.first?.id
        }
        try saveCatalog(catalog)
        return catalog
    }

    private func normalizeSourceURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func uniqueName(desired: String, existing: [String]) -> String {
        let base = desired.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = base.isEmpty ? "未命名配置" : base
        let taken = Set(existing)
        if !taken.contains(root) { return root }
        var suffix = 2
        while taken.contains("\(root) \(suffix)") {
            suffix += 1
        }
        return "\(root) \(suffix)"
    }
}

/// 配置管理与导入：多份配置持久化保存/切换/编辑/删除，以及订阅 URL / 文件 / 粘贴导入。
///
/// 0.1.2 起配置主存储在主 App 沙盒，App Group 只作镜像；
/// 连接时经 providerConfiguration 把全文传给隧道扩展。
/// App Group 权益缺失不再阻断导入与连接。
@MainActor
final class ConfigStore: ObservableObject {
    @Published var profiles: [ConfigProfile] = []
    @Published var activeProfileID: String?
    @Published var configName: String = SharedState.configName
    @Published var hasConfig: Bool = false
    @Published var busy = false
    @Published var updatingProfileID: String?
    @Published var message: String?
    @Published var messageIsError = false
    /// 导入/保存成功计数：导入页观察它自动关闭并刷新列表。
    @Published var importSuccessCount = 0
    /// 成功/失败反馈计数：界面观察它弹醒目提示，不靠 Form 底部小字。
    @Published var feedbackCount = 0
    /// 最近一次失败的脱敏诊断（复制给开发者排查用，不含订阅地址与节点凭据）。
    @Published var lastDiagnostic: String?

    private let repository = ProfileRepository()

    var activeProfile: ConfigProfile? {
        guard let activeProfileID else { return profiles.first }
        return profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first
    }

    nonisolated static let starterYAMLTemplate = """
    proxies:
      - name: 示例节点
        type: ss
        server: example.com
        port: 8388
        cipher: aes-128-gcm
        password: replace-with-your-password
        udp: true
    proxy-groups:
      - name: 代理
        type: select
        proxies:
          - 示例节点
          - DIRECT
    rules:
      - MATCH,代理
    """

    init() { refresh() }

    func refresh() {
        let catalog = repository.migrateLegacyIfNeeded(
            legacyYAML: Self.legacyRawYAML(),
            legacyName: SharedState.configName
        )
        apply(catalog: catalog, syncMirror: true)
    }

    private func apply(catalog: ProfileCatalog, syncMirror: Bool) {
        profiles = catalog.profiles
        activeProfileID = catalog.activeID ?? catalog.profiles.first?.id
        if let active = activeProfile,
           var yaml = repository.readYAML(for: active),
           !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 0.7.3：自动修复被转义写坏的节点名（字面量 \U0001F1FA 等），落盘后直接可连
            let (repaired, fixCount) = ProxyGroupEdit.repairEscapedUnicode(yaml)
            if fixCount > 0 {
                yaml = repaired
                if let (_, updated) = try? repository.updateProfile(
                    id: active.id, name: active.name, yaml: repaired,
                    sourceURL: active.sourceURL) {
                    profiles = updated.profiles
                }
                AppLog.log("[配置] 已自动修复 \(fixCount) 处被转义的节点名（如国旗 emoji），配置已落盘")
            }
            configName = active.name
            hasConfig = true
            if syncMirror {
                mirrorActiveYAML(yaml, name: active.name)
            }
        } else {
            configName = ""
            hasConfig = false
            if syncMirror {
                clearActiveMirror()
            }
        }
    }

    private func mirrorActiveYAML(_ yaml: String, name: String) {
        try? yaml.write(to: SharedState.sandboxConfigURL, atomically: true, encoding: .utf8)
        if let mirror = SharedState.configFileURL {
            try? yaml.write(to: mirror, atomically: true, encoding: .utf8)
        }
        SharedState.configName = name
    }

    private func clearActiveMirror() {
        try? FileManager.default.removeItem(at: SharedState.sandboxConfigURL)
        if let mirror = SharedState.configFileURL {
            try? FileManager.default.removeItem(at: mirror)
        }
        SharedState.configName = ""
    }

    /// 当前配置全文：优先从激活配置档案读取，回退沙盒/App Group 镜像。
    nonisolated static func currentYAML() -> String? {
        let repo = ProfileRepository()
        let catalog = repo.loadCatalog()
        if let activeID = catalog.activeID,
           let active = catalog.profiles.first(where: { $0.id == activeID }),
           let text = repo.readYAML(for: active),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ProxyGroupEdit.repairEscapedUnicode(text).0
        }
        if let legacy = legacyRawYAML() {
            return ProxyGroupEdit.repairEscapedUnicode(legacy).0
        }
        return nil
    }

    nonisolated private static func legacyRawYAML() -> String? {
        if let text = try? String(contentsOf: SharedState.sandboxConfigURL, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let url = SharedState.configFileURL,
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return nil
    }

    func yamlText(for profile: ConfigProfile) -> String {
        repository.readYAML(for: profile) ?? ""
    }

    // MARK: - 配置选择 / 新建 / 编辑 / 删除

    func selectProfile(_ profile: ConfigProfile) {
        do {
            let (selected, catalog) = try repository.selectProfile(id: profile.id)
            apply(catalog: catalog, syncMirror: true)
            AppLog.log("[配置] 切换配置「\(selected.name)」\(selected.byteCount) 字节，节点 \(selected.nodeCount)")
            message = "已切换到「\(selected.name)」（若已连接请重连生效）"
            messageIsError = false
            lastDiagnostic = nil
            feedbackCount += 1
        } catch {
            fail(error, source: "切换配置", content: nil)
        }
    }

    /// 新建并保存配置（支持 Clash YAML 或节点链接，校验失败不落盘）。
    @discardableResult
    func createProfile(name: String, rawText: String, sourceURL: String? = nil) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            fail("请先填写配置名称", source: "新建配置", content: nil)
            return false
        }
        let trimmedBody = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else {
            fail("配置内容不能为空", source: "新建配置", content: nil)
            return false
        }
        do {
            let normalized = try Self.normalize(trimmedBody)
            let (profile, catalog) = try repository.addProfile(
                name: trimmedName,
                yaml: normalized.yaml,
                sourceURL: sourceURL,
                activate: true
            )
            apply(catalog: catalog, syncMirror: true)
            AppLog.log("[配置] 新建保存「\(profile.name)」\(profile.byteCount) 字节，节点 \(profile.nodeCount)")
            var text = "已保存新配置「\(profile.name)」"
            if profile.nodeCount > 0 { text += "，\(profile.nodeCount) 个节点" }
            if let blocker = ConfigInspect.inspect(normalized.yaml).connectBlocker {
                text += "（提示：\(blocker)）"
            }
            message = text
            messageIsError = false
            lastDiagnostic = nil
            importSuccessCount += 1
            feedbackCount += 1
            return true
        } catch {
            fail(error, source: "新建配置", content: trimmedBody)
            return false
        }
    }

    /// 保存修改后的已有配置（拒绝空内容、HTML 或非 Clash JSON，避免误覆盖写坏）。
    @discardableResult
    func saveEditedProfile(id: String, name: String, yamlText: String, sourceURL: String?) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            fail("配置名称不能为空", source: "编辑配置", content: nil)
            return false
        }
        let trimmedBody = yamlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else {
            fail("配置内容不能为空", source: "编辑配置", content: nil)
            return false
        }
        guard trimmedBody.utf8.count <= Self.maxFileBytes else {
            fail(ImportError.fileTooLarge(trimmedBody.utf8.count), source: "编辑配置", content: nil)
            return false
        }
        let inspected = ConfigInspect.inspect(trimmedBody)
        let finalYAML: String
        switch inspected.format {
        case .clashYAML:
            finalYAML = yamlText
        case .linkList, .base64:
            do {
                finalYAML = try Self.normalize(trimmedBody).yaml
            } catch {
                fail(error, source: "编辑配置", content: trimmedBody)
                return false
            }
        case .singboxJSON, .jsonUnknown, .html, .unknown:
            fail(ImportError.unrecognized, source: "编辑配置", content: trimmedBody)
            return false
        }

        do {
            let (updated, catalog) = try repository.updateProfile(
                id: id,
                name: trimmedName,
                yaml: finalYAML,
                sourceURL: sourceURL
            )
            apply(catalog: catalog, syncMirror: true)
            AppLog.log(
                "[配置] 编辑保存「\(updated.name)」\(updated.byteCount) 字节，"
                + "节点 \(updated.nodeCount)，策略组 \(updated.groupCount)")
            var text = "已保存修改「\(updated.name)」"
            if updated.nodeCount > 0 { text += "（\(updated.nodeCount) 个节点）" }
            if let blocker = ConfigInspect.inspect(finalYAML).connectBlocker {
                text += "。注意：\(blocker)"
            } else if updated.id == activeProfileID {
                text += "，若已连接请重连生效"
            }
            message = text
            messageIsError = false
            lastDiagnostic = nil
            feedbackCount += 1
            return true
        } catch {
            fail(error, source: "编辑配置", content: nil)
            return false
        }
    }

    func deleteProfile(_ profile: ConfigProfile) {
        do {
            let catalog = try repository.deleteProfile(id: profile.id)
            apply(catalog: catalog, syncMirror: true)
            AppLog.log("[配置] 删除配置「\(profile.name)」剩余 \(catalog.profiles.count) 份")
            message = "已删除配置「\(profile.name)」"
            messageIsError = false
            lastDiagnostic = nil
            feedbackCount += 1
        } catch {
            fail(error, source: "删除配置", content: nil)
        }
    }

    /// 刷新单份来自订阅 URL 的配置（失败不覆盖原正文）。
    func refreshSubscription(profile: ConfigProfile) async {
        guard let rawURL = profile.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: rawURL),
              url.scheme == "http" || url.scheme == "https" else {
            fail("该配置没有有效的订阅 URL", source: "更新订阅", content: nil)
            return
        }
        updatingProfileID = profile.id
        busy = true
        defer {
            updatingProfileID = nil
            busy = false
        }
        AppLog.log("[配置] 开始刷新订阅「\(profile.name)」host=\(url.host ?? "?")")
        do {
            let normalized = try await Self.fetchAndNormalizeSubscription(url)
            let (updated, catalog) = try repository.updateProfile(
                id: profile.id,
                name: profile.name,
                yaml: normalized.yaml,
                sourceURL: rawURL
            )
            apply(catalog: catalog, syncMirror: true)
            AppLog.log("[配置] 订阅刷新成功「\(updated.name)」\(updated.byteCount) 字节，节点 \(updated.nodeCount)")
            var text = "已更新「\(updated.name)」"
            if updated.nodeCount > 0 { text += "，\(updated.nodeCount) 个节点" }
            if updated.id == activeProfileID { text += "，重连后生效" }
            message = text
            messageIsError = false
            lastDiagnostic = nil
            feedbackCount += 1
        } catch {
            fail(error, source: "更新订阅", content: nil)
        }
    }

    // MARK: - 订阅 URL

    func importSubscription(urlString: String, customName: String? = nil) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" else {
            fail("订阅地址不是合法的 http(s) URL", source: "订阅URL", content: trimmed)
            return
        }
        busy = true
        defer { busy = false }
        AppLog.log("[导入] 开始订阅下载 host=\(url.host ?? "?") AppGroup=\(SharedState.appGroupAvailable)")
        do {
            let normalized = try await Self.fetchAndNormalizeSubscription(url)
            let chosenName = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalName = (chosenName?.isEmpty == false) ? chosenName! : (url.host ?? "订阅")
            try saveImported(normalized: normalized, name: finalName, sourceURL: trimmed)
        } catch {
            fail(error, source: "订阅URL", content: nil)
        }
    }

    nonisolated private static func fetchAndNormalizeSubscription(_ url: URL) async throws -> Normalized {
        let text = try await downloadSubscription(url)
        AppLog.log("[导入] 下载完成 \(text.utf8.count) 字节，\(ConfigInspect.inspect(text).summary)，首行类型=\(classifyFirstLine(text))")
        do {
            return try normalize(text)
        } catch let error as ImportError where error.isUnrecognizedContent {
            // 内容识别不了：多半机场按 UA/flag 返回了别的格式，带 flag=clashmeta 重试一次
            guard let retryURL = urlAddingClashFlag(url) else { throw error }
            AppLog.log("[导入] 内容未识别，带 flag=clashmeta 重试")
            let retryText = try await downloadSubscription(retryURL)
            AppLog.log("[导入] 重试下载完成 \(retryText.utf8.count) 字节，\(ConfigInspect.inspect(retryText).summary)，首行类型=\(classifyFirstLine(retryText))")
            return try normalize(retryText)
        }
    }

    /// 下载订阅原文。UA 用主流 Clash 客户端口径，避免机场返回 HTML 或通用格式。
    nonisolated static func downloadSubscription(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("clash-verge/v2.0.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse {
            AppLog.log("[导入] HTTP \(http.statusCode)，\(data.count) 字节")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let preview = Self.sanitizedPreview(data)
            throw ImportError.httpStatus(http.statusCode, preview)
        }
        guard data.count <= maxFileBytes else { throw ImportError.fileTooLarge(data.count) }
        guard let text = decodeText(data) else { throw ImportError.unreadableEncoding }
        return text
    }

    /// 响应预览脱敏：截 100 字，长串（疑似 token）打码。
    nonisolated static func sanitizedPreview(_ data: Data) -> String {
        let raw = String(data: data.prefix(512), encoding: .utf8) ?? ""
        let oneLine = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
        let redacted = oneLine.replacingOccurrences(
            of: "[A-Za-z0-9_\\-]{24,}", with: "***", options: .regularExpression)
        return String(redacted.prefix(100))
    }

    nonisolated static func urlAddingClashFlag(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var items = components.queryItems ?? []
        if items.contains(where: { $0.name == "flag" }) { return nil }
        items.append(URLQueryItem(name: "flag", value: "clashmeta"))
        components.queryItems = items
        return components.url
    }

    // MARK: - 粘贴 / 文件

    func importPasted(_ text: String, customName: String? = nil) {
        AppLog.log("[导入] 开始粘贴导入 \(text.utf8.count) 字节，首行类型=\(Self.classifyFirstLine(text))")
        let trimmed = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (trimmed?.isEmpty == false) ? trimmed! : "粘贴导入"
        importText(text, name: finalName, source: "粘贴")
    }

    /// 文件导入（fileImporter / 其他 App 分享打开）：与粘贴走同一条解析链，
    /// 解析失败不覆盖现有配置（save 只在 normalize 成功后执行）。
    func importFile(at url: URL) {
        AppLog.log("[导入] 开始文件导入 ext=\(url.pathExtension) AppGroup=\(SharedState.appGroupAvailable)")
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > Self.maxFileBytes {
                throw ImportError.fileTooLarge(size)
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxFileBytes else {
                throw ImportError.fileTooLarge(data.count)
            }
            guard let text = Self.decodeText(data) else {
                throw ImportError.unreadableEncoding
            }
            AppLog.log("[导入] 文件读取 \(data.count) 字节，首行类型=\(Self.classifyFirstLine(text))")
            let name = url.deletingPathExtension().lastPathComponent
            importText(text, name: name.isEmpty ? "文件导入" : name, source: "文件")
        } catch {
            fail(error, source: "文件", content: nil)
        }
    }

    private func importText(_ text: String, name: String, source: String) {
        do {
            try saveImported(normalized: try Self.normalize(text), name: name, sourceURL: nil)
        } catch {
            fail(error, source: source, content: text)
        }
    }

    // MARK: - 落盘

    private func saveImported(normalized: Normalized, name: String, sourceURL: String?) throws {
        let (profile, catalog) = try repository.addProfile(
            name: name,
            yaml: normalized.yaml,
            sourceURL: sourceURL,
            activate: true
        )
        apply(catalog: catalog, syncMirror: true)
        AppLog.log(
            "[导入] 保存成功「\(profile.name)」\(profile.byteCount) 字节"
            + "，节点 \(normalized.nodeCount)，跳过 \(normalized.skipped.count)"
            + "，共 \(catalog.profiles.count) 份配置"
            + "，路径=沙盒\(SharedState.appGroupAvailable ? "+AppGroup镜像" : "（AppGroup不可用）")")
        var text = "已导入并保存配置「\(profile.name)」"
        if normalized.nodeCount > 0 { text += "，\(normalized.nodeCount) 个节点" }
        if !normalized.skipped.isEmpty {
            let schemes = Array(Set(normalized.skipped)).sorted().joined(separator: "/")
            text += "，跳过 \(normalized.skipped.count) 条不支持（\(schemes)）"
        }
        if !SharedState.appGroupAvailable {
            text += "。注意：App Group 不可用，小组件状态可能不更新，连接不受影响"
        }
        message = text
        messageIsError = false
        lastDiagnostic = nil
        importSuccessCount += 1
        feedbackCount += 1
    }

    private func fail(_ error: Error, source: String, content: String?) {
        // 用户看到中文可读文案；原始错误只进日志与脱敏诊断，不甩英文原文。
        let nsError = error as NSError
        AppLog.log("[导入] 原始错误（\(source)）\(nsError.domain) \(nsError.code)：\(error.localizedDescription)")
        fail(Self.friendlyErrorText(error), source: source, content: content,
             errorType: "\(String(describing: type(of: error))) \(nsError.domain) \(nsError.code)")
    }

    /// 系统/网络错误中文化：ATS、超时、DNS、TLS 等常见 URLError 映射成可读中文，
    /// 未知错误只报错误码（详情在日志），不把英文原文甩给用户。
    nonisolated static func friendlyErrorText(_ error: Error) -> String {
        if let importError = error as? ImportError {
            return importError.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorAppTransportSecurityRequiresSecureConnection: // -1022
                return "订阅是 http 明文地址，被系统安全策略（ATS）拦了；0.1.3 起已放行明文订阅，若仍出现请确认装的是最新版"
            case NSURLErrorTimedOut:
                return "下载超时，检查网络或订阅服务器是否可达后重试"
            case NSURLErrorCannotFindHost:
                return "找不到订阅服务器（域名解析失败），检查地址是否写对"
            case NSURLErrorCannotConnectToHost:
                return "连不上订阅服务器，检查地址、端口与网络"
            case NSURLErrorNetworkConnectionLost:
                return "下载中途连接断了，换个网络重试"
            case NSURLErrorNotConnectedToInternet:
                return "当前没有网络连接"
            case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
                return "订阅地址格式不对，检查是否完整复制"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid:
                return "订阅服务器的 HTTPS 证书有问题（过期/自签/域名不符），联系机场或换 https 地址"
            case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication:
                return "订阅服务器要求登录验证，这个地址不能直接下载"
            case NSURLErrorBadServerResponse:
                return "订阅服务器返回了异常响应，稍后重试或联系机场"
            case NSURLErrorRedirectToNonExistentLocation, NSURLErrorHTTPTooManyRedirects:
                return "订阅地址重定向异常，检查地址是否已失效"
            case NSURLErrorDataLengthExceedsMaximum:
                return "订阅内容太大，超过上限"
            default:
                return "网络下载失败（错误码 \(nsError.code)），详情见日志"
            }
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoSuchFileError:
                return "文件不存在或已被移动，重新选择"
            case NSFileReadNoPermissionError:
                return "没有权限读取这个文件，重新选择或换个位置"
            case NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return "配置写不进 App 沙盒，重启 App 后重试"
            case NSFileWriteOutOfSpaceError:
                return "手机存储空间不足，清理后重试"
            default:
                break
            }
        }
        return "操作失败（\(nsError.domain) \(nsError.code)），详情见日志"
    }

    private func fail(_ text: String, source: String, content: String?, errorType: String = "校验") {
        message = "导入失败：\(text)"
        messageIsError = true
        lastDiagnostic = Self.diagnostic(
            source: source, errorType: errorType, errorText: text, content: content)
        AppLog.log("[导入] 失败（\(source)）：\(text)")
        feedbackCount += 1
    }

    /// 脱敏诊断：只含来源、错误、内容长度、首行类型判定、App Group 状态。
    /// 不含订阅地址、节点链接与任何凭据。
    nonisolated static func diagnostic(
        source: String, errorType: String, errorText: String, content: String?
    ) -> String {
        var lines = [
            "梦屿导入诊断",
            "来源: \(source)",
            "错误类型: \(errorType)",
            "错误: \(errorText)",
            "\(SharedState.appGroupDiagnostic)",
        ]
        if let content {
            lines.append("内容长度: \(content.utf8.count) 字节")
            lines.append("首行类型: \(classifyFirstLine(content))")
            lines.append("行数: \(content.split(whereSeparator: \.isNewline).count)")
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func classifyFirstLine(_ content: String) -> String {
        let first = content.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if first.isEmpty { return "空" }
        let lower = first.lowercased()
        if lower.hasPrefix("<!doctype") || lower.hasPrefix("<html") { return "HTML页面" }
        if lower.hasPrefix("{") || lower.hasPrefix("[") { return "JSON" }
        if let schemeEnd = first.range(of: "://") {
            return "节点链接(\(first[..<schemeEnd.lowerBound].lowercased()))"
        }
        if first.contains(":") && !first.contains(" ") { return "YAML或键值行" }
        if first.count > 40, decodeBase64(first) != nil { return "base64文本" }
        return "纯文本"
    }

    nonisolated static let maxFileBytes = 10 * 1024 * 1024

    /// UTF-8 优先，失败依次试 UTF-16、GB18030（国内机场导出常见）。
    nonisolated static func decodeText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gb18030)
    }

    /// 容错 base64：去空白、URL-safe 转标准、补 padding。
    nonisolated static func decodeBase64(_ raw: String) -> Data? {
        var cleaned = raw.filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = cleaned.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { cleaned += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: cleaned)
    }

    enum ImportError: LocalizedError {
        case unrecognized
        case noUsableLinks(skipped: [String])
        case unsupportedLink(String)
        case httpStatus(Int, String)
        case fileTooLarge(Int)
        case unreadableEncoding

        var isUnrecognizedContent: Bool {
            switch self {
            case .unrecognized, .noUsableLinks: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .unrecognized:
                return "内容既不是 Clash YAML 也不是可识别的节点链接（Surge/Loon 配置请先转 Clash YAML）"
            case .noUsableLinks(let skipped):
                let schemes = Array(Set(skipped)).sorted().joined(separator: "/")
                return "没有可用的节点链接，\(skipped.count) 条都不支持（\(schemes)）"
            case .unsupportedLink(let scheme):
                return "暂不支持 \(scheme):// 链接"
            case .httpStatus(let code, let preview):
                return preview.isEmpty
                    ? "订阅下载失败：HTTP \(code)"
                    : "订阅下载失败：HTTP \(code)，响应：\(preview)"
            case .fileTooLarge(let size):
                return "内容太大（\(size / 1024 / 1024)MB），上限 10MB，确认选的是配置文件"
            case .unreadableEncoding:
                return "内容编码读不了，请转成 UTF-8 文本再导入"
            }
        }
    }

    struct Normalized {
        var yaml: String
        var nodeCount: Int
        var skipped: [String]
    }

    /// 把订阅原文规范化为 Clash YAML：
    /// - 含 proxies / proxy-groups / proxy-providers 顶层键的 YAML 原样保留
    /// - base64（多行/URL-safe/带空白）节点列表先解码
    /// - 节点链接逐条转换，不支持的跳过计数，不整单失败
    nonisolated static func normalize(_ raw: String) throws -> Normalized {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ImportError.unrecognized }
        // JSON 先判定：sing-box/未知 JSON 不能被 "proxies": 键误认成 YAML 放行，
        // 否则导入成功、连接时内核静默死（0.1.3 真机问题）
        let inspected = ConfigInspect.inspect(text)
        if inspected.format == .singboxJSON || inspected.format == .jsonUnknown {
            throw ImportError.unrecognized
        }
        if isClashYAML(text) {
            // YAML 也数节点：proxies 条目数（0 时连接前预检会拦截并明示）
            return Normalized(
                yaml: text,
                nodeCount: ConfigInspect.inspect(text).proxyCount ?? 0,
                skipped: [])
        }

        var lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // 整段 base64（单行或多行折行）：没有链接痕迹时尝试解码
        if !lines.contains(where: { $0.contains("://") }),
           let decoded = decodeBase64(text),
           let decodedText = String(data: decoded, encoding: .utf8),
           decodedText.contains("://") || isClashYAML(decodedText) {
            if isClashYAML(decodedText) {
                return Normalized(
                    yaml: decodedText,
                    nodeCount: ConfigInspect.inspect(decodedText).proxyCount ?? 0,
                    skipped: [])
            }
            lines = decodedText.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }

        // 逐行收集链接；单行 base64 包裹的链接也解开
        var links: [String] = []
        for line in lines {
            if line.contains("://") {
                links.append(line)
            } else if let decoded = decodeBase64(line),
                      let decodedText = String(data: decoded, encoding: .utf8),
                      decodedText.contains("://") {
                links.append(contentsOf: decodedText.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.contains("://") })
            }
        }
        guard !links.isEmpty else { throw ImportError.unrecognized }

        var proxies: [String] = []
        var names: [String] = []
        var usedNames: Set<String> = []
        var skipped: [String] = []
        for (index, link) in links.enumerated() {
            do {
                let (rawName, yaml) = try NodeLinkConverter.convert(
                    link, fallbackName: "节点\(index + 1)")
                // 重名节点 mihomo 会拒，自动加后缀
                var name = rawName
                var suffix = 2
                while usedNames.contains(name) {
                    name = "\(rawName) \(suffix)"
                    suffix += 1
                }
                usedNames.insert(name)
                names.append(name)
                proxies.append(yaml.replacingOccurrences(
                    of: "  - name: \(yamlQuote(rawName))",
                    with: "  - name: \(yamlQuote(name))", options: [], range: yaml.startIndex..<yaml.endIndex))
            } catch let error as ImportError {
                if case .unsupportedLink(let scheme) = error {
                    skipped.append(scheme)
                } else {
                    skipped.append(linkScheme(link))
                }
            } catch {
                skipped.append(linkScheme(link))
            }
        }
        guard !proxies.isEmpty else { throw ImportError.noUsableLinks(skipped: skipped) }

        let nameList = names.map { "      - \(yamlQuote($0))" }.joined(separator: "\n")
        let yaml = """
        proxies:
        \(proxies.joined(separator: "\n"))
        proxy-groups:
          - name: 代理
            type: select
            proxies:
        \(nameList)
              - DIRECT
        rules:
          - MATCH,代理
        """
        return Normalized(yaml: yaml, nodeCount: proxies.count, skipped: skipped)
    }

    nonisolated static func isClashYAML(_ text: String) -> Bool {
        // 顶层键判定：容忍缩进、引号与冒号前空格
        let pattern = #"(?m)^[ \t]*["']?(proxies|proxy-groups|proxy-providers)["']?[ \t]*:"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    nonisolated static func linkScheme(_ link: String) -> String {
        guard let end = link.range(of: "://") else { return "unknown" }
        return String(link[..<end.lowerBound]).lowercased()
    }

    nonisolated static func yamlQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

/// 节点链接 → mihomo proxies 条目。字段按 mihomo 文档口径，拿不准的宁缺勿错；
/// 复杂传输参数请用 Clash YAML 导入。
enum NodeLinkConverter {
    static func convert(_ link: String, fallbackName: String) throws -> (String, String) {
        let scheme = ConfigStore.linkScheme(link)
        switch scheme {
        case "ss": return try convertShadowsocks(link, fallbackName: fallbackName)
        case "trojan": return try convertTrojan(link, fallbackName: fallbackName)
        case "vless": return try convertVLESS(link, fallbackName: fallbackName)
        case "vmess": return try convertVMess(link, fallbackName: fallbackName)
        case "hysteria2", "hy2": return try convertHysteria2(link, fallbackName: fallbackName)
        case "hysteria", "hy": return try convertHysteria(link, fallbackName: fallbackName)
        case "tuic": return try convertTUIC(link, fallbackName: fallbackName)
        case "anytls": return try convertAnyTLS(link, fallbackName: fallbackName)
        case "tsubasa": return try convertTsubasa(link, fallbackName: fallbackName)
        case "socks5", "socks": return try convertSocks(link, fallbackName: fallbackName)
        case "http", "https": return try convertHTTPProxy(link, fallbackName: fallbackName)
        default: throw ConfigStore.ImportError.unsupportedLink(scheme)
        }
    }

    private static func fragmentName(_ url: URL, fallback: String) -> String {
        let raw = url.fragment?.removingPercentEncoding ?? ""
        return raw.isEmpty ? fallback : raw
    }

    private static func entry(_ fields: [(String, String)]) -> String {
        fields.map { "    \($0.0): \($0.1)" }.joined(separator: "\n")
    }

    private static func proxyYAML(name: String, fields: [(String, String)]) -> String {
        "  - name: \(ConfigStore.yamlQuote(name))\n" + entry(fields)
    }

    private static func queryItems(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            result[item.name] = item.value ?? ""
        }
        return result
    }

    private static func truthy(_ value: String?) -> Bool {
        ["1", "true", "yes"].contains((value ?? "").lowercased())
    }

    /// alpn 查询参数（逗号分隔）→ YAML 列表片段
    private static func alpnField(_ raw: String?) -> (String, String)? {
        guard let raw, !raw.isEmpty else { return nil }
        let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !items.isEmpty else { return nil }
        return ("alpn", "\n" + items.map { "      - \($0)" }.joined(separator: "\n"))
    }

    /// ws / grpc 传输参数（vless / trojan / vmess 共用）
    private static func transportFields(
        network: String?, query: [String: String]
    ) -> [(String, String)] {
        guard let network, network != "tcp", !network.isEmpty else { return [] }
        var fields: [(String, String)] = [("network", network)]
        if network == "ws" {
            var opts = "      path: \(ConfigStore.yamlQuote(query["path"] ?? "/"))"
            if let host = query["host"], !host.isEmpty {
                opts += "\n      headers:\n        Host: \(ConfigStore.yamlQuote(host))"
            }
            fields.append(("ws-opts", "\n" + opts))
        } else if network == "grpc" {
            let service = query["serviceName"] ?? query["service-name"] ?? ""
            if !service.isEmpty {
                fields.append(("grpc-opts", "\n      grpc-service-name: \(ConfigStore.yamlQuote(service))"))
            }
        }
        return fields
    }

    private static func convertShadowsocks(_ link: String, fallbackName: String) throws -> (String, String) {
        // ss://base64(method:password)@host:port#name 或 ss://method:password@host:port#name
        // 也兼容 ss://base64(method:password@host:port)#name（旧式整段编码，可能不含 = 或 /）
        var effective = link
        let initialURL = URL(string: link)
        if initialURL?.host == nil || initialURL?.port == nil || initialURL?.user == nil {
            let rawBody = String(link.dropFirst("ss://".count))
            let body = rawBody.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if let firstPart = body.first, !firstPart.isEmpty, !firstPart.contains("@"),
               let decoded = ConfigStore.decodeBase64(firstPart),
               let text = String(data: decoded, encoding: .utf8), text.contains("@") {
                effective = "ss://" + text + (body.count > 1 && !body[1].isEmpty ? "#" + body[1] : "")
            }
        }
        guard let url = URL(string: effective), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        var userinfo = url.user ?? ""
        if let password = url.password { userinfo += ":" + password }
        userinfo = userinfo.removingPercentEncoding ?? userinfo
        if !userinfo.contains(":"),
           let decoded = ConfigStore.decodeBase64(userinfo),
           let text = String(data: decoded, encoding: .utf8) {
            userinfo = text
        }
        let parts = userinfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty else { throw ConfigStore.ImportError.unrecognized }
        let name = fragmentName(url, fallback: fallbackName)
        return (name, proxyYAML(name: name, fields: [
            ("type", "ss"), ("server", host), ("port", "\(port)"),
            ("cipher", parts[0]), ("password", ConfigStore.yamlQuote(parts[1])),
            ("udp", "true"),
        ]))
    }

    private static func convertTrojan(_ link: String, fallbackName: String) throws -> (String, String) {
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let password = url.user?.removingPercentEncoding else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "trojan"), ("server", host), ("port", "\(port)"),
            ("password", ConfigStore.yamlQuote(password)), ("udp", "true"),
        ]
        if let sni = query["sni"] ?? query["peer"], !sni.isEmpty { fields.append(("sni", sni)) }
        if truthy(query["allowInsecure"]) || truthy(query["insecure"]) {
            fields.append(("skip-cert-verify", "true"))
        }
        if let fp = query["fp"], !fp.isEmpty { fields.append(("client-fingerprint", fp)) }
        if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
        fields += transportFields(network: query["type"], query: query)
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertVLESS(_ link: String, fallbackName: String) throws -> (String, String) {
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let uuid = url.user else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "vless"), ("server", host), ("port", "\(port)"),
            ("uuid", uuid), ("udp", "true"),
        ]
        if let flow = query["flow"], !flow.isEmpty { fields.append(("flow", flow)) }
        let security = query["security"] ?? ""
        if security == "tls" || security == "reality" {
            fields.append(("tls", "true"))
            if let sni = query["sni"], !sni.isEmpty { fields.append(("servername", sni)) }
            if let fp = query["fp"], !fp.isEmpty { fields.append(("client-fingerprint", fp)) }
            if truthy(query["allowInsecure"]) || truthy(query["insecure"]) {
                fields.append(("skip-cert-verify", "true"))
            }
            if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
            if security == "reality", let pbk = query["pbk"], !pbk.isEmpty {
                var reality = "      public-key: \(pbk)"
                if let sid = query["sid"], !sid.isEmpty { reality += "\n      short-id: \(ConfigStore.yamlQuote(sid))" }
                fields.append(("reality-opts", "\n" + reality))
            }
        }
        fields += transportFields(network: query["type"], query: query)
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertVMess(_ link: String, fallbackName: String) throws -> (String, String) {
        let parts = String(link.dropFirst("vmess://".count))
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty else {
            throw ConfigStore.ImportError.unrecognized
        }
        let payload = String(first)
        guard let data = ConfigStore.decodeBase64(payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let host = json["add"] as? String, !host.isEmpty,
              let uuid = json["id"] as? String, !uuid.isEmpty else {
            throw ConfigStore.ImportError.unrecognized
        }
        let port = (json["port"] as? NSNumber)?.intValue ?? Int(json["port"] as? String ?? "") ?? 443
        let name = (json["ps"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        var fields: [(String, String)] = [
            ("type", "vmess"), ("server", host), ("port", "\(port)"),
            ("uuid", uuid),
            ("alterId", "\((json["aid"] as? NSNumber)?.intValue ?? Int(json["aid"] as? String ?? "") ?? 0)"),
            ("cipher", (json["scy"] as? String) ?? "auto"),
            ("udp", "true"),
        ]
        if (json["tls"] as? String) == "tls" {
            fields.append(("tls", "true"))
            if let sni = json["sni"] as? String, !sni.isEmpty {
                fields.append(("servername", sni))
            }
        }
        var query: [String: String] = [:]
        if let path = json["path"] as? String { query["path"] = path }
        if let hostHeader = json["host"] as? String { query["host"] = hostHeader }
        fields += transportFields(network: json["net"] as? String, query: query)
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertHysteria2(_ link: String, fallbackName: String) throws -> (String, String) {
        // hysteria2://password@host:port?sni=&insecure=1&obfs=salamander&obfs-password=#name
        guard let url = URL(string: link), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        var password = url.user?.removingPercentEncoding ?? ""
        if let pass = url.password?.removingPercentEncoding, !pass.isEmpty {
            password = password.isEmpty ? pass : password + ":" + pass
        }
        guard !password.isEmpty else { throw ConfigStore.ImportError.unrecognized }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "hysteria2"), ("server", host), ("port", "\(port)"),
            ("password", ConfigStore.yamlQuote(password)),
        ]
        if let sni = query["sni"], !sni.isEmpty { fields.append(("sni", sni)) }
        if truthy(query["insecure"]) || truthy(query["allowInsecure"]) {
            fields.append(("skip-cert-verify", "true"))
        }
        if let obfs = query["obfs"], !obfs.isEmpty {
            fields.append(("obfs", obfs))
            if let obfsPassword = query["obfs-password"], !obfsPassword.isEmpty {
                fields.append(("obfs-password", ConfigStore.yamlQuote(obfsPassword)))
            }
        }
        if let up = query["upmbps"] ?? query["up"], Int(up) != nil { fields.append(("up", up)) }
        if let down = query["downmbps"] ?? query["down"], Int(down) != nil {
            fields.append(("down", down))
        }
        if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertHysteria(_ link: String, fallbackName: String) throws -> (String, String) {
        // hysteria://host:port?auth=&peer=&insecure=1&upmbps=&downmbps=&alpn=#name
        guard let url = URL(string: link), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "hysteria"), ("server", host), ("port", "\(port)"),
        ]
        if let auth = query["auth"] ?? query["auth_str"], !auth.isEmpty {
            fields.append(("auth-str", ConfigStore.yamlQuote(auth)))
        }
        if let sni = query["peer"] ?? query["sni"], !sni.isEmpty { fields.append(("sni", sni)) }
        if truthy(query["insecure"]) { fields.append(("skip-cert-verify", "true")) }
        if let up = query["upmbps"], Int(up) != nil { fields.append(("up", up)) }
        if let down = query["downmbps"], Int(down) != nil { fields.append(("down", down)) }
        if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertTUIC(_ link: String, fallbackName: String) throws -> (String, String) {
        // tuic://uuid:password@host:port?sni=&alpn=h3&congestion_control=bbr&allow_insecure=1#name
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let uuid = url.user, !uuid.isEmpty else {
            throw ConfigStore.ImportError.unrecognized
        }
        let password = url.password?.removingPercentEncoding ?? ""
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "tuic"), ("server", host), ("port", "\(port)"),
            ("uuid", uuid), ("password", ConfigStore.yamlQuote(password)),
        ]
        if let sni = query["sni"], !sni.isEmpty { fields.append(("sni", sni)) }
        if truthy(query["allow_insecure"]) || truthy(query["insecure"]) {
            fields.append(("skip-cert-verify", "true"))
        }
        if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
        if let cc = query["congestion_control"] ?? query["congestion-controller"], !cc.isEmpty {
            fields.append(("congestion-controller", cc))
        }
        if let mode = query["udp_relay_mode"] ?? query["udp-relay-mode"], !mode.isEmpty {
            fields.append(("udp-relay-mode", mode))
        }
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertAnyTLS(_ link: String, fallbackName: String) throws -> (String, String) {
        // anytls://password@host:port?sni=&insecure=1&fp=chrome#name
        guard let url = URL(string: link), let host = url.host, let port = url.port,
              let password = url.user?.removingPercentEncoding, !password.isEmpty else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "anytls"), ("server", host), ("port", "\(port)"),
            ("password", ConfigStore.yamlQuote(password)), ("udp", "true"),
        ]
        if let sni = query["sni"], !sni.isEmpty { fields.append(("sni", sni)) }
        if truthy(query["insecure"]) || truthy(query["allowInsecure"]) {
            fields.append(("skip-cert-verify", "true"))
        }
        if let fp = query["fp"], !fp.isEmpty { fields.append(("client-fingerprint", fp)) }
        if let alpn = alpnField(query["alpn"]) { fields.append(alpn) }
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertTsubasa(_ link: String, fallbackName: String) throws -> (String, String) {
        do {
            let node = try TsubasaURI.parse(link, fallbackName: fallbackName)
            return (node.name, node.toClashYAML())
        } catch {
            throw ConfigStore.ImportError.unrecognized
        }
    }

    private static func convertSocks(_ link: String, fallbackName: String) throws -> (String, String) {
        // socks5://[user:pass@]host:port#name，userinfo 也可能是 base64(user:pass)
        guard let url = URL(string: link), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "socks5"), ("server", host), ("port", "\(port)"), ("udp", "true"),
        ]
        var username = url.user?.removingPercentEncoding ?? ""
        var password = url.password?.removingPercentEncoding ?? ""
        if password.isEmpty, !username.isEmpty,
           let decoded = ConfigStore.decodeBase64(username),
           let text = String(data: decoded, encoding: .utf8), text.contains(":") {
            let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 {
                username = parts[0]
                password = parts[1]
            }
        }
        if !username.isEmpty { fields.append(("username", ConfigStore.yamlQuote(username))) }
        if !password.isEmpty { fields.append(("password", ConfigStore.yamlQuote(password))) }
        return (name, proxyYAML(name: name, fields: fields))
    }

    private static func convertHTTPProxy(_ link: String, fallbackName: String) throws -> (String, String) {
        // http(s)://[user:pass@]host:port#name —— 注意订阅 URL 不会走到这里，
        // 只有粘贴/文件里的多行链接列表才逐条转换。
        guard let url = URL(string: link), let host = url.host, let port = url.port else {
            throw ConfigStore.ImportError.unrecognized
        }
        let query = queryItems(url)
        let name = fragmentName(url, fallback: fallbackName)
        var fields: [(String, String)] = [
            ("type", "http"), ("server", host), ("port", "\(port)"),
        ]
        if let username = url.user?.removingPercentEncoding, !username.isEmpty {
            fields.append(("username", ConfigStore.yamlQuote(username)))
        }
        if let password = url.password?.removingPercentEncoding, !password.isEmpty {
            fields.append(("password", ConfigStore.yamlQuote(password)))
        }
        if ConfigStore.linkScheme(link) == "https" {
            fields.append(("tls", "true"))
            if let sni = query["sni"], !sni.isEmpty { fields.append(("sni", sni)) }
            if truthy(query["insecure"]) || truthy(query["allowInsecure"]) {
                fields.append(("skip-cert-verify", "true"))
            }
        }
        return (name, proxyYAML(name: name, fields: fields))
    }
}
