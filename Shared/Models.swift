import Foundation

/// 监控项匹配类型：区分常规 `.app` 应用与独立后台/命令行守护进程。
enum WatchTargetKind: String, Codable, Hashable {
    /// macOS `.app` 应用包（按外层 `.app` 路径或 Bundle ID 归并主进程与全部 Helper 子进程）
    case application
    /// 独立后台或命令行守护进程（如 `LaunchDaemon`、`LaunchAgent`、`ollama`、`frpc`）
    case cliProcess
}

/// 应用列表排序维度。
enum SortOption: String, Codable, CaseIterable, Identifiable {
    case cpu
    case gpu
    case ram
    case name
    case manual

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .ram: return "RAM"
        case .name: return "名称"
        case .manual: return "手动"
        }
    }
}

/// 菜单栏正常状态（无高占用告警时）的展示样式。
enum MenuBarIdleStyle: String, Codable, CaseIterable, Identifiable {
    /// 仅展示极简状态图标（最省菜单栏空间）
    case iconOnly
    /// 展示关注服务的存活计数（如 3/3）
    case watchedCount

    var id: String { rawValue }

    var label: String {
        switch self {
        case .iconOnly: return "极简图标"
        case .watchedCount: return "关注计数 (x/x)"
        }
    }
}

/// 存在多个高占用应用时的菜单栏排版方式。
enum MenuBarAlertLayout: String, Codable, CaseIterable, Identifiable {
    /// 每 3 秒轮播切换，末尾附带 (+N) 计数，适配刘海屏窄空间
    case carousel
    /// 横向并排展示多个异常应用
    case all
    /// 仅展示当前 CPU 占用最高的 1 个应用
    case topOne

    var id: String { rawValue }

    var label: String {
        switch self {
        case .carousel: return "轮播切换"
        case .all: return "全部并排"
        case .topOne: return "仅显示最高"
        }
    }
}

/// 菜单栏高占用告警时的内容形式。
enum MenuBarAlertDisplay: String, Codable, CaseIterable, Identifiable {
    /// 显示应用名称与 CPU 占比（如 App 99%）
    case nameAndPercent
    /// 显示应用小图标与 CPU 占比
    case iconAndPercent

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nameAndPercent: return "应用名 + 占比"
        case .iconAndPercent: return "应用图标 + 占比"
        }
    }
}

/// 磁盘上已注册的独立第三方 LaunchDaemon / LaunchAgent 描述。
struct RegisteredLaunchService: Identifiable, Hashable {
    /// 对应 `WatchedItem.cliProcess` 的稳定 ID（`cli:<可执行文件名小写>`）
    let id: String
    let label: String
    let processName: String
    let executablePath: String
    let isSystemDaemon: Bool
    var isRunning: Bool
}

/// 用户置顶关注的应用或命令行进程配置。
struct WatchedItem: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var kind: WatchTargetKind
    var bundleIdentifier: String?
    var appPath: String?
    var processName: String?

    /// 为 `.app` 应用构造稳定的监控项配置。
    ///
    /// - Parameters:
    ///   - name: 展示名称（如 `"ExampleApp"`）。
    ///   - bundleIdentifier: 应用的 Bundle ID（如 `"com.example.app"`）。
    ///   - appPath: 外层 `.app` 路径（如 `"/Applications/ExampleApp.app"`）。
    /// - Returns: 对应的 `WatchedItem` 实例。
    static func application(name: String, bundleIdentifier: String?, appPath: String) -> WatchedItem {
        let stableID = "app:\(appPath.lowercased())"
        return WatchedItem(
            id: stableID,
            name: name,
            kind: .application,
            bundleIdentifier: bundleIdentifier,
            appPath: appPath,
            processName: nil
        )
    }

    /// 为命令行或 LaunchDaemon 守护进程构造稳定的监控项配置。
    ///
    /// - Parameters:
    ///   - processName: 可执行文件名（如 `"ollama"`）。
    ///   - displayName: 可选展示名称，留空时复用进程名。
    /// - Returns: 对应的 `WatchedItem` 实例。
    static func cliProcess(processName: String, displayName: String? = nil) -> WatchedItem {
        let trimmed = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? trimmed
        return WatchedItem(
            id: "cli:\(trimmed.lowercased())",
            name: title,
            kind: .cliProcess,
            bundleIdentifier: nil,
            appPath: nil,
            processName: trimmed
        )
    }
}

/// 单个应用或守护进程组的实时资源快照（已聚合全部 Helper 子进程）。
struct ProcessGroupSnapshot: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var kind: WatchTargetKind
    var bundleIdentifier: String?
    var appPath: String?
    var processName: String?
    var isRunning: Bool
    var isWatched: Bool
    /// 是否为 `root`（UID 0）运行的系统级守护进程
    var isRootOwned: Bool
    var primaryPID: Int32?
    var pids: [Int32]
    var processCount: Int
    /// 聚合后的物理内存足迹（字节，与系统活动监视器“内存”列口径一致）
    var memoryBytes: UInt64
    /// 聚合后的 CPU 占用百分比（按单核满载 = 100.0% 口径计算）
    var cpuPercent: Double
    /// 聚合后的 GPU 占用百分比（Apple Silicon 通过 IOKit AGXDeviceUserClient 采集）
    var gpuPercent: Double
    /// 占用最高的具体子进程名（方便定位单线程卡死来源）
    var hottestProcessName: String?
    var hottestProcessCPU: Double
}

/// 持续高 CPU 占用的异常耗电告警条目。
struct HighCPUAlert: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var appPath: String?
    var bundleIdentifier: String?
    var pids: [Int32]
    var cpuPercent: Double
    var gpuPercent: Double
    var memoryBytes: UInt64
    /// 连续超过阈值的持续秒数
    var durationSeconds: Int
    var hottestProcessName: String?
}

/// 用户可调监控、排序、弹窗高度、菜单栏展现与告警参数（向后兼容旧版配置反序列化）。
struct MonitorSettings: Codable, Hashable {
    /// 列表排序维度（默认按 CPU 降序）
    var sortOption: SortOption = .cpu
    /// 是否将关注应用置顶显示
    var pinWatchedOnTop: Bool = true
    /// 下拉弹窗列表区域高度（支持底部拖拽调整并持久化，范围 220～760pt）
    var panelListHeight: Double = 440.0
    /// 菜单栏正常态显示样式（默认极简图标）
    var menuBarIdleStyle: MenuBarIdleStyle = .iconOnly
    /// 多个高占用应用时的菜单栏排版方式（默认轮播）
    var menuBarAlertLayout: MenuBarAlertLayout = .carousel
    /// 菜单栏高占用告警时的内容形式（默认应用名 + 占比）
    var menuBarAlertDisplay: MenuBarAlertDisplay = .nameAndPercent
    /// 列表显示指标开关（默认仅显示 RAM 与 CPU；未开启 GPU 且未按 GPU 排序时跳过 IOKit 采样以节约性能）
    var showRAM: Bool = true
    var showCPU: Bool = true
    var showGPU: Bool = false
    var showProcessCount: Bool = false
    /// 单应用/进程 CPU 告警阈值（单核口径，默认 80%）
    var cpuAlertThreshold: Double = 80.0
    /// 菜单栏动态显示高占用应用的持续时长门槛（下限 5 秒，默认 5 秒）
    var menuBarAlertDurationSeconds: Int = 5
    /// 推送系统通知的独立持续时长门槛（默认 60 秒）
    var notificationDurationSeconds: Int = 60
    /// 是否推送 macOS 系统通知
    var enableSystemNotifications: Bool = true
    /// 同一应用系统通知冷却时间（秒，默认 15 分钟）
    var notificationCooldownSeconds: Int = 900
    /// 不触发 CPU 告警的应用/进程分组 ID
    var ignoredCPUAlertIDs: [String] = []

    /// 当前在列表中启用展示的指标数量（用于计算稳定的自适应弹窗宽度档位）。
    var visibleMetricCount: Int {
        [showRAM, showCPU, showGPU, showProcessCount].filter { $0 }.count
    }

    /// 是否需要执行 IOKit 进程级 GPU 采集（仅在展示 GPU 或按 GPU 排序时开启，否则跳过以省电）。
    var shouldSampleGPU: Bool {
        showGPU || sortOption == .gpu
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sortOption = try c.decodeIfPresent(SortOption.self, forKey: .sortOption) ?? .cpu
        pinWatchedOnTop = try c.decodeIfPresent(Bool.self, forKey: .pinWatchedOnTop) ?? true
        let rawHeight = try c.decodeIfPresent(Double.self, forKey: .panelListHeight) ?? 440.0
        panelListHeight = min(760.0, max(220.0, rawHeight))
        menuBarIdleStyle = try c.decodeIfPresent(MenuBarIdleStyle.self, forKey: .menuBarIdleStyle) ?? .iconOnly
        menuBarAlertLayout = try c.decodeIfPresent(MenuBarAlertLayout.self, forKey: .menuBarAlertLayout) ?? .carousel
        menuBarAlertDisplay = try c.decodeIfPresent(MenuBarAlertDisplay.self, forKey: .menuBarAlertDisplay) ?? .nameAndPercent
        showRAM = try c.decodeIfPresent(Bool.self, forKey: .showRAM) ?? true
        showCPU = try c.decodeIfPresent(Bool.self, forKey: .showCPU) ?? true
        showGPU = try c.decodeIfPresent(Bool.self, forKey: .showGPU) ?? false
        showProcessCount = try c.decodeIfPresent(Bool.self, forKey: .showProcessCount) ?? false
        cpuAlertThreshold = try c.decodeIfPresent(Double.self, forKey: .cpuAlertThreshold) ?? 80.0
        menuBarAlertDurationSeconds = max(5, try c.decodeIfPresent(Int.self, forKey: .menuBarAlertDurationSeconds) ?? 5)
        notificationDurationSeconds = max(10, try c.decodeIfPresent(Int.self, forKey: .notificationDurationSeconds) ?? 60)
        enableSystemNotifications = try c.decodeIfPresent(Bool.self, forKey: .enableSystemNotifications) ?? true
        notificationCooldownSeconds = try c.decodeIfPresent(Int.self, forKey: .notificationCooldownSeconds) ?? 900
        ignoredCPUAlertIDs = try c.decodeIfPresent([String].self, forKey: .ignoredCPUAlertIDs) ?? []
    }
}

/// 写入共享文件、供桌面小组件直接渲染的精简快照项。
struct WidgetServiceItem: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var isRunning: Bool
    var isWatched: Bool
    var memoryBytes: UInt64
    var cpuPercent: Double
    var gpuPercent: Double
    var isHighCPU: Bool
}

struct WidgetSnapshot: Codable, Hashable {
    var updatedAt: Date
    var runningWatchedCount: Int
    var totalWatchedCount: Int
    var totalRunningAppsCount: Int
    var watchedServices: [WidgetServiceItem]
    /// 未设置关注项时，小组件自动展示资源占用最高的运行中应用
    var topRunningServices: [WidgetServiceItem]
    var activeAlerts: [HighCPUAlert]

    static var placeholder: WidgetSnapshot {
        WidgetSnapshot(
            updatedAt: Date(),
            runningWatchedCount: 2,
            totalWatchedCount: 2,
            totalRunningAppsCount: 12,
            watchedServices: [
                WidgetServiceItem(id: "demo-1", name: "CloudDrive", isRunning: true, isWatched: true, memoryBytes: 185 * 1024 * 1024, cpuPercent: 0.4, gpuPercent: 0.0, isHighCPU: false),
                WidgetServiceItem(id: "demo-2", name: "LocalAgent", isRunning: true, isWatched: true, memoryBytes: 96 * 1024 * 1024, cpuPercent: 1.2, gpuPercent: 0.5, isHighCPU: false)
            ],
            topRunningServices: [],
            activeAlerts: []
        )
    }
}

/// 资源数值格式化工具。
enum ResourceFormatter {
    /// 将字节数格式化为紧凑易读的内存字符串（如 `"184M"`、`"1.5G"`）。
    ///
    /// - Parameter bytes: 物理内存字节数。
    /// - Returns: 格式化后的内存文本。
    ///
    /// Examples:
    /// - `ResourceFormatter.memory(0)` -> `"0M"`
    /// - `ResourceFormatter.memory(256 * 1024 * 1024)` -> `"256M"`
    /// - `ResourceFormatter.memory(1_610_612_736)` -> `"1.5G"`
    static func memory(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.1fG", mb / 1024.0)
        }
        if mb >= 10.0 {
            return String(format: "%.0fM", mb)
        }
        if mb >= 0.1 {
            return String(format: "%.1fM", mb)
        }
        return "0M"
    }

    /// 将 CPU 百分比格式化为紧凑文本（如 `"0%"`、`"0.8%"`、`"99%"`）。
    ///
    /// - Parameter percent: 单核口径 CPU 占比。
    /// - Returns: 格式化后的百分比字符串。
    static func cpu(_ percent: Double) -> String {
        if percent >= 10.0 {
            return String(format: "%.0f%%", percent)
        }
        if percent >= 0.1 {
            return String(format: "%.1f%%", percent)
        }
        return "0%"
    }

    /// 将 GPU 百分比格式化为紧凑文本（如 `"0%"`、`"4.2%"`、`"38%"`）。
    ///
    /// - Parameter percent: Metal GPU 执行时间占比。
    /// - Returns: 格式化后的百分比字符串。
    static func gpu(_ percent: Double) -> String {
        if percent >= 10.0 {
            return String(format: "%.0f%%", percent)
        }
        if percent >= 0.1 {
            return String(format: "%.1f%%", percent)
        }
        return "0%"
    }

    /// 将持续秒数格式化为简明中文时长（如 `"45 秒"`、`"3 分 12 秒"`）。
    ///
    /// - Parameter seconds: 持续秒数。
    /// - Returns: 可读时长字符串。
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds) 秒"
        }
        let minutes = seconds / 60
        let rem = seconds % 60
        return rem == 0 ? "\(minutes) 分钟" : "\(minutes) 分 \(rem) 秒"
    }
}
