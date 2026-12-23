import AppKit
import SwiftUI

/// WatchBar 应用入口：以轻量状态图标驻留菜单栏，并在出现异常高占用进程时动态点名告警。
@main
struct WatchBarApp: App {
    @StateObject private var monitor = ProcessMonitor()

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanelView(monitor: monitor)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        if !monitor.activeAlerts.isEmpty {
            alertMenuBarLabel
        } else {
            idleMenuBarLabel
        }
    }

    // ***** 正常态菜单栏展示 *****

    @ViewBuilder
    private var idleMenuBarLabel: some View {
        let iconName = monitor.hasStoppedWatchedService
            ? "exclamationmark.circle.fill"
            : "waveform.path.ecg.rectangle"

        switch monitor.settings.menuBarIdleStyle {
        case .iconOnly:
            if monitor.hasStoppedWatchedService {
                Image(systemName: iconName)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .orange)
            } else {
                Image(systemName: iconName)
            }
        case .watchedCount:
            HStack(spacing: 3) {
                if monitor.hasStoppedWatchedService {
                    Image(systemName: iconName)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .orange)
                } else {
                    Image(systemName: iconName)
                }
                Text("\(monitor.runningWatchedCount)/\(monitor.totalWatchedCount)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
            }
        }
    }

    // ***** 异常高 CPU 告警态动态展示 *****

    @ViewBuilder
    private var alertMenuBarLabel: some View {
        switch monitor.settings.menuBarAlertLayout {
        case .carousel:
            if let current = monitor.currentCarouselAlert {
                HStack(spacing: 4) {
                    alertBadgeItem(current)
                    if monitor.activeAlerts.count > 1 {
                        Text("(+\(monitor.activeAlerts.count - 1))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                }
            }
        case .topOne:
            if let first = monitor.activeAlerts.first {
                alertBadgeItem(first)
            }
        case .all:
            let visible = Array(monitor.activeAlerts.prefix(3))
            HStack(spacing: 6) {
                ForEach(visible) { alert in
                    alertBadgeItem(alert)
                }
                if monitor.activeAlerts.count > 3 {
                    Text("+\(monitor.activeAlerts.count - 3)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private func alertBadgeItem(_ alert: HighCPUAlert) -> some View {
        HStack(spacing: 3) {
            switch monitor.settings.menuBarAlertDisplay {
            case .nameAndPercent:
                Image(systemName: "flame.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.red)
                Text("\(shortName(alert.name)) \(ResourceFormatter.cpu(alert.cpuPercent))")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            case .iconAndPercent:
                if let icon = menuBarAppIcon(at: alert.appPath) {
                    Image(nsImage: icon)
                } else {
                    Image(systemName: "flame.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.red)
                }
                Text(ResourceFormatter.cpu(alert.cpuPercent))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
        }
    }

    private func menuBarAppIcon(at appPath: String?) -> NSImage? {
        guard let appPath, FileManager.default.fileExists(atPath: appPath) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: appPath)
        let resized = NSImage(size: NSSize(width: 15, height: 15))
        resized.lockFocus()
        icon.draw(in: NSRect(x: 0, y: 0, width: 15, height: 15))
        resized.unlockFocus()
        resized.isTemplate = false
        return resized
    }

    /// 截断过长的应用名，避免异常告警时挤占过多菜单栏宽度。
    ///
    /// - Parameter name: 原始应用名。
    /// - Returns: 最多 8 个字符的紧凑展示名。
    private func shortName(_ name: String) -> String {
        if name.count <= 8 { return name }
        return String(name.prefix(7)) + "…"
    }
}
