#!/bin/bash
# agl_minimal_patch.sh —— 清理 2.x 留下的旧补丁副本
#
# 用法:
#   ./agl_minimal_patch.sh status  /path/to/Antigravity.app
#   ./agl_minimal_patch.sh revert  /path/to/Antigravity.app
#
# 3.0.0 完全不在磁盘上改目标应用：启动瞬间注入环境变量 / 写 IDE 的 http.proxy。
# 所以这个脚本不再提供 apply —— 它只剩一个用途：把 2.x 时代打过的
# `_Unlocked.app`（Info.plist 里有 LSEnvironment 与 DYLD_INSERT_LIBRARIES）
# 还原成官方形态，免得旧副本继续拖着一个已经没人维护的 dylib 路径。
#
# 它依赖什么:
#   ~/.config/antigravity/goproxy_ca.pem      被 MITM 的 CA（网关用哪个就填哪个）
#   ~/.config/antigravity/combined_ca.pem     系统根 + 上面那个 CA 的合并库
#   ~/.config/antigravity/proxy_config.json   网关配置
#   本地网关监听 127.0.0.1:18081（本脚本不负责启动它）
#
# 回滚:
#   revert 会从 Info.plist.agl.bak 还原并重新签名，恢复到打补丁前的状态。

set -euo pipefail

PB=/usr/libexec/PlistBuddy
CONFIG_DIR="${HOME}/.config/antigravity"

die() { printf '错误: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }

usage() {
  cat >&2 <<'EOF'
用法: agl_minimal_patch.sh <status|revert> /path/to/Antigravity.app
EOF
  exit 2
}

MODE="${1:-}"
APP="${2:-}"
[ -n "$MODE" ] && [ -n "$APP" ] || usage

APP="${APP%/}"
PLIST="${APP}/Contents/Info.plist"
BACKUP="${APP}/Contents/Info.plist.agl.bak"
[ -f "$PLIST" ] || die "找不到 $PLIST（请确认指向 .app 包）"

case "$MODE" in
  status)
    note "== LSEnvironment =="
    if "$PB" -c "Print :LSEnvironment" "$PLIST" 2>/dev/null; then :; else note "(无)"; fi
    note
    note "== 签名 =="
    codesign -dv "$APP" 2>&1 | sed -n '1,6p' || true
    note
    note "== 备份 =="
    [ -f "$BACKUP" ] && note "存在: $BACKUP" || note "不存在（未打过补丁）"
    note
    note "== 结论 =="
    if "$PB" -c "Print :LSEnvironment:HTTPS_PROXY" "$PLIST" >/dev/null 2>&1; then
      note "环境变量注入: 已启用 → $( "$PB" -c "Print :LSEnvironment:HTTPS_PROXY" "$PLIST" )"
    else
      note "环境变量注入: 未启用"
    fi
    if "$PB" -c "Print :LSEnvironment:DYLD_INSERT_LIBRARIES" "$PLIST" >/dev/null 2>&1; then
      note "dylib 注入: 仍存在 → $( "$PB" -c "Print :LSEnvironment:DYLD_INSERT_LIBRARIES" "$PLIST" )"
    else
      note "dylib 注入: 无"
    fi
    ;;

  revert)
    [ -f "$BACKUP" ] || die "找不到备份 $BACKUP，无法还原"
    cp -p "$BACKUP" "$PLIST"
    note "已从备份还原 Info.plist"
    xattr -cr "$APP" 2>/dev/null || true
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || die "ad-hoc 重签名失败"
    note "ad-hoc 重签名完成；建议执行 status 复核"
    ;;

  *) usage ;;
esac
