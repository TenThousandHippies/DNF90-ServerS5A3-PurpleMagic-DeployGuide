#!/bin/bash
# =============================================================================
# ops-setup-qq-binding.sh — 一键配置 QQ 绑定（会先让你选方案）
#
# 方案 A：在 DNF 服务器 Docker 部署 AstrBot + NapCat（推荐，全自动起容器）
# 方案 B：复用现有 AstrBot + NapCat（机器人在另一台服务器）
# 方案 C：在 DNF 服务器运行官方 QQ Agent（旧方案，不推荐）
# 方案 D：只开本机 127.0.0.1:8782（机器人已同机或自己接）
# 方案 E：不配置，跳过（不修改任何配置）
#
# 用法：
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh                    # 交互选择
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh --mode a           # Docker AstrBot + NapCat
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh --mode b --remote root@152.32.216.181
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh --mode c           # QQ Agent（旧方案）
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh --mode d           # 只开本机接口
#   bash /srv/dnf/ops/ops-setup-qq-binding.sh --mode e           # 不配置
# =============================================================================
set -uo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
PM=${PM_ROOT:-/srv/dnf/PurpleMagic}
MODE=""
REMOTE=""
REMOTE_PORT=18782
SSH_PORT=22
KEY=${SSH_KEY:-$HOME/.ssh/id_ed25519}
ASTRBOT_DIR=/root/astrbot/data
QQAGENT_DIR=/srv/dnf/qq-agent
QQAGENT_REPO=${QQAGENT_REPO:-https://github.com/TenThousandHippies/QQ-agent-90cn.git}
QQAGENT_ZIP_URL=${QQAGENT_ZIP_URL:-}
IMAGE_SOURCE=""
IMAGE_DIR=""
ASTRBOT_TAR=""
NAPCAT_TAR=""
ASTRBOT_IMAGE=""
NAPCAT_IMAGE=""
NAPCAT_WEBUI_PORT=""
ASSUME_YES=0
SELF=$(readlink -f "$0")

die() { printf '[X] %s\n' "$*" >&2; exit 1; }
ok()  { printf '[OK] %s\n' "$*"; }
warn(){ printf '[!] %s\n' "$*"; }
qq_pct(){ printf '[%3d%%] %s\n' "$1" "$2"; }

node_major() {
  command -v node >/dev/null 2>&1 || { echo 0; return; }
  node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0
}

ensure_node() {
  local major; major=$(node_major)
  qq_pct 5 "检查 Node.js 版本"
  if [ "$major" -ge 22 ]; then
    ok "Node.js $(node -v)"
    return 0
  fi
  qq_pct 10 "未检测到 Node.js 22+，准备自动安装"
  echo "-> 开始自动安装（Ubuntu/Debian）"
  command -v curl >/dev/null 2>&1 || {
    sudo apt-get update -qq && sudo apt-get install -y -qq curl ca-certificates xz-utils || die "无法安装 curl"
  }
  if command -v apt-get >/dev/null 2>&1; then
    qq_pct 25 "下载 NodeSource 22.x 配置"
    if curl -fsSL --progress-bar --retry 2 --connect-timeout 15 --max-time 60         https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh; then
      sudo -E bash /tmp/nodesource_setup.sh >/tmp/nodesource_setup.log 2>&1 || true
      sudo apt-get install -y -qq nodejs >/tmp/nodesource_install.log 2>&1 || true
    fi
  fi
  hash -r 2>/dev/null || true
  major=$(node_major)
  if [ "$major" -lt 22 ]; then
    qq_pct 45 "NodeSource 不可用，改用官方/镜像 tarball"
    local arch version base url
    case "$(uname -m)" in
      x86_64|amd64) arch=x64 ;;
      aarch64|arm64) arch=arm64 ;;
      *) die "不支持的 CPU 架构：$(uname -m)" ;;
    esac
    version=${NODE_VERSION:-22.22.2}
    for base in https://nodejs.org/dist https://npmmirror.com/mirrors/node; do
      url="$base/v$version/node-v$version-linux-$arch.tar.xz"
      echo "-> 尝试 $url"
      if curl -fL --progress-bar --retry 3 --connect-timeout 20 --max-time 300 "$url" -o /tmp/node.tar.xz; then
        break
      fi
      rm -f /tmp/node.tar.xz
    done
    [ -s /tmp/node.tar.xz ] || die "Node.js 下载失败（可设置 NODE_VERSION 后重试）"
    qq_pct 55 "解压并安装 Node.js tarball"
    sudo mkdir -p /usr/local/lib/nodejs
    sudo tar -xJf /tmp/node.tar.xz -C /usr/local/lib/nodejs || die "解压 Node.js 失败"
    sudo ln -sf "/usr/local/lib/nodejs/node-v$version-linux-$arch/bin/node" /usr/local/bin/node
    sudo ln -sf "/usr/local/lib/nodejs/node-v$version-linux-$arch/bin/npm" /usr/local/bin/npm
    sudo ln -sf "/usr/local/lib/nodejs/node-v$version-linux-$arch/bin/npx" /usr/local/bin/npx
    hash -r 2>/dev/null || true
  fi
  major=$(node_major)
  qq_pct 65 "验证 Node.js 安装"
  [ "$major" -ge 22 ] || die "Node.js 安装失败，请手动安装 22+ 后重跑 --mode b"
  qq_pct 70 "Node.js $(node -v) 就绪"
}

ensure_git() {
  command -v git >/dev/null 2>&1 && return 0
  echo "-> 安装 git"
  sudo apt-get update -qq && sudo apt-get install -y -qq git || die "git 安装失败"
}

prepare_qqagent_dir() {
  if [ -d "$QQAGENT_DIR" ] && [ -w "$QQAGENT_DIR" ]; then
    return 0
  fi
  echo "-> 准备 $QQAGENT_DIR（sudo 创建并授权给当前用户）"
  sudo mkdir -p "$QQAGENT_DIR" || die "无法创建 $QQAGENT_DIR"
  sudo chown -R "$(id -u):$(id -g)" "$QQAGENT_DIR" || die "无法授权 $QQAGENT_DIR"
}

install_qqagent() {
  local repo inner
  if [ -n "$QQAGENT_ZIP_URL" ]; then
    echo "-> 下载 QQ Agent ZIP：$QQAGENT_ZIP_URL"
    curl -fL --retry 3 --connect-timeout 20 --max-time 300 "$QQAGENT_ZIP_URL" -o /tmp/qqagent.zip || return 1
    rm -rf "$QQAGENT_DIR"; mkdir -p "$QQAGENT_DIR"
    python3 -m zipfile -e /tmp/qqagent.zip "$QQAGENT_DIR" || return 1
    inner=$(find "$QQAGENT_DIR" -mindepth 1 -maxdepth 1 -type d | head -1)
    if [ -n "$inner" ] && [ -f "$inner/package.json" ]; then
      cp -a "$inner"/. "$QQAGENT_DIR"/ && rm -rf "$inner"
    fi
    return 0
  fi
  for repo in "$QQAGENT_REPO"; do
    echo "-> git clone $repo"
    rm -rf "$QQAGENT_DIR"
    if git clone --depth 1 "$repo" "$QQAGENT_DIR" 2>/tmp/qqagent_clone.err; then
      return 0
    fi
    sed -n '1,3p' /tmp/qqagent_clone.err >&2 || true
  done
  return 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE=${2:-}; shift 2 ;;
    --remote) REMOTE=${2:-}; shift 2 ;;
    --remote-port) REMOTE_PORT=${2:-}; shift 2 ;;
    --ssh-port) SSH_PORT=${2:-}; shift 2 ;;
    --key) KEY=${2:-}; shift 2 ;;
    --astrbot-dir) ASTRBOT_DIR=${2:-}; shift 2 ;;
    --qqagent-dir) QQAGENT_DIR=${2:-}; shift 2 ;;
    --images) IMAGE_SOURCE=${2:-}; shift 2 ;;
    --image-dir) IMAGE_DIR=${2:-}; shift 2 ;;
    --astrbot-tar) ASTRBOT_TAR=${2:-}; shift 2 ;;
    --napcat-tar) NAPCAT_TAR=${2:-}; shift 2 ;;
    --astrbot-image) ASTRBOT_IMAGE=${2:-}; shift 2 ;;
    --napcat-image) NAPCAT_IMAGE=${2:-}; shift 2 ;;
    --napcat-webui-port) NAPCAT_WEBUI_PORT=${2:-}; shift 2 ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --local-only) MODE=d; shift ;;
    -h|--help) sed -n '2,22p' "$SELF"; exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
done

if [ -z "$MODE" ]; then
  cat <<'EOF'
请选择 QQ 绑定方案：
  1) 方案 A：在 DNF 服务器 Docker 部署 AstrBot + NapCat（推荐）
  2) 方案 B：复用现有 AstrBot + NapCat（机器人在另一台服务器）
  3) 方案 C：在 DNF 服务器运行官方 QQ Agent（旧方案，不推荐）
  4) 方案 D：只开本机接口 127.0.0.1:8782
  5) 方案 E：不配置，跳过（不启用 QQ 绑定）
EOF
  read -rp "请输入 1/2/3/4/5 [1]: " pick
  case "${pick:-1}" in
    1) MODE=a ;;
    2) MODE=b ;;
    3) MODE=c ;;
    4) MODE=d ;;
    5) MODE=e ;;
    *) die "无效选择" ;;
  esac
fi

# 兼容旧参数 --mode skip
[ "$MODE" = "skip" ] && MODE=e
case "$MODE" in a|b|c|d|e) ;; *) die "MODE 只能是 a/b/c/d/e" ;; esac

if [ "$MODE" = "e" ]; then
  echo "已跳过：未修改 gateway.json，未建立隧道，未安装任何机器人插件。"
  echo "玩家仍可正常注册/登录/改密；登录器建议把 EnableQQBinding 设为 false。"
  exit 0
fi

[ -x "$DIR/ops-enable-qq-bot.sh" ] || die "缺少 $DIR/ops-enable-qq-bot.sh"

echo "== 1/3 开启网关 QQ 接口 =="
bash "$DIR/ops-enable-qq-bot.sh" || die "开启网关 QQ 接口失败"

TOKEN=$(python3 - "$PM/runtime/selfhost/gateway.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(d.get("qq_bot_token", ""))
PY
) || die "读取 qq_bot_token 失败"
[ ${#TOKEN} -ge 32 ] || die "qq_bot_token 无效"

ENDPOINT="http://127.0.0.1:8782"

if [ "$MODE" = "a" ]; then
  echo "== 2/3 在 DNF 服务器 Docker 部署 AstrBot + NapCat =="
  HELPER="$DIR/ops-astrbot-napcat.sh"
  [ -f "$HELPER" ] || die "缺少 $HELPER（用最新工具包覆盖 ops 目录）"
  HELPER_ARGS=()
  [ -n "$IMAGE_SOURCE" ] && HELPER_ARGS+=(--images "$IMAGE_SOURCE")
  [ -n "$IMAGE_DIR" ] && HELPER_ARGS+=(--image-dir "$IMAGE_DIR")
  [ -n "$ASTRBOT_TAR" ] && HELPER_ARGS+=(--astrbot-tar "$ASTRBOT_TAR")
  [ -n "$NAPCAT_TAR" ] && HELPER_ARGS+=(--napcat-tar "$NAPCAT_TAR")
  [ -n "$ASTRBOT_IMAGE" ] && HELPER_ARGS+=(--astrbot-image "$ASTRBOT_IMAGE")
  [ -n "$NAPCAT_IMAGE" ] && HELPER_ARGS+=(--napcat-image "$NAPCAT_IMAGE")
  [ -n "$NAPCAT_WEBUI_PORT" ] && HELPER_ARGS+=(--webui-port "$NAPCAT_WEBUI_PORT")
  QQ_BOT_TOKEN="$TOKEN" bash "$HELPER" "${HELPER_ARGS[@]}" || die "AstrBot + NapCat 部署失败"
  echo "== 3/3 等待你完成 AstrBot/NapCat 初始化 =="
  cat <<EOF

下一步（Docker 方案 A）：
  1. SSH 隧道：ssh -L 6185:127.0.0.1:6185 -L 16099:127.0.0.1:16099 ubuntu@<服务器IP>
  2. 打开 NapCat http://127.0.0.1:16099/webui/，扫码登录机器人 QQ
  3. NapCat 网络配置 → 新建 WebSocket 客户端：
       ws://host.docker.internal:6199/ws
     不要启用 WebSocket 服务/反向服务
  4. 打开 AstrBot http://127.0.0.1:6185，完成初始化并确认 aiocqhttp/OneBot v11
  5. AstrBot 插件页启用「PurpleMagic 账号绑定」，填：
       endpoint: $ENDPOINT
       token:    $TOKEN
  6. GM → 反作弊 → 账号与 QQ 号，添加允许群并选择绑定方式

EOF

elif [ "$MODE" = "b" ]; then
  if [ -z "$REMOTE" ]; then
    read -rp "机器人服务器 SSH（如 root@152.32.216.181）: " REMOTE
  fi
  [ -n "$REMOTE" ] || die "方案 B 需要机器人服务器 SSH"

  ssh_ok() { ssh -o BatchMode=yes -o ConnectTimeout=8 -p "$SSH_PORT" -i "$KEY" "$REMOTE" 'echo ok' >/dev/null 2>&1; }

  if [ ! -f "$KEY" ]; then
    mkdir -p "$(dirname "$KEY")"
    ssh-keygen -t ed25519 -N '' -f "$KEY" >/dev/null 2>&1 || die "生成 SSH 密钥失败：$KEY"
    ok "已生成 SSH 密钥：$KEY"
  fi

  if ! ssh_ok; then
    echo "需要把公钥复制到 $REMOTE（会提示输入一次该服务器密码）"
    DO_COPY=0
    if [ "$ASSUME_YES" = 1 ]; then
      DO_COPY=1
    elif [ -t 0 ]; then
      read -rp "现在执行 ssh-copy-id？[Y/n]: " ans
      [ -z "$ans" ] || [ "$ans" = y ] || [ "$ans" = Y ] && DO_COPY=1
    fi
    if [ "$DO_COPY" = 1 ]; then
      ssh-copy-id -i "$KEY.pub" -p "$SSH_PORT" "$REMOTE" || true
    fi
    if ! ssh_ok; then
      printf '[X] 免密 SSH 仍未配置。请在 DNF 服务器手动执行：\n'
      printf '    ssh-copy-id -i %s.pub -p %s %s\n' "$KEY" "$SSH_PORT" "$REMOTE"
      printf '然后重跑：bash %s --mode b --remote %s\n' "$SELF" "$REMOTE"
      exit 1
    fi
    ok "免密 SSH 已配置"
  fi

  echo "== 2/3 建立持久隧道 =="
  bash "$DIR/ops-setup-qq-tunnel.sh" --remote "$REMOTE" --remote-port "$REMOTE_PORT" \
    --ssh-port "$SSH_PORT" --key "$KEY" || die "隧道配置失败"
  ENDPOINT="http://127.0.0.1:$REMOTE_PORT"

  echo "== 3/3 复制 AstrBot 插件 =="
  SRC=""
  for c in "$DIR/astrbot-plugin/purplemagic-binding" "$DIR/../toolkit/astrbot-plugin/purplemagic-binding" \
           "$PM/../toolkit/astrbot-plugin/purplemagic-binding" "$PM/../astrbot-plugin/purplemagic-binding"; do
    [ -d "$c" ] && SRC=$c && break
  done
  if [ -n "$SRC" ] && [ -d "$SRC" ]; then
    ssh -o BatchMode=yes -p "$SSH_PORT" -i "$KEY" "$REMOTE" "mkdir -p '$ASTRBOT_DIR/plugins'" || die "创建远端插件目录失败"
    scp -q -r -P "$SSH_PORT" -i "$KEY" "$SRC" "$REMOTE:$ASTRBOT_DIR/plugins/" || die "复制插件失败"
    ok "已复制到 $REMOTE:$ASTRBOT_DIR/plugins/purplemagic-binding"
    CONTAINER=$(ssh -o BatchMode=yes -p "$SSH_PORT" -i "$KEY" "$REMOTE" \
      "docker ps --format '{{.Names}}' | grep -i astrbot | head -1" 2>/dev/null || true)
    if [ -n "$CONTAINER" ]; then
      ssh -o BatchMode=yes -p "$SSH_PORT" -i "$KEY" "$REMOTE" "docker restart '$CONTAINER'" >/dev/null \
        && ok "已重启 AstrBot 容器：$CONTAINER"
    else
      warn "未检测到 astrbot 容器，请手动重启 AstrBot"
    fi
  else
    warn "工具包里没有 astrbot-plugin/purplemagic-binding，跳过插件复制"
  fi

  cat <<EOF

下一步（AstrBot 页面）：
  1. 打开「插件」→「PurpleMagic 账号绑定」
  2. endpoint 填：$ENDPOINT
  3. token 填：$TOKEN
  4. 启用插件
  5. 确认 NapCat 已连接、机器人在允许群内

EOF

elif [ "$MODE" = "c" ]; then
  echo "== 2/3 准备 QQ Agent =="
  qq_pct 5 "准备 QQ Agent 环境"
  ensure_node
  ensure_git

  qq_pct 75 "准备 $QQAGENT_DIR"
  prepare_qqagent_dir
  if [ ! -f "$QQAGENT_DIR/package.json" ]; then
    qq_pct 80 "克隆 QQ Agent 源码"
    install_qqagent || {
      warn "无法从 GitHub 获取 QQ Agent（仓库可能改名/私有）"
      echo "请把 QQ Agent 0.4 源码放到 $QQAGENT_DIR，或用："
      echo "  QQAGENT_ZIP_URL=<zip直链> bash $SELF --mode c"
      echo "  bash $SELF --mode c --qqagent-dir <已解压目录>"
      exit 1
    }
  else
    ok "已存在 $QQAGENT_DIR"
  fi
  if [ -f "$QQAGENT_DIR/package.json" ]; then
    qq_pct 85 "安装 Node 依赖（npm install）"
    echo "-> npm install"
    (cd "$QQAGENT_DIR" && npm install --omit=dev --no-audit --no-fund) ||
      (cd "$QQAGENT_DIR" && npm install --omit=dev --no-audit --no-fund --registry=https://registry.npmmirror.com) ||
      die "npm install 失败"
  else
    warn "$QQAGENT_DIR 缺少 package.json，请确认是 QQ Agent 0.4 源码"
  fi

  echo "== 3/3 安装官方绑定插件 =="
  SRC="$PM/integrations/qq-agent/plugins/purplemagic-binding"
  [ -d "$SRC" ] || SRC="$DIR/integrations/qq-agent/plugins/purplemagic-binding"
  [ -d "$SRC" ] || die "找不到官方插件目录 integrations/qq-agent/plugins/purplemagic-binding"
  mkdir -p "$QQAGENT_DIR/plugins"
  rm -rf "$QQAGENT_DIR/plugins/purplemagic-binding"
  cp -r "$SRC" "$QQAGENT_DIR/plugins/"
  python3 "$PM/integrations/qq-agent/install_adapter.py" "$QQAGENT_DIR" \
    || python3 "$DIR/integrations/qq-agent/install_adapter.py" "$QQAGENT_DIR" \
    || die "安装 QQ Agent 适配失败"
  qq_pct 95 "安装 PurpleMagic 绑定插件"
  ok "官方插件与适配已安装到 $QQAGENT_DIR"
  qq_pct 100 "QQ Agent 环境准备完成"

  cat <<EOF

下一步（QQ Agent）：
  1. 配置 OneBot（NapCat/Lagrange）连接，登录机器人 QQ；
  2. 打开「插件 → PurpleMagic 账号绑定」，填：
       endpoint: http://127.0.0.1:8782
       token   : $TOKEN
  3. 启动 QQ Agent（无桌面服务器用 npm run server；不要用 Electron 的 npm start）
  4. 机器人加入 GM 配置的允许群

EOF

elif [ "$MODE" = "d" ]; then
  echo "== 2/3 仅开启本机接口 =="
  ok "只开启 127.0.0.1:8782（未建隧道、未装插件）"
else
  echo "已跳过：未修改 gateway.json，未建立隧道，未安装任何机器人插件。"
fi

echo
ok "QQ 绑定接口已就绪"
echo "  endpoint: $ENDPOINT"
echo "  token   : $TOKEN"
echo
echo "最后别忘了：GM → 反作弊 → 账号与 QQ 号 → 添加允许群并选择绑定方式。"
echo "机器人服务器换 IP：重跑本脚本，方案 B 传新的 --remote 即可（Token 不变）。"
