#!/bin/bash
# sidecar-awake 安装 / 卸载
#
#   安装：curl -fsSL https://raw.githubusercontent.com/leosun111/sidecar-awake/main/install.sh | bash
#   卸载：curl -fsSL https://raw.githubusercontent.com/leosun111/sidecar-awake/main/install.sh | bash -s -- uninstall
#
# 做的事：下载源码（一个 .m 文件）→ 用你 Mac 上的 clang 编译 → 本机签名 → 自检
#        → 放到 ~/.sidecar-awake/ → 注册为登录后自动运行的后台程序（LaunchAgent）。
# 不需要 sudo，不改系统设置，不联网上报。
set -euo pipefail

REPO="leosun111/sidecar-awake"
LABEL="local.sidecar-awake"
DIR="$HOME/.sidecar-awake"
BIN="$DIR/sidecar-awake"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/sidecar-awake.log"

say() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "只支持 macOS。"

if [ "${1:-install}" = uninstall ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  rm -rf "$DIR"
  defaults delete "$LABEL" >/dev/null 2>&1 || true
  say "✓ 已卸载 sidecar-awake。日志还在 $LOG，可以自己删。"
  exit 0
fi
[ "${1:-install}" = install ] || die "用法：install.sh [install|uninstall]"

if ! xcrun --find clang >/dev/null 2>&1; then
  xcode-select --install >/dev/null 2>&1 || true
  die "需要先装「命令行开发者工具」。已弹出安装窗口，装好后再运行一次这条命令。"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

self="${BASH_SOURCE[0]:-}"
if [ -n "$self" ] && [ -f "$self" ] && [ -f "$(dirname "$self")/sidecar-awake.m" ]; then
  src="$(cd "$(dirname "$self")" && pwd)/sidecar-awake.m"
else
  say "→ 下载源码"
  curl -fsSL "https://github.com/$REPO/archive/refs/heads/main.tar.gz" | tar -xz -C "$work"
  src="$(ls "$work"/*/sidecar-awake.m)"
fi

say "→ 编译"
xcrun clang -fobjc-arc -O2 -Wall -framework Foundation -framework CoreGraphics -framework IOKit \
  "$src" -o "$work/sidecar-awake"
codesign --force --sign - --identifier "$LABEL" "$work/sidecar-awake" >/dev/null 2>&1
"$work/sidecar-awake" --selftest >/dev/null || die "自检没通过，已停止安装。"

say "→ 安装到 $DIR"
mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
mv -f "$work/sidecar-awake" "$BIN"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/sidecar-awake.err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"

say ""
"$BIN" --status || true
say ""
say "✓ 装好了，以后登录 Mac 就会自动运行。"
say "  试一下：按 iPad 电源键灭屏，再按亮，几秒内会自动连上随航。"
say "  实时看它在想什么：~/.sidecar-awake/sidecar-awake --watch"
say "  日志：$LOG"
say "  卸载：curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | bash -s -- uninstall"
