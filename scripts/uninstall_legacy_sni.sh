#!/bin/bash
# 移除 2.x 时期为 Gemini 安装的 root SNI 分流器。
#
# Gemini 目标已在 3.0.0 移除（它本身就走系统代理，不需要我们接管），
# 但它当年装的 LaunchDaemon 可能还留在系统里。这个脚本只做清理：
# 卸载服务 + 删除 plist + 删除二进制，不动其它任何东西。
set -euo pipefail

LABEL="com.antigravity.sniredirect"
PLIST="/Library/LaunchDaemons/${LABEL}.plist"
BIN="/usr/local/bin/sni_redirect"

echo "=== 检查 ${LABEL}"
if sudo -n launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  echo "服务在运行，停止并卸载"
  sudo launchctl bootout "system/${LABEL}" || true
else
  echo "服务未加载"
fi

if [ -f "$PLIST" ]; then sudo rm -f "$PLIST"; echo "已删除 $PLIST"; else echo "无 plist"; fi
if [ -f "$BIN" ]; then sudo rm -f "$BIN"; echo "已删除 $BIN"; else echo "无二进制"; fi

echo "=== 完成；hosts 与系统代理均未改动"
