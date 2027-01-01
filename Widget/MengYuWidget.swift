import SwiftUI
import WidgetKit

struct MengYuEntry: TimelineEntry {
    let date: Date
    let running: Bool
    let configName: String
}

struct MengYuProvider: TimelineProvider {
    func placeholder(in context: Context) -> MengYuEntry {
        MengYuEntry(date: Date(), running: false, configName: "")
    }

    func getSnapshot(in context: Context, completion: @escaping (MengYuEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MengYuEntry>) -> Void) {
        // 状态变化由主 App / 扩展 reloadAllTimelines 主动刷新；这里给一个兜底周期
        let next = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: [currentEntry()], policy: .after(next)))
    }

    private func currentEntry() -> MengYuEntry {
        MengYuEntry(
            date: Date(),
            running: SharedState.tunnelRunning,
            configName: SharedState.configName
        )
    }
}

struct MengYuWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MengYuEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: entry.running ? "shield.fill" : "shield.slash")
                    .foregroundStyle(entry.running
                        ? AnyShapeStyle(LinearGradient(
                            colors: [Color(hue: 0.60, saturation: 0.45, brightness: 1.0),
                                     Color(hue: 0.60, saturation: 0.85, brightness: 0.62)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        : AnyShapeStyle(Color.secondary))
                Text("梦屿").font(.headline)
            }
            Text(entry.running ? "已连接" : "未连接")
                .font(family == .systemSmall ? .subheadline : .title3)
                .fontWeight(.semibold)
            if family != .systemSmall {
                Text(entry.configName.isEmpty ? "暂无配置" : "配置：\(entry.configName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) {
            ZStack {
                Color(.systemBackground)
                LinearGradient(
                    colors: [Color(hue: 0.60, saturation: 0.55, brightness: 0.95).opacity(0.28),
                             Color(hue: 0.60, saturation: 0.85, brightness: 0.62).opacity(0.10)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .widgetURL(URL(string: "mengyu://home"))
    }
}

@main
struct MengYuWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MengYuWidget", provider: MengYuProvider()) { entry in
            MengYuWidgetView(entry: entry)
        }
        .configurationDisplayName("梦屿状态")
        .description("显示连接状态与当前配置，点按打开梦屿。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
