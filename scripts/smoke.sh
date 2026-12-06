#!/usr/bin/env bash
# Rekindle · P3 自动冒烟：快照直达主界面 → 六项断言 → PASS/FAIL 报告
# 用法：scripts/smoke.sh           冒烟（VM 不在跑则先走 up.sh resume 冷链拉起）
#       scripts/smoke.sh --tap    追加输入实证：QMP tap「开始游戏」验证坐标链路
# 出口码：0=全绿；1=任一断言 FAIL（明细已打印）；2=参数错误
# 断言集：adb 通 / 游戏进程 / gate 6600 ESTABLISHED / 分辨率 1920x1080 / 无 ANR / 无新 tombstone
# 铁律同 up.sh：bash 3.2 下 $VAR 后接 CJK 必须 ${VAR}；grep -c/pidof 探测管道必须 || true 兜底
set -euo pipefail

usage() {
  cat <<'EOF'
用法：
  scripts/smoke.sh         执行真实 CLI/VM 冒烟
  scripts/smoke.sh --tap   冒烟并追加 QMP 输入实证
  scripts/smoke.sh --help  显示本帮助
EOF
}

fail_usage() {
  echo "FAIL: $*" >&2
  usage >&2
  exit 2
}

# 参数路径必须早于证据目录、adb 探测和 VM 操作，保证帮助与错误零副作用。
case "${1:-}" in
  -h|--help)
    [[ "$#" -eq 1 ]] || fail_usage "--help 不接受额外参数"
    usage
    exit 0
    ;;
  "") [[ "$#" -eq 0 ]] || fail_usage "不接受空参数" ;;
  --tap) [[ "$#" -eq 1 ]] || fail_usage "--tap 不接受额外参数" ;;
  *) fail_usage "未知参数: $1" ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIDFILE="${REPO_ROOT}/images/m1-qemu.pid"
ADB_BIN="${REPO_ROOT}/tools/platform-tools/adb"
[[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
if [[ -z "$ADB_BIN" || ! -x "$ADB_BIN" ]]; then
  echo "FAIL: 未找到可执行的 adb（bundled 与 PATH 均不可用）" >&2
  exit 1
fi
ADB="$ADB_BIN -s 127.0.0.1:15555"
GAME_PKG="com.netease.dhxy.qihoo"
GATE_PORT_HEX="19C8"
EVIDENCE_DIR="${REPO_ROOT}/images/smoke"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS · $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL · $*"; }
info() { echo "[smoke] $*"; }

vm_running() { [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

mkdir -p "$EVIDENCE_DIR"
T0=$(date +%s)

# ---------- 0. 前置：VM 就位（不在跑则 resume 快照链） ----------
if ! vm_running; then
  info "VM 未运行，走 up.sh resume 快照链 …"
  "${SCRIPT_DIR}/up.sh" resume || { echo "FAIL: 快照链未直达主界面"; exit 1; }
else
  info "VM 已在运行（pid=$(cat "$PIDFILE")），直接冒烟"
fi

# ---------- 1. adb 通路 ----------
BOOTED="$($ADB shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
[[ "$BOOTED" == "1" ]] && ok "adb 通路（boot_completed=1）" || bad "adb 通路（boot_completed=${BOOTED:-空}）"

# ---------- 2. 游戏进程 ----------
PID="$($ADB shell "pidof $GAME_PKG || true" 2>/dev/null | tr -d '\r ')"
[[ -n "$PID" ]] && ok "游戏进程在线 pid=${PID}" || bad "游戏进程不在线"

# ---------- 3. gate 6600 ESTABLISHED（主界面铁证） ----------
GATE="$($ADB shell "su 0 cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -i ':$GATE_PORT_HEX' | grep -c ' 01 ' || true" 2>/dev/null | tr -d '\r')"
[[ "${GATE:-0}" != "0" ]] && ok "gate 6600 ESTABLISHED" || bad "gate 6600 未连"

# ---------- 4. 分辨率 ----------
SIZE="$($ADB shell wm size 2>/dev/null | tr -d '\r' || true)"
echo "$SIZE" | grep -q "1920x1080" && ok "分辨率 1920x1080（${SIZE}）" || bad "分辨率异常（${SIZE}）"

# ---------- 5. 无 ANR ----------
FOCUS="$($ADB shell "dumpsys activity lru 2>/dev/null | grep -i 'Not Responding' | head -1 || true" 2>/dev/null | tr -d '\r')"
[[ -z "$FOCUS" ]] && ok "无 ANR" || bad "检出 ANR：${FOCUS}"

# ---------- 6. 无新 tombstone（10 分钟内） ----------
TOMB="$($ADB shell "su 0 find /data/tombstones -name 'tombstone_*' -mmin -10 2>/dev/null | head -3 || true" 2>/dev/null | tr -d '\r')"
[[ -z "$TOMB" ]] && ok "无新 tombstone（10min 窗）" || bad "新 tombstone：${TOMB}"

# ---------- 7. 可选：QMP 输入实证 ----------
if [[ "${1:-}" == "--tap" ]]; then
  info "QMP tap (16252,26443) = 「开始游戏」按钮 49.6%,80.7% …"
  python3 "${SCRIPT_DIR}/w10-qmp-test.py" tap 16252 26443 >/dev/null 2>&1 \
    && ok "QMP tap 已注入（截图复核按钮响应）" || bad "QMP tap 注入失败"
fi

# ---------- 证据：截图 ----------
SHOT="${EVIDENCE_DIR}/smoke-$(date +%Y%m%d-%H%M%S).png"
$ADB exec-out screencap -p > "$SHOT" 2>/dev/null || true
[[ -s "$SHOT" ]] && info "截图落盘 ${SHOT}"

ELAPSED=$(( $(date +%s) - T0 ))
echo "----------------------------------------"
if [[ "$FAIL" -eq 0 ]]; then
  echo "SMOKE PASS · ${PASS} 项全绿 · ${ELAPSED}s"
  exit 0
else
  echo "SMOKE FAIL · ${PASS} 过 ${FAIL} 挂 · ${ELAPSED}s"
  exit 1
fi
