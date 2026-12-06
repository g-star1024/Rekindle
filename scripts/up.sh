#!/usr/bin/env bash
# Rekindle · P0 启动链全自动：冷启动 → 进游戏主界面（gate 6600 ESTABLISHED）一条龙
# 用法：
#   scripts/up.sh          冷链：boot → adb 就绪 → ARP 固化 → wm size → 全新拉起游戏 → 点开始 → 等 gate
#   scripts/up.sh resume   快链：-loadvm REKINDLE_SNAP（默认 game-main-v5）→ adb 重连 → 验证进程+gate
# 出口码：0=主界面在线（gate 已连）；非 0=链路断点已打印
# 坑（macOS 自带 bash 3.2 + UTF-8 locale）：$变量名 紧跟全角标点（，。（）等）会被
# 吞进变量名 → set -u 下报 "unbound variable"。铁律：$VAR 后接 CJK 字符必须写 ${VAR}。
# 坑（set -e + pipefail）：grep -c / pidof 零匹配返回 1，命令替换赋值整体即失败，
# 脚本无任何报错静默 EXIT=1。铁律：这类探测管道必须 || true 兜底。
set -euo pipefail

usage() {
  cat <<'EOF'
用法：
  scripts/up.sh          冷启动并进入游戏主界面
  scripts/up.sh resume   恢复快照并验证游戏主界面
  scripts/up.sh --help   显示本帮助

resume 使用 REKINDLE_SNAP 指定的快照。
EOF
}

fail_usage() {
  echo "FAIL: $*" >&2
  usage >&2
  exit 2
}

# 参数路径必须早于 adb 探测、配置加载和 VM 操作，保证帮助与错误零副作用。
case "${1:-}" in
  -h|--help)
    [[ "$#" -eq 1 ]] || fail_usage "--help 不接受额外参数"
    usage
    exit 0
    ;;
  "") [[ "$#" -eq 0 ]] || fail_usage "不接受空参数" ;;
  resume) [[ "$#" -eq 1 ]] || fail_usage "resume 不接受额外参数" ;;
  *) fail_usage "未知命令: $1" ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PIDFILE="${REPO_ROOT}/images/m1-qemu.pid"
ADB_BIN="${REPO_ROOT}/tools/platform-tools/adb"
[[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
[[ -n "$ADB_BIN" ]] || { echo "FAIL: adb 未找到"; exit 1; }
ADB="$ADB_BIN -s 127.0.0.1:15555"

GAME_PKG="com.netease.dhxy.qihoo"
GATE_PORT_HEX="19C8"   # 6600
SNAP_NAME="${REKINDLE_SNAP:-game-main-v5}"

# M4 通用配置后端：config/emulator.conf + presets（环境变量 > 主配置 > 预设 > 内置）
# 预设档位：performance(12G/6核/1080p) | balanced(8G/4核/1080p,默认) | compatibility(4G/4核/720p/std)
source "${REPO_ROOT}/scripts/libconf.sh"

# 快照兼容铁律：resume game-main-v5 必须用 compatibility 档（REKINDLE_PRESET=compatibility），
# -loadvm 要求设备模型/smp/内存与拍摄时严格一致（v5 出生=std+4096+4+coreaudio/ac97，
# ramblock 名按设备型号生成，std≠virtio-vga 直接 -22 拒载）。
# 快照出生配置注释（game-main-v5 拍摄现场·实证）：-vga std + smp 4 + mem 4096
# + 音频 coreaudio+AC97（M3 翻案：HDA+coreaudio 时钟错配 underrun 洪泛
# 60% CPU 死刑；AC97 固定 48kHz 硬件时钟天然吸收错配 → 2min underrun=1、
# audio-service 3.9%、PCM RUNNING 真出声，详见 m2-下载链路根因验证记录.md 续十二）。

die()  { echo "FAIL: $*" >&2; exit 1; }
info() { echo "[up] $*"; }

vm_running() { [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

wait_adb() {  # $1=超时秒；loadvm 后 slirp TCP 状态跳变，需 disconnect 重连
  local deadline=$(( $(date +%s) + $1 ))
  while (( $(date +%s) < deadline )); do
    "$ADB_BIN" disconnect 127.0.0.1:15555 >/dev/null 2>&1 || true
    "$ADB_BIN" connect 127.0.0.1:15555 >/dev/null 2>&1 || true
    [[ "$($ADB shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]] && return 0
    sleep 3
  done
  return 1
}

fix_arp() {  # 三件套之三：静态邻居固化（idempotent；loadvm 会恢复快照时点内存，重放兜底）
  # 根因实锤（2026-10-24 冷链）：guest 根本没有 /sbin/arp（busybox 在 /system/xbin/arp），
  # 且 slirp 不应答 10.0.2.3(DNS) 的 ARP → INCOMPLETE → DNS 全挂 → 游戏 grey_test 超时死循环黑屏。
  # 正解：guest 自带 ip 命令，ip neigh replace ... nud permanent，已验证落表 PERMANENT。
  local i n dev
  dev="$($ADB shell 'su 0 ip -4 route show default 2>/dev/null' | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | tr -d '\r')"
  dev="${dev:-wifi_eth}"
  for i in 1 2 3 4 5; do
    $ADB shell "su 0 ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 dev $dev nud permanent; su 0 ip neigh replace 10.0.2.3 lladdr 52:55:0a:00:02:03 dev $dev nud permanent" >/dev/null 2>&1 || true
    n="$($ADB shell 'su 0 ip neigh show' 2>/dev/null | grep -c 'PERMANENT' | tr -d ' \r' || true)"  # || true 兜底：grep -c 零匹配返回 1，pipefail+set -e 会静默杀脚本
    [[ "$n" -ge 2 ]] && { info "邻居固化: ${n} 条 PERMANENT（dev=${dev}，第 ${i} 次）"; return 0; }
    sleep 3
  done
  info "WARN: 邻居固化 5 次未成（当前 ${n:-0} 条 PERMANENT）——动态学习可自愈，继续"
}

game_pid() { $ADB shell "pidof $GAME_PKG || true" 2>/dev/null | tr -d '\r '; }  # guest 侧 || true：pidof 无匹配返回 1，pipefail+set -e 会静默杀脚本

gate_up() {  # gate 6600 ESTABLISHED（/proc/net/tcp 状态 01）
  [[ "$($ADB shell "su 0 cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | grep -i ':$GATE_PORT_HEX' | grep -c ' 01 '" 2>/dev/null | tr -d '\r')" != "0" ]]
}

wait_gate() {  # $1=超时秒
  local deadline=$(( $(date +%s) + $1 ))
  while (( $(date +%s) < deadline )); do
    gate_up && return 0
    sleep 5
  done
  return 1
}

# ---------- 快链：快照恢复 ----------
if [[ "${1:-}" == "resume" ]]; then
  vm_running && die "VM 已在运行，先 scripts/run.sh stop 再走 resume（-loadvm 只能冷进程加载）"
  REKINDLE_LOADVM="$SNAP_NAME" "${SCRIPT_DIR}/run.sh" boot
  info "loadvm $SNAP_NAME 加载中，等 adb 重连 …"
  wait_adb 90 || die "adb 重连超时"
  fix_arp
  pid="$(game_pid)"; [[ -n "$pid" ]] || die "游戏进程未随快照复活"
  info "游戏进程在线 pid=${pid}，等 gate …"
  wait_gate 60 || die "gate 6600 未恢复"
  info "OK · 主界面在线（快照 ${SNAP_NAME}，pid=${pid}，gate ESTABLISHED）"
  "${SCRIPT_DIR}/run.sh" shot || true
  exit 0
fi

# ---------- 冷链：全新启动 ----------
if ! vm_running; then
  "${SCRIPT_DIR}/run.sh" boot
else
  info "VM 已在运行，跳过 boot，直接续链"
fi
info "等客系统 boot_completed …"
wait_adb 180 || die "boot_completed 超时"
fix_arp

# M4：分辨率/DPI 走配置（REKINDLE_VIDEO/REKINDLE_DPI，config/emulator.conf 或预设档）
if [[ -n "${REKINDLE_VIDEO:-}" ]]; then
  info "钉显示分辨率 ${REKINDLE_VIDEO}"
  $ADB shell wm size "${REKINDLE_VIDEO}"
fi
if [[ -n "${REKINDLE_DPI:-}" ]]; then
  info "钉像素密度 ${REKINDLE_DPI}"
  $ADB shell wm density "${REKINDLE_DPI}"
fi

# 铁律（M2 实锤）：必须 force-stop 后全新拉起——PushLocalService 无头回收进程
# 附加 UI 会在 loading 中途 SIGSEGV（fault addr 0x4c，被 breakpad 吞噬无 tombstone）
info "force-stop 后全新拉起 $GAME_PKG"
$ADB shell am force-stop "$GAME_PKG"
sleep 2
$ADB shell "monkey -p $GAME_PKG -c android.intent.category.LAUNCHER 1" >/dev/null

info "等游戏进程 …"
# SwiftShader 冷启动渲染栈加载慢，进程可见可能 >60s；120s 超时 + 超时后再补一次 monkey
deadline=$(( $(date +%s) + 120 ))
while (( $(date +%s) < deadline )); do
  pid="$(game_pid)"; [[ -n "$pid" ]] && break; sleep 3
done
if [[ -z "${pid:-}" ]]; then
  info "120s 未见进程，补发 monkey"
  $ADB shell "monkey -p $GAME_PKG -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1
  deadline=$(( $(date +%s) + 60 ))
  while (( $(date +%s) < deadline )); do
    pid="$(game_pid)"; [[ -n "$pid" ]] && break; sleep 3
  done
fi
[[ -n "${pid:-}" ]] || die "游戏进程两轮未起"
info "pid=${pid}，等选服屏（loading ~45s）…"
sleep 45

# 开始游戏按钮：wm 1920x1080 生效后 inject 坐标=截图坐标（1:1，pointer_location 实锤）
for i in 1 2 3; do
  info "点开始游戏 (960,877) 第 $i 次，等 gate …"
  $ADB shell input tap 960 877
  wait_gate 60 && { info "OK · 主界面在线（冷链，pid=${pid}，gate ESTABLISHED）"; "${SCRIPT_DIR}/run.sh" shot || true; exit 0; }
done
die "三次点按后 gate 仍未连——截图取证：scripts/run.sh shot"
