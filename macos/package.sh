#!/bin/bash
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SOURCE_DIR/.." && pwd)"
STAGING_DIR="$SOURCE_DIR/build/package/ClaudeControl-macOS"
DIST_DIR="$ROOT_DIR/dist"
if [ -d "$STAGING_DIR" ]; then rm -rf "$STAGING_DIR"; fi
mkdir -p "$STAGING_DIR" "$DIST_DIR"
APP_NAME='Claude 一键工具'
VERSION="$(tr -d '\r\n' < "$ROOT_DIR/VERSION")"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_DIR/build/$APP_NAME.app/Contents/Info.plist")"
if [ "$APP_VERSION" != "$VERSION" ]; then
    printf '构建版本与 VERSION 不一致，请先运行 bash macos/build.sh。\n' >&2
    exit 1
fi
/usr/bin/codesign --verify --deep --strict "$SOURCE_DIR/build/$APP_NAME.app"
/usr/bin/ditto "$SOURCE_DIR/build/$APP_NAME.app" "$STAGING_DIR/$APP_NAME.app"
cp "$SOURCE_DIR/install.sh" "$STAGING_DIR/安装桌面按钮.command"
chmod +x "$STAGING_DIR/安装桌面按钮.command"
cp "$ROOT_DIR/docs/PRIVACY.md" "$STAGING_DIR/PRIVACY.md"
cat > "$STAGING_DIR/使用说明.txt" <<'INFO'
Claude Check & Close — macOS 12+（Apple Silicon / Intel）

双击“Claude 一键工具.app”即可检查 Claude Desktop、Claude Code、Claude Duet 和关联子进程。
“重新检查”只读取状态。展开详情可核对进程路径和警告。需要关闭时点“一键关闭”，随后会进行三轮只读复查。
请保留同一个窗口，以便继续跟踪主程序退出后留下的任务。关闭途中新启动的进程会保留，核对详情后可重试。
双击“安装桌面按钮.command”：复制应用并创建桌面入口；旧版安装的两个应用和桌面入口会被替换。
也可以把 .app 拖到 Dock；旧版留在 Dock 的图标需手动移除。

请先保存工作。关闭可能中断 Claude、Duet、SSH 会话和开发服务。
如有残留、受保护进程或检查不完整提示，应先处理，不能认为已全部关闭。

本工具离线检查原生程序签名，不会启动 Claude。正在运行的应用仍可能自行联网。
准备切换代理时，请先关闭、确认检查完整且没有残留，再切换网络。
详见同目录 PRIVACY.md。

下载版采用临时签名，未进行 Apple 公证；可选择在本机从源码构建。
源码、构建与测试说明：
https://github.com/xuchao-nebulalink/Claude_CheckAndClose
INFO
# Publish only a fresh, complete archive. Never merge with a previous dual-app ZIP.
WORK_DIR="$(mktemp -d "$DIST_DIR/.macos-package.XXXXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
ARCHIVE="ClaudeControl-macOS-universal.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$STAGING_DIR" "$WORK_DIR/$ARCHIVE"
/usr/bin/unzip -t "$WORK_DIR/$ARCHIVE" >/dev/null
mv -f "$WORK_DIR/$ARCHIVE" "$DIST_DIR/$ARCHIVE"
printf '已生成 %s 版安装包 %s\n' "$VERSION" "$DIST_DIR/$ARCHIVE"
