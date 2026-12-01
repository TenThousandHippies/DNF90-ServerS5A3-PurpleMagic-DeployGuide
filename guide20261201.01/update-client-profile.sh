#!/bin/bash
# =============================================================================
# update-client-profile.sh — 运行中服务器更新客户端文件并刷新登录器 profile
#
# 支持三种情况：
#   1) 只更新 Script.pvf
#   2) 只更新 DNF.exe
#   3) 同时更新 DNF.exe + Script.pvf
#
# 安全流程（默认）：
#   提示玩家退出 → 停止游戏服务/gateway → 备份数据库 → 复制新文件
#   → 重新生成 profile → 迁移 Hub → 启动游戏服务/gateway → 校验
#
# 用法：
#   bash /srv/dnf/ops/update-client-profile.sh
#   bash /srv/dnf/ops/update-client-profile.sh --mode pvf --pvf /srv/dnf/assets/Script.pvf
#   bash /srv/dnf/ops/update-client-profile.sh --mode exe --exe /srv/dnf/assets/DNF.exe
#   bash /srv/dnf/ops/update-client-profile.sh --exe DNF.exe --pvf Script.pvf
#   bash /srv/dnf/ops/update-client-profile.sh --mode pvf --pvf Script.pvf --yes
#   bash /srv/dnf/ops/update-client-profile.sh --help
#
# 注意：更新 PVF 会让游戏服务端重新加载，必须短暂停服；请先让玩家退出。
# =============================================================================
set -uo pipefail

PM=${PM_ROOT:-/srv/dnf/PurpleMagic}
SERVER=${SERVER_ROOT:-/srv/dnf/ServerS5A3}
ASSETS=${ASSETS_DIR:-/srv/dnf/assets}
EXE=""
PVF=""
MODE=""
ASSUME_YES=0
ORIG_ARGS=("$@")
SELF=$(readlink -f "$0")

die() { printf '[X] %s\n' "$*" >&2; exit 1; }
ok()  { printf '[OK] %s\n' "$*"; }
warn(){ printf '[!] %s\n' "$*"; }

usage() {
  sed -n '2,20p' "$SELF" | sed 's/^# \{0,1\}//'
}

ask_path() {
  local label=$1 def=$2 p
  while true; do
    printf '%s [%s]: ' "$label" "$def" >&2
    read -r p || return 1
    [ -z "$p" ] && p=$def
    [ -f "$p" ] && { echo "$p"; return 0; }
    warn "文件不存在：$p"
  done
}

pick_mode() {
  echo
  echo "请选择要更新的内容："
  echo "  1) 只更新 Script.pvf"
  echo "  2) 只更新 DNF.exe"
  echo "  3) 同时更新 DNF.exe 和 Script.pvf"
  echo "  4) 退出"
  local m
  read -rp "请输入 1/2/3/4 [1]: " m || exit 1
  case "${m:-1}" in
    1) MODE=pvf ;;
    2) MODE=exe ;;
    3) MODE=both ;;
    4) exit 0 ;;
    *) die "无效选择" ;;
  esac
}

# ---- 参数 ---------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE=${2:-}; shift 2 ;;
    --exe)  EXE=${2:-};  shift 2 ;;
    --pvf)  PVF=${2:-};  shift 2 ;;
    --pm)   PM=${2:-};   shift 2 ;;
    --server) SERVER=${2:-}; shift 2 ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数：$1（用 --help 查看）" ;;
  esac
done

# ---- 没有参数时进入小白菜单 --------------------------------------------
if [ -z "$MODE" ] && [ -z "$EXE" ] && [ -z "$PVF" ]; then
  pick_mode
fi

if [ -n "$EXE" ] && [ -n "$PVF" ]; then
  MODE=both
elif [ -n "$EXE" ] && [ -z "$MODE" ]; then
  MODE=exe
elif [ -n "$PVF" ] && [ -z "$MODE" ]; then
  MODE=pvf
fi

case "$MODE" in
  pvf|exe|both) ;;
  "") die "--mode 只能是 pvf / exe / both" ;;
  *) die "--mode 只能是 pvf / exe / both" ;;
esac

# ---- 选择文件 -----------------------------------------------------------
case "$MODE" in
  pvf)
    [ -n "$PVF" ] || PVF=$(ask_path "新的 Script.pvf 路径" "$ASSETS/Script.pvf") || exit 1
    ;;
  exe)
    [ -n "$EXE" ] || EXE=$(ask_path "新的 DNF.exe 路径" "$ASSETS/DNF.exe") || exit 1
    ;;
  both)
    [ -n "$EXE" ] || EXE=$(ask_path "新的 DNF.exe 路径" "$ASSETS/DNF.exe") || exit 1
    [ -n "$PVF" ] || PVF=$(ask_path "新的 Script.pvf 路径" "$ASSETS/Script.pvf") || exit 1
    ;;
esac

[ -n "$PVF" ] && [ -f "$PVF" ] || { [ "$MODE" = "exe" ] || die "找不到 Script.pvf：$PVF"; }
[ -n "$EXE" ] && [ -f "$EXE" ] || { [ "$MODE" = "pvf" ] || die "找不到 DNF.exe：$EXE"; }
[ -d "$PM" ] || die "PurpleMagic 目录不存在：$PM（可用 --pm 指定）"

CLIENT=$PM/runtime/client-input
LAUNCH=$PM/runtime/launcher-input
STAMP=$(date +%Y%m%d-%H%M%S)

for f in "$LAUNCH/server.json" "$LAUNCH/local-tls.pem" "$LAUNCH/local-tls-key.pem" \
         "$LAUNCH/update-public.pem" "$LAUNCH/profile.json" \
         "$CLIENT/DNF.exe" "$CLIENT/Script.pvf" \
         "$PM/scripts/prepare_launcher_profile.py"; do
  [ -f "$f" ] || die "缺少 $f"
done

# ---- Docker 权限 --------------------------------------------------------
if docker info >/dev/null 2>&1; then
  DOCKER="docker"
elif sudo -n docker info >/dev/null 2>&1; then
  DOCKER="sudo -n docker"
else
  RUN_ARGS=(--pm "$PM" --server "$SERVER" --mode "$MODE")
  [ -n "$EXE" ] && RUN_ARGS+=(--exe "$EXE")
  [ -n "$PVF" ] && RUN_ARGS+=(--pvf "$PVF")
  [ "$ASSUME_YES" = 1 ] && RUN_ARGS+=(--yes)
  exec sg docker -c "$(printf '%q ' "$SELF" "${RUN_ARGS[@]}")"
fi

COMPOSE=(compose --env-file "$PM/runtime/selfhost/compose.env" -f "$PM/deploy/selfhost/compose.yaml")

TOOL=""
for p in /srv/dnf/tools/hub-migrate-profile.py "$PM/../tools/hub-migrate-profile.py" \
         "$PM/../toolkit/tools/hub-migrate-profile.py" \
         "$(dirname "$SELF")/../tools/hub-migrate-profile.py" \
         "$(dirname "$SELF")/tools/hub-migrate-profile.py"; do
  [ -f "$p" ] && TOOL=$p && break
done
[ -n "$TOOL" ] || die "找不到 hub-migrate-profile.py（从工具包复制到 /srv/dnf/tools/）"

cd "$PM" || die "无法进入 $PM"

# ---- 1. 停服 + 备份数据库 ----------------------------------------------
echo "== 1/7 停止服务 =="
SERVER_CONTAINER=${SERVER_CONTAINER:-servers5a3-local-server-1}
if ! $DOCKER ps -a --format '{{.Names}}' | grep -qx "$SERVER_CONTAINER"; then
  die "找不到游戏服务端容器 $SERVER_CONTAINER（不会修改源码，请先确认部署状态）"
fi

if [ "$ASSUME_YES" != 1 ]; then
  echo
  echo "更新 PVF 需要重启游戏服务端。请先让所有玩家关闭游戏客户端和登录器。"
  echo "如果现在还有人在线，继续操作会出现回档、价格不一致或连接中断。"
  read -rp "确认所有人已退出，并继续停服更新？输入 YES 继续 [y/N]: " go
  case "$go" in YES|yes|Y|y) ;; *) echo "已取消"; exit 0 ;; esac
fi

$DOCKER "${COMPOSE[@]}" stop gateway gm edge >/dev/null 2>&1 || warn "gateway/gm/edge 停止失败，继续"
$DOCKER stop "$SERVER_CONTAINER" >/dev/null || die "游戏服务端停止失败"
ok "游戏服务端已停止（数据库保持运行）"

echo "== 2/7 备份数据库 =="
BACKUP_SCRIPT=""
for p in "$(dirname "$SELF")/ops-backup.sh" /srv/dnf/ops/ops-backup.sh "$PM/../ops/ops-backup.sh"; do
  [ -f "$p" ] && BACKUP_SCRIPT=$p && break
done
[ -n "$BACKUP_SCRIPT" ] || die "找不到 ops-backup.sh；请先复制工具包的 ops-backup.sh 到 /srv/dnf/ops/"
bash "$BACKUP_SCRIPT" || die "数据库备份失败；游戏服务端当前已停止，请修复备份后重跑"
ok "数据库备份完成"

# ---- 3. 备份旧文件 ------------------------------------------------------
echo "== 3/7 备份旧文件 =="
cp -f "$CLIENT/DNF.exe" "$CLIENT/DNF.exe.bak-$STAMP"
cp -f "$CLIENT/Script.pvf" "$CLIENT/Script.pvf.bak-$STAMP"
cp -f "$LAUNCH/profile.json" "$LAUNCH/profile-$STAMP.json"
OLD_PROFILE="$LAUNCH/profile-$STAMP.json"
if [ -f runtime/selfhost/private/player-profile.json ]; then
  cp -f runtime/selfhost/private/player-profile.json "runtime/selfhost/private/player-profile.json.bak-$STAMP"
fi
ok "备份完成（$STAMP）"

# ---- 4. 复制新文件 ------------------------------------------------------
echo "== 4/7 复制新客户端文件 =="
case "$MODE" in
  pvf)
    cp -f "$PVF" "$CLIENT/Script.pvf"
    ok "Script.pvf $(sha256sum "$CLIENT/Script.pvf" | cut -d' ' -f1)"
    ;;
  exe)
    cp -f "$EXE" "$CLIENT/DNF.exe"
    ok "DNF.exe $(sha256sum "$CLIENT/DNF.exe" | cut -d' ' -f1)"
    ;;
  both)
    cp -f "$EXE" "$CLIENT/DNF.exe"
    cp -f "$PVF" "$CLIENT/Script.pvf"
    ok "DNF.exe $(sha256sum "$CLIENT/DNF.exe" | cut -d' ' -f1)"
    ok "Script.pvf $(sha256sum "$CLIENT/Script.pvf" | cut -d' ' -f1)"
    ;;
esac

# 服务端游戏进程读取的是 ServerS5A3/runtime/docker/data/Script.pvf；
# 只改 PurpleMagic/client-input 不会改变实际购买价格。
if [ "$MODE" != "exe" ]; then
  SERVER_PVF=$SERVER/runtime/docker/data/Script.pvf
  [ -f "$SERVER_PVF" ] || die "找不到服务端运行时 PVF：$SERVER_PVF"
  cp -f "$SERVER_PVF" "$SERVER_PVF.bak-$STAMP"
  cp -f "$PVF" "$SERVER_PVF"
  ok "服务端 PVF 已更新：$SERVER_PVF"
  if [ -f "$PM/runtime/selfhost/assets/Script.pvf" ]; then
    cp -f "$PM/runtime/selfhost/assets/Script.pvf" "$PM/runtime/selfhost/assets/Script.pvf.bak-$STAMP"
    cp -f "$PVF" "$PM/runtime/selfhost/assets/Script.pvf"
    warn "PurpleMagic 索引仍是旧 PVF；道具/价格变化后请重建索引"
  fi
fi

# ---- 5. 重新生成 profile ------------------------------------------------
echo "== 5/7 重新生成 profile =="
rm -f "$LAUNCH/profile.json"
python3 scripts/prepare_launcher_profile.py \
  --connection "$LAUNCH/server.json" \
  --client "$CLIENT" \
  --certificate "$LAUNCH/local-tls.pem" \
  --public-key "$LAUNCH/update-public.pem" \
  --output "$LAUNCH/profile.json" || die "profile 生成失败"

python3 - "$OLD_PROFILE" "$LAUNCH/profile.json" <<'PY' || die "profile 开关处理失败"
import json, sys
old = json.load(open(sys.argv[1], encoding="utf-8"))
new = json.load(open(sys.argv[2], encoding="utf-8"))
for key in ("EnableQQBinding", "RequireQQBinding"):
    if key in old:
        new[key] = old[key]
new.setdefault("EnableQQBinding", True)
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(new, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("EnableQQBinding=%s RequireQQBinding=%s" % (
    new.get("EnableQQBinding"), new.get("RequireQQBinding")))
PY
ok "profile 已更新"

# ---- 4. 迁移 Hub --------------------------------------------------------
echo "== 6/7 迁移 Hub 发布状态 =="
$DOCKER "${COMPOSE[@]}" stop gateway >/dev/null 2>&1 || true
python3 "$TOOL" --selfhost runtime/selfhost --profile "$LAUNCH/profile.json" || die "Hub 迁移失败"
if ! python3 - runtime/selfhost/hub/state.json "$LAUNCH/profile.json" <<'PY'
import json, sys
st = json.load(open(sys.argv[1], encoding="utf-8"))["published"]
new = json.load(open(sys.argv[2], encoding="utf-8"))
for key in ("ExeSha256", "PvfSha256"):
    a = str(st.get("profile", {}).get(key, "")).lower()
    b = str(new.get(key, "")).lower()
    if a != b:
        print("[X] published %s=%s, expected %s" % (key, a, b))
        sys.exit(1)
print("[OK] published profile matches, sequence", st.get("sequence"))
PY
then
  $DOCKER "${COMPOSE[@]}" up -d gateway >/dev/null 2>&1 || true
  die "Hub 发布状态未更新（见上面 published 哈希）；gateway 已按旧状态启动"
fi

echo "== 7/7 启动游戏服务与 gateway =="
$DOCKER start "$SERVER_CONTAINER" >/dev/null || die "游戏服务端启动失败"
for i in $(seq 1 60); do
  sleep 3
  curl -s --max-time 4 http://127.0.0.1:17002/api/status | grep -q '"ok":true' && break
done
$DOCKER "${COMPOSE[@]}" up -d gateway gm edge >/dev/null || die "gateway/gm/edge 启动失败"
ok "游戏服务端和 gateway 已启动"

# ---- 校验 bootstrap -----------------------------------------------------
echo "== 校验 bootstrap =="
CA=$PM/runtime/selfhost/tls-player/ca.pem
API=$(python3 -c "import json;print(json.load(open('$LAUNCH/profile.json'))['ApiUrl'])")
EXE_HASH=$(sha256sum "$CLIENT/DNF.exe" | cut -d' ' -f1)
PVF_HASH=$(sha256sum "$CLIENT/Script.pvf" | cut -d' ' -f1)
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

for i in $(seq 1 30); do
  sleep 2
  curl -s --max-time 6 --cacert "$CA" -o "$TMP" "$API/launcher/v2/bootstrap.json" 2>/dev/null || true
  [ -s "$TMP" ] && break
done
[ -s "$TMP" ] || {
  warn "无法获取 bootstrap（$API），gateway 日志："
  $DOCKER "${COMPOSE[@]}" logs --tail 50 gateway
  die "校验失败"
}

python3 - "$EXE_HASH" "$PVF_HASH" "$TMP" <<'PY'
import base64, json, sys
want_exe, want_pvf, path = sys.argv[1], sys.argv[2], sys.argv[3]
env = json.load(open(path, encoding="utf-8"))
p = json.loads(base64.b64decode(env["Payload"]))
prof = p["profile"]
print("sequence:", p.get("sequence"))
print("ExeSha256:", prof.get("ExeSha256"), "expected:", want_exe)
print("PvfSha256:", prof.get("PvfSha256"), "expected:", want_pvf)
ok_exe = str(prof.get("ExeSha256", "")).lower() == want_exe.lower()
ok_pvf = str(prof.get("PvfSha256", "")).lower() == want_pvf.lower()
print("[%s] ExeSha256" % ("PASS" if ok_exe else "FAIL"))
print("[%s] PvfSha256" % ("PASS" if ok_pvf else "FAIL"))
sys.exit(0 if ok_exe and ok_pvf else 1)
PY
RESULT=$?
[ "$RESULT" = 0 ] || die "bootstrap 哈希不一致；备份在 $CLIENT/*.bak-$STAMP 和 $LAUNCH/profile-$STAMP.json"

ok "完成：客户端重启登录器即可拉到新 profile（无需重编登录器）"
echo "回滚："
echo "  cp $CLIENT/DNF.exe.bak-$STAMP $CLIENT/DNF.exe"
echo "  cp $CLIENT/Script.pvf.bak-$STAMP $CLIENT/Script.pvf"
[ "$MODE" != "exe" ] && echo "  cp $SERVER/runtime/docker/data/Script.pvf.bak-$STAMP $SERVER/runtime/docker/data/Script.pvf"
echo "  cp $LAUNCH/profile-$STAMP.json $LAUNCH/profile.json"
echo "  python3 $TOOL --selfhost runtime/selfhost --profile $LAUNCH/profile.json"
echo "  $DOCKER ${COMPOSE[*]} up -d gateway"
