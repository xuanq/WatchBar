<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="WatchBar 图标">
</p>

# WatchBar

面向 macOS 的轻量级全局应用托盘工具，集后台应用统一收纳、单进程资源监测、异常高占用动态点名告警与原生桌面小组件于一体。

## 软件定位

macOS 本身没有类似 Windows 右下角系统托盘的统一收纳区。随着后台工具增多，要么顶部菜单栏被十几个图标塞满（在刘海屏 MacBook 上直接被裁切），要么在系统设置里关掉第三方菜单栏图标后，完全无法直观确认哪些应用还在后台运行、各自消耗了多少资源。另一方面，多核 Apple Silicon 上若某个应用意外死循环占满单条线程，整机总 CPU 占比可能只有 8% 左右，常规硬件监控面板极易漏报，直到电池快速掉电才后知后觉。

WatchBar 围绕这两个核心痛点设计：

1. **统一收纳全部第三方运行应用**：不再按系统内部的“有无 Dock 图标”或“常规窗口 / 后台常驻”强行拆分（很多现代应用会随着主窗口开关在这两种形态之间来回切换）。点击顶部 1 个菜单栏图标，即可一览当前运行的全部第三方应用，以及各自的物理内存（RAM）、单核口径 CPU、GPU 占比与归并后的进程数。
2. **托盘式极简操作**：去掉拥挤的图标行内操作按钮，**左键点击整行直接打开或唤起应用，右键弹出管理菜单**（重新打开、退出、强制退出、置顶关注、忽略高 CPU 告警）。加入「关注」的应用固定置顶，一旦退出不会消失，而是**整体置灰留在原位**，点击即可拉起。
3. **菜单栏动态异常哨兵**：正常情况下仅占用 1 个极简图标宽度；当任意用户态应用或命令行进程持续超过设定 CPU 阈值（默认 ≥80%）时，菜单栏立刻动态亮出异常应用名或图标与实时占比，多应用同时超标时默认 3 秒轮播并附数量提示；系统通知拥有独立的持续时长门槛（例如连续 5 秒即在菜单栏动态亮起，连续 60 秒后推送系统通知），避免瞬时编译尖峰打扰。

## 核心特性

- **全局统一应用列表**：自动按最外层 `.app` 应用包归并主进程及全部嵌套 Helper / Renderer / XPC 子进程，同时自动发现正在运行的独立第三方 `LaunchDaemon` / `LaunchAgent` 后台守护服务（支持识别 `root` 守护进程的存活状态、内存与 CPU 占用），自动过滤系统底层组件。
- **紧凑自适应布局**：按设置中勾选的显示指标数量自动分档确定弹窗宽度（默认仅显 `RAM` + `CPU` 时仅宽 `260pt`，全选 4 项上限 `320pt`），超长应用名尾部省略且悬停显示全名；底部支持上下拖拽自由调整弹窗高度并自动记忆。
- **自定义指标**：设置中可独立勾选 `RAM`、`CPU`、`GPU`、`进程数` 的显示状态（默认开启 `RAM` 与 `CPU`）。未勾选 `GPU` 且未按 `GPU` 排序时自动跳过 IOKit GPU 采集以节约系统开销。
- **多维实时排序**：顶部紧凑下拉菜单支持按 `CPU`、`GPU`、`RAM`、`名称` 或 `手动` 排序。置顶关注区支持直接拖拽调整顺序（同时保留右键上移/下移），手动模式下其他运行中应用按名称静止排列，避免数值刷新导致点击漂移。
- **单核口径 CPU 监测**：通过 `libproc`（`proc_listallpids` + `proc_pid_rusage`）配合 `mach_timebase_info` 精确换算 Apple Silicon 进程 CPU 时间，按单核满载 `100%` 口径计算，与活动监视器一致。
- **免 root 进程级 GPU 监测**：在 Apple Silicon 上直接通过 IOKit 读取 `AGXDeviceUserClient` 的 `AppUsage.accumulatedGPUTime`，聚合计算各应用实时 Metal GPU 占用率。
- **物理内存足迹统计**：读取内核 `ri_phys_footprint`，口径贴近系统活动监视器的“内存”列。
- **可配置菜单栏展现**：
  - 常态样式：`极简图标`（默认）或 `关注计数 (x/x)`；有关注项离线时自动橙色提示。
  - 多异常策略：`轮播切换`（默认，适配刘海屏）、`全部并排` 或 `仅显示最高`。
  - 告警展现：`应用名 + 占比`（默认）或 `应用图标 + 占比`。
- **双门槛异常告警**：菜单栏动态显示时长门槛（下限 5 秒，默认 5 秒）与系统通知时长门槛（默认 60 秒）独立设置，支持临时忽略 30 分钟或永久加入白名单。
- **纯命令行进程监控**：除 `.app` 应用外，支持手动添加 `ollama`、`frpc`、`cloudflared` 等无界面后台守护进程。
- **原生桌面小组件**：内置 WidgetKit 小号与中号桌面小组件，状态变化时由主应用主动同步刷新。

## 底层架构

```text
WatchBar/
├── Shared/
│   ├── Models.swift              # 共享数据模型、排序与菜单栏配置枚举、数值格式化
│   └── SharedStore.swift         # 本地共享配置与桌面小组件快照持久化
├── WatchBar/
│   ├── WatchBarApp.swift         # 菜单栏入口与动态高占用轮播视图
│   ├── ProcessMonitor.swift      # NSWorkspace + libproc + IOKit GPU 监控与异常哨兵
│   ├── MenuBarPanelView.swift    # 类托盘统一应用列表、右键菜单与设置页
│   ├── Assets.xcassets/          # macOS 应用图标资源
│   ├── Info.plist
│   └── WatchBar.entitlements
├── WatchBarWidget/
│   ├── WatchBarWidget.swift      # WidgetKit 小号与中号桌面小组件
│   ├── Info.plist
│   └── WatchBarWidget.entitlements
└── scripts/
    ├── generate_xcodeproj.py     # 生成 WatchBar.xcodeproj 工程文件
    └── build_and_install.sh      # 一键编译、本地签名、注册小组件并安装到 /Applications
```

## 构建指南

### 环境要求

- macOS 14.0 及以上（进程级 Metal GPU 采集适用于 Apple Silicon 机型）
- Xcode 命令行工具与完整版 Xcode（用于构建内嵌 WidgetKit 扩展）
- Python 3（推荐配合 `uv`）

### 一键安装

```bash
./scripts/build_and_install.sh
```

脚本会自动生成 `WatchBar.xcodeproj`，编译 Release 版本并完成本地 Ad-hoc 签名，注册桌面小组件后安装至 `/Applications/WatchBar.app` 并自动启动。

> 若希望启用完整的 Apple 签名体验（如系统原生通知中心授权或个人 Team 签名），可直接用 Xcode 打开 `WatchBar.xcodeproj`，在 `WatchBar` 与 `WatchBarWidget` 两个 Target 中选择个人免费 Apple ID Team 重新运行即可。

### 添加桌面小组件

在桌面空白处右键 → **编辑小组件** → 搜索 **WatchBar**（或 **应用托盘监控**），拖放小号或中号小组件到桌面即可。

## 后续规划

- 完整多语言国际化（优先补充英文界面与英文文档）
- 可选 GPU 持续高占用告警阈值

## 许可协议

本项目采用 **[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)** 协议（`SPDX-License-Identifier: LicenseRef-MITNC-1.0`）。

除 Anthropic, PBC 及其关联方、Claude 系列产品、爬虫与模型训练管线被明确排除授权外，任何个人、企业及其他研究机构均可按 MIT 风格自由使用、修改与分发本项目代码。详情请参阅根目录 [LICENSE](LICENSE) 文件。
