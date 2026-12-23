#!/usr/bin/env bash
# 编译、本地签名并安装 WatchBar（含 WidgetKit 桌面小组件）到 /Applications/WatchBar.app
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "1/4 生成 Xcode 工程文件..."
uv run python3 scripts/generate_xcodeproj.py

echo "2/4 编译 Release 版本（WatchBar + WatchBarWidget）..."
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project WatchBar.xcodeproj \
  -scheme WatchBar \
  -configuration Release \
  -derivedDataPath build \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build | tail -n 12

APP_SRC="$ROOT_DIR/build/Build/Products/Release/WatchBar.app"
APP_DST="/Applications/WatchBar.app"

echo "3/4 安装并签名到 $APP_DST..."
pkill -x WatchBar || true
sleep 0.5
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"

codesign --force --sign "-" --entitlements WatchBarWidget/WatchBarWidget.entitlements "$APP_DST/Contents/PlugIns/WatchBarWidget.appex"
codesign --force --sign "-" --entitlements WatchBar/WatchBar.entitlements "$APP_DST"
codesign --verify --deep --strict "$APP_DST"

echo "4/4 注册桌面小组件并启动 WatchBar..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DST"
pluginkit -a "$APP_DST/Contents/PlugIns/WatchBarWidget.appex" || true
pluginkit -e use -i local.watchbar.app.widget || true
open -a "$APP_DST"

echo "完成：WatchBar 已安装并启动。"
