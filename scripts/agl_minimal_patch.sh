#!/bin/bash
# agl_minimal_patch.sh —— Antigravity 最小注入补丁（只写环境变量，不注入 dylib）
#
# 用法:
#   ./agl_minimal_patch.sh status  /path/to/Antigravity.app
#   ./agl_minimal_patch.sh apply   /path/to/Antigravity.app [gateway_port]
#   ./agl_minimal_patch.sh revert  /path/to/Antigravity.app
#
# 它做什么:
#   在 Info.plist 的 LSEnvironment 里写 6 个环境变量，删掉 DYLD_INSERT_LIBRARIES，
#   然后 ad-hoc 重签名。不复制 dylib、不装 root 守护、不改 hosts、不改系统代理、
#   不往钥匙串写根证书。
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
GATEWAY_PORT="${3:-18081}"

die() { printf '错误: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }

usage() {
  cat >&2 <<'EOF'
用法: agl_minimal_patch.sh <status|apply|revert> /path/to/Antigravity.app [gateway_port]
EOF
  exit 2
}

MODE="${1:-}"
APP="${2:-}"
[ -n "$MODE" ] && [ -n "$APP" ] || usage

APP="${APP%/}"
case "$GATEWAY_PORT" in
  ''|*[!0-9]*) die "网关端口必须是数字，收到: $GATEWAY_PORT（参数顺序: mode app [port]）" ;;
esac
[ "$GATEWAY_PORT" -ge 1 ] && [ "$GATEWAY_PORT" -le 65535 ] || die "端口超出范围: $GATEWAY_PORT"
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
      note "dylib 注入: 无（最小模式）"
    fi
    ;;

  apply)
    [ -f "${CONFIG_DIR}/combined_ca.pem" ] || die "缺少 ${CONFIG_DIR}/combined_ca.pem（先在 Launcher 里重建合并信任库）"
    [ -f "${CONFIG_DIR}/proxy_config.json" ] || die "缺少 ${CONFIG_DIR}/proxy_config.json"
    command -v codesign >/dev/null || die "缺少 codesign"

    if [ ! -f "$BACKUP" ]; then
      cp -p "$PLIST" "$BACKUP"
      note "已备份原始 Info.plist → $BACKUP"
    else
      note "备份已存在，沿用: $BACKUP"
    fi

    # 清掉旧的 LSEnvironment，重建（保证可重复执行）
    "$PB" -c "Delete :LSEnvironment" "$PLIST" >/dev/null 2>&1 || true
    "$PB" -c "Add :LSEnvironment dict" "$PLIST"
    "$PB" -c "Add :LSEnvironment:HTTPS_PROXY string http://127.0.0.1:${GATEWAY_PORT}" "$PLIST"
    "$PB" -c "Add :LSEnvironment:HTTP_PROXY string http://127.0.0.1:${GATEWAY_PORT}" "$PLIST"
    "$PB" -c "Add :LSEnvironment:NO_PROXY string 127.0.0.1,localhost" "$PLIST"
    "$PB" -c "Add :LSEnvironment:SSL_CERT_FILE string ${CONFIG_DIR}/combined_ca.pem" "$PLIST"
    "$PB" -c "Add :LSEnvironment:NODE_EXTRA_CA_CERTS string ${CONFIG_DIR}/goproxy_ca.pem" "$PLIST"
    "$PB" -c "Add :LSEnvironment:ANTIGRAVITY_CONFIG string ${CONFIG_DIR}/proxy_config.json" "$PLIST"
    "$PB" -c "Set :SUEnableAutomaticChecks false" "$PLIST" 2>/dev/null \
      || "$PB" -c "Add :SUEnableAutomaticChecks bool false" "$PLIST"
    note "LSEnvironment 已写入（不含 DYLD_INSERT_LIBRARIES）"

    xattr -cr "$APP" 2>/dev/null || true
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || die "ad-hoc 重签名失败"
    note "ad-hoc 重签名完成"
    note
    note "生效方式: 完全退出 App（含菜单栏图标）后重新打开。"
    note "验证: $0 status \"$APP\""
    note "回滚: $0 revert \"$APP\""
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
