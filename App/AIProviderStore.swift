import Foundation

/// 按档案分开记录的本地用量与阈值告警配置（不含 API Key；API Key 仅存于 Keychain）。
struct AIProfileUsageStats: Codable, Equatable, Sendable {
    var dayKey: String = ""
    var todayTokens: Int = 0
    var todayRequests: Int = 0
    var monthKey: String = ""
    var monthTokens: Int = 0
    var monthRequests: Int = 0

    mutating func normalizeDateBuckets(now: Date = Date()) {
        let currentDay = Self.dayString(now)
        let currentMonth = Self.monthString(now)
        if dayKey != currentDay {
            dayKey = currentDay
            todayTokens = 0
            todayRequests = 0
        }
        if monthKey != currentMonth {
            monthKey = currentMonth
            monthTokens = 0
            monthRequests = 0
        }
    }

    mutating func record(usage: OpenAITokenUsage?, now: Date = Date()) {
        normalizeDateBuckets(now: now)
        let tokens = max(0, usage?.totalTokens ?? 0)
        todayTokens += tokens
        todayRequests += 1
        monthTokens += tokens
        monthRequests += 1
    }

    mutating func reset(now: Date = Date()) {
        dayKey = Self.dayString(now)
        monthKey = Self.monthString(now)
        todayTokens = 0
        todayRequests = 0
        monthTokens = 0
        monthRequests = 0
    }

    private static func dayString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private static func monthString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM"
        return fmt.string(from: date)
    }
}

struct AIQuotaThresholdSettings: Codable, Equatable, Sendable {
    var lowBalanceAlertEnabled: Bool = true
    var lowBalanceThreshold: Double = 5.0
    var monthlyTokenAlertEnabled: Bool = false
    var monthlyTokenThreshold: Int = 1_000_000
}

/// OpenAI 兼容服务商档案元数据（不含 API Key；API Key 仅存于 Keychain）。
struct AIProviderProfile: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var baseURL: String
    var model: String
    var temperature: Double
    var cachedModels: [String]
    var modelsFetchedAt: Date?
    var usage: AIProfileUsageStats
    var lastQuota: OpenAIQuotaInfo?
    var thresholds: AIQuotaThresholdSettings
    var updatedAt: Date

    init(
        id: String,
        name: String,
        baseURL: String,
        model: String,
        temperature: Double = 0.3,
        cachedModels: [String] = [],
        modelsFetchedAt: Date? = nil,
        usage: AIProfileUsageStats = AIProfileUsageStats(),
        lastQuota: OpenAIQuotaInfo? = nil,
        thresholds: AIQuotaThresholdSettings = AIQuotaThresholdSettings(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.temperature = temperature
        self.cachedModels = cachedModels
        self.modelsFetchedAt = modelsFetchedAt
        self.usage = usage
        self.lastQuota = lastQuota
        self.thresholds = thresholds
        self.updatedAt = updatedAt
    }

    // 兼容 0.3.0 旧档案 JSON 字段缺省解码
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        model = try c.decode(String.self, forKey: .model)
        temperature = (try? c.decode(Double.self, forKey: .temperature)) ?? 0.3
        cachedModels = (try? c.decode([String].self, forKey: .cachedModels)) ?? []
        modelsFetchedAt = try? c.decode(Date.self, forKey: .modelsFetchedAt)
        usage = (try? c.decode(AIProfileUsageStats.self, forKey: .usage)) ?? AIProfileUsageStats()
        lastQuota = try? c.decode(OpenAIQuotaInfo.self, forKey: .lastQuota)
        thresholds = (try? c.decode(AIQuotaThresholdSettings.self, forKey: .thresholds)) ?? AIQuotaThresholdSettings()
        updatedAt = (try? c.decode(Date.self, forKey: .updatedAt)) ?? Date()
    }

    /// 检查当前档案是否触发了余额或月用量阈值提醒。
    func activeAlerts(now: Date = Date()) -> [String] {
        var warnings: [String] = []
        if thresholds.lowBalanceAlertEnabled,
           let quota = lastQuota,
           let remaining = quota.remainingBalance,
           remaining <= thresholds.lowBalanceThreshold {
            warnings.append(
                String(
                    format: "余额提醒：%@ 当前余额 %.2f %@，低于阈值 %.2f",
                    name, remaining, quota.currency, thresholds.lowBalanceThreshold
                )
            )
        }
        var currentUsage = usage
        currentUsage.normalizeDateBuckets(now: now)
        if thresholds.monthlyTokenAlertEnabled,
           thresholds.monthlyTokenThreshold > 0,
           currentUsage.monthTokens >= thresholds.monthlyTokenThreshold {
            warnings.append(
                "用量提醒：\(name) 本月已消耗 \(currentUsage.monthTokens) tokens，已达到阈值 \(thresholds.monthlyTokenThreshold)"
            )
        }
        return warnings
    }
}

/// 管理 App 内 AI 助手的多份 OpenAI 兼容接口档案：
/// - 档案元数据、温度、本地用量与阈值配置存 UserDefaults（按档案独立记录）
/// - API Key 严格只存 Keychain（本机区，不进日志、不进备份），UI 默认打码展示。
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
        temperature: Double = 0.3,
        newAPIKey: String?,
        clearAPIKey: Bool = false,
        cachedModels: [String] = [],
        modelsFetchedAt: Date? = nil,
        thresholds: AIQuotaThresholdSettings? = nil,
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

        let previous = profiles.first(where: { $0.id == targetID })
        let item = AIProviderProfile(
            id: targetID,
            name: finalName,
            baseURL: cleanURL,
            model: cleanModel,
            temperature: max(0.0, min(2.0, temperature)),
            cachedModels: cachedModels,
            modelsFetchedAt: modelsFetchedAt ?? previous?.modelsFetchedAt,
            usage: previous?.usage ?? AIProfileUsageStats(),
            lastQuota: previous?.lastQuota,
            thresholds: thresholds ?? previous?.thresholds ?? AIQuotaThresholdSettings(),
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

    func recordUsage(profileID: String, usage: OpenAITokenUsage?) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].usage.record(usage: usage)
        persist()
    }

    func resetUsage(profileID: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].usage.reset()
        persist()
    }

    func updateQuota(profileID: String, quota: OpenAIQuotaInfo) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].lastQuota = quota
        persist()
    }

    func updateThresholds(profileID: String, thresholds: AIQuotaThresholdSettings) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].thresholds = thresholds
        persist()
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
            profiles = decoded.map { p in
                var copy = p
                copy.usage.normalizeDateBuckets()
                return copy
            }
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
