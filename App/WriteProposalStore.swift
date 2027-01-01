import Foundation

/// 受控写操作的动作载荷（只有用户在预览弹窗中显式点「确认生效」后才会执行）。
enum WriteActionKind: Equatable, Sendable {
    case setMode(from: ProxyMode, to: ProxyMode)
    case selectProxy(group: String, from: String, to: String)
    case updateConfig(
        profileID: String,
        profileName: String,
        newName: String,
        newYAML: String,
        reason: String
    )
    case rollbackConfig(
        snapshotID: String,
        profileID: String,
        profileName: String,
        restoredYAML: String
    )
    // 0.5.8 受控写扩容（全部预览 + 手动确认；涉配置的先留回滚快照）
    case switchProfile(profileID: String, fromName: String, toName: String)
    case importSubscription(url: String, name: String)
    case updateSubscription(profileID: String, profileName: String)
    case writeModule(id: String, text: String, enable: Bool)
    case setModuleEnabled(id: String, name: String, enabled: Bool)
    case updateRemoteModule(id: String, name: String)
    case setMITMEnabled(Bool)
    case setLoopbackEnabled(Bool)
    case setVPNConnected(Bool)
    case upsertSkill(skill: AgentSkill)
    case deleteSkill(id: String, name: String)
    case invalidateLedger(query: String, evidence: String)

    var affectsConfigFile: Bool {
        switch self {
        case .updateConfig, .rollbackConfig, .switchProfile,
             .importSubscription, .updateSubscription:
            return true
        default:
            return false
        }
    }
}

enum WriteProposalStatus: Equatable, Sendable {
    case pending
    case applied
    case rejected
    case failed(String)

    var rawName: String {
        switch self {
        case .pending: return "pending"
        case .applied: return "applied"
        case .rejected: return "rejected"
        case .failed: return "failed"
        }
    }

    var displayTitle: String {
        switch self {
        case .pending: return "待确认"
        case .applied: return "已生效"
        case .rejected: return "已拒绝"
        case .failed(let msg): return "执行失败：\(msg)"
        }
    }
}

struct WriteProposal: Identifiable, Equatable, Sendable {
    var id: String
    var caller: ToolCallerKind
    var toolName: String
    var title: String
    var summary: String
    var validationSummary: String
    var diffPreview: String
    var action: WriteActionKind
    var createdAt: Date
    var status: WriteProposalStatus
    var resolvedAt: Date?
    var snapshotIDBeforeApply: String?
}

/// 配置与运行状态变更通知记录（用于 App 内顶部横幅与变更历史）。
struct ChangeNotice: Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var title: String
    var detail: String
    var isRollbackAvailable: Bool
    var snapshotID: String?
}

/// 线程安全的待确认写操作队列（纯 Foundation，供 AgentToolRegistry / MCP / AI 助手 / selftest 共用）。
/// 铁律：AI 或 MCP 只能调用 enqueue() 提交待确认提案，绝不能绕过 confirm() 直接执行写入。
final class WriteProposalStore: @unchecked Sendable {
    private let lock = NSLock()
    private var proposals: [WriteProposal] = []
    private let maxProposals = 60
    var onChange: (([WriteProposal]) -> Void)?

    func enqueue(_ proposal: WriteProposal) {
        let snapshot: [WriteProposal]
        let callback: (([WriteProposal]) -> Void)?
        lock.lock()
        proposals.insert(proposal, at: 0)
        if proposals.count > maxProposals {
            proposals.removeLast(proposals.count - maxProposals)
        }
        snapshot = proposals
        callback = onChange
        lock.unlock()
        callback?(snapshot)
    }

    func all() -> [WriteProposal] {
        lock.lock()
        defer { lock.unlock() }
        return proposals
    }

    func pending() -> [WriteProposal] {
        lock.lock()
        defer { lock.unlock() }
        return proposals.filter { $0.status == .pending }
    }

    func proposal(id: String) -> WriteProposal? {
        lock.lock()
        defer { lock.unlock() }
        return proposals.first { $0.id == id }
    }

    @discardableResult
    func markApplied(id: String, snapshotIDBeforeApply: String?) -> WriteProposal? {
        update(id: id) { item in
            item.status = .applied
            item.resolvedAt = Date()
            item.snapshotIDBeforeApply = snapshotIDBeforeApply
        }
    }

    @discardableResult
    func markRejected(id: String) -> WriteProposal? {
        update(id: id) { item in
            item.status = .rejected
            item.resolvedAt = Date()
        }
    }

    @discardableResult
    func markFailed(id: String, error: String) -> WriteProposal? {
        update(id: id) { item in
            item.status = .failed(error)
            item.resolvedAt = Date()
        }
    }

    private func update(id: String, mutate: (inout WriteProposal) -> Void) -> WriteProposal? {
        let updated: WriteProposal?
        let snapshot: [WriteProposal]
        let callback: (([WriteProposal]) -> Void)?
        lock.lock()
        if let idx = proposals.firstIndex(where: { $0.id == id }) {
            mutate(&proposals[idx])
            updated = proposals[idx]
        } else {
            updated = nil
        }
        snapshot = proposals
        callback = onChange
        lock.unlock()
        if updated != nil {
            callback?(snapshot)
        }
        return updated
    }

    static func makeProposalID() -> String {
        "chg-" + UUID().uuidString.prefix(8).lowercased()
    }
}
