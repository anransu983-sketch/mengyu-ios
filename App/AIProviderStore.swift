import Foundation

/// OpenAI 兼容服务商档案元数据（不含 API Key；API Key 仅存于 Keychain）。
struct AIProviderProfile: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var cachedModels: [String]
    var updatedAt: Date
}

/// 管理 App 内 AI 助手的多份 OpenAI 兼容接口档案：
/// - 档案元数据（名称、Base URL、模型名、缓存模型列表）存 UserDefaults
/// - API Key 严格只存 Keychain（本机区，不进日志、不进备份），UI 仅展示打码值。
@MainActor
final class AIProviderStore: ObservableObject {
    private static let profilesKey = "mengyu.ai.profiles.v1"
    private static let activeIDKey = "mengyu.ai.activeProfileID.v1"

    @Published private(set) var profiles: [AIProviderProfile] = []
    @Published var activeProfileID: String? {
        didSet {
            UserDefaults.standard.set(activeProfileID, forKey: Self.activeIDKey)
        }
    }

    init() {
        load()
    }

    var activeProfile: AIProviderProfile? {
        if let activeProfileID, let match = profiles.first(where: { $0.id == activeProfileID }) {
            return match
        }
        return profiles.first
    }

    private static func keyAccount(for id: String) -> String {
        "ai.provider.apikey.\(id)"
    }

    func apiKey(for profileID: String) -> String {
        KeychainStore.read(account: Self.keyAccount(for: profileID)) ?? ""
    }

    func hasAPIKey(for profileID: String) -> Bool {
        !apiKey(for: profileID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func maskedAPIKey(for profileID: String) -> String {
        let key = apiKey(for: profileID)
        guard !key.isEmpty else { return "未设置" }
        return SensitiveMasker.maskSecretForDisplay(key)
    }

    func saveProfile(
        id: String?,
        name: String,
        baseURL: String,
        model: String,
        newAPIKey: String?,
        clearAPIKey: Bool = false,
        cachedModels: [String] = [],
        activate: Bool = true
    ) -> AIProviderProfile {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "未命名接口" : cleanName
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetID = id ?? UUID().uuidString

        if clearAPIKey {
            KeychainStore.delete(account: Self.keyAccount(for: targetID))
        } else if let newAPIKey {
            let trimmedKey = newAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                KeychainStore.save(trimmedKey, account: Self.keyAccount(for: targetID))
            }
        }

        let item = AIProviderProfile(
            id: targetID,
            name: finalName,
            baseURL: cleanURL,
            model: cleanModel,
            cachedModels: cachedModels,
            updatedAt: Date()
        )
        if let idx = profiles.firstIndex(where: { $0.id == targetID }) {
            profiles[idx] = item
        } else {
            profiles.append(item)
        }
        if activate || activeProfileID == nil {
            activeProfileID = targetID
        }
        persist()
        return item
    }

    func selectProfile(id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
    }

    func deleteProfile(id: String) {
        KeychainStore.delete(account: Self.keyAccount(for: id))
        profiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = profiles.first?.id
        }
        persist()
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.profilesKey),
           let decoded = try? JSONDecoder().decode([AIProviderProfile].self, from: data) {
            profiles = decoded
        } else {
            profiles = []
        }
        let savedActive = UserDefaults.standard.string(forKey: Self.activeIDKey)
        if let savedActive, profiles.contains(where: { $0.id == savedActive }) {
            activeProfileID = savedActive
        } else {
            activeProfileID = profiles.first?.id
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: Self.profilesKey)
        }
    }
}
