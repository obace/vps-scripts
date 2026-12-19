#!/bin/bash
set -euo pipefail

CONF_FILE="/etc/sysctl.d/99-disable-ipv6.conf"
ACTION="${1:-off}"

if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "错误: 需要 root 权限，请切换到 root 或安装 sudo 后重试。"
  exit 1
fi

case "$ACTION" in
  off|disable)
    # 防止在纯 IPv6 SSH 会话中误禁用导致失联
    if [ -n "${SSH_CONNECTION:-}" ]; then
      CLIENT_IP="${SSH_CONNECTION%% *}"
      if [[ "$CLIENT_IP" == *:* && "$CLIENT_IP" != ::ffff:* ]]; then
        echo "错误: 检测到当前 SSH 连接通过 IPv6 (${CLIENT_IP}) 建立，已取消操作以防失联。"
        exit 1
      fi
    fi

    echo "正在写入 IPv6 禁用配置到 ${CONF_FILE} ..."
    ${SUDO} mkdir -p /etc/sysctl.d
    ${SUDO} tee "$CONF_FILE" >/dev/null <<'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF

    ${SUDO} sysctl -p "$CONF_FILE" >/dev/null

    # 验证是否真正生效
    for key in all default lo; do
      val="$(cat "/proc/sys/net/ipv6/conf/${key}/disable_ipv6" 2>/dev/null || echo '')"
      if [ "$val" != "1" ]; then
        echo "错误: net.ipv6.conf.${key}.disable_ipv6 当前值为 '${val:-未知}'，未能成功禁用（可能受容器/内核限制）。"
        exit 1
      fi
    done

    if [ -f /etc/sysctl.conf ] && grep -Eq '^\s*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6\s*=' /etc/sysctl.conf; then
      echo "提示: /etc/sysctl.conf 中存在旧的 disable_ipv6 配置，当前已通过 ${CONF_FILE} 接管。"
    fi

    echo "IPv6 已成功禁用（含 all / default / lo）。如需恢复请运行: bash $0 on"
    ;;

  on|enable)
    echo "正在移除 ${CONF_FILE} 并恢复 IPv6 ..."
    ${SUDO} rm -f "$CONF_FILE"
    ${SUDO} sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null
    ${SUDO} sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null
    ${SUDO} sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null

    for key in all default lo; do
      val="$(cat "/proc/sys/net/ipv6/conf/${key}/disable_ipv6" 2>/dev/null || echo '')"
      if [ "$val" != "0" ]; then
        echo "错误: net.ipv6.conf.${key}.disable_ipv6 当前值为 '${val:-未知}'，未能成功恢复。"
        exit 1
      fi
    done

    if [ -f /etc/sysctl.conf ] && grep -Eq '^\s*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6\s*=\s*1' /etc/sysctl.conf; then
      echo "提示: /etc/sysctl.conf 中仍有 disable_ipv6 = 1，请手动删除以免重启后再次被禁用。"
    fi

    echo "IPv6 已恢复启用（含 all / default / lo）。"
    ;;

  *)
    echo "用法: bash $0 [off|on]"
    echo "  不带参数或 off: 禁用 IPv6（默认）"
    echo "  on: 恢复启用 IPv6"
    exit 1
    ;;
esac
