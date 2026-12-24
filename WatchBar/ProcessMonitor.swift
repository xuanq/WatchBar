import AppKit
import Combine
import Darwin
import Foundation
import IOKit
import OSLog
import ServiceManagement
import UserNotifications

/// 单个原始进程的底层采集记录（来自 libproc 或针对 root 守护进程的按需 ps 补采）。
private struct RawProcessSample {
    let pid: Int32
    let executablePath: String
    let processName: String
    let isRootOwned: Bool
    let memoryBytes: UInt64
    /// 来自 libproc 的累计 CPU 纳秒数（当前用户进程）；root 进程为 nil，改用 directCPUPercent
    let cpuTimeNanoseconds: Double?
    /// 来自 `/bin/ps` 的瞬时 CPU 占比（仅用于非当前用户的 root 守护进程）
    let directCPUPercent: Double?
}

/// 进程、独立后台守护服务与 GPU 底层扫描工具。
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

    /// 扫描 `/Library/LaunchDaemons`、`/Library/LaunchAgents` 与 `~/Library/LaunchAgents`，
    /// 筛出不属于任何 `.app` 包且非苹果系统的独立第三方后台守护服务。
    ///
    /// - Returns: 按服务名去重排序后的已注册独立后台服务清单。
    static func discoverStandaloneLaunchServices() -> [RegisteredLaunchService] {
        let userAgentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
        let searchDirs: [(URL, Bool)] = [
            (URL(fileURLWithPath: "/Library/LaunchDaemons"), true),
            (URL(fileURLWithPath: "/Library/LaunchAgents"), false),
            (userAgentsDir, false)
        ]

        var byID: [String: RegisteredLaunchService] = [:]

        for (dir, isDaemon) in searchDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for fileURL in files where fileURL.pathExtension == "plist" {
                guard let data = try? Data(contentsOf: fileURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else {
                    continue
                }

                let label = (plist["Label"] as? String) ?? fileURL.deletingPathExtension().lastPathComponent
                if label.hasPrefix("com.apple.") { continue }

                var executable = plist["Program"] as? String
                if executable == nil, let args = plist["ProgramArguments"] as? [String] {
                    executable = args.first
                }
                guard let execPath = executable, !execPath.isEmpty else { continue }

                // 排除系统自带工具、shell 包装器，以及已经归属于某个 `.app` 应用包的辅助项
                if execPath.hasPrefix("/System/")
                    || execPath.hasPrefix("/usr/bin/")
                    || execPath.hasPrefix("/bin/")
                    || execPath.hasPrefix("/sbin/")
                    || execPath.hasPrefix("/Library/Apple/")
                {
                    continue
                }
                if outerAppBundlePath(from: execPath) != nil { continue }

                let processName = URL(fileURLWithPath: execPath).lastPathComponent
                guard !processName.isEmpty else { continue }
                let id = "cli:\(processName.lowercased())"

                // 若同进程名存在多处注册，优先保留系统级 Daemon 记录
                if let existing = byID[id], existing.isSystemDaemon && !isDaemon {
                    continue
                }
                byID[id] = RegisteredLaunchService(
                    id: id,
                    label: label,
                    processName: processName,
                    executablePath: execPath,
                    isSystemDaemon: isDaemon,
                    isRunning: false
                )
            }
        }

        return byID.values.sorted {
            $0.processName.localizedCaseInsensitiveCompare($1.processName) == .orderedAscending
        }
    }

    /// 枚举当前用户进程，并按需识别符合条件的第三方 `root` 守护进程（如 LaunchDaemon 与手动关注的 CLI 进程）。
    ///
    /// - Parameters:
    ///   - trackedProcessNamesLower: 已注册独立后台服务及手动关注 CLI 进程的小写名集合。
    ///   - queryRootMetricsWithPS: 是否对命中的 root 进程调用一次轻量 `/bin/ps` 补采真实 CPU 与内存。
    /// - Returns: 按 PID 索引的进程采样字典。
    fileprivate static func captureProcesses(
        trackedProcessNamesLower: Set<String>,
        queryRootMetricsWithPS: Bool
    ) -> [Int32: RawProcessSample] {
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

        // 记录命中第三方应用或已注册守护进程的 root PID，供后面单次批量 `/bin/ps` 补采
        var rootCandidates: [(pid: Int32, path: String, name: String)] = []
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        // ***** 第二步：采集当前用户进程，并筛选需要补采的第三方 root 进程 *****
        for index in 0..<actualCount {
            let pid = pids[index]
            if pid <= 0 { continue }

            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard pathLen > 0 else { continue }
            let executablePath = String(cString: pathBuffer)
            let processName = URL(fileURLWithPath: executablePath).lastPathComponent

            var bsdInfo = proc_bsdinfo()
            let bsdSize = proc_pidinfo(
                pid,
                PROC_PIDTBSDINFO,
                0,
                &bsdInfo,
                Int32(MemoryLayout<proc_bsdinfo>.stride)
            )

            if bsdSize > 0 && bsdInfo.pbi_uid == currentUID {
                var rusage = rusage_info_v4()
                let rusageResult = withUnsafeMutablePointer(to: &rusage) { ptr in
                    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                        proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
                    }
                }
                if rusageResult != 0 { continue }

                let totalMachTicks = rusage.ri_user_time &+ rusage.ri_system_time
                let cpuNs = Double(totalMachTicks) * machTimeToNanoseconds
                result[pid] = RawProcessSample(
                    pid: pid,
                    executablePath: executablePath,
                    processName: processName,
                    isRootOwned: false,
                    memoryBytes: rusage.ri_phys_footprint,
                    cpuTimeNanoseconds: cpuNs,
                    directCPUPercent: nil
                )
            } else {
                // 非当前用户（通常为 root）：仅保留第三方 LaunchDaemon / 手动关注进程 / 第三方 .app 内部提权组件
                if isAppleSystemExecutablePath(executablePath) { continue }
                let isTrackedDaemon = trackedProcessNamesLower.contains(processName.lowercased())
                let isInsideThirdPartyApp = (outerAppBundlePath(from: executablePath) != nil)
                if isTrackedDaemon || isInsideThirdPartyApp {
                    rootCandidates.append((pid: pid, path: executablePath, name: processName))
                }
            }
        }

        // ***** 第三步：对少量命中的第三方 root 进程执行单次轻量 `/bin/ps` 补采 CPU 与 RSS *****
        if !rootCandidates.isEmpty {
            let psMetrics = queryRootMetricsWithPS
                ? capturePSMetrics(for: rootCandidates.map(\.pid))
                : [:]
            for item in rootCandidates {
                let metric = psMetrics[item.pid]
                result[item.pid] = RawProcessSample(
                    pid: item.pid,
                    executablePath: item.path,
                    processName: item.name,
                    isRootOwned: true,
                    memoryBytes: metric?.memoryBytes ?? 0,
                    cpuTimeNanoseconds: nil,
                    directCPUPercent: metric?.cpuPercent ?? 0.0
                )
            }
        }

        return result
    }

    /// 针对少量 root 守护进程 PID 调用一次 `/bin/ps -p` 读取 `%cpu` 与 `rss`（系统自带 setuid，免管理员密码）。
    ///
    /// - Parameter pids: 需要补采的 PID 列表。
    /// - Returns: 按 PID 索引的 `(cpuPercent, memoryBytes)` 字典。
    private static func capturePSMetrics(for pids: [Int32]) -> [Int32: (cpuPercent: Double, memoryBytes: UInt64)] {
        guard !pids.isEmpty else { return [:] }
        let pidArg = pids.map(String.init).joined(separator: ",")

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", pidArg, "-o", "pid=,%cpu=,rss="]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8) else { return [:] }

            var metrics: [Int32: (Double, UInt64)] = [:]
            for line in output.split(separator: "\n") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 3,
                      let pid = Int32(parts[0]),
                      let cpu = Double(parts[1]),
                      let rssKB = UInt64(parts[2])
                else {
                    continue
                }
                metrics[pid] = (cpu, rssKB * 1024)
            }
            return metrics
        } catch {
            return [:]
        }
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

    private static func isAppleSystemExecutablePath(_ path: String) -> Bool {
        path.hasPrefix("/System/")
            || path.hasPrefix("/usr/")
            || path.hasPrefix("/bin/")
            || path.hasPrefix("/sbin/")
            || path.hasPrefix("/Library/Apple/")
    }
}

/// 核心全局应用托盘、第三方后台守护服务与单进程异常耗电监控引擎。
@MainActor
final class ProcessMonitor: ObservableObject {
    @Published var watchedItems: [WatchedItem] = []
    @Published var settings: MonitorSettings = MonitorSettings()

    /// 置顶关注区（包含运行中与已退出置灰项）
    @Published private(set) var watchedSnapshots: [ProcessGroupSnapshot] = []
    /// 全部未关注的运行中第三方应用及独立后台守护进程（统一展示）
    @Published private(set) var otherRunningApps: [ProcessGroupSnapshot] = []
    /// 磁盘上已注册的全部独立第三方 LaunchDaemon / LaunchAgent（供 `+` 页一键勾选，含未运行项）
    @Published private(set) var registeredLaunchServices: [RegisteredLaunchService] = []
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
    private var lastRootPSSampleAt: Date = .distantPast
    private var cachedRootMetrics: [Int32: (cpu: Double, mem: UInt64)] = [:]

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
        refreshRegisteredLaunchServices()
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

    /// 重新扫描磁盘上已注册的独立第三方 LaunchDaemon / LaunchAgent 列表。
    func refreshRegisteredLaunchServices() {
        registeredLaunchServices = ProcessScanner.discoverStandaloneLaunchServices()
    }

    /// 立即执行一次全量采样（CPU / GPU / RAM + 独立后台守护服务）并更新界面与桌面小组件快照。
    ///
    /// - Parameter forceWidgetReload: 是否强制触发 WidgetKit 重载。
    func sampleNow(forceWidgetReload: Bool = false) {
        let now = Date()
        if forceWidgetReload {
            refreshRegisteredLaunchServices()
        }

        // 汇总所有需要识别的独立守护进程名（已注册 LaunchDaemon/Agent + 用户手动添加的 CLI 进程）
        var trackedNamesLower = Set(registeredLaunchServices.map { $0.processName.lowercased() })
        for item in watchedItems where item.kind == .cliProcess {
            trackedNamesLower.insert((item.processName ?? item.name).lowercased())
        }

        // 对 root 进程的 `/bin/ps` 补采做节流：面板展开时每 3 秒，收起时每 5 秒（或强制刷新时立即采）
        let psInterval: TimeInterval = isPopoverOpen ? 3.0 : 5.0
        let shouldQueryRootPS = forceWidgetReload || now.timeIntervalSince(lastRootPSSampleAt) >= psInterval
        if shouldQueryRootPS {
            lastRootPSSampleAt = now
        }

        let currentRaw = ProcessScanner.captureProcesses(
            trackedProcessNamesLower: trackedNamesLower,
            queryRootMetricsWithPS: shouldQueryRootPS
        )
        // 仅当用户勾选展示 GPU 或按 GPU 排序时才执行 IOKit 扫描；否则跳过以节约 CPU 与内核开销
        let shouldSampleGPU = settings.shouldSampleGPU
        let currentGPU: [Int32: UInt64] = shouldSampleGPU
            ? ProcessScanner.capturePerPIDGPUTimeNanoseconds()
            : [:]
        let runningApps = NSWorkspace.shared.runningApplications

        // ***** 第一步：计算本周期每 PID 的 CPU% 与 GPU%，并复用未到补采周期的 root 指标缓存 *****
        let deltaWallSeconds: Double? = previousSampleDate.map { now.timeIntervalSince($0) }
        var perPIDCPU: [Int32: Double] = [:]
        var perPIDGPU: [Int32: Double] = [:]
        var effectiveMemoryByPID: [Int32: UInt64] = [:]

        if shouldQueryRootPS {
            var nextCache: [Int32: (Double, UInt64)] = [:]
            for (pid, sample) in currentRaw where sample.isRootOwned {
                nextCache[pid] = (sample.directCPUPercent ?? 0.0, sample.memoryBytes)
            }
            cachedRootMetrics = nextCache
        }

        for (pid, sample) in currentRaw {
            if sample.isRootOwned {
                if shouldQueryRootPS {
                    perPIDCPU[pid] = sample.directCPUPercent ?? 0.0
                    effectiveMemoryByPID[pid] = sample.memoryBytes
                } else if let cached = cachedRootMetrics[pid] {
                    perPIDCPU[pid] = cached.cpu
                    effectiveMemoryByPID[pid] = cached.mem
                } else {
                    perPIDCPU[pid] = 0.0
                    effectiveMemoryByPID[pid] = 0
                }
            } else {
                effectiveMemoryByPID[pid] = sample.memoryBytes
                if let dt = deltaWallSeconds, dt > 0.2,
                   let currNs = sample.cpuTimeNanoseconds,
                   let prev = previousSamples[pid],
                   let prevNs = prev.cpuTimeNanoseconds,
                   sample.executablePath == prev.executablePath {
                    let deltaCpuNs = max(0.0, currNs - prevNs)
                    perPIDCPU[pid] = (deltaCpuNs / (dt * 1_000_000_000.0)) * 100.0
                }
            }
        }

        if shouldSampleGPU {
            if let dt = deltaWallSeconds, dt > 0.2 {
                let dtNs = dt * 1_000_000_000.0
                for (pid, gpuNs) in currentGPU {
                    if let prevGpuNs = previousGPUTimes[pid], gpuNs >= prevGpuNs {
                        perPIDGPU[pid] = (Double(gpuNs - prevGpuNs) / dtNs) * 100.0
                    }
                }
            }
            previousGPUTimes = currentGPU
        } else if !previousGPUTimes.isEmpty {
            previousGPUTimes.removeAll()
        }
        previousSamples = currentRaw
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

        // ***** 第三步：将底层进程按外层 `.app` 或独立进程名分组聚合 *****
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

        // 更新已注册独立 LaunchDaemon / LaunchAgent 的实时存活状态（供 `+` 页展示）
        registeredLaunchServices = registeredLaunchServices.map { svc in
            var copy = svc
            copy.isRunning = !(groupedCLIByName[svc.processName.lowercased()]?.isEmpty ?? true)
            return copy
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

            let totalMem = samples.reduce(UInt64(0)) { $0 &+ (effectiveMemoryByPID[$1.pid] ?? 0) }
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
                isRootOwned: false,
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

        // ***** 第四步：构建置顶关注区（含已退出置灰项）与全部其他运行中应用/独立守护服务 *****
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
                            isRootOwned: false,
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
                let totalMem = samples.reduce(UInt64(0)) { $0 &+ (effectiveMemoryByPID[$1.pid] ?? 0) }
                var totalCPU = 0.0
                var totalGPU = 0.0
                for s in samples {
                    totalCPU += perPIDCPU[s.pid] ?? 0.0
                    totalGPU += perPIDGPU[s.pid] ?? 0.0
                }
                let pids = samples.map(\.pid).sorted()
                let isRoot = !samples.isEmpty && samples.allSatisfy(\.isRootOwned)
                matchedRunningIDs.insert(item.id)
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
                        isRootOwned: isRoot,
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

        // 未关注的运行中项 = 全部未关注运行中第三方 `.app` + 全部未关注的运行中独立第三方 LaunchDaemon / LaunchAgent
        var rawOthers: [ProcessGroupSnapshot] = runningAppSnapshotsByPath.values.filter {
            $0.isRunning && !matchedRunningIDs.contains($0.id) && !watchedIDSet.contains($0.id)
        }

        for svc in registeredLaunchServices where svc.isRunning {
            guard !watchedIDSet.contains(svc.id) && !matchedRunningIDs.contains(svc.id) else { continue }
            let samples = groupedCLIByName[svc.processName.lowercased()] ?? []
            guard !samples.isEmpty else { continue }
            let totalMem = samples.reduce(UInt64(0)) { $0 &+ (effectiveMemoryByPID[$1.pid] ?? 0) }
            var totalCPU = 0.0
            var totalGPU = 0.0
            for s in samples {
                totalCPU += perPIDCPU[s.pid] ?? 0.0
                totalGPU += perPIDGPU[s.pid] ?? 0.0
            }
            let pids = samples.map(\.pid).sorted()
            let isRoot = samples.allSatisfy(\.isRootOwned)
            rawOthers.append(
                ProcessGroupSnapshot(
                    id: svc.id,
                    name: svc.processName,
                    kind: .cliProcess,
                    bundleIdentifier: nil,
                    appPath: nil,
                    processName: svc.processName,
                    isRunning: true,
                    isWatched: false,
                    isRootOwned: isRoot,
                    primaryPID: pids.first,
                    pids: pids,
                    processCount: pids.count,
                    memoryBytes: totalMem,
                    cpuPercent: totalCPU,
                    gpuPercent: totalGPU,
                    hottestProcessName: svc.processName,
                    hottestProcessCPU: totalCPU
                )
            )
        }

        // ***** 第五步：执行单进程异常高 CPU 哨兵检测（含菜单栏时长与通知独立时长，覆盖第三方 root 守护进程） *****
        var alertCandidates: [ProcessGroupSnapshot] = Array(runningAppSnapshotsByPath.values)
        for (cliKey, samples) in groupedCLIByName {
            guard let first = samples.first, !isAppleSystemPath(first.executablePath) else { continue }
            var totalCPU = 0.0
            var totalGPU = 0.0
            let totalMem = samples.reduce(UInt64(0)) { $0 &+ (effectiveMemoryByPID[$1.pid] ?? 0) }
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
                        isRootOwned: samples.allSatisfy(\.isRootOwned),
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

        watchedSnapshots = Self.sortWatched(rawWatched, by: settings.sortOption)
        otherRunningApps = Self.sortRunning(rawOthers, by: settings.sortOption)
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

    /// 按当前选定维度对未关注的运行中应用与守护进程排序（手动模式下按名称静止排列，避免数值刷新导致条目跳动）。
    ///
    /// - Parameters:
    ///   - items: 运行中应用/服务快照数组。
    ///   - option: 目标排序维度。
    /// - Returns: 排序后的快照数组。
    static func sortRunning(_ items: [ProcessGroupSnapshot], by option: SortOption) -> [ProcessGroupSnapshot] {
        let effectiveOption: SortOption = (option == .manual) ? .name : option
        return items.sorted { compareResourceMetric($0, $1, by: effectiveOption) }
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
        case .name:
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    // ***** 关注列表、手动排序与设置管理 *****

    /// 切换指定应用或守护进程的关注状态（置顶/取消置顶）。
    ///
    /// - Parameter snapshot: 目标应用或服务快照。
    func toggleWatch(_ snapshot: ProcessGroupSnapshot) {
        if watchedItems.contains(where: { $0.id == snapshot.id }) {
            removeFromWatchlist(id: snapshot.id)
        } else {
            addToWatchlist(snapshot)
        }
    }

    /// 将某个应用或服务快照加入置顶关注列表。
    ///
    /// - Parameter snapshot: 当前运行中的应用或服务快照。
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

    /// 将已注册的独立第三方 LaunchDaemon / LaunchAgent 加入置顶关注列表（即使当前未运行）。
    ///
    /// - Parameter service: 扫描到的已注册后台服务。
    func addRegisteredServiceToWatchlist(_ service: RegisteredLaunchService) {
        addCLIProcessToWatchlist(processName: service.processName, displayName: service.processName)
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

    /// 添加命令行或守护进程到关注列表。
    ///
    /// - Parameters:
    ///   - processName: 进程名（如 `"ollama"`、`"frpc"`）。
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

    /// 通过拖拽将指定关注项移动到目标关注项的位置，并自动切换为手动排序保存。
    ///
    /// - Parameters:
    ///   - sourceID: 被拖拽的关注项 ID。
    ///   - targetID: 放置目标关注项 ID。
    func reorderWatchedItem(from sourceID: String, to targetID: String) {
        guard sourceID != targetID,
              let fromIndex = watchedItems.firstIndex(where: { $0.id == sourceID }),
              let toIndex = watchedItems.firstIndex(where: { $0.id == targetID })
        else {
            return
        }
        let moved = watchedItems.remove(at: fromIndex)
        watchedItems.insert(moved, at: toIndex)
        if settings.sortOption != .manual {
            settings.sortOption = .manual
        }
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
        settings.panelListHeight = min(760.0, max(220.0, settings.panelListHeight))
        persistState()
        watchedSnapshots = Self.sortWatched(watchedSnapshots, by: settings.sortOption)
        otherRunningApps = Self.sortRunning(otherRunningApps, by: settings.sortOption)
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

    /// 优雅退出指定应用或当前用户的后台进程。
    ///
    /// - Parameter snapshot: 目标进程组快照。
    func quit(_ snapshot: ProcessGroupSnapshot) {
        guard !snapshot.isRootOwned else { return }
        terminateGroup(appPath: snapshot.appPath, pids: snapshot.pids, force: false)
    }

    /// 强制结束指定应用或当前用户的后台进程（用于无响应或单核卡死的异常进程）。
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
        guard let appPath = snapshot.appPath, !snapshot.isRootOwned else { return }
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
