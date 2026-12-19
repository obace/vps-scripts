#!/bin/bash
set -euo pipefail

# 极简 VPS 网速测试脚本：直接运行即测下载与上传，结果中文显示
# 优先使用 Ookla 官方节点，失败自动回退 Cloudflare
OOKLA_VERSION="1.2.0"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 检测并按需安装基础命令（仅在缺失且具备 root 权限时安装）
install_pkg() {
  local pkg="$1"
  if [ "$(id -u)" -ne 0 ]; then
    echo "缺少依赖 ${pkg}，请先安装或使用 root 权限运行。"
    exit 1
  fi
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" >/dev/null
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y "$pkg" >/dev/null
  elif command -v yum >/dev/null 2>&1; then
    yum install -y "$pkg" >/dev/null
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "$pkg" >/dev/null
  else
    echo "缺少依赖 ${pkg}，请先手动安装。"
    exit 1
  fi
}

command -v curl >/dev/null 2>&1 || install_pkg curl

# 回退方案：使用 Cloudflare 节点测试下载与上传（仅依赖 curl）
run_cloudflare() {
  echo "正在使用 Cloudflare 节点测速，请稍候..."
  local dl_bytes=50000000 # 50 MB（Cloudflare 单次请求上限小于 100 MB）
  local ul_bytes=25000000 # 25 MB
  local ul_file="${TMP_DIR}/upload.bin"

  local dl_speed ul_speed dl_mbps ul_mbps
  dl_speed="$(curl -fsSL -o /dev/null --max-time 15 -w '%{speed_download}' "https://speed.cloudflare.com/__down?bytes=${dl_bytes}" 2>/dev/null || true)"
  head -c "$ul_bytes" /dev/zero > "$ul_file"
  ul_speed="$(curl -fsSL -o /dev/null --max-time 15 -w '%{speed_upload}' --data-binary "@${ul_file}" "https://speed.cloudflare.com/__up" 2>/dev/null || true)"

  dl_mbps="$(awk -v s="${dl_speed:-0}" 'BEGIN { if (s+0 > 0) printf "%.2f", (s * 8) / 1000000; else printf "0.00" }')"
  ul_mbps="$(awk -v s="${ul_speed:-0}" 'BEGIN { if (s+0 > 0) printf "%.2f", (s * 8) / 1000000; else printf "0.00" }')"

  echo "================================"
  echo "测速方式: Cloudflare"
  echo "下载速度: ${dl_mbps} Mbps"
  echo "上传速度: ${ul_mbps} Mbps"
  echo "================================"

  if [ "$dl_mbps" = "0.00" ] && [ "$ul_mbps" = "0.00" ]; then
    echo "测速失败，请检查网络连接。"
    exit 1
  fi
}

# 将 Ookla TSV 输出格式化为中文结果
print_ookla_zh() {
  local tsv_file="$1"
  awk -F'\t' '
    NR == 1 {
      for (i = 1; i <= NF; i++) {
        gsub(/\r/, "", $i)
        col[$i] = i
      }
      next
    }
    NR == 2 {
      found = 1
      for (i = 1; i <= NF; i++) gsub(/\r/, "", $i)
      sname = (col["server name"] ? $col["server name"] : "")
      sid   = (col["server id"]   ? $col["server id"]   : "")
      lat   = (col["idle latency"] ? $col["idle latency"] : "")
      jit   = (col["idle jitter"]  ? $col["idle jitter"]  : "")
      loss  = (col["packet loss"]  ? $col["packet loss"]  : "")
      dl    = (col["download"]     ? $col["download"]     : "")
      ul    = (col["upload"]       ? $col["upload"]       : "")
      url   = (col["share url"]    ? $col["share url"]    : "")

      if (dl !~ /^[0-9.]+$/ || ul !~ /^[0-9.]+$/) {
        exit 1
      }

      print "================================"
      print "测速方式: Ookla Speedtest"
      if (sname != "" && sid != "") {
        printf "测速节点: %s (ID: %s)\n", sname, sid
      } else if (sname != "") {
        printf "测速节点: %s\n", sname
      }
      if (lat ~ /^[0-9.]+$/ && jit ~ /^[0-9.]+$/) {
        printf "延迟抖动: %.2f ms（抖动 %.2f ms）\n", lat, jit
      } else if (lat ~ /^[0-9.]+$/) {
        printf "网络延迟: %.2f ms\n", lat
      }
      if (loss ~ /^[0-9.]+$/) {
        printf "丢包率:   %.2f%%\n", loss
      }
      printf "下载速度: %.2f Mbps\n", (dl * 8) / 1000000
      printf "上传速度: %.2f Mbps\n", (ul * 8) / 1000000
      if (url != "") {
        printf "结果链接: %s\n", url
      }
      print "================================"
    }
    END {
      if (!found) exit 1
    }
  ' "$tsv_file"
}

# 优先复用系统中已安装的 Ookla 官方 speedtest（排除 Python 版 speedtest-cli）
SPEEDTEST_BIN=""
if command -v speedtest >/dev/null 2>&1 && speedtest --version 2>/dev/null | grep -qi "Ookla"; then
  SPEEDTEST_BIN="$(command -v speedtest)"
else
  case "$(uname -m)" in
    x86_64|amd64)  ARCH="x86_64" ;;
    aarch64|arm64) ARCH="aarch64" ;;
    armv7l|armv7)  ARCH="armhf" ;;
    armv6l)        ARCH="armel" ;;
    i386|i686)     ARCH="i386" ;;
    *)             ARCH="" ;;
  esac

  if [ -n "$ARCH" ] && command -v tar >/dev/null 2>&1; then
    OOKLA_URL="https://install.speedtest.net/app/cli/ookla-speedtest-${OOKLA_VERSION}-linux-${ARCH}.tgz"
    if curl -fsSL --max-time 30 "$OOKLA_URL" | tar -xz -C "$TMP_DIR" speedtest 2>/dev/null; then
      chmod +x "${TMP_DIR}/speedtest"
      SPEEDTEST_BIN="${TMP_DIR}/speedtest"
    fi
  fi
fi

if [ -n "$SPEEDTEST_BIN" ]; then
  # 若用户传入列表/帮助/版本/自定义格式参数，直接透传给 Ookla
  for arg in "$@"; do
    case "$arg" in
      -L|--servers|-h|--help|-V|--version|-f|--format|--format=*)
        exec "$SPEEDTEST_BIN" --accept-license --accept-gdpr "$@"
        ;;
    esac
  done

  echo "正在使用 Ookla 节点测速，请稍候..."
  TSV_FILE="${TMP_DIR}/ookla.tsv"
  if "$SPEEDTEST_BIN" --accept-license --accept-gdpr -f tsv --output-header "$@" >"$TSV_FILE" 2>/dev/null && print_ookla_zh "$TSV_FILE"; then
    exit 0
  fi
  echo "Ookla 测速失败，自动切换 Cloudflare 节点..."
fi

run_cloudflare
