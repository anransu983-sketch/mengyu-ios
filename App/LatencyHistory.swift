import SwiftUI

/// 节点延迟历史：只记录真实测速接口结果，落盘保留最近 24 次，不编造数据。
@MainActor
final class LatencyHistoryStore: ObservableObject {
    static let shared = LatencyHistoryStore()
    private static let key = "mengyu.latencyHistory.v1"
    private static let cap = 24

    @Published private(set) var history: [String: [Int]] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([String: [Int]].self, from: data) {
            history = decoded
        }
    }

    func points(for node: String) -> [Int] { history[node] ?? [] }

    func record(node: String, delay: Int) {
        guard delay > 0 else { return }
        var list = history[node] ?? []
        list.append(delay)
        if list.count > Self.cap { list.removeFirst(list.count - Self.cap) }
        history[node] = list
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    /// 最近趋势：末点相对前一点，负=变快。
    func trend(for node: String) -> Int? {
        let list = points(for: node)
        guard list.count >= 2 else { return nil }
        return list[list.count - 1] - list[list.count - 2]
    }
}

/// 延迟分档颜色（数字与曲线一致）：低绿 / 中橙 / 高红。
enum DelayTier {
    static func color(_ delay: Int) -> Color {
        if delay < 180 { return .green }
        if delay < 450 { return .orange }
        return .red
    }
}

struct SparklineShape: Shape {
    let points: [Int]
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        let minV = Double(points.min() ?? 0)
        let maxV = Double(points.max() ?? 1)
        let span = max(maxV - minV, 1)
        let stepX = rect.width / Double(points.count - 1)
        for (i, value) in points.enumerated() {
            let x = rect.minX + stepX * Double(i)
            let ratio = (Double(value) - minV) / span
            let y = rect.maxY - 2 - ratio * (rect.height - 4)
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        return path
    }
}

/// 节点卡迷你延迟曲线：面积填充主题派生色、线条分档色；
/// 新点落入时线条生长动画；数据不足显示占位说明，不画假曲线。
struct LatencySparkline: View {
    let points: [Int]
    var height: CGFloat = 26
    var showPlaceholder: Bool = true
    @State private var progress: CGFloat = 0

    var body: some View {
        MotionAware { motion, theme in
            Group {
                if points.count >= 2, let last = points.last {
                    ZStack(alignment: .bottom) {
                        SparklineShape(points: points)
                            .fill(theme.primary.opacity(0.14))
                        SparklineShape(points: points)
                            .trim(from: 0, to: progress)
                            .stroke(DelayTier.color(last),
                                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    }
                    .frame(height: height)
                    .onAppear { animate(motion) }
                    .onChange(of: points.count) { _, _ in
                        progress = motion.active ? 0.55 : 1
                        animate(motion)
                    }
                } else if points.count == 1, let only = points.first {
                    HStack(spacing: 5) {
                        Circle().fill(DelayTier.color(only)).frame(width: 6, height: 6)
                        if showPlaceholder {
                            Text("再测一次成曲线")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .frame(height: height, alignment: .leading)
                } else if showPlaceholder {
                    Text("测速后显示延迟曲线")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .frame(height: height, alignment: .leading)
                } else {
                    Color.clear.frame(height: height)
                }
            }
        }
    }

    private func animate(_ motion: MotionEnv) {
        withAnimation(motion.anim(MotionToken.gentle)) { progress = 1 }
    }
}

/// 策略组头部趋势箭头：变快绿下箭头、变慢红上箭头、持平灰横线。
struct LatencyTrendArrow: View {
    let trend: Int?
    var body: some View {
        if let trend {
            if trend < -5 {
                Image(systemName: "arrow.down.right")
                    .font(.caption2.weight(.bold)).foregroundStyle(.green)
            } else if trend > 5 {
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.bold)).foregroundStyle(.red)
            } else {
                Image(systemName: "minus")
                    .font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
        }
    }
}

/// 节点自定义图标：SF Symbol 或 emoji，落盘 UserDefaults，恢复默认即清除。
@MainActor
final class NodeIconStore: ObservableObject {
    static let shared = NodeIconStore()
    private static let key = "mengyu.nodeIcons.v1"
    @Published private(set) var icons: [String: String] = [:]
    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            icons = decoded
        }
    }
    func icon(for node: String) -> String? { icons[node] }
    func setIcon(_ value: String?, for node: String) {
        if let value { icons[node] = value } else { icons.removeValue(forKey: node) }
        if let data = try? JSONEncoder().encode(icons) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

/// 节点图标渲染：值形如 "sf:bolt.fill" 或 "emoji:🚀"，无自定义时不显示。
struct NodeIconView: View {
    let value: String?
    var size: CGFloat = 15
    var body: some View {
        if let value {
            if value.hasPrefix("sf:") {
                Image(systemName: String(value.dropFirst(3)))
                    .font(.system(size: size)).foregroundStyle(Color.accentColor)
            } else if value.hasPrefix("emoji:") {
                Text(String(value.dropFirst(6))).font(.system(size: size + 1))
            }
        }
    }
}

extension LatencyHistoryStore {
    /// 最近 24 次统计（真实历史，不足如实报次数）。
    func stats(for node: String) -> (count: Int, min: Int, avg: Int, max: Int)? {
        let list = points(for: node)
        guard !list.isEmpty else { return nil }
        return (list.count, list.min() ?? 0, list.reduce(0, +) / list.count, list.max() ?? 0)
    }
}

/// 节点详情大曲线：面积填充主题色 + 分档色线条 + 数据点；不足 2 点显示占位。
struct LatencyBigChart: View {
    let points: [Int]
    @State private var progress: CGFloat = 0
    var body: some View {
        MotionAware { motion, theme in
            Group {
                if points.count >= 2, let last = points.last {
                    ZStack {
                        SparklineShape(points: points)
                            .fill(LinearGradient(colors: [theme.primary.opacity(0.28), theme.primary.opacity(0.03)],
                                                 startPoint: .top, endPoint: .bottom))
                        SparklineShape(points: points)
                            .trim(from: 0, to: progress)
                            .stroke(DelayTier.color(last),
                                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    }
                    .frame(height: 120)
                    .onAppear {
                        withAnimation(motion.anim(MotionToken.gentle)) { progress = 1 }
                    }
                    .onChange(of: points.count) { _, _ in
                        progress = motion.active ? 0.55 : 1
                        withAnimation(motion.anim(MotionToken.gentle)) { progress = 1 }
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "chart.xyaxis.line")
                            .font(.title3).foregroundStyle(.tertiary)
                        Text(points.isEmpty ? "暂无测速记录，测速后显示曲线" : "只有 1 次记录，再测一次成曲线")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
        }
    }
}
