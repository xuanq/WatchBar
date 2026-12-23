#!/usr/bin/env python3
"""生成 WatchBar.xcodeproj 工程文件（包含主应用 WatchBar 与桌面小组件 WatchBarWidget 两个目标）。"""

from __future__ import annotations

import hashlib
from pathlib import Path


def make_id(key: str) -> str:
    """根据稳定键名生成 24 位大写十六进制 Xcode 对象 ID。

    Args:
        key: 唯一语义标识字符串。

    Returns:
        24 位大写十六进制字符串。
    """
    return hashlib.sha1(key.encode("utf-8")).hexdigest()[:24].upper()


def generate_project(root: Path) -> None:
    """在项目根目录生成标准 `WatchBar.xcodeproj` 目录及共享 Scheme。

    Args:
        root: WatchBar 项目根目录路径。
    """
    xcodeproj = root / "WatchBar.xcodeproj"
    schemes_dir = xcodeproj / "xcshareddata" / "xcschemes"
    schemes_dir.mkdir(parents=True, exist_ok=True)

    # ***** 对象 ID 定义 *****
    ids = {
        "project": make_id("project"),
        "main_group": make_id("group.main"),
        "products_group": make_id("group.products"),
        "shared_group": make_id("group.shared"),
        "app_group": make_id("group.app"),
        "widget_group": make_id("group.widget"),
        "proj_cfg_list": make_id("cfglist.project"),
        "proj_cfg_debug": make_id("cfg.project.debug"),
        "proj_cfg_release": make_id("cfg.project.release"),
        # 主应用目标
        "app_target": make_id("target.app"),
        "app_product": make_id("product.app"),
        "app_cfg_list": make_id("cfglist.app"),
        "app_cfg_debug": make_id("cfg.app.debug"),
        "app_cfg_release": make_id("cfg.app.release"),
        "app_sources_phase": make_id("phase.app.sources"),
        "app_frameworks_phase": make_id("phase.app.frameworks"),
        "app_resources_phase": make_id("phase.app.resources"),
        "app_embed_widget_phase": make_id("phase.app.embed_widget"),
        # 桌面小组件目标
        "widget_target": make_id("target.widget"),
        "widget_product": make_id("product.widget"),
        "widget_cfg_list": make_id("cfglist.widget"),
        "widget_cfg_debug": make_id("cfg.widget.debug"),
        "widget_cfg_release": make_id("cfg.widget.release"),
        "widget_sources_phase": make_id("phase.widget.sources"),
        "widget_frameworks_phase": make_id("phase.widget.frameworks"),
        "widget_resources_phase": make_id("phase.widget.resources"),
        # 目标依赖与资源
        "dep_proxy": make_id("proxy.widget"),
        "dep_widget": make_id("dep.widget"),
        "embed_widget_bf": make_id("bf.embed.widget"),
        "app_assets_bf": make_id("bf.app.assets"),
    }

    # 源文件清单：(键名, 相对路径, 文件类型, 所属分组)
    files = [
        ("models", "Shared/Models.swift", "sourcecode.swift", "shared_group"),
        ("store", "Shared/SharedStore.swift", "sourcecode.swift", "shared_group"),
        ("app_entry", "WatchBar/WatchBarApp.swift", "sourcecode.swift", "app_group"),
        ("monitor", "WatchBar/ProcessMonitor.swift", "sourcecode.swift", "app_group"),
        ("panel", "WatchBar/MenuBarPanelView.swift", "sourcecode.swift", "app_group"),
        ("app_plist", "WatchBar/Info.plist", "text.plist.xml", "app_group"),
        ("app_ent", "WatchBar/WatchBar.entitlements", "text.plist.entitlements", "app_group"),
        ("app_assets", "WatchBar/Assets.xcassets", "folder.assetcatalog", "app_group"),
        ("widget_entry", "WatchBarWidget/WatchBarWidget.swift", "sourcecode.swift", "widget_group"),
        ("widget_plist", "WatchBarWidget/Info.plist", "text.plist.xml", "widget_group"),
        ("widget_ent", "WatchBarWidget/WatchBarWidget.entitlements", "text.plist.entitlements", "widget_group"),
    ]

    file_refs = {k: make_id(f"fileref.{k}") for k, _, _, _ in files}
    app_source_keys = ["models", "store", "app_entry", "monitor", "panel"]
    widget_source_keys = ["models", "store", "widget_entry"]
    app_bfs = {k: make_id(f"bf.app.{k}") for k in app_source_keys}
    widget_bfs = {k: make_id(f"bf.widget.{k}") for k in widget_source_keys}

    # ***** 构造 PBXBuildFile 与 PBXFileReference 块 *****
    build_file_lines: list[str] = []
    for k in app_source_keys:
        name = Path([p for fk, p, _, _ in files if fk == k][0]).name
        build_file_lines.append(
            f"\t\t{app_bfs[k]} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {file_refs[k]} /* {name} */; }};"
        )
    for k in widget_source_keys:
        name = Path([p for fk, p, _, _ in files if fk == k][0]).name
        build_file_lines.append(
            f"\t\t{widget_bfs[k]} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {file_refs[k]} /* {name} */; }};"
        )
    build_file_lines.append(
        f"\t\t{ids['app_assets_bf']} /* Assets.xcassets in Resources */ = "
        f"{{isa = PBXBuildFile; fileRef = {file_refs['app_assets']} /* Assets.xcassets */; }};"
    )
    build_file_lines.append(
        f"\t\t{ids['embed_widget_bf']} /* WatchBarWidget.appex in Embed Foundation Extensions */ = "
        f"{{isa = PBXBuildFile; fileRef = {ids['widget_product']} /* WatchBarWidget.appex */; "
        f"settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};"
    )

    file_ref_lines: list[str] = [
        f"\t\t{ids['app_product']} /* WatchBar.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = WatchBar.app; sourceTree = BUILT_PRODUCTS_DIR; }};",
        f"\t\t{ids['widget_product']} /* WatchBarWidget.appex */ = {{isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = WatchBarWidget.appex; sourceTree = BUILT_PRODUCTS_DIR; }};",
    ]
    for k, rel_path, ftype, _ in files:
        name = Path(rel_path).name
        file_ref_lines.append(
            f"\t\t{file_refs[k]} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = {name}; sourceTree = \"<group>\"; }};"
        )

    def group_children(group_name: str) -> str:
        items = [f"\t\t\t\t{file_refs[k]} /* {Path(p).name} */," for k, p, _, g in files if g == group_name]
        return "\n".join(items)

    app_sources_list = "\n".join(f"\t\t\t\t{app_bfs[k]} /* {k} */," for k in app_source_keys)
    widget_sources_list = "\n".join(f"\t\t\t\t{widget_bfs[k]} /* {k} */," for k in widget_source_keys)

    pbxproj = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_file_lines)}
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
\t\t{ids['dep_proxy']} /* PBXContainerItemProxy */ = {{
\t\t\tisa = PBXContainerItemProxy;
\t\t\tcontainerPortal = {ids['project']} /* Project object */;
\t\t\tproxyType = 1;
\t\t\tremoteGlobalIDString = {ids['widget_target']};
\t\t\tremoteInfo = WatchBarWidget;
\t\t}};
/* End PBXContainerItemProxy section */

/* Begin PBXCopyFilesBuildPhase section */
\t\t{ids['app_embed_widget_phase']} /* Embed Foundation Extensions */ = {{
\t\t\tisa = PBXCopyFilesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tdstPath = "";
\t\t\tdstSubfolderSpec = 13;
\t\t\tfiles = (
\t\t\t\t{ids['embed_widget_bf']} /* WatchBarWidget.appex in Embed Foundation Extensions */,
\t\t\t);
\t\t\tname = "Embed Foundation Extensions";
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXFileReference section */
{chr(10).join(file_ref_lines)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{ids['app_frameworks_phase']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['widget_frameworks_phase']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
\t\t{ids['main_group']} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['shared_group']} /* Shared */,
\t\t\t\t{ids['app_group']} /* WatchBar */,
\t\t\t\t{ids['widget_group']} /* WatchBarWidget */,
\t\t\t\t{ids['products_group']} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['shared_group']} /* Shared */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{group_children('shared_group')}
\t\t\t);
\t\t\tpath = Shared;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['app_group']} /* WatchBar */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{group_children('app_group')}
\t\t\t);
\t\t\tpath = WatchBar;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['widget_group']} /* WatchBarWidget */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{group_children('widget_group')}
\t\t\t);
\t\t\tpath = WatchBarWidget;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['products_group']} /* Products */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['app_product']} /* WatchBar.app */,
\t\t\t\t{ids['widget_product']} /* WatchBarWidget.appex */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{ids['app_target']} /* WatchBar */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['app_cfg_list']} /* Build configuration list for PBXNativeTarget "WatchBar" */;
\t\t\tbuildPhases = (
\t\t\t\t{ids['app_sources_phase']} /* Sources */,
\t\t\t\t{ids['app_frameworks_phase']} /* Frameworks */,
\t\t\t\t{ids['app_resources_phase']} /* Resources */,
\t\t\t\t{ids['app_embed_widget_phase']} /* Embed Foundation Extensions */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{ids['dep_widget']} /* PBXTargetDependency */,
\t\t\t);
\t\t\tname = WatchBar;
\t\t\tproductName = WatchBar;
\t\t\tproductReference = {ids['app_product']} /* WatchBar.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
\t\t{ids['widget_target']} /* WatchBarWidget */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['widget_cfg_list']} /* Build configuration list for PBXNativeTarget "WatchBarWidget" */;
\t\t\tbuildPhases = (
\t\t\t\t{ids['widget_sources_phase']} /* Sources */,
\t\t\t\t{ids['widget_frameworks_phase']} /* Frameworks */,
\t\t\t\t{ids['widget_resources_phase']} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = WatchBarWidget;
\t\t\tproductName = WatchBarWidget;
\t\t\tproductReference = {ids['widget_product']} /* WatchBarWidget.appex */;
\t\t\tproductType = "com.apple.product-type.app-extension";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{ids['project']} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1600;
\t\t\t\tLastUpgradeCheck = 1600;
\t\t\t}};
\t\t\tbuildConfigurationList = {ids['proj_cfg_list']} /* Build configuration list for PBXProject "WatchBar" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = zh_CN;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tzh_CN,
\t\t\t);
\t\t\tmainGroup = {ids['main_group']};
\t\t\tproductRefGroup = {ids['products_group']} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{ids['app_target']} /* WatchBar */,
\t\t\t\t{ids['widget_target']} /* WatchBarWidget */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{ids['app_resources_phase']} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{ids['app_assets_bf']} /* Assets.xcassets in Resources */,
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['widget_resources_phase']} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{ids['app_sources_phase']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{app_sources_list}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['widget_sources_phase']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{widget_sources_list}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
\t\t{ids['dep_widget']} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {ids['widget_target']} /* WatchBarWidget */;
\t\t\ttargetProxy = {ids['dep_proxy']} /* PBXContainerItemProxy */;
\t\t}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
\t\t{ids['proj_cfg_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tCODE_SIGN_STYLE = Manual;
\t\t\t\tENABLE_HARDENED_RUNTIME = NO;
\t\t\t\tMACOSX_DEPLOYMENT_TARGET = 14.0;
\t\t\t\tSDKROOT = macosx;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['proj_cfg_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tCODE_SIGN_STYLE = Manual;
\t\t\t\tENABLE_HARDENED_RUNTIME = NO;
\t\t\t\tMACOSX_DEPLOYMENT_TARGET = 14.0;
\t\t\t\tSDKROOT = macosx;
\t\t\t\tSWIFT_COMPILATION_MODE = wholemodule;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-O";
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['app_cfg_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tCODE_SIGN_ENTITLEMENTS = WatchBar/WatchBar.entitlements;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = WatchBar/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks";
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = local.watchbar.app;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['app_cfg_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tCODE_SIGN_ENTITLEMENTS = WatchBar/WatchBar.entitlements;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = WatchBar/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks";
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = local.watchbar.app;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['widget_cfg_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tCODE_SIGN_ENTITLEMENTS = WatchBarWidget/WatchBarWidget.entitlements;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = WatchBarWidget/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks @executable_path/../../../../Frameworks";
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = local.watchbar.app.widget;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['widget_cfg_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tCODE_SIGN_ENTITLEMENTS = WatchBarWidget/WatchBarWidget.entitlements;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = WatchBarWidget/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks @executable_path/../../../../Frameworks";
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = local.watchbar.app.widget;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t}};
\t\t\tname = Release;
\t\t}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{ids['proj_cfg_list']} /* Build configuration list for PBXProject "WatchBar" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['proj_cfg_debug']} /* Debug */,
\t\t\t\t{ids['proj_cfg_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['app_cfg_list']} /* Build configuration list for PBXNativeTarget "WatchBar" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['app_cfg_debug']} /* Debug */,
\t\t\t\t{ids['app_cfg_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['widget_cfg_list']} /* Build configuration list for PBXNativeTarget "WatchBarWidget" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['widget_cfg_debug']} /* Debug */,
\t\t\t\t{ids['widget_cfg_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */
\t}};
\trootObject = {ids['project']} /* Project object */;
}}
"""

    (xcodeproj / "project.pbxproj").write_text(pbxproj, encoding="utf-8")

    scheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1600"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{ids['app_target']}"
               BuildableName = "WatchBar.app"
               BlueprintName = "WatchBar"
               ReferencedContainer = "container:WatchBar.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction
      buildConfiguration = "Release"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{ids['app_target']}"
            BuildableName = "WatchBar.app"
            BlueprintName = "WatchBar"
            ReferencedContainer = "container:WatchBar.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
"""
    (schemes_dir / "WatchBar.xcscheme").write_text(scheme, encoding="utf-8")
    print(f"已生成工程文件: {xcodeproj}")


if __name__ == "__main__":
    generate_project(Path(__file__).resolve().parent.parent)
