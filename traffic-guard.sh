#!/bin/bash
set -euo pipefail

CONF_FILE="/etc/traffic-guard.conf"
WORKER_SCRIPT="/usr/local/sbin/traffic-guard.sh"
CRON_FILE="/etc/cron.d/traffic-guard"
BYPASS_FILE="/etc/traffic-guard.bypass"
LOG_FILE="/var/log/traffic-guard.log"

if [ "$(id -u)" -ne 0 ]; then
  echo "错误: 请使用 root 权限运行此脚本（例如 sudo -i 后再执行）。"
  exit 1
fi

read_tty() {
  local prompt="$1"
  local var_name="$2"
  local input=""
  if [ -r /dev/tty ]; then
    read -r -p "$prompt" input </dev/tty
  else
    read -r -p "$prompt" input
  fi
  printf -v "$var_name" '%s' "$input"
}

detect_iface() {
  ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true
}

install_deps() {
  local need_pkgs=()
  command -v vnstat >/dev/null 2>&1 || need_pkgs+=(vnstat)
  command -v cron >/dev/null 2>&1 || need_pkgs+=(cron)

  if [ "${#need_pkgs[@]}" -gt 0 ]; then
    if ! command -v apt-get >/dev/null 2>&1; then
      echo "错误: 当前仅支持 Debian/Ubuntu (apt-get) 系统，请手动安装: ${need_pkgs[*]}"
      exit 1
    fi
    echo "正在安装依赖: ${need_pkgs[*]} ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${need_pkgs[@]}" >/dev/null
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now vnstat >/dev/null 2>&1 || systemctl start vnstat >/dev/null 2>&1 || true
    systemctl enable --now cron >/dev/null 2>&1 || systemctl start cron >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    service vnstat start >/dev/null 2>&1 || true
    service cron start >/dev/null 2>&1 || true
  fi
}

write_worker() {
  cat > "$WORKER_SCRIPT" << 'EOF'
#!/bin/bash
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

CONF_FILE="/etc/traffic-guard.conf"
BYPASS_FILE="/etc/traffic-guard.bypass"
LOG_FILE="/var/log/traffic-guard.log"

log() {
  echo "$(date -u '+%Y-%m-%d %H:%M:%S UTC') $1" >> "$LOG_FILE"
}

if [ -f "$BYPASS_FILE" ]; then
  exit 0
fi

if [ ! -f "$CONF_FILE" ]; then
  exit 0
fi

# shellcheck disable=SC1090
source "$CONF_FILE"

QUOTA_GB="${QUOTA_GB:-1000}"
THRESHOLD_PERCENT="${THRESHOLD_PERCENT:-85}"
IFACE="${IFACE:-}"

if [ -z "$IFACE" ]; then
  IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)
fi

if [ -z "$IFACE" ]; then
  log "ERROR: 无法自动检测到默认网卡，请在 ${CONF_FILE} 中手动指定 IFACE"
  exit 1
fi

LINE=$(vnstat --oneline b -i "$IFACE" 2>/dev/null || true)
TOTAL_BYTES=$(echo "$LINE" | cut -d';' -f11)

if ! [[ "$TOTAL_BYTES" =~ ^[0-9]+$ ]]; then
  log "WARN: 暂未获取到有效的 vnstat 数据 (iface=${IFACE})"
  exit 0
fi

LIMIT_BYTES=$(( QUOTA_GB * 1000 * 1000 * 1000 * THRESHOLD_PERCENT / 100 ))

if [ "$TOTAL_BYTES" -ge "$LIMIT_BYTES" ]; then
  USED_GB=$(awk "BEGIN {printf \"%.2f\", ${TOTAL_BYTES} / 1000000000}")
  LIMIT_GB=$(awk "BEGIN {printf \"%.2f\", ${LIMIT_BYTES} / 1000000000}")
  log "ALERT: 流量已达 ${USED_GB} GB (阈值 ${LIMIT_GB} GB, 套餐 ${QUOTA_GB} GB 的 ${THRESHOLD_PERCENT}%)，执行自动关机"
  /sbin/shutdown -h now "Traffic limit reached (${USED_GB} GB / ${LIMIT_GB} GB)"
fi
EOF
  chmod 755 "$WORKER_SCRIPT"
}

write_cron() {
  cat > "$CRON_FILE" << EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/5 * * * * root ${WORKER_SCRIPT}
EOF
  chmod 644 "$CRON_FILE"
}

apply_config() {
  local quota_gb="$1"
  local threshold_pct="$2"
  local iface

  install_deps
  iface="$(detect_iface)"

  cat > "$CONF_FILE" << EOF
QUOTA_GB=${quota_gb}
THRESHOLD_PERCENT=${threshold_pct}
IFACE="${iface}"
EOF
  chmod 644 "$CONF_FILE"

  write_worker
  write_cron

  local limit_gb
  limit_gb=$(awk "BEGIN {printf \"%.1f\", ${quota_gb} * ${threshold_pct} / 100}")

  echo ""
  echo "=========================================="
  echo "  AWS Lightsail 流量自动关机已配置完成！"
  echo "=========================================="
  echo "  监听网卡   : ${iface:-自动检测}"
  echo "  套餐流量   : ${quota_gb} GB (按 1TB=1000GB 保守计算)"
  echo "  关机阈值   : ${threshold_pct}% (${limit_gb} GB)"
  echo "  检查频率   : 每 5 分钟一次 (${CRON_FILE})"
  echo "  配置文件   : ${CONF_FILE}"
  echo "  日志文件   : ${LOG_FILE}"
  echo "------------------------------------------"
  echo "  提示:"
  echo "  1. Lightsail 统计【入站 + 出站】总流量，UTC 每月 1 号 00:00 清零。"
  echo "  2. 触发关机后若当月需临时开机，请在开机后立即执行:"
  echo "     touch ${BYPASS_FILE}"
  echo "=========================================="

  # 执行一次检测（如当前未超限仅做预热；若刚装 vnstat 暂无数据则属正常）
  "$WORKER_SCRIPT" || true
}

show_status() {
  echo ""
  echo "---------- 当前流量监控状态 ----------"
  if [ -f "$CONF_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    local limit_gb
    limit_gb=$(awk "BEGIN {printf \"%.1f\", ${QUOTA_GB:-0} * ${THRESHOLD_PERCENT:-85} / 100}")
    echo "状态       : 已安装"
    echo "套餐额度   : ${QUOTA_GB:-未知} GB"
    echo "关机阈值   : ${THRESHOLD_PERCENT:-85}% (${limit_gb} GB)"
    echo "监听网卡   : ${IFACE:-自动检测}"
  else
    echo "状态       : 未安装"
  fi

  if [ -f "$BYPASS_FILE" ]; then
    echo "临时跳过   : 已开启 (${BYPASS_FILE} 存在，当前不会自动关机)"
  else
    echo "临时跳过   : 未开启 (正常保护中)"
  fi

  if command -v vnstat >/dev/null 2>&1; then
    local iface="${IFACE:-$(detect_iface)}"
    local line total_bytes used_gb
    line=$(vnstat --oneline b -i "$iface" 2>/dev/null || true)
    total_bytes=$(echo "$line" | cut -d';' -f11)
    if [[ "$total_bytes" =~ ^[0-9]+$ ]]; then
      used_gb=$(awk "BEGIN {printf \"%.2f\", ${total_bytes} / 1000000000}")
      echo "本月已用   : ${used_gb} GB (vnstat 统计: RX+TX)"
    else
      echo "本月已用   : 暂无数据（vnstat 刚启动时需等待几分钟采集）"
    fi
  fi

  if [ -f "$LOG_FILE" ]; then
    echo "最近日志   :"
    tail -n 5 "$LOG_FILE" | sed 's/^/  /'
  fi
  echo "--------------------------------------"
}

toggle_bypass() {
  if [ -f "$BYPASS_FILE" ]; then
    rm -f "$BYPASS_FILE"
    echo "已关闭临时跳过，恢复自动关机保护。"
  else
    touch "$BYPASS_FILE"
    echo "已开启临时跳过 (${BYPASS_FILE})，当前不会触发自动关机。"
  fi
}

uninstall_guard() {
  rm -f "$CRON_FILE" "$WORKER_SCRIPT" "$CONF_FILE" "$BYPASS_FILE"
  echo "已卸载流量自动关机脚本与定时任务（vnstat 软件包已保留，如需卸载可运行 apt remove -y vnstat）。"
}

detect_plan_by_mem() {
  local mem_mb
  mem_mb=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)

  if [ "$mem_mb" -lt 700 ]; then
    DETECTED_SPEC="512 MB (\$5 套餐)"
    DETECTED_QUOTA=1000
  elif [ "$mem_mb" -lt 1400 ]; then
    DETECTED_SPEC="1 GB (\$7 套餐)"
    DETECTED_QUOTA=2000
  elif [ "$mem_mb" -lt 2800 ]; then
    DETECTED_SPEC="2 GB (\$12 套餐)"
    DETECTED_QUOTA=3000
  elif [ "$mem_mb" -lt 5500 ]; then
    DETECTED_SPEC="4 GB (\$24 套餐)"
    DETECTED_QUOTA=4000
  elif [ "$mem_mb" -lt 11000 ]; then
    DETECTED_SPEC="8 GB (\$44 套餐)"
    DETECTED_QUOTA=5000
  elif [ "$mem_mb" -lt 22000 ]; then
    DETECTED_SPEC="16 GB (\$84 套餐)"
    DETECTED_QUOTA=6000
  else
    DETECTED_SPEC="32 GB (\$164 套餐)"
    DETECTED_QUOTA=7000
  fi
  DETECTED_MEM_MB="$mem_mb"
}

# 支持命令行参数快速非交互部署: -a (自动探测内存) 或 -q <GB> -p <PERCENT>
CLI_AUTO=0
CLI_QUOTA=""
CLI_PCT="85"
while getopts "aq:p:" opt; do
  case "$opt" in
    a) CLI_AUTO=1 ;;
    q) CLI_QUOTA="$OPTARG" ;;
    p) CLI_PCT="$OPTARG" ;;
    *) echo "用法: bash $0 [-a] [-q 流量GB] [-p 阈值百分比]" && exit 1 ;;
  esac
done

if ! [[ "$CLI_PCT" =~ ^[0-9]+$ ]] || [ "$CLI_PCT" -le 0 ] || [ "$CLI_PCT" -gt 100 ]; then
  echo "错误: -p 必须为 1-100 的整数"
  exit 1
fi

if [ "$CLI_AUTO" -eq 1 ]; then
  detect_plan_by_mem
  echo "检测到本机内存 ${DETECTED_MEM_MB} MB -> 自动匹配: ${DETECTED_SPEC}，流量上限 ${DETECTED_QUOTA} GB"
  apply_config "$DETECTED_QUOTA" "$CLI_PCT"
  exit 0
fi

if [ -n "$CLI_QUOTA" ]; then
  if ! [[ "$CLI_QUOTA" =~ ^[0-9]+$ ]] || [ "$CLI_QUOTA" -le 0 ]; then
    echo "错误: -q 必须为正整数 (单位 GB)"
    exit 1
  fi
  apply_config "$CLI_QUOTA" "$CLI_PCT"
  exit 0
fi

detect_plan_by_mem

clear 2>/dev/null || true
echo "=========================================="
echo "  AWS Lightsail 流量自动关机安装脚本"
echo "=========================================="
echo "  探测内存   : ${DETECTED_MEM_MB} MB -> ${DETECTED_SPEC} (${DETECTED_QUOTA} GB)"
if [ -f "$CONF_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONF_FILE"
  echo "  当前配置   : ${QUOTA_GB:-?} GB / 阈值 ${THRESHOLD_PERCENT:-85}%"
  [ -f "$BYPASS_FILE" ] && echo "  当前状态   : [已开启临时跳过]" || echo "  当前状态   : [保护运行中]"
else
  echo "  当前状态   : 未安装"
fi
echo "------------------------------------------"
echo "  请选择你的 Lightsail 套餐 (默认 85% 关机):"
echo "    1) 自动匹配当前机器 (${DETECTED_SPEC} -> ${DETECTED_QUOTA} GB) [默认/回车]"
echo "    2) \$5  套餐 -> 1000 GB (1 TB)  [850 GB 关机]"
echo "    3) \$7  套餐 -> 2000 GB (2 TB)  [1700 GB 关机]"
echo "    4) \$12 套餐 -> 3000 GB (3 TB)  [2550 GB 关机]"
echo "    5) \$24 套餐 -> 4000 GB (4 TB)  [3400 GB 关机]"
echo "    6) 自定义流量上限与百分比 (如香港/悉尼半折区)"
echo "------------------------------------------"
echo "    7) 查看当前流量统计与状态"
echo "    8) 开启/关闭 临时跳过关机 (Bypass)"
echo "    9) 卸载流量自动关机"
echo "    0) 退出"
echo "=========================================="

read_tty "请输入选项 [0-9] (直接回车选 1): " choice
choice="${choice:-1}"

case "$choice" in
  1) apply_config "$DETECTED_QUOTA" 85 ;;
  2) apply_config 1000 85 ;;
  3) apply_config 2000 85 ;;
  4) apply_config 3000 85 ;;
  5) apply_config 4000 85 ;;
  6)
    read_tty "请输入套餐总流量 (GB，例如香港 $5 填 500): " custom_gb
    if ! [[ "$custom_gb" =~ ^[0-9]+$ ]] || [ "$custom_gb" -le 0 ]; then
      echo "错误: 请输入正整数。"
      exit 1
    fi
    read_tty "请输入关机阈值百分比 (默认 85，直接回车使用 85): " custom_pct
    custom_pct="${custom_pct:-85}"
    if ! [[ "$custom_pct" =~ ^[0-9]+$ ]] || [ "$custom_pct" -le 0 ] || [ "$custom_pct" -gt 100 ]; then
      echo "错误: 百分比必须为 1-100 的整数。"
      exit 1
    fi
    apply_config "$custom_gb" "$custom_pct"
    ;;
  7) show_status ;;
  8) toggle_bypass ;;
  9) uninstall_guard ;;
  0) exit 0 ;;
  *) echo "无效选项，退出。" && exit 1 ;;
esac
