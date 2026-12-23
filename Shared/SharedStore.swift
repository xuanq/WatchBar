import Darwin
import Foundation
import OSLog
import WidgetKit

/// 主 App 与桌面小组件共享的数据存储层（使用真实用户目录下的 `Library/Application Support/WatchBar`）。
///
/// 主 App 以非沙盒方式读写状态与快照；WidgetKit 扩展在沙盒内通过只读路径权限直接读取快照，
/// 避免本地 Ad-hoc 签名下 App Group 容器被系统拒绝写入的问题。
enum SharedStore {
    static let widgetKind = "WatchBarStatusWidget"

    private static let stateFileName = "watchbar_state.json"
    private static let widgetSnapshotFileName = "widget_snapshot.json"
    private static let logger = Logger(subsystem: "local.watchbar.app", category: "SharedStore")

    struct PersistedState: Codable {
        var watchedItems: [WatchedItem]
        var settings: MonitorSettings
    }

    /// 获取当前登录用户的真实主目录（在沙盒 Widget 扩展内也能解析出 `/Users/<user>` 而非容器路径）。
    ///
    /// - Returns: 真实用户主目录 URL。
    static func realUserHomeURL() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// 返回共享数据目录路径：`<realHome>/Library/Application Support/WatchBar`。
    ///
    /// - Parameter createIfNeeded: 写入端传 `true` 以自动建目录，只读端（Widget）传 `false`。
    /// - Returns: 共享数据目录 URL。
    static func dataDirectoryURL(createIfNeeded: Bool) -> URL {
        let dir = realUserHomeURL()
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("WatchBar", isDirectory: true)

        if createIfNeeded {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                logger.error("创建数据目录失败 (\(dir.path, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }
        }
        return dir
    }

    /// 读取持久化保存的关注列表与监控设置。
    ///
    /// - Returns: 已保存的状态；首次启动无文件时返回 `nil`。
    static func loadState() -> PersistedState? {
        let url = dataDirectoryURL(createIfNeeded: false).appendingPathComponent(stateFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(PersistedState.self, from: data)
        } catch {
            logger.error("读取配置失败 (\(url.path, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 保存关注列表与监控设置到本地目录。
    ///
    /// - Parameters:
    ///   - watchedItems: 当前关注列表。
    ///   - settings: 当前监控设置。
    static func saveState(watchedItems: [WatchedItem], settings: MonitorSettings) {
        let url = dataDirectoryURL(createIfNeeded: true).appendingPathComponent(stateFileName)
        let state = PersistedState(watchedItems: watchedItems, settings: settings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("保存配置失败 (\(url.path, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 写入最新快照并按需主动通知 WidgetKit 刷新桌面小组件。
    ///
    /// - Parameters:
    ///   - snapshot: 最新的小组件展示快照。
    ///   - reloadWidget: 是否立即触发 `WidgetCenter.shared.reloadTimelines`。
    static func saveWidgetSnapshot(_ snapshot: WidgetSnapshot, reloadWidget: Bool) {
        let url = dataDirectoryURL(createIfNeeded: true).appendingPathComponent(widgetSnapshotFileName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("写入小组件快照失败 (\(url.path, privacy: .public)): \(error.localizedDescription, privacy: .public)")
        }
        if reloadWidget {
            WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        }
    }

    /// 供桌面小组件读取最近一次主 App 写入的快照。
    ///
    /// - Returns: 最新快照；未找到文件时返回 `nil`。
    static func loadWidgetSnapshot() -> WidgetSnapshot? {
        let url = dataDirectoryURL(createIfNeeded: false).appendingPathComponent(widgetSnapshotFileName)
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(WidgetSnapshot.self, from: data)
        } catch {
            logger.error("读取小组件快照失败 (\(url.path, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
