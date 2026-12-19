#!/bin/bash
set -euo pipefail

# 内置默认 Token（懒人模式直接运行即可；如需挂到自己账号，请使用 -t 传入你的 Token）
TMTOKEN="R5Gd/5PCCp8YMgWKJTPnzm0reMHvKK4TaQx0T0fWpwg="
CONTAINER_NAME="tm"
WATCHTOWER_NAME="tm-watchtower"
WATCHTOWER_IMAGE="nickfedor/watchtower:latest"
DATA_VOLUME="tm-data"

while getopts "t:T:" opt; do
  case "$opt" in
    t|T) TMTOKEN="$OPTARG" ;;
    *) echo "用法: bash $0 [-t TOKEN]" && exit 1 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 root 权限运行此脚本（例如 sudo -i）"
  exit 1
fi

if [ -z "$TMTOKEN" ]; then
  echo "Token 不能为空，请前往 https://app.traffmonetizer.io 获取"
  exit 1
fi

# 识别 CPU 架构，匹配官方 cli_v2 标签
case "$(uname -m)" in
  x86_64|amd64) ARCH="latest" ;;
  aarch64|arm64) ARCH="arm64v8" ;;
  armv7l) ARCH="arm32v7" ;;
  *) echo "不支持的 CPU 架构: $(uname -m)" && exit 1 ;;
esac

TM_IMAGE="traffmonetizer/cli_v2:${ARCH}"

# 安装 curl（如缺失）
install_curl() {
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl
  elif command -v yum >/dev/null 2>&1; then
    yum install -y curl
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache curl
  else
    echo "未找到受支持的包管理器，请先手动安装 curl"
    exit 1
  fi
}

# 启动并等待 Docker daemon 就绪
start_docker() {
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker >/dev/null 2>&1 || systemctl start docker >/dev/null 2>&1 || true
  elif command -v rc-service >/dev/null 2>&1; then
    rc-update add docker default >/dev/null 2>&1 || true
    rc-service docker start >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    service docker start >/dev/null 2>&1 || true
  fi

  local i
  for i in $(seq 1 15); do
    if docker info >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  echo "Docker 服务未就绪，请检查 Docker 安装状态和日志"
  exit 1
}

if ! command -v curl >/dev/null 2>&1; then
  echo "正在安装 curl..."
  install_curl
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "正在安装 Docker..."
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache docker
  else
    curl -fsSL https://get.docker.com | sh
  fi
fi

if ! docker info >/dev/null 2>&1; then
  echo "正在启动 Docker 服务..."
  start_docker
fi

# 仅在 json-file / local 日志驱动下启用日志轮转，避免其他驱动报错
LOG_DRIVER="$(docker info --format '{{.LoggingDriver}}' 2>/dev/null || echo '')"
LOG_OPTS=()
if [ "$LOG_DRIVER" = "json-file" ] || [ "$LOG_DRIVER" = "local" ]; then
  LOG_OPTS=(--log-opt max-size=10m --log-opt max-file=2)
fi

container_exists() {
  docker container inspect "$1" >/dev/null 2>&1
}

needs_tm_recreate() {
  local new_image_id="$1"
  if ! container_exists "$CONTAINER_NAME"; then
    return 0
  fi

  local cur_status cur_image_id cur_cmd cur_log_max
  cur_status="$(docker inspect --format '{{.State.Status}}' "$CONTAINER_NAME")"
  cur_image_id="$(docker inspect --format '{{.Image}}' "$CONTAINER_NAME")"
  cur_cmd="$(docker inspect --format '{{join .Config.Cmd " "}}' "$CONTAINER_NAME")"
  cur_log_max="$(docker inspect --format '{{index .HostConfig.LogConfig.Config "max-size"}}' "$CONTAINER_NAME" 2>/dev/null || true)"

  [ "$cur_status" != "running" ] && return 0
  [ "$cur_image_id" != "$new_image_id" ] && return 0
  [ "$cur_cmd" != "--token ${TMTOKEN} start accept" ] && return 0
  if [ "${#LOG_OPTS[@]}" -gt 0 ] && [ "$cur_log_max" != "10m" ]; then
    return 0
  fi
  return 1
}

needs_wt_recreate() {
  local new_image_id="$1"
  if ! container_exists "$WATCHTOWER_NAME"; then
    return 0
  fi

  local cur_status cur_image_id cur_cmd cur_log_max
  cur_status="$(docker inspect --format '{{.State.Status}}' "$WATCHTOWER_NAME")"
  cur_image_id="$(docker inspect --format '{{.Image}}' "$WATCHTOWER_NAME")"
  cur_cmd="$(docker inspect --format '{{join .Config.Cmd " "}}' "$WATCHTOWER_NAME")"
  cur_log_max="$(docker inspect --format '{{index .HostConfig.LogConfig.Config "max-size"}}' "$WATCHTOWER_NAME" 2>/dev/null || true)"

  [ "$cur_status" != "running" ] && return 0
  [ "$cur_image_id" != "$new_image_id" ] && return 0
  [ "$cur_cmd" != "$CONTAINER_NAME" ] && return 0
  if [ "${#LOG_OPTS[@]}" -gt 0 ] && [ "$cur_log_max" != "10m" ]; then
    return 0
  fi
  return 1
}

UPDATED=false

# 拉取最新 TraffMonetizer 镜像
echo "正在拉取最新镜像 ${TM_IMAGE} ..."
docker pull "$TM_IMAGE"
TM_IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$TM_IMAGE")"

if needs_tm_recreate "$TM_IMAGE_ID"; then
  echo "正在部署/更新 TraffMonetizer 容器 (${CONTAINER_NAME}) ..."
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker run -d \
    --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    "${LOG_OPTS[@]}" \
    -e HOME=/var/lib/tm \
    -v "${DATA_VOLUME}:/var/lib/tm" \
    "$TM_IMAGE" \
    --token "$TMTOKEN" start accept >/dev/null
  UPDATED=true
else
  echo "${CONTAINER_NAME} 已是最新镜像且配置未变化，跳过重建。"
fi

# 兼容迁移旧版脚本创建的 watchtower（仅当镜像和监控目标完全匹配旧脚本时移除）
if container_exists "watchtower"; then
  OLD_WT_IMG="$(docker inspect --format '{{.Config.Image}}' watchtower 2>/dev/null || true)"
  OLD_WT_CMD="$(docker inspect --format '{{join .Config.Cmd " "}}' watchtower 2>/dev/null || true)"
  if [ "$OLD_WT_IMG" = "$WATCHTOWER_IMAGE" ] && [ "$OLD_WT_CMD" = "$CONTAINER_NAME" ]; then
    echo "检测到旧版脚本创建的 watchtower 容器，正在迁移至 ${WATCHTOWER_NAME} ..."
    docker rm -f watchtower >/dev/null 2>&1 || true
  fi
fi

# 拉取并部署/更新 Watchtower 自动更新（仅监控 tm 容器）
echo "正在拉取最新镜像 ${WATCHTOWER_IMAGE} ..."
docker pull "$WATCHTOWER_IMAGE"
WT_IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$WATCHTOWER_IMAGE")"

if needs_wt_recreate "$WT_IMAGE_ID"; then
  echo "正在部署/更新 Watchtower 容器 (${WATCHTOWER_NAME}) ..."
  docker rm -f "$WATCHTOWER_NAME" >/dev/null 2>&1 || true
  docker run -d \
    --name "$WATCHTOWER_NAME" \
    --restart unless-stopped \
    "${LOG_OPTS[@]}" \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -e WATCHTOWER_CLEANUP=true \
    -e WATCHTOWER_POLL_INTERVAL=21600 \
    "$WATCHTOWER_IMAGE" \
    "$CONTAINER_NAME" >/dev/null
  UPDATED=true
else
  echo "${WATCHTOWER_NAME} 已是最新镜像且配置未变化，跳过重建。"
fi

# 有容器更新时清理旧的悬空镜像
if [ "$UPDATED" = true ]; then
  docker image prune -f >/dev/null 2>&1 || true
fi

echo ""
echo "部署完成！正在检查容器状态和最近日志..."
sleep 3
docker ps --filter "name=^${CONTAINER_NAME}$" --filter "name=^${WATCHTOWER_NAME}$" --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"
echo ""
echo "--- ${CONTAINER_NAME} 最近日志（看到 connected 即正常）---"
docker logs --tail 10 "$CONTAINER_NAME" 2>&1 || true
echo ""
echo "实时查看日志命令: docker logs -f ${CONTAINER_NAME}"
