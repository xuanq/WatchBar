import AppKit
import Combine
import Darwin
import Foundation
import IOKit
import OSLog
import ServiceManagement
import UserNotifications

/// 单个原始进程的底层采集记录（来自 libproc）。
private struct RawProcessSample {
    let pid: Int32
    let executablePath: String
    let processName: String
    let memoryBytes: UInt64
    let cpuTimeNanoseconds: Double
}

/// 进程与 GPU 底层扫描工具：直接调用 macOS `libproc` 与 IOKit `AGXDeviceUserClient` 采集资源指标。
enum ProcessScanner {
    /// 将 Mach 绝对时间刻度换算为纳秒的比例因子（Apple Silicon 上非 1:1，必须换算）。
    private static let machTimeToNanoseconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    /// 从可执行文件路径中提取最外层 `.app` 应用包路径，用于将主程序与嵌套 Helper 归并统计。
    ///
    /// - Parameter executablePath: 进程完整可执行文件路径。
    /// - Returns: 最外层 `.app` 目录路径；若不属于 `.app` 包则返回 `nil`。
    ///
    /// Examples:
    /// - `"/Applications/ExampleApp.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"` -> `"/Applications/ExampleApp.app"`
    /// - `"/Applications/SyncDrive.app/Contents/SyncService.app/Contents/MacOS/SyncService"` -> `"/Applications/SyncDrive.app"`
    /// - `"/opt/homebrew/bin/ollama"` -> `nil`
    static func outerAppBundlePath(from executablePath: String) -> String? {
        if let range = executablePath.range(of: ".app/") {
            return String(executablePath[..<range.lowerBound]) + ".app"
        }
        if executablePath.hasSuffix(".app") {
            return executablePath
        }
        return nil
    }

    /// 枚举当前登录用户（`getuid()`）的全部存活进程，读取其路径、物理内存足迹与累计 CPU 时间。
    ///
    /// - Returns: 按 PID 索引的进程采样字典。
    fileprivate static func captureCurrentUserProcesses() -> [Int32: RawProcessSample] {
        let currentUID = getuid()

        // ***** 第一步：通过 proc_listallpids 获取全量 PID 列表（返回值直接为 PID 个数，非字节数） *****
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [:] }

        var pids = [Int32](repeating: 0, count: Int(estimatedCount) + 64)
        let returnedCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        guard returnedCount > 0 else { return [:] }
        let actualCount = min(Int(returnedCount), pids.count)

        var result: [Int32: RawProcessSample] = [:]
        result.reserveCapacity(actualCount / 2)

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        // ***** 第二步：过滤当前用户进程并采集物理内存与 CPU 时间 *****
        for index in 0..<actualCount {
            let pid = pids[index]
            if pid <= 0 { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = proc_pidinfo(
                pid,
                PROC_PIDTBSDINFO,
                0,
                &bsdInfo,
                Int32(MemoryLayout<proc_bsdinfo>.stride)
            )
            if bsdSize <= 0 || bsdInfo.pbi_uid != currentUID {
                continue
            }

            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard pathLen > 0 else { continue }
            let executablePath = String(cString: pathBuffer)

            var rusage = rusage_info_v4()
            let rusageResult = withUnsafeMutablePointer(to: &rusage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
                }
            }
            if rusageResult != 0 {
                continue
            }

            let totalMachTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuNs = Double(totalMachTicks) * machTimeToNanoseconds
            let processName = URL(fileURLWithPath: executablePath).lastPathComponent

            result[pid] = RawProcessSample(
                pid: pid,
                executablePath: executablePath,
                processName: processName,
                memoryBytes: rusage.ri_phys_footprint,
                cpuTimeNanoseconds: cpuNs
            )
        }

        return result
    }

    /// 通过 IOKit 枚举 `IOAccelerator` 及其 `AGXDeviceUserClient` 子节点，按 PID 汇总累计 Metal GPU 执行时间（纳秒）。
    ///
    /// 注意：`AGXDeviceUserClient` 在 IORegistry 中标记为 `!registered, !matched`，
    /// 必须先匹配已注册的 `IOAccelerator`，再通过 `IORegistryEntryGetChildIterator` 遍历子节点读取。
    ///
    /// - Returns: 按 PID 索引的累计 GPU 执行纳秒数（免 root 权限；非 Apple Silicon 机型返回空字典）。
    static func capturePerPIDGPUTimeNanoseconds() -> [Int32: UInt64] {
        var accIterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator") else { return [:] }
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &accIterator)
        guard kr == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(accIterator) }

        var gpuTimeByPID: [Int32: UInt64] = [:]

        while true {
            let accelerator = IOIteratorNext(accIterator)
            if accelerator == 0 { break }
            defer { IOObjectRelease(accelerator) }

            var childIterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(childIterator) }

            while true {
                let child = IOIteratorNext(childIterator)
                if child == 0 { break }
                defer { IOObjectRelease(child) }

                var propsRef: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(child, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let props = propsRef?.takeRetainedValue() as? [String: Any],
                      let creator = props["IOUserClientCreator"] as? String,
                      let pid = parseCreatorPID(creator),
                      let appUsage = props["AppUsage"] as? [[String: Any]]
                else {
                    continue
                }

                var entrySum: UInt64 = 0
                for queue in appUsage {
                    if let time = (queue["accumulatedGPUTime"] as? NSNumber)?.uint64Value {
                        entrySum &+= time
                    }
                }
                if entrySum > 0 {
                    gpuTimeByPID[pid, default: 0] &+= entrySum
                }
            }
        }

        return gpuTimeByPID
    }

    /// 从 IORegistry `IOUserClientCreator` 字段解析 PID。
    ///
    /// - Parameter creator: 形如 `"pid 178, WindowServer"` 的字符串。
    /// - Returns: 解析出的 PID，格式不匹配时返回 `nil`。
    static func parseCreatorPID(_ creator: String) -> Int32? {
        guard creator.hasPrefix("pid ") else { return nil }
        let rest = creator.dropFirst(4)
        let digits = rest.prefix { $0.isNumber }
        return Int32(digits)
    }
}

/// 核心全局应用托盘与单进程异常耗电监控引擎。
@MainActor
final class ProcessMonitor: ObservableObject {
    @Published var watchedItems: [WatchedItem] = []
    @Published var settings: MonitorSettings = MonitorSettings()

    /// 置顶关注区（包含运行中与已退出置灰项）
    @Published private(set) var watchedSnapshots: [ProcessGroupSnapshot] = []
    /// 全部未关注的运行中第三方应用（统一展示，不按有无 Dock 图标拆分）
    @Published private(set) var otherRunningApps: [ProcessGroupSnapshot] = []
    /// 当前达到菜单栏显示门槛的异常高占用告警列表
    @Published private(set) var activeAlerts: [HighCPUAlert] = []
    /// 菜单栏多异常轮播时的当前下标
    @Published private(set) var carouselIndex: Int = 0
    @Published private(set) var lastUpdated: Date = Date()
    @Published var launchAtLoginEnabled: Bool = false

    private var sampleTimer: Timer?
    private var carouselTimer: Timer?
    private var isPopoverOpen: Bool = false
    private var workspaceObservers: [NSObjectProtocol] = []

    // CPU 与 GPU 差分采样缓存
    private var previousSamples: [Int32: RawProcessSample] = [:]
    private var previousGPUTimes: [Int32: UInt64] = [:]
    private var previousSampleDate: Date?

    // 持续高 CPU 告警追踪（菜单栏显示与系统通知共享计时起点，分别按独立时长门槛触发）
    private var highCPUStartTimes: [String: Date] = [:]
    private var lastNotificationTimes: [String: Date] = [:]
    private var snoozedUntil: [String: Date] = [:]

    // 桌面小组件刷新节流状态
    private var lastWidgetSignature: String = ""
    private var lastWidgetReloadAt: Date = .distantPast
    private var lastWidgetWriteAt: Date = .distantPast
    private var nativeNotificationAuthorized: Bool = false

    private let selfBundleID = Bundle.main.bundleIdentifier ?? "local.watchbar.app"
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private let logger = Logger(subsystem: "local.watchbar.app", category: "ProcessMonitor")

    init() {
        loadInitialState()
        syncLaunchAtLoginState()
        requestNotificationAuthorization()
        registerWorkspaceObservers()
        sampleNow(forceWidgetReload: true)
        restartSampleTimer()
    }

    deinit {
        sampleTimer?.invalidate()
        carouselTimer?.invalidate()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    // ***** 对外汇总属性 *****

    var runningWatchedCount: Int {
        watchedSnapshots.filter(\.isRunning).count
    }

    var totalWatchedCount: Int {
        watchedSnapshots.count
    }

    var totalRunningAppsCount: Int {
        runningWatchedCount + otherRunningApps.count
    }

    var hasStoppedWatchedService: Bool {
        totalWatchedCount > 0 && runningWatchedCount < totalWatchedCount
    }

    /// 轮播模式下当前菜单栏应展示的异常告警条目。
    var currentCarouselAlert: HighCPUAlert? {
        guard !activeAlerts.isEmpty else { return nil }
        return activeAlerts[carouselIndex % activeAlerts.count]
    }

    // ***** 生命周期与采样调度 *****

    /// 告知监控器当前下拉面板是否打开，用于切换采样间隔（展开 1.5 秒，收起 2.5 秒）。
    ///
    /// - Parameter open: 面板当前是否可见。
    func setPopoverOpen(_ open: Bool) {
        guard isPopoverOpen != open else { return }
        isPopoverOpen = open
        restartSampleTimer()
        if open {
            sampleNow(forceWidgetReload: false)
        }
    }

    /// 立即执行一次全量采样（CPU / GPU / RAM）并更新界面与桌面小组件快照。
    ///
    /// - Parameter forceWidgetReload: 是否强制触发 WidgetKit 重载。
    func sampleNow(forceWidgetReload: Bool = false) {
        let now = Date()
        let currentRaw = ProcessScanner.captureCurrentUserProcesses()
        let currentGPU = ProcessScanner.capturePerPIDGPUTimeNanoseconds()
        let runningApps = NSWorkspace.shared.runningApplications

        // ***** 第一步：计算本周期每 PID 的 CPU% 与 GPU% *****
        let deltaWallSeconds: Double? = previousSampleDate.map { now.timeIntervalSince($0) }
        var perPIDCPU: [Int32: Double] = [:]
        var perPIDGPU: [Int32: Double] = [:]

        if let dt = deltaWallSeconds, dt > 0.2 {
            let dtNs = dt * 1_000_000_000.0
            for (pid, sample) in currentRaw {
                if let prev = previousSamples[pid], sample.executablePath == prev.executablePath {
                    let deltaCpuNs = max(0.0, sample.cpuTimeNanoseconds - prev.cpuTimeNanoseconds)
                    perPIDCPU[pid] = (deltaCpuNs / dtNs) * 100.0
                }
            }
            for (pid, gpuNs) in currentGPU {
                if let prevGpuNs = previousGPUTimes[pid], gpuNs >= prevGpuNs {
                    perPIDGPU[pid] = (Double(gpuNs - prevGpuNs) / dtNs) * 100.0
                }
            }
        }
        previousSamples = currentRaw
        previousGPUTimes = currentGPU
        previousSampleDate = now

        // ***** 第二步：汇总运行中的应用元数据（按最外层 `.app` 路径归并） *****
        struct AppMeta {
            var name: String
            var bundleIdentifier: String?
            var primaryPID: Int32?
        }

        var appMetaByOuterPath: [String: AppMeta] = [:]
        for app in runningApps {
            let rawPath = app.bundleURL?.path ?? app.executableURL?.path ?? ""
            guard let outerPath = ProcessScanner.outerAppBundlePath(from: rawPath) else { continue }
            let isExactOuter = (app.bundleURL?.path == outerPath)
            let fallbackName = URL(fileURLWithPath: outerPath).deletingPathExtension().lastPathComponent
            let displayName = isExactOuter ? (app.localizedName ?? fallbackName) : fallbackName

            var meta = appMetaByOuterPath[outerPath] ?? AppMeta(
                name: displayName,
                bundleIdentifier: isExactOuter ? app.bundleIdentifier : nil
            )
            if isExactOuter {
                if let loc = app.localizedName, !loc.isEmpty {
                    meta.name = loc
                }
                if let bid = app.bundleIdentifier {
                    meta.bundleIdentifier = bid
                }
                meta.primaryPID = app.processIdentifier
            }
            appMetaByOuterPath[outerPath] = meta
        }

        // ***** 第三步：将 libproc 进程按外层 `.app` 或 CLI 进程名聚合 *****
        var groupedByAppPath: [String: [RawProcessSample]] = [:]
        var groupedCLIByName: [String: [RawProcessSample]] = [:]

        for sample in currentRaw.values {
            if sample.pid == selfPID { continue }
            if let outerPath = ProcessScanner.outerAppBundlePath(from: sample.executablePath) {
                groupedByAppPath[outerPath, default: []].append(sample)
            } else {
                let key = sample.processName.lowercased()
                groupedCLIByName[key, default: []].append(sample)
            }
        }

        let watchedIDSet = Set(watchedItems.map(\.id))
        var runningAppSnapshotsByPath: [String: ProcessGroupSnapshot] = [:]
        let allOuterPaths = Set(appMetaByOuterPath.keys).union(groupedByAppPath.keys)

        for outerPath in allOuterPaths {
            if isAppleSystemPath(outerPath) { continue }
            let samples = groupedByAppPath[outerPath] ?? []
            let meta = appMetaByOuterPath[outerPath]
            if samples.isEmpty && meta == nil { continue }

            let name = meta?.name ?? appDisplayName(at: outerPath)
            let bundleID = meta?.bundleIdentifier ?? appBundleIdentifier(at: outerPath)
            if let bid = bundleID, isExcludedBundleID(bid) { continue }

            let totalMem = samples.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
            var totalCPU = 0.0
            var totalGPU = 0.0
            var hottestName: String?
            var hottestCPU = 0.0

            for s in samples {
                let c = perPIDCPU[s.pid] ?? 0.0
                totalCPU += c
                totalGPU += perPIDGPU[s.pid] ?? 0.0
                if c > hottestCPU {
                    hottestCPU = c
                    hottestName = s.processName
                }
            }

            let pids = samples.map(\.pid).sorted()
            let primaryPID = meta?.primaryPID ?? pids.first
            let groupID = "app:\(outerPath.lowercased())"

            let snapshot = ProcessGroupSnapshot(
                id: groupID,
                name: name,
                kind: .application,
                bundleIdentifier: bundleID,
                appPath: outerPath,
                processName: nil,
                isRunning: !pids.isEmpty || primaryPID != nil,
                isWatched: watchedIDSet.contains(groupID),
                primaryPID: primaryPID,
                pids: pids,
                processCount: max(pids.count, primaryPID == nil ? 0 : 1),
                memoryBytes: totalMem,
                cpuPercent: totalCPU,
                gpuPercent: totalGPU,
                hottestProcessName: hottestName,
                hottestProcessCPU: hottestCPU
            )
            runningAppSnapshotsByPath[outerPath.lowercased()] = snapshot
        }

        // ***** 第四步：构建置顶关注区（含已退出置灰项）与全量其他运行中第三方应用 *****
        var rawWatched: [ProcessGroupSnapshot] = []
        var matchedRunningIDs = Set<String>()

        for item in watchedItems {
            switch item.kind {
            case .application:
                let key = (item.appPath ?? "").lowercased()
                if var matched = runningAppSnapshotsByPath[key] {
                    matched.name = item.name
                    matched.isWatched = true
                    matchedRunningIDs.insert(matched.id)
                    rawWatched.append(matched)
                } else if let bid = item.bundleIdentifier,
                          var matchedByBid = runningAppSnapshotsByPath.values.first(where: { $0.bundleIdentifier == bid }) {
                    matchedByBid.name = item.name
                    matchedByBid.isWatched = true
                    matchedRunningIDs.insert(matchedByBid.id)
                    rawWatched.append(matchedByBid)
                } else {
                    rawWatched.append(
                        ProcessGroupSnapshot(
                            id: item.id,
                            name: item.name,
                            kind: .application,
                            bundleIdentifier: item.bundleIdentifier,
                            appPath: item.appPath,
                            processName: nil,
                            isRunning: false,
                            isWatched: true,
                            primaryPID: nil,
                            pids: [],
                            processCount: 0,
                            memoryBytes: 0,
                            cpuPercent: 0,
                            gpuPercent: 0,
                            hottestProcessName: nil,
                            hottestProcessCPU: 0
                        )
                    )
                }

            case .cliProcess:
                let procKey = (item.processName ?? item.name).lowercased()
                let samples = groupedCLIByName[procKey] ?? []
                let totalMem = samples.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
                var totalCPU = 0.0
                var totalGPU = 0.0
                for s in samples {
                    totalCPU += perPIDCPU[s.pid] ?? 0.0
                    totalGPU += perPIDGPU[s.pid] ?? 0.0
                }
                let pids = samples.map(\.pid).sorted()
                rawWatched.append(
                    ProcessGroupSnapshot(
                        id: item.id,
                        name: item.name,
                        kind: .cliProcess,
                        bundleIdentifier: nil,
                        appPath: nil,
                        processName: item.processName ?? item.name,
                        isRunning: !pids.isEmpty,
                        isWatched: true,
                        primaryPID: pids.first,
                        pids: pids,
                        processCount: pids.count,
                        memoryBytes: totalMem,
                        cpuPercent: totalCPU,
                        gpuPercent: totalGPU,
                        hottestProcessName: samples.first?.processName,
                        hottestProcessCPU: totalCPU
                    )
                )
            }
        }

        let rawOthers = runningAppSnapshotsByPath.values.filter {
            $0.isRunning && !matchedRunningIDs.contains($0.id) && !watchedIDSet.contains($0.id)
        }

        // ***** 第五步：执行单进程异常高 CPU 哨兵检测（含菜单栏时长与通知独立时长） *****
        var alertCandidates: [ProcessGroupSnapshot] = Array(runningAppSnapshotsByPath.values)
        for (cliKey, samples) in groupedCLIByName {
            guard let first = samples.first, !isAppleSystemPath(first.executablePath) else { continue }
            var totalCPU = 0.0
            var totalGPU = 0.0
            let totalMem = samples.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
            for s in samples {
                totalCPU += perPIDCPU[s.pid] ?? 0.0
                totalGPU += perPIDGPU[s.pid] ?? 0.0
            }
            if totalCPU >= settings.cpuAlertThreshold * 0.5 {
                alertCandidates.append(
                    ProcessGroupSnapshot(
                        id: "cli:\(cliKey)",
                        name: first.processName,
                        kind: .cliProcess,
                        bundleIdentifier: nil,
                        appPath: nil,
                        processName: first.processName,
                        isRunning: true,
                        isWatched: watchedIDSet.contains("cli:\(cliKey)"),
                        primaryPID: first.pid,
                        pids: samples.map(\.pid),
                        processCount: samples.count,
                        memoryBytes: totalMem,
                        cpuPercent: totalCPU,
                        gpuPercent: totalGPU,
                        hottestProcessName: first.processName,
                        hottestProcessCPU: totalCPU
                    )
                )
            }
        }

        let newAlerts = evaluateHighCPUAlerts(candidates: alertCandidates, now: now)

        // 应用用户选择的排序规则并发布界面状态
        watchedSnapshots = sortWatchedSnapshots(rawWatched, by: settings.sortOption)
        otherRunningApps = sortRunningSnapshots(Array(rawOthers), by: settings.sortOption)
        activeAlerts = newAlerts
        lastUpdated = now

        updateCarouselTimerState()
        syncWidgetSnapshot(now: now, forceReload: forceWidgetReload)
    }

    // ***** 排序逻辑 *****

    /// 按当前选定维度对关注列表排序；手动模式下严格保持用户置顶顺序。
    ///
    /// - Parameters:
    ///   - items: 原始关注区快照数组（按 `watchedItems` 手动顺序）。
    ///   - option: 目标排序维度。
    /// - Returns: 排序后的快照数组。
    static func sortWatched(_ items: [ProcessGroupSnapshot], by option: SortOption) -> [ProcessGroupSnapshot] {
        if option == .manual {
            return items
        }
        return items.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning {
                return lhs.isRunning && !rhs.isRunning
            }
            return compareResourceMetric(lhs, rhs, by: option)
        }
    }

    /// 按当前选定维度对未关注的运行中应用排序（手动模式下默认按内存降序以保持列表规整）。
    ///
    /// - Parameters:
    ///   - items: 运行中应用快照数组。
    ///   - option: 目标排序维度。
    /// - Returns: 排序后的快照数组。
    static func sortRunning(_ items: [ProcessGroupSnapshot], by option: SortOption) -> [ProcessGroupSnapshot] {
        let effectiveOption: SortOption = (option == .manual) ? .ram : option
        return items.sorted { compareResourceMetric($0, $1, by: effectiveOption) }
    }

    private func sortWatchedSnapshots(_ items: [ProcessGroupSnapshot], by option: SortOption) -> [ProcessGroupSnapshot] {
        Self.sortWatched(items, by: option)
    }

    private func sortRunningSnapshots(_ items: [ProcessGroupSnapshot], by option: SortOption) -> [ProcessGroupSnapshot] {
        Self.sortRunning(items, by: option)
    }

    private static func compareResourceMetric(_ lhs: ProcessGroupSnapshot, _ rhs: ProcessGroupSnapshot, by option: SortOption) -> Bool {
        switch option {
        case .cpu:
            if abs(lhs.cpuPercent - rhs.cpuPercent) > 0.05 {
                return lhs.cpuPercent > rhs.cpuPercent
            }
            if lhs.memoryBytes != rhs.memoryBytes {
                return lhs.memoryBytes > rhs.memoryBytes
            }
        case .gpu:
            if abs(lhs.gpuPercent - rhs.gpuPercent) > 0.05 {
                return lhs.gpuPercent > rhs.gpuPercent
            }
            if abs(lhs.cpuPercent - rhs.cpuPercent) > 0.05 {
                return lhs.cpuPercent > rhs.cpuPercent
            }
            if lhs.memoryBytes != rhs.memoryBytes {
                return lhs.memoryBytes > rhs.memoryBytes
            }
        case .ram, .manual:
            if lhs.memoryBytes != rhs.memoryBytes {
                return lhs.memoryBytes > rhs.memoryBytes
            }
            if abs(lhs.cpuPercent - rhs.cpuPercent) > 0.05 {
                return lhs.cpuPercent > rhs.cpuPercent
            }
        }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    // ***** 关注列表、手动排序与设置管理 *****

    /// 切换指定应用的关注状态（置顶/取消置顶）。
    ///
    /// - Parameter snapshot: 目标应用快照。
    func toggleWatch(_ snapshot: ProcessGroupSnapshot) {
        if watchedItems.contains(where: { $0.id == snapshot.id }) {
            removeFromWatchlist(id: snapshot.id)
        } else {
            addToWatchlist(snapshot)
        }
    }

    /// 将某个应用快照加入置顶关注列表。
    ///
    /// - Parameter snapshot: 当前运行中的应用快照。
    func addToWatchlist(_ snapshot: ProcessGroupSnapshot) {
        guard !watchedItems.contains(where: { $0.id == snapshot.id }) else { return }
        let item: WatchedItem
        switch snapshot.kind {
        case .application:
            guard let path = snapshot.appPath else { return }
            item = WatchedItem.application(
                name: snapshot.name,
                bundleIdentifier: snapshot.bundleIdentifier,
                appPath: path
            )
        case .cliProcess:
            item = WatchedItem.cliProcess(
                processName: snapshot.processName ?? snapshot.name,
                displayName: snapshot.name
            )
        }
        watchedItems.append(item)
        persistState()
        sampleNow(forceWidgetReload: true)
    }

    /// 通过 `.app` 文件路径将任意已安装应用加入关注列表（即使当前未运行）。
    ///
    /// - Parameter appURL: 用户通过访达选择的 `.app` 路径。
    func addApplicationURLToWatchlist(_ appURL: URL) {
        let path = appURL.path
        let name = appDisplayName(at: path)
        let bundleID = appBundleIdentifier(at: path)
        let item = WatchedItem.application(name: name, bundleIdentifier: bundleID, appPath: path)
        guard !watchedItems.contains(where: { $0.id == item.id }) else { return }
        watchedItems.append(item)
        persistState()
        sampleNow(forceWidgetReload: true)
    }

    /// 添加命令行后台进程到关注列表。
    ///
    /// - Parameters:
    ///   - processName: 进程名（如 `"ollama"`）。
    ///   - displayName: 可选展示名称。
    func addCLIProcessToWatchlist(processName: String, displayName: String? = nil) {
        let trimmed = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let item = WatchedItem.cliProcess(processName: trimmed, displayName: displayName)
        guard !watchedItems.contains(where: { $0.id == item.id }) else { return }
        watchedItems.append(item)
        persistState()
        sampleNow(forceWidgetReload: true)
    }

    /// 从关注列表移除指定项。
    ///
    /// - Parameter id: 监控项 ID。
    func removeFromWatchlist(id: String) {
        watchedItems.removeAll { $0.id == id }
        persistState()
        sampleNow(forceWidgetReload: true)
    }

    /// 在手动排序下将关注项上移或下移一位。
    ///
    /// - Parameters:
    ///   - id: 关注项 ID。
    ///   - delta: `-1` 表示上移，`+1` 表示下移。
    func moveWatchedItem(id: String, by delta: Int) {
        guard let index = watchedItems.firstIndex(where: { $0.id == id }) else { return }
        let target = index + delta
        guard target >= 0 && target < watchedItems.count else { return }
        let item = watchedItems.remove(at: index)
        watchedItems.insert(item, at: target)
        if settings.sortOption != .manual {
            settings.sortOption = .manual
        }
        persistState()
        sampleNow(forceWidgetReload: true)
    }

    /// 能否在手动排序下向指定方向移动该关注项。
    ///
    /// - Parameters:
    ///   - id: 关注项 ID。
    ///   - delta: `-1`（上移）或 `+1`（下移）。
    /// - Returns: 是否允许移动。
    func canMoveWatchedItem(id: String, by delta: Int) -> Bool {
        guard let index = watchedItems.firstIndex(where: { $0.id == id }) else { return false }
        let target = index + delta
        return target >= 0 && target < watchedItems.count
    }

    /// 更新监控设置并立即落盘与刷新排序。
    ///
    /// - Parameter update: 修改设置的闭包。
    func updateSettings(_ update: (inout MonitorSettings) -> Void) {
        update(&settings)
        settings.menuBarAlertDurationSeconds = max(5, settings.menuBarAlertDurationSeconds)
        settings.notificationDurationSeconds = max(10, settings.notificationDurationSeconds)
        persistState()
        watchedSnapshots = sortWatchedSnapshots(watchedSnapshots, by: settings.sortOption)
        otherRunningApps = sortRunningSnapshots(otherRunningApps, by: settings.sortOption)
        updateCarouselTimerState()
        sampleNow(forceWidgetReload: false)
    }

    /// 临时静音某个进程的 CPU 告警（默认 30 分钟）。
    ///
    /// - Parameters:
    ///   - alertID: 告警项分组 ID。
    ///   - minutes: 静音分钟数。
    func snoozeAlert(id alertID: String, minutes: Int = 30) {
        snoozedUntil[alertID] = Date().addingTimeInterval(Double(minutes * 60))
        highCPUStartTimes.removeValue(forKey: alertID)
        activeAlerts.removeAll { $0.id == alertID }
        updateCarouselTimerState()
        syncWidgetSnapshot(now: Date(), forceReload: true)
    }

    /// 将某个进程加入永久 CPU 告警忽略列表。
    ///
    /// - Parameter alertID: 告警项分组 ID。
    func ignoreCPUAlertPermanently(id alertID: String) {
        if !settings.ignoredCPUAlertIDs.contains(alertID) {
            settings.ignoredCPUAlertIDs.append(alertID)
            persistState()
        }
        highCPUStartTimes.removeValue(forKey: alertID)
        activeAlerts.removeAll { $0.id == alertID }
        updateCarouselTimerState()
        syncWidgetSnapshot(now: Date(), forceReload: true)
    }

    /// 从永久 CPU 告警忽略列表移除指定项。
    ///
    /// - Parameter alertID: 告警项分组 ID。
    func removeIgnoredCPUAlert(id alertID: String) {
        settings.ignoredCPUAlertIDs.removeAll { $0 == alertID }
        persistState()
    }

    /// 切换开机自动启动（基于 macOS `SMAppService.mainApp`）。
    ///
    /// - Parameter enabled: 目标开关状态。
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            logger.error("设置开机自启失败: \(error.localizedDescription, privacy: .public)")
        }
        syncLaunchAtLoginState()
    }

    // ***** 应用控制操作：打开/启动、重新打开、退出、强制退出 *****

    /// 启动或唤起指定 `.app` 应用（无论是否在关注列表，左键点击均可直接调用）。
    ///
    /// - Parameter appPath: 应用包路径。
    func launchOrOpenApp(at appPath: String) {
        let url = URL(fileURLWithPath: appPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                self?.sampleNow(forceWidgetReload: true)
            }
        }
    }

    /// 优雅退出指定应用或进程组。
    ///
    /// - Parameter snapshot: 目标进程组快照。
    func quit(_ snapshot: ProcessGroupSnapshot) {
        terminateGroup(appPath: snapshot.appPath, pids: snapshot.pids, force: false)
    }

    /// 强制结束指定应用或进程组（用于无响应或单核卡死的异常进程）。
    ///
    /// - Parameters:
    ///   - appPath: 应用包路径（可选）。
    ///   - pids: 需要结束的 PID 列表。
    func forceQuit(appPath: String?, pids: [Int32]) {
        terminateGroup(appPath: appPath, pids: pids, force: true)
    }

    /// 重新打开指定 `.app` 应用：先优雅退出，等待退出完成后再拉起。
    ///
    /// - Parameter snapshot: 目标应用快照。
    func restart(_ snapshot: ProcessGroupSnapshot) {
        guard let appPath = snapshot.appPath else { return }
        terminateGroup(appPath: appPath, pids: snapshot.pids, force: false)
        Task { @MainActor [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(300))
                let stillAlive = snapshot.pids.contains { kill($0, 0) == 0 }
                if !stillAlive { break }
            }
            self?.launchOrOpenApp(at: appPath)
        }
    }

    // ***** 内部实现 *****

    private func terminateGroup(appPath: String?, pids: [Int32], force: Bool) {
        if let appPath {
            let normalized = appPath.lowercased()
            let matchingApps = NSWorkspace.shared.runningApplications.filter { app in
                let p = app.bundleURL?.path ?? app.executableURL?.path ?? ""
                return ProcessScanner.outerAppBundlePath(from: p)?.lowercased() == normalized
            }
            for app in matchingApps {
                if force {
                    app.forceTerminate()
                } else {
                    app.terminate()
                }
            }
        }

        if force || appPath == nil {
            let signal = force ? SIGKILL : SIGTERM
            for pid in pids where pid > 0 && pid != selfPID {
                kill(pid, signal)
            }
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            self?.sampleNow(forceWidgetReload: true)
        }
    }

    private func evaluateHighCPUAlerts(candidates: [ProcessGroupSnapshot], now: Date) -> [HighCPUAlert] {
        let threshold = settings.cpuAlertThreshold
        let releaseThreshold = threshold * 0.7
        let menuBarRequiredSeconds = max(5, settings.menuBarAlertDurationSeconds)
        let notifyRequiredSeconds = max(menuBarRequiredSeconds, settings.notificationDurationSeconds)
        let ignoredSet = Set(settings.ignoredCPUAlertIDs)

        var seenIDs = Set<String>()
        var alerts: [HighCPUAlert] = []

        for group in candidates {
            seenIDs.insert(group.id)
            if ignoredSet.contains(group.id) {
                highCPUStartTimes.removeValue(forKey: group.id)
                continue
            }
            if let snoozeEnd = snoozedUntil[group.id], snoozeEnd > now {
                highCPUStartTimes.removeValue(forKey: group.id)
                continue
            }

            if group.cpuPercent >= threshold {
                let startTime = highCPUStartTimes[group.id] ?? now
                highCPUStartTimes[group.id] = startTime
                let elapsed = Int(now.timeIntervalSince(startTime))

                if elapsed >= menuBarRequiredSeconds {
                    let alert = HighCPUAlert(
                        id: group.id,
                        name: group.name,
                        appPath: group.appPath,
                        bundleIdentifier: group.bundleIdentifier,
                        pids: group.pids,
                        cpuPercent: group.cpuPercent,
                        gpuPercent: group.gpuPercent,
                        memoryBytes: group.memoryBytes,
                        durationSeconds: elapsed,
                        hottestProcessName: group.hottestProcessName
                    )
                    alerts.append(alert)

                    if elapsed >= notifyRequiredSeconds {
                        maybeSendNotification(for: alert, now: now)
                    }
                }
            } else if group.cpuPercent < releaseThreshold {
                highCPUStartTimes.removeValue(forKey: group.id)
            }
        }

        for existingID in Array(highCPUStartTimes.keys) where !seenIDs.contains(existingID) {
            highCPUStartTimes.removeValue(forKey: existingID)
        }

        return alerts.sorted { $0.cpuPercent > $1.cpuPercent }
    }

    private func maybeSendNotification(for alert: HighCPUAlert, now: Date) {
        guard settings.enableSystemNotifications else { return }
        if let lastTime = lastNotificationTimes[alert.id],
           now.timeIntervalSince(lastTime) < Double(settings.notificationCooldownSeconds) {
            return
        }
        lastNotificationTimes[alert.id] = now

        let title = "异常 CPU 占用：\(alert.name)"
        let hotHint = alert.hottestProcessName.map { "（\($0)）" } ?? ""
        let body = "\(alert.name)\(hotHint) 已连续 \(ResourceFormatter.duration(alert.durationSeconds)) 占用 \(ResourceFormatter.cpu(alert.cpuPercent)) CPU，可能存在异常耗电。"

        if nativeNotificationAuthorized {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "watchbar.cpu.\(alert.id)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        } else {
            sendAppleScriptNotification(title: title, body: body)
        }
    }

    /// 本地 Ad-hoc 签名下系统不允许直接使用 `UNUserNotificationCenter` 时，通过 `osascript` 发送系统通知。
    private func sendAppleScriptNotification(title: String, body: String) {
        let escapedTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\" sound name \"Glass\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try? process.run()
    }

    private func updateCarouselTimerState() {
        let needsCarousel = activeAlerts.count > 1 && settings.menuBarAlertLayout == .carousel
        if needsCarousel {
            if carouselTimer == nil {
                carouselTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, !self.activeAlerts.isEmpty else { return }
                        self.carouselIndex = (self.carouselIndex + 1) % self.activeAlerts.count
                    }
                }
            }
        } else {
            carouselTimer?.invalidate()
            carouselTimer = nil
            if carouselIndex != 0 {
                carouselIndex = 0
            }
        }
    }

    private func syncWidgetSnapshot(now: Date, forceReload: Bool) {
        let alertIDs = Set(activeAlerts.map(\.id))
        let widgetServices = watchedSnapshots.map { item in
            WidgetServiceItem(
                id: item.id,
                name: item.name,
                isRunning: item.isRunning,
                isWatched: true,
                memoryBytes: item.memoryBytes,
                cpuPercent: item.cpuPercent,
                gpuPercent: item.gpuPercent,
                isHighCPU: alertIDs.contains(item.id)
            )
        }

        let topRunning = otherRunningApps.prefix(6).map { item in
            WidgetServiceItem(
                id: item.id,
                name: item.name,
                isRunning: true,
                isWatched: false,
                memoryBytes: item.memoryBytes,
                cpuPercent: item.cpuPercent,
                gpuPercent: item.gpuPercent,
                isHighCPU: alertIDs.contains(item.id)
            )
        }

        let snapshot = WidgetSnapshot(
            updatedAt: now,
            runningWatchedCount: runningWatchedCount,
            totalWatchedCount: totalWatchedCount,
            totalRunningAppsCount: totalRunningAppsCount,
            watchedServices: widgetServices,
            topRunningServices: topRunning,
            activeAlerts: activeAlerts
        )

        let statusSignature = widgetServices.map { "\($0.id):\($0.isRunning):\($0.isHighCPU)" }.joined(separator: "|")
            + "##" + activeAlerts.map { "\($0.id)" }.joined(separator: ",")
        let stateChanged = (statusSignature != lastWidgetSignature)
        let periodicReloadDue = now.timeIntervalSince(lastWidgetReloadAt) >= 600
        let shouldReload = forceReload || stateChanged || periodicReloadDue
        let shouldWrite = shouldReload || now.timeIntervalSince(lastWidgetWriteAt) >= 60

        if shouldReload {
            lastWidgetSignature = statusSignature
            lastWidgetReloadAt = now
        }
        if shouldWrite {
            lastWidgetWriteAt = now
            SharedStore.saveWidgetSnapshot(snapshot, reloadWidget: shouldReload)
        }
    }

    private func loadInitialState() {
        if let saved = SharedStore.loadState() {
            watchedItems = saved.watchedItems
            settings = saved.settings
            return
        }
        watchedItems = []
        settings = MonitorSettings()
        persistState()
    }

    private func persistState() {
        SharedStore.saveState(watchedItems: watchedItems, settings: settings)
    }

    private func restartSampleTimer() {
        sampleTimer?.invalidate()
        let interval: TimeInterval = isPopoverOpen ? 1.5 : 2.5
        sampleTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleNow(forceWidgetReload: false)
            }
        }
    }

    private func registerWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sampleNow(forceWidgetReload: false)
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sampleNow(forceWidgetReload: false)
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            Task { @MainActor in
                self?.nativeNotificationAuthorized = granted
                if let error {
                    self?.logger.info("原生通知未启用（将改用 osascript 通知）: \(error.localizedDescription, privacy: .public)")
                } else {
                    self?.logger.info("原生通知权限状态: \(granted, privacy: .public)")
                }
            }
        }
    }

    private func syncLaunchAtLoginState() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    private func isAppleSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/System/")
            || path.hasPrefix("/usr/")
            || path.hasPrefix("/bin/")
            || path.hasPrefix("/sbin/")
            || path.hasPrefix("/Library/Apple/")
    }

    private func isExcludedBundleID(_ bundleID: String) -> Bool {
        bundleID.hasPrefix("com.apple.") || bundleID == selfBundleID
    }

    private func appDisplayName(at appPath: String) -> String {
        if let bundle = Bundle(path: appPath) {
            if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !displayName.isEmpty {
                return displayName
            }
            if let bundleName = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !bundleName.isEmpty {
                return bundleName
            }
        }
        return URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
    }

    private func appBundleIdentifier(at appPath: String) -> String? {
        Bundle(path: appPath)?.bundleIdentifier
    }
}
