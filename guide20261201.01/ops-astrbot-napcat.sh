#!/bin/bash
# =============================================================================
# ops-astrbot-napcat.sh — 在 DNF 服务器 Docker 部署 AstrBot + NapCat
#
# 方案 A：假设 .130 没有 NapCat 容器，直接创建标准的 astrbot / napcat。
#
# 组件：
#   astrbot   AstrBot，host 网络，WebUI 6185，OneBot v11 WS 6199
#   napcat    NapCat，bridge 网络，WebUI 6099（映射到公网）
#
# 数据卷（按你的要求）：
#   /srv/astrbot/data                  -> /AstrBot/data
#   /srv/astrbot/napcat/config         -> /app/napcat/config
#   /srv/astrbot/ntqq                  -> /app/.config/QQ
#
# OneBot：
#   NapCat 作为 WebSocket 客户端 → ws://host.docker.internal:6199/ws → AstrBot
#
# PurpleMagic：
#   AstrBot 是 host 网络，插件 endpoint 用 http://127.0.0.1:8782
#
# 后台运行：
#   docker compose up -d + restart: unless-stopped，关闭终端不影响。
# =============================================================================
set -uo pipefail

ROOT=${QQBOT_ROOT:-/srv/dnf/qq-bot}
ASTRBOT_IMAGE=${ASTRBOT_IMAGE:-soulter/astrbot:latest}
NAPCAT_IMAGE=${NAPCAT_IMAGE:-mlikiowa/napcat-docker:latest}
NAPCAT_WEBUI_PORT=${NAPCAT_WEBUI_PORT:-6099}
ASTRBOT_DATA=${ASTRBOT_DATA:-/srv/astrbot/data}
NAPCAT_CONFIG=${NAPCAT_CONFIG:-/srv/astrbot/napcat/config}
NAPCAT_QQ=${NAPCAT_QQ:-/srv/astrbot/ntqq}
QQ_BOT_TOKEN=${QQ_BOT_TOKEN:-}
PLUGIN_SRC=${PLUGIN_SRC:-}
IMAGE_SOURCE=${QQBOT_IMAGE_SOURCE:-}
IMAGE_DIR=${QQBOT_IMAGE_DIR:-/srv/dnf/images}
ASTRBOT_TAR=${ASTRBOT_TAR:-}
NAPCAT_TAR=${NAPCAT_TAR:-}

ok(){ printf '[OK] %s\n' "$*"; }
warn(){ printf '[!] %s\n' "$*"; }
die(){ printf '[X] %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --images) IMAGE_SOURCE=${2:-}; shift 2 ;;
    --image-dir) IMAGE_DIR=${2:-}; shift 2 ;;
    --astrbot-tar) ASTRBOT_TAR=${2:-}; shift 2 ;;
    --napcat-tar) NAPCAT_TAR=${2:-}; shift 2 ;;
    --astrbot-image) ASTRBOT_IMAGE=${2:-}; shift 2 ;;
    --napcat-image) NAPCAT_IMAGE=${2:-}; shift 2 ;;
    --webui-port) NAPCAT_WEBUI_PORT=${2:-}; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
done

command -v docker >/dev/null 2>&1 || die "缺少 docker"
docker compose version >/dev/null 2>&1 || die "缺少 docker compose"

if [ -z "$IMAGE_SOURCE" ]; then
  if [ -t 0 ]; then
    echo "AstrBot / NapCat 镜像来源："
    echo "  1) 本地镜像包（docker save 的 .tar.gz，适合离线/国内网络）"
    echo "  2) 在线拉取（docker pull）"
    read -rp "请选择 [1/2，默认 1]: " pick
    case "${pick:-1}" in
      1) IMAGE_SOURCE=local ;;
      2) IMAGE_SOURCE=pull ;;
      *) die "无效选择" ;;
    esac
  else
    IMAGE_SOURCE=local
  fi
fi
case "$IMAGE_SOURCE" in local|pull) ;; *) die "--images 只能是 local 或 pull" ;; esac

# 假设 .130 没有旧的 astrbot/napcat 容器；有则停止，避免同名冲突
for cn in astrbot napcat; do
  if sg docker -c "docker ps -a --format '{{.Names}}'" 2>/dev/null | grep -qx "$cn"; then
    die "已存在容器 $cn；方案 A 假设没有旧 NapCat/AstrBot，请先手动删除或改名"
  fi
done

sudo mkdir -p "$ROOT" "$ASTRBOT_DATA" "$NAPCAT_CONFIG" "$NAPCAT_QQ"
sudo chown -R "$(id -u):$(id -g)" "$ROOT" "$ASTRBOT_DATA" "$NAPCAT_CONFIG" "$NAPCAT_QQ" 2>/dev/null || true

find_image() {
  local kw=$1 explicit=${2:-} found
  if [ -n "$explicit" ]; then
    [ -f "$explicit" ] || die "镜像包不存在：$explicit"
    echo "$explicit"; return 0
  fi
  [ -d "$IMAGE_DIR" ] || return 1
  found=$(find "$IMAGE_DIR" -maxdepth 2 -type f -name "*.tar.gz" -iname "*${kw}*" | sort | tail -1)
  [ -n "$found" ] && echo "$found"
}

verify_tar() {
  local f=$1 expected actual
  [ -f "$f" ] || die "镜像包不存在：$f"
  if [ -f "$f.sha256" ]; then
    expected=$(awk '{print $1}' "$f.sha256" | head -1)
    actual=$(sha256sum "$f" | awk '{print $1}')
    [ "$expected" = "$actual" ] || die "SHA256 校验失败：$f"
    ok "SHA256 校验通过：$(basename "$f")"
  else
    warn "没有 .sha256，跳过校验：$(basename "$f")"
  fi
}

load_local_images() {
  local at nt
  at=$(find_image astrbot "$ASTRBOT_TAR") || true
  nt=$(find_image napcat "$NAPCAT_TAR") || true
  [ -n "$at" ] || die "未找到 AstrBot 镜像包（*astrbot*.tar.gz），可用 --astrbot-tar 指定"
  [ -n "$nt" ] || die "未找到 NapCat 镜像包（*napcat*.tar.gz），可用 --napcat-tar 指定"

  echo "== 导入本地镜像 =="
  echo "  AstrBot: $at"
  echo "  NapCat : $nt"
  verify_tar "$at"
  verify_tar "$nt"

  sg docker -c "docker load -i '$at'" || die "AstrBot 镜像导入失败"
  sg docker -c "docker load -i '$nt'" || die "NapCat 镜像导入失败"

  sg docker -c "docker image inspect '$ASTRBOT_IMAGE'" >/dev/null 2>&1 || \
    die "导入后找不到镜像 $ASTRBOT_IMAGE；请用 --astrbot-image 指定实际 tag"
  sg docker -c "docker image inspect '$NAPCAT_IMAGE'" >/dev/null 2>&1 || \
    die "导入后找不到镜像 $NAPCAT_IMAGE；请用 --napcat-image 指定实际 tag"
  ok "本地镜像已导入"
}

pull_images() {
  echo "== 在线拉取镜像 =="
  sg docker -c "docker pull '$ASTRBOT_IMAGE'" || die "AstrBot 镜像拉取失败"
  sg docker -c "docker pull '$NAPCAT_IMAGE'" || die "NapCat 镜像拉取失败"
  ok "在线镜像已拉取"
}

if [ "$IMAGE_SOURCE" = "local" ]; then
  load_local_images
else
  pull_images
fi

cat > "$ROOT/.env" <<EOF
ASTRBOT_IMAGE=$ASTRBOT_IMAGE
NAPCAT_IMAGE=$NAPCAT_IMAGE
NAPCAT_WEBUI_PORT=$NAPCAT_WEBUI_PORT
NAPCAT_UID=$(id -u)
NAPCAT_GID=$(id -g)
EOF

cat > "$ROOT/compose.yaml" <<EOF
services:
  astrbot:
    image: \${ASTRBOT_IMAGE}
    container_name: astrbot
    network_mode: host
    restart: unless-stopped
    volumes:
      - $ASTRBOT_DATA:/AstrBot/data
      - /etc/localtime:/etc/localtime:ro
      - /etc/timezone:/etc/timezone:ro

  napcat:
    image: \${NAPCAT_IMAGE}
    container_name: napcat
    restart: unless-stopped
    ports:
      - "\${NAPCAT_WEBUI_PORT}:6099"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    environment:
      - NAPCAT_UID=\${NAPCAT_UID}
      - NAPCAT_GID=\${NAPCAT_GID}
    volumes:
      - $NAPCAT_CONFIG:/app/napcat/config
      - $NAPCAT_QQ:/app/.config/QQ
EOF

echo "== 启动 AstrBot + NapCat（后台）=="
sg docker -c "cd '$ROOT' && docker compose --env-file .env up -d" || die "docker compose up 失败"
sg docker -c "cd '$ROOT' && docker compose --env-file .env ps"

# 复制 PurpleMagic AstrBot 插件
if [ -z "$PLUGIN_SRC" ]; then
  for p in \
    "$(dirname "$0")/astrbot-plugin/purplemagic-binding" \
    "/srv/dnf/toolkit/astrbot-plugin/purplemagic-binding" \
    "/srv/dnf/PurpleMagic/../toolkit/astrbot-plugin/purplemagic-binding" \
    "/srv/dnf/PurpleMagic/astrbot-plugin/purplemagic-binding"; do
    [ -d "$p" ] && PLUGIN_SRC="$p" && break
  done
fi
if [ -n "$PLUGIN_SRC" ] && [ -d "$PLUGIN_SRC" ]; then
  mkdir -p "$ASTRBOT_DATA/plugins"
  rm -rf "$ASTRBOT_DATA/plugins/purplemagic-binding"
  cp -r "$PLUGIN_SRC" "$ASTRBOT_DATA/plugins/"
  sg docker -c "docker restart astrbot" >/dev/null 2>&1 || true
  ok "PurpleMagic AstrBot 插件已复制并重启 AstrBot"
else
  warn "未找到 astrbot-plugin/purplemagic-binding，跳过插件复制"
fi

PUBLIC_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

AstrBot / NapCat 已后台启动，关闭当前终端不会停止。

公网访问（需要在云安全组/防火墙放行端口）：
  AstrBot : http://${PUBLIC_IP:-<服务器公网IP>}:6185
  NapCat  : http://${PUBLIC_IP:-<服务器公网IP>}:${NAPCAT_WEBUI_PORT}/webui/

首次配置：
1. 打开 NapCat WebUI，扫码登录机器人 QQ；
2. NapCat 网络配置 → 新建「WebSocket 客户端」：
     URL: ws://host.docker.internal:6199/ws
     心跳/重连间隔: 1000
     不要启用 WebSocket 服务/反向服务
3. 打开 AstrBot WebUI，完成初始化；
4. 确认 AstrBot 的 aiocqhttp / OneBot v11 平台监听 6199；
5. AstrBot 插件页启用「PurpleMagic 账号绑定」，填：
     endpoint: http://127.0.0.1:8782
     token   : ${QQ_BOT_TOKEN:-<ops-setup-qq-binding.sh 打印的 qq_bot_token>}
6. GM → 反作弊 → 账号与 QQ 号，添加允许群。

数据目录：
  AstrBot:      $ASTRBOT_DATA
  NapCat 配置:  $NAPCAT_CONFIG
  NapCat QQ:    $NAPCAT_QQ

后台管理：
  cd $ROOT && docker compose --env-file .env ps
  docker logs --tail 100 astrbot
  docker logs --tail 100 napcat
  cd $ROOT && docker compose --env-file .env restart
EOF
