#!/usr/bin/env bash
# Rekindle · M0 开机验证：QEMU + HVF 启动 Android-x86 9.0-r2
# 用法：
#   scripts/start-vm.sh boot   后台启动虚拟机（无头模式，shot 命令抓屏取证）
#   scripts/start-vm.sh shot   经 QEMU monitor 抓屏取证（输出 PNG 到 images/）
#   scripts/start-vm.sh stop   停止虚拟机
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ISO="${REPO_ROOT}/images/android-x86_64-9.0-r2.iso"
MON_SOCK="${REPO_ROOT}/images/m0-monitor.sock"
PIDFILE="${REPO_ROOT}/images/m0-qemu.pid"
BOOT_TS="${REPO_ROOT}/images/m0-boot-ts"
# QEMU 二进制：优先环境变量 → 仓库自带预编译版 → 系统 PATH
QEMU_BIN="${QEMU_BIN:-}"
if [[ -z "$QEMU_BIN" ]]; then
  if [[ -x "${REPO_ROOT}/tools/qemu/bin/qemu-system-x86_64" ]]; then
    QEMU_BIN="${REPO_ROOT}/tools/qemu/bin/qemu-system-x86_64"
  else
    QEMU_BIN="qemu-system-x86_64"
  fi
fi

# QEMU 数据目录（BIOS/固件）：BOX.app 自带，自动识别；亦可 QEMU_DATADIR 覆盖
QEMU_DATADIR="${QEMU_DATADIR:-}"
if [[ -z "$QEMU_DATADIR" && "$QEMU_BIN" == /Applications/BOX.app/* ]]; then
  QEMU_DATADIR="/Applications/BOX.app/Contents/Resources/qemu"
fi
L_FLAG=()
[[ -n "$QEMU_DATADIR" ]] && L_FLAG=(-L "$QEMU_DATADIR")

cmd="${1:-boot}"

case "$cmd" in
  boot)
    [[ -f "$ISO" ]] || { echo "FAIL: ISO 不存在: $ISO"; exit 1; }
    [[ -x "$(command -v "$QEMU_BIN")" ]] || { echo "FAIL: qemu 未找到（当前: $QEMU_BIN），先跑 scripts/bootstrap.sh 或设置 QEMU_BIN"; exit 1; }
    [[ "$(sysctl -n kern.hv_support)" == "1" ]] || { echo "FAIL: HVF 不可用"; exit 1; }
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "已在运行 (pid $(cat "$PIDFILE"))"; exit 0
    fi
    date +%s > "$BOOT_TS"
    echo "[rekindle] 启动 QEMU + HVF … 无头模式（shot 取证） ADB: adb connect 127.0.0.1:15555"
    # 坑：adb server 的 emulator scanner 会抢扫 5554-5682 端口段并冒充 emulator console，
    #     导致纯 adbd 握手死锁 offline——hostfwd 必须挪出该段，故用 15555。
    "$QEMU_BIN" \
      "${L_FLAG[@]}" \
      -name rekindle-m0 \
      -machine q35 \
      -accel hvf \
      -cpu host \
      -smp 2 \
      -m 2048 \
      -cdrom "$ISO" \
      -boot d \
      -vga std \
      -device virtio-net-pci,netdev=n0 \
      -netdev user,id=n0,hostfwd=tcp:127.0.0.1:15555-:5555 \
      -monitor unix:"$MON_SOCK",server,nowait \
      -display none \
      -pidfile "$PIDFILE" \
      -daemonize \
      -D "${REPO_ROOT}/images/m0-qemu.log"
    echo "[rekindle] 已启动 (pid $(cat "$PIDFILE"))，开机计时起点已记录"
    ;;
  shot)
    [[ -S "$MON_SOCK" ]] || { echo "FAIL: monitor socket 不存在，VM 未启动"; exit 1; }
    ts="$(date +%Y%m%d-%H%M%S)"
    ppm="${REPO_ROOT}/images/m0-screen-${ts}.ppm"
    png="${REPO_ROOT}/images/m0-screen-${ts}.png"
    echo "screendump ${ppm}" | nc -U -w 2 "$MON_SOCK" >/dev/null
    sleep 1
    [[ -f "$ppm" ]] || { echo "FAIL: screendump 未生成"; exit 1; }
    sips -s format png "$ppm" --out "$png" >/dev/null
    rm -f "$ppm"
    if [[ -f "$BOOT_TS" ]]; then
      elapsed=$(( $(date +%s) - $(cat "$BOOT_TS") ))
      echo "[rekindle] 截图: $png  (距启动 ${elapsed}s)"
    else
      echo "[rekindle] 截图: $png"
    fi
    ;;
  adb)
    ADB_BIN="${REPO_ROOT}/tools/platform-tools/adb"
    [[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
    [[ -n "$ADB_BIN" ]] || { echo "FAIL: adb 未找到"; exit 1; }
    "$ADB_BIN" connect 127.0.0.1:15555
    "$ADB_BIN" -s 127.0.0.1:15555 shell getprop sys.boot_completed 2>/dev/null || \
      echo "提示: 需在客系统控制台（Alt-F1）执行:
  setprop service.adb.tcp.port 5555; stop adbd; start adbd
  ip link set wifi_eth up; ip addr add 10.0.2.15/24 dev wifi_eth
  ip route add default via 10.0.2.2 dev wifi_eth
  ip rule add pref 5000 lookup main
  （Android-x86 9 真实网卡为 wifi_eth，wlan0 是 virt_wifi 上层设备 ARP 不通；
    无 dhcpcd 需静态配置；Android 策略路由默认不查 main 表需补规则）"
    ;;
  stop)
    [[ -f "$PIDFILE" ]] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE" "$MON_SOCK" "$BOOT_TS"
    echo "[rekindle] 已停止"
    ;;
  *)
    echo "用法: $0 [boot|shot|adb|stop]"; exit 1
    ;;
esac
