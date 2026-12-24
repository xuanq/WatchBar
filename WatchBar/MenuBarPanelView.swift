import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 菜单栏下拉面板的子页面模式。
private enum PanelPage {
    case main
    case addCustom
    case settings
}

/// 置顶关注区的拖拽重排代理：在拖拽悬停时展示插入提示，松手后持久化新顺序。
private struct WatchedReorderDropDelegate: DropDelegate {
    let targetID: String
    @Binding var draggingID: String?
    @Binding var dropTargetID: String?
    let onCommit: (String, String) -> Void

    func dropEntered(info: DropInfo) {
        guard let sourceID = draggingID, sourceID != targetID else { return }
        dropTargetID = targetID
    }

    func dropExited(info: DropInfo) {
        if dropTargetID == targetID {
            dropTargetID = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggingID = nil
            dropTargetID = nil
        }
        guard let sourceID = draggingID, sourceID != targetID else { return false }
        onCommit(sourceID, targetID)
        return true
    }
}

/// WatchBar 菜单栏主面板视图：自适应紧凑宽度、拖拽手动排序、自由勾选显示指标、底部拖拽调高度。
struct MenuBarPanelView: View {
    @ObservedObject var monitor: ProcessMonitor
    @State private var currentPage: PanelPage = .main
    @State private var searchText: String = ""
    @State private var hoveredRowID: String?
    @State private var draggingWatchedID: String?
    @State private var dropTargetID: String?
    @State private var cliProcessName: String = ""
    @State private var cliDisplayName: String = ""

    // 底部拖拽调整列表高度的实时状态
    @State private var liveListHeight: CGFloat = 440
    @State private var dragStartHeight: CGFloat?
    @State private var isHoveringResizeHandle: Bool = false

    private let minListHeight: CGFloat = 220
    private let maxListHeight: CGFloat = 760

    /// 按当前勾选的显示指标数量分档确定面板宽度（上限 320pt，避免随应用名变化抖动）。
    private var panelWidth: CGFloat {
        let mainWidth: CGFloat
        switch monitor.settings.visibleMetricCount {
        case 0...2:
            mainWidth = 260
        case 3:
            mainWidth = 288
        default:
            mainWidth = 320
        }
        return currentPage == .main ? mainWidth : max(mainWidth, 304)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            switch currentPage {
            case .main:
                mainContent
            case .addCustom:
                addCustomView
            case .settings:
                settingsView
            }
        }
        .frame(width: panelWidth)
        .onAppear {
            liveListHeight = CGFloat(monitor.settings.panelListHeight)
            monitor.setPopoverOpen(true)
        }
        .onDisappear {
            if isHoveringResizeHandle {
                NSCursor.pop()
                isHoveringResizeHandle = false
            }
            draggingWatchedID = nil
            dropTargetID = nil
            monitor.setPopoverOpen(false)
            currentPage = .main
            searchText = ""
        }
    }

    // ***** 顶部导航栏 *****

    private var headerBar: some View {
        HStack(spacing: 6) {
            if currentPage != .main {
                Button {
                    currentPage = .main
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
            }

            Text(pageTitle)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            if currentPage == .main {
                Text("\(monitor.totalRunningAppsCount)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .help("当前共 \(monitor.totalRunningAppsCount) 个第三方应用或后台服务运行中")

                if monitor.hasStoppedWatchedService {
                    let offlineCount = monitor.totalWatchedCount - monitor.runningWatchedCount
                    Text("\(offlineCount)离线")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
            }

            Spacer(minLength: 4)

            if currentPage == .main {
                iconButton(systemName: "arrow.clockwise", help: "立即刷新并同步桌面小组件") {
                    monitor.sampleNow(forceWidgetReload: true)
                }
                iconButton(systemName: "plus", help: "添加应用、后台守护服务或命令行进程") {
                    cliProcessName = ""
                    cliDisplayName = ""
                    monitor.refreshRegisteredLaunchServices()
                    monitor.sampleNow(forceWidgetReload: false)
                    currentPage = .addCustom
                }
                iconButton(systemName: "gearshape", help: "监控、指标与告警设置") {
                    currentPage = .settings
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
    }

    private var pageTitle: String {
        switch currentPage {
        case .main: return "WatchBar"
        case .addCustom: return "添加应用或后台服务"
        case .settings: return "设置"
        }
    }

    // ***** 主页面：搜索框、排序下拉菜单、双行紧凑列表与底部拖拽调节条 *****

    private var mainContent: some View {
        VStack(spacing: 0) {
            // 搜索框 + 紧凑排序下拉菜单
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    TextField("搜索…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                sortDropdownMenu
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)

            if !monitor.activeAlerts.isEmpty {
                highCPUAlertBanner
                    .padding(.bottom, 6)
            }

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let filteredWatched = filterSnapshots(monitor.watchedSnapshots)
                    let filteredOthers = filterSnapshots(monitor.otherRunningApps)

                    if !filteredWatched.isEmpty {
                        sectionHeader(
                            title: monitor.settings.sortOption == .manual ? "置顶关注 · 可拖拽" : "置顶关注",
                            count: filteredWatched.count
                        )
                        ForEach(filteredWatched) { item in
                            watchedDraggableRow(item)
                        }
                    }

                    if !filteredOthers.isEmpty {
                        sectionHeader(
                            title: filteredWatched.isEmpty ? "运行中" : "其他运行中",
                            count: filteredOthers.count
                        )
                        .padding(.top, filteredWatched.isEmpty ? 0 : 6)

                        ForEach(filteredOthers) { item in
                            appTrayRow(item)
                        }
                    }

                    if filteredWatched.isEmpty && filteredOthers.isEmpty {
                        Text(searchText.isEmpty ? "当前未检测到运行中的第三方应用" : "没有匹配项")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    }
                }
                .padding(.vertical, 5)
            }
            .frame(height: liveListHeight)

            Divider()

            bottomBarWithResizeHandle
        }
    }

    private var sortDropdownMenu: some View {
        Menu {
            ForEach(SortOption.allCases) { option in
                Button {
                    monitor.updateSettings { $0.sortOption = option }
                } label: {
                    HStack {
                        Text("按\(option.label)排序")
                        if monitor.settings.sortOption == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 9.5))
                Text(monitor.settings.sortOption.label)
                    .font(.system(size: 10.5, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换列表排序方式")
    }

    // ***** 异常高 CPU 告警条 *****

    private var highCPUAlertBanner: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(monitor.activeAlerts) { alert in
                HStack(spacing: 6) {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(.red)
                        .font(.system(size: 11))

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(alert.name)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                            Text(ResourceFormatter.cpu(alert.cpuPercent))
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.red)
                        }
                        Text("持续 \(ResourceFormatter.duration(alert.durationSeconds))")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 2)

                    Button("强退") {
                        monitor.forceQuit(appPath: alert.appPath, pids: alert.pids)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.mini)

                    Button("忽略") {
                        monitor.snoozeAlert(id: alert.id, minutes: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.red.opacity(0.24), lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, 9)
    }

    // ***** 置顶关注行（支持拖拽排序与放置提示线） *****

    private func watchedDraggableRow(_ item: ProcessGroupSnapshot) -> some View {
        VStack(spacing: 0) {
            if dropTargetID == item.id {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 1)
            }
            appTrayRow(item)
                .opacity(draggingWatchedID == item.id ? 0.35 : 1.0)
                .onDrag {
                    draggingWatchedID = item.id
                    return NSItemProvider(object: item.id as NSString)
                }
                .onDrop(
                    of: [.text],
                    delegate: WatchedReorderDropDelegate(
                        targetID: item.id,
                        draggingID: $draggingWatchedID,
                        dropTargetID: $dropTargetID
                    ) { sourceID, targetID in
                        monitor.reorderWatchedItem(from: sourceID, to: targetID)
                    }
                )
        }
    }

    // ***** 双行紧凑托盘行（全部指标遵循统一设置开关，长应用名尾部截断 + 悬停显示全名） *****

    private func appTrayRow(_ item: ProcessGroupSnapshot) -> some View {
        let isHotCPU = item.isRunning && item.cpuPercent >= monitor.settings.cpuAlertThreshold
        let isHovered = (hoveredRowID == item.id)
        let hasAnyVisibleMetric = monitor.settings.visibleMetricCount > 0

        return HStack(spacing: 8) {
            appIconView(appPath: item.appPath, isCLI: item.kind == .cliProcess, size: hasAnyVisibleMetric ? 22 : 18)
                .saturation(item.isRunning ? 1.0 : 0.0)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if item.isWatched {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(item.isRunning ? Color.yellow : Color.gray)
                    }
                    Text(item.name)
                        .font(.system(size: 12, weight: item.isWatched ? .medium : .regular))
                        .foregroundStyle(item.isRunning ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if item.isRootOwned {
                        Text("root")
                            .font(.system(size: 8, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    Spacer(minLength: 0)
                }

                if item.isRunning {
                    if hasAnyVisibleMetric {
                        metricsSubtitleLine(item, isHotCPU: isHotCPU)
                    }
                } else {
                    Text(item.appPath != nil ? "未运行 · 点击启动" : "未运行")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, hasAnyVisibleMetric ? 5 : 4)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(
                    isHotCPU
                        ? Color.red.opacity(isHovered ? 0.14 : 0.08)
                        : (isHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
        )
        .opacity(item.isRunning ? 1.0 : 0.45)
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
        .help(item.name)
        .onHover { inside in
            hoveredRowID = inside ? item.id : (hoveredRowID == item.id ? nil : hoveredRowID)
        }
        .onTapGesture {
            if let path = item.appPath {
                monitor.launchOrOpenApp(at: path)
            }
        }
        .contextMenu {
            rowContextMenu(item)
        }
    }

    @ViewBuilder
    private func metricsSubtitleLine(_ item: ProcessGroupSnapshot, isHotCPU: Bool) -> some View {
        let isHotGPU = item.gpuPercent >= 50.0
        HStack(spacing: 7) {
            if monitor.settings.showRAM {
                Text("RAM \(ResourceFormatter.memory(item.memoryBytes))")
                    .foregroundStyle(.secondary)
            }

            if monitor.settings.showCPU {
                Text("CPU \(ResourceFormatter.cpu(item.cpuPercent))")
                    .foregroundStyle(isHotCPU ? .red : .secondary)
                    .fontWeight(isHotCPU ? .semibold : .regular)
            }

            if monitor.settings.showGPU {
                Text("GPU \(ResourceFormatter.gpu(item.gpuPercent))")
                    .foregroundStyle(isHotGPU ? .orange : .secondary)
            }

            if monitor.settings.showProcessCount {
                Text("\(item.processCount)进程")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .lineLimit(1)
    }

    @ViewBuilder
    private func rowContextMenu(_ item: ProcessGroupSnapshot) -> some View {
        if let path = item.appPath {
            Button(item.isRunning ? "打开" : "启动") {
                monitor.launchOrOpenApp(at: path)
            }
            if item.isRunning {
                Button("重新打开") {
                    monitor.restart(item)
                }
            }
        } else if item.isRootOwned {
            Text("系统级守护进程（root 运行）")
        }

        if item.isRunning && !item.isRootOwned {
            Divider()
            Button("退出") {
                monitor.quit(item)
            }
            Button("强制退出", role: .destructive) {
                monitor.forceQuit(appPath: item.appPath, pids: item.pids)
            }
        }

        Divider()

        Button(item.isWatched ? "取消关注" : "置顶关注") {
            monitor.toggleWatch(item)
        }

        if item.isWatched {
            if monitor.canMoveWatchedItem(id: item.id, by: -1) {
                Button("上移一位（手动排序）") {
                    monitor.moveWatchedItem(id: item.id, by: -1)
                }
            }
            if monitor.canMoveWatchedItem(id: item.id, by: 1) {
                Button("下移一位（手动排序）") {
                    monitor.moveWatchedItem(id: item.id, by: 1)
                }
            }
        }

        Divider()

        if monitor.settings.ignoredCPUAlertIDs.contains(item.id) {
            Button("恢复高 CPU 告警") {
                monitor.removeIgnoredCPUAlert(id: item.id)
            }
        } else {
            Button("永久忽略高 CPU 告警") {
                monitor.ignoreCPUAlertPermanently(id: item.id)
            }
        }
    }

    private func sectionHeader(title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    // ***** 底部栏 + 可拖拽高度调节条 *****

    private var bottomBarWithResizeHandle: some View {
        VStack(spacing: 0) {
            HStack {
                Text("左键打开 · 右键管理")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(monitor.lastUpdated.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 11)
            .padding(.top, 5)
            .padding(.bottom, 2)

            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(isHoveringResizeHandle ? 0.36 : 0.16))
                    .frame(width: 36, height: 3.5)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 12)
            .contentShape(Rectangle())
            .help("上下拖拽调整面板高度")
            .onHover { hovering in
                if hovering && !isHoveringResizeHandle {
                    NSCursor.resizeUpDown.push()
                    isHoveringResizeHandle = true
                } else if !hovering && isHoveringResizeHandle {
                    NSCursor.pop()
                    isHoveringResizeHandle = false
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartHeight ?? liveListHeight
                        if dragStartHeight == nil {
                            dragStartHeight = start
                        }
                        let proposed = start + value.translation.height
                        liveListHeight = min(maxListHeight, max(minListHeight, proposed))
                    }
                    .onEnded { _ in
                        dragStartHeight = nil
                        let saved = Double(liveListHeight.rounded())
                        monitor.updateSettings { $0.panelListHeight = saved }
                    }
            )
        }
    }

    // ***** 子页面：添加未运行应用、已注册第三方后台服务或命令行进程 *****

    private var addCustomView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("添加已安装应用")
                        .font(.system(size: 12, weight: .semibold))
                    Text("运行中的应用可直接在主列表右键「置顶关注」；未启动的应用可从访达添加。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Button("从访达选择 .app…") {
                        chooseAppFromFinder()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if !monitor.registeredLaunchServices.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已注册的第三方后台守护服务")
                            .font(.system(size: 12, weight: .semibold))
                        let watchedIDs = Set(monitor.watchedItems.map(\.id))
                        ForEach(monitor.registeredLaunchServices) { svc in
                            let added = watchedIDs.contains(svc.id)
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(svc.isRunning ? Color.green : Color.gray.opacity(0.45))
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(svc.processName)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    Text(svc.isSystemDaemon ? "系统级 LaunchDaemon" : "用户级 LaunchAgent")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if added {
                                    Text("已关注")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Button("关注") {
                                        monitor.addRegisteredServiceToWatchlist(svc)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("手动添加命令行进程")
                        .font(.system(size: 12, weight: .semibold))
                    TextField("可执行文件名（如 ollama、frpc）", text: $cliProcessName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    TextField("展示名称（可选）", text: $cliDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    HStack {
                        Spacer()
                        Button("添加并关注") {
                            monitor.addCLIProcessToWatchlist(
                                processName: cliProcessName,
                                displayName: cliDisplayName
                            )
                            cliProcessName = ""
                            cliDisplayName = ""
                            currentPage = .main
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(cliProcessName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 460)
    }

    // ***** 子页面：列表指标、菜单栏展示与异常耗电告警设置 *****

    private var settingsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                // 列表显示指标开关
                VStack(alignment: .leading, spacing: 6) {
                    Text("列表显示指标")
                        .font(.system(size: 12, weight: .semibold))

                    LazyVGrid(
                        columns: [GridItem(.flexible()), GridItem(.flexible())],
                        alignment: .leading,
                        spacing: 6
                    ) {
                        Toggle("RAM（内存）", isOn: Binding(
                            get: { monitor.settings.showRAM },
                            set: { v in monitor.updateSettings { $0.showRAM = v } }
                        ))
                        Toggle("CPU", isOn: Binding(
                            get: { monitor.settings.showCPU },
                            set: { v in monitor.updateSettings { $0.showCPU = v } }
                        ))
                        Toggle("GPU", isOn: Binding(
                            get: { monitor.settings.showGPU },
                            set: { v in monitor.updateSettings { $0.showGPU = v } }
                        ))
                        Toggle("进程数", isOn: Binding(
                            get: { monitor.settings.showProcessCount },
                            set: { v in monitor.updateSettings { $0.showProcessCount = v } }
                        ))
                    }
                    .font(.system(size: 11))

                    Text("未勾选 GPU 且未按 GPU 排序时将自动跳过 GPU 采样以节约性能；异常 CPU 哨兵始终在后台运行。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }

                Divider()

                // 菜单栏展现设置
                VStack(alignment: .leading, spacing: 8) {
                    Text("菜单栏展示")
                        .font(.system(size: 12, weight: .semibold))

                    HStack {
                        Text("常态显示")
                            .font(.system(size: 11))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { monitor.settings.menuBarIdleStyle },
                            set: { v in monitor.updateSettings { $0.menuBarIdleStyle = v } }
                        )) {
                            ForEach(MenuBarIdleStyle.allCases) { style in
                                Text(style.label).tag(style)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 132)
                    }

                    HStack {
                        Text("多应用高占用策略")
                            .font(.system(size: 11))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { monitor.settings.menuBarAlertLayout },
                            set: { v in monitor.updateSettings { $0.menuBarAlertLayout = v } }
                        )) {
                            ForEach(MenuBarAlertLayout.allCases) { layout in
                                Text(layout.label).tag(layout)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 132)
                    }

                    HStack {
                        Text("高占用展现形式")
                            .font(.system(size: 11))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { monitor.settings.menuBarAlertDisplay },
                            set: { v in monitor.updateSettings { $0.menuBarAlertDisplay = v } }
                        )) {
                            ForEach(MenuBarAlertDisplay.allCases) { display in
                                Text(display.label).tag(display)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 132)
                    }
                }

                Divider()

                // 单进程异常耗电哨兵
                VStack(alignment: .leading, spacing: 8) {
                    Text("异常 CPU 耗电哨兵")
                        .font(.system(size: 12, weight: .semibold))

                    HStack {
                        Text("CPU 触发阈值（单核口径）")
                            .font(.system(size: 11))
                        Spacer()
                        Text("\(Int(monitor.settings.cpuAlertThreshold))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    Slider(
                        value: Binding(
                            get: { monitor.settings.cpuAlertThreshold },
                            set: { v in monitor.updateSettings { $0.cpuAlertThreshold = v } }
                        ),
                        in: 40...200,
                        step: 10
                    )

                    HStack {
                        Text("菜单栏动态显示时长门槛")
                            .font(.system(size: 11))
                        Spacer()
                        Text("\(monitor.settings.menuBarAlertDurationSeconds) 秒")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    Slider(
                        value: Binding(
                            get: { Double(monitor.settings.menuBarAlertDurationSeconds) },
                            set: { v in monitor.updateSettings { $0.menuBarAlertDurationSeconds = Int(v) } }
                        ),
                        in: 5...120,
                        step: 5
                    )

                    Toggle("持续超标时发送系统通知", isOn: Binding(
                        get: { monitor.settings.enableSystemNotifications },
                        set: { v in monitor.updateSettings { $0.enableSystemNotifications = v } }
                    ))
                    .font(.system(size: 11))

                    if monitor.settings.enableSystemNotifications {
                        HStack {
                            Text("系统通知独立时长门槛")
                                .font(.system(size: 11))
                            Spacer()
                            Text("\(monitor.settings.notificationDurationSeconds) 秒")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        }
                        Slider(
                            value: Binding(
                                get: { Double(monitor.settings.notificationDurationSeconds) },
                                set: { v in monitor.updateSettings { $0.notificationDurationSeconds = Int(v) } }
                            ),
                            in: 10...300,
                            step: 10
                        )
                    }

                    Toggle("开机自动启动 WatchBar", isOn: Binding(
                        get: { monitor.launchAtLoginEnabled },
                        set: { monitor.setLaunchAtLogin($0) }
                    ))
                    .font(.system(size: 11))
                }

                if !monitor.settings.ignoredCPUAlertIDs.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("CPU 告警永久忽略列表")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(monitor.settings.ignoredCPUAlertIDs, id: \.self) { ignoredID in
                            HStack {
                                Text(friendlyIgnoredLabel(for: ignoredID))
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Spacer()
                                Button("恢复监控") {
                                    monitor.removeIgnoredCPUAlert(id: ignoredID)
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10))
                            }
                        }
                    }
                }

                Divider()

                HStack {
                    Text("WatchBar v1.3")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("退出 WatchBar", role: .destructive) {
                        NSApp.terminate(nil)
                    }
                    .controlSize(.small)
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 460)
    }

    // ***** 辅助方法 *****

    private func filterSnapshots(_ items: [ProcessGroupSnapshot]) -> [ProcessGroupSnapshot] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func chooseAppFromFinder() {
        let panel = NSOpenPanel()
        panel.title = "选择需要置顶关注的应用"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            for url in panel.urls {
                monitor.addApplicationURLToWatchlist(url)
            }
            currentPage = .main
        }
    }

    @ViewBuilder
    private func appIconView(appPath: String?, isCLI: Bool = false, size: CGFloat) -> some View {
        if let appPath, FileManager.default.fileExists(atPath: appPath) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: appPath))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(0.08))
                Image(systemName: isCLI ? "terminal.fill" : "app.dashed")
                    .font(.system(size: size * 0.52))
                    .foregroundStyle(.secondary)
            }
            .frame(width: size, height: size)
        }
    }

    private func friendlyIgnoredLabel(for id: String) -> String {
        if id.hasPrefix("app:") {
            let path = String(id.dropFirst(4))
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        if id.hasPrefix("cli:") {
            return String(id.dropFirst(4))
        }
        return id
    }

    private func iconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
