import SwiftUI
import WidgetKit

/// 桌面小组件时间线条目。
struct WatchBarEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let isLoadedFromStore: Bool
}

/// 从共享数据目录读取主 App 写入的最新快照，驱动桌面小组件展示。
struct WatchBarTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchBarEntry {
        WatchBarEntry(date: Date(), snapshot: .placeholder, isLoadedFromStore: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchBarEntry) -> Void) {
        if let saved = SharedStore.loadWidgetSnapshot() {
            completion(WatchBarEntry(date: saved.updatedAt, snapshot: saved, isLoadedFromStore: true))
        } else {
            completion(WatchBarEntry(date: Date(), snapshot: .placeholder, isLoadedFromStore: false))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchBarEntry>) -> Void) {
        let now = Date()
        let entry: WatchBarEntry
        if let saved = SharedStore.loadWidgetSnapshot() {
            entry = WatchBarEntry(date: saved.updatedAt, snapshot: saved, isLoadedFromStore: true)
        } else {
            entry = WatchBarEntry(date: now, snapshot: .placeholder, isLoadedFromStore: false)
        }

        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now) ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

/// 桌面小组件主体视图：自适应小号（systemSmall）与中号（systemMedium）两种尺寸。
struct WatchBarWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchBarEntry

    private var snapshot: WidgetSnapshot { entry.snapshot }

    private var displayServices: [WidgetServiceItem] {
        snapshot.watchedServices.isEmpty ? snapshot.topRunningServices : snapshot.watchedServices
    }

    private var statusColor: Color {
        if !snapshot.activeAlerts.isEmpty { return .red }
        if snapshot.totalWatchedCount > 0 && snapshot.runningWatchedCount < snapshot.totalWatchedCount {
            return .orange
        }
        return .green
    }

    var body: some View {
        Group {
            switch family {
            case .systemMedium:
                mediumView
            default:
                smallView
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    // ***** 小号桌面小组件 *****

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(snapshot.watchedServices.isEmpty ? "运行应用" : "置顶关注")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(
                    snapshot.totalWatchedCount > 0
                        ? "\(snapshot.runningWatchedCount)/\(snapshot.totalWatchedCount)"
                        : "\(snapshot.totalRunningAppsCount)"
                )
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor)
            }

            if let alert = snapshot.activeAlerts.first {
                HStack(spacing: 4) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 10))
                    Text("\(alert.name) \(ResourceFormatter.cpu(alert.cpuPercent))")
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            }

            let visibleItems = Array(displayServices.prefix(snapshot.activeAlerts.isEmpty ? 4 : 3))
            if visibleItems.isEmpty {
                Spacer()
                Text("打开 WatchBar 查看运行中的应用")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(visibleItems) { item in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(item.isRunning ? (item.isHighCPU ? Color.red : Color.green) : Color.gray.opacity(0.5))
                                .frame(width: 6, height: 6)
                            Text(item.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(item.isRunning ? .primary : .secondary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(item.isRunning ? ResourceFormatter.memory(item.memoryBytes) : "未运行")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(item.isRunning ? Color.secondary : Color.orange)
                        }
                        .opacity(item.isRunning ? 1.0 : 0.55)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack {
                Text("共 \(snapshot.totalRunningAppsCount) 运行")
                Spacer()
                Text(snapshot.updatedAt.formatted(date: .omitted, time: .shortened))
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(.tertiary)
        }
        .padding(2)
    }

    // ***** 中号桌面小组件 *****

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text("WatchBar")
                    .font(.system(size: 13, weight: .semibold))

                Text(
                    snapshot.totalWatchedCount > 0
                        ? "关注 \(snapshot.runningWatchedCount)/\(snapshot.totalWatchedCount)"
                        : "\(snapshot.totalRunningAppsCount) 个运行中"
                )
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(statusColor.opacity(0.12), in: Capsule())

                Spacer()

                if snapshot.totalWatchedCount > 0 {
                    Text("共 \(snapshot.totalRunningAppsCount) 运行")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                Text(snapshot.updatedAt.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            if let alert = snapshot.activeAlerts.first {
                HStack(spacing: 6) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 11))
                    Text("异常高占用：\(alert.name) · CPU \(ResourceFormatter.cpu(alert.cpuPercent))（已持续 \(ResourceFormatter.duration(alert.durationSeconds))）")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            let maxItems = snapshot.activeAlerts.isEmpty ? 6 : 4
            let items = Array(displayServices.prefix(maxItems))
            if items.isEmpty {
                Spacer()
                Text("打开 WatchBar 置顶常用应用或实时查看运行状态。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 6
                ) {
                    ForEach(items) { item in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(item.isRunning ? (item.isHighCPU ? Color.red : Color.green) : Color.gray.opacity(0.5))
                                .frame(width: 6, height: 6)
                            Text(item.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(item.isRunning ? .primary : .secondary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            if item.isRunning {
                                Text("\(ResourceFormatter.memory(item.memoryBytes)) · \(ResourceFormatter.cpu(item.cpuPercent))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(item.isHighCPU ? .red : .secondary)
                            } else {
                                Text("未运行")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .opacity(item.isRunning ? 1.0 : 0.55)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(2)
    }
}

struct WatchBarStatusWidget: Widget {
    let kind: String = SharedStore.widgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WatchBarTimelineProvider()) { entry in
            WatchBarWidgetView(entry: entry)
        }
        .configurationDisplayName("应用托盘监控")
        .description("实时显示置顶关注应用及高占用应用的运行状态、内存、CPU 与异常耗电告警。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct WatchBarWidgetBundle: WidgetBundle {
    var body: some Widget {
        WatchBarStatusWidget()
    }
}
