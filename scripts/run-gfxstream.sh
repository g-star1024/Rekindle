#!/bin/bash
# Rekindle · gfxstream API30 guest 启动（路线B 验证机）
# 与 run.sh（A9 guest）完全独立：五块静态 virtio 盘（vda=system vdb=vendor vdc=product
# vdd=system_ext vde=userdata），自编 6.1 内核 + 改造 ramdisk（fstab.rekindle 双塞），
# virtio-vga-rutabaga host 渲染。首验无头（display none），串口 socket 取证。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GSTACK="${REKINDLE_GSTACK:-/tmp/guest-stack}"
GBUILD="$GSTACK/guest-build"
RUNTIME_IMAGES="${REKINDLE_RUNTIME_IMAGES:-$REPO_ROOT/images/runtime/api30}"

KERNEL="${REKINDLE_KERNEL:-$REPO_ROOT/images/staging/bzImage-6.1.190-rekindle}"
INITRD="$RUNTIME_IMAGES/ramdisk-rekindle.img"
IMG_STATE="${REKINDLE_STATE_DIR:-$GBUILD/state}"          # pid/log/command
SOCK_DIR="${REKINDLE_SOCK_DIR:-$IMG_STATE}"
mkdir -p "$IMG_STATE" "$SOCK_DIR"
PIDFILE="$IMG_STATE/qemu.pid"
MON_SOCK="$SOCK_DIR/monitor.sock"
SERIAL_SOCK="$SOCK_DIR/serial.sock"
LOG="$IMG_STATE/qemu.log"
QMP_SOCK="$SOCK_DIR/qmp.sock"
OVERLAY_DIR="${REKINDLE_OVERLAY_DIR:-$GBUILD/overlay}"
ADB_BIN="${ADB_BIN:-$REPO_ROOT/tools/platform-tools/adb}"
[[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
ADB_TARGET="${ADB_TARGET:-127.0.0.1:15555}"
ADB_BIND_HOST="${REKINDLE_ADB_BIND_HOST:-${ADB_TARGET%:*}}"
ADB_PORT="${REKINDLE_ADB_PORT:-${ADB_TARGET##*:}}"
BOOT_WAIT_TIMEOUT="${BOOT_WAIT_TIMEOUT:-240}"

QEMU_IMG="${QEMU_IMG:-/tmp/qemu-src/build-gfx/qemu-img}"
QEMU_BIN="${QEMU_BIN:-/tmp/qemu-src/build-gfx/qemu-system-x86_64}"
[[ -x "$QEMU_BIN" ]] || QEMU_BIN="$(command -v qemu-system-x86_64)"
"$QEMU_BIN" -device virtio-vga-rutabaga,help >/dev/null 2>&1 || { echo "FAIL: $QEMU_BIN 无 rutabaga 支持"; exit 1; }

usage() { echo "用法: $0 {boot|gui|wait|stop|shot|status}"; exit 1; }
[[ $# -ge 1 ]] || usage
cmd="$1"

record_backing_state() {
  local phase="$1" f
  : > "$IMG_STATE/backing-$phase.txt"
  for f in "$RUNTIME_IMAGES/system-work.img" "$RUNTIME_IMAGES/vendor-work.img" \
           "$RUNTIME_IMAGES/product.img" "$RUNTIME_IMAGES/system_ext-work.img" \
           "$RUNTIME_IMAGES/userdata-rekindle.img"; do
    stat -f '%N size=%z mtime=%m ctime=%c' "$f" >> "$IMG_STATE/backing-$phase.txt"
  done
}

prepare_overlay() {
  local name="$1" backing="$2" info
  local overlay="$OVERLAY_DIR/$name.qcow2"
  if [[ ! -f "$overlay" ]]; then
    "$QEMU_IMG" create -f qcow2 -F raw -b "$backing" "$overlay" >/dev/null
  fi
  info="$("$QEMU_IMG" info "$overlay")"
  [[ "$info" == *"file format: qcow2"* ]] || { echo "FAIL: $overlay 不是 qcow2"; exit 1; }
  [[ "$info" == *"backing file: $backing"* ]] || { echo "FAIL: $overlay backing 不匹配"; exit 1; }
  [[ "$info" == *"backing file format: raw"* ]] || { echo "FAIL: $overlay backing 不是 raw"; exit 1; }
  "$QEMU_IMG" info --backing-chain "$overlay" > "$IMG_STATE/$name-backing.txt"
}

adb_state() {
  "$ADB_BIN" devices 2>/dev/null | awk -v target="$ADB_TARGET" '$1 == target {print $2}'
}

wait_for_boot() {
  local vm_pid="$1" require_new="${2:-1}" previous_boot_id="" boot_id="" boot_completed="" state="" next_connect=0
  [[ -n "$ADB_BIN" && -x "$ADB_BIN" ]] || { echo "FAIL: 无 adb，无法验证同代际启动"; return 1; }
  [[ -f "$IMG_STATE/boot-id.txt" ]] && previous_boot_id="$(cat "$IMG_STATE/boot-id.txt")"
  : > "$IMG_STATE/adb-connect.log"
  "$ADB_BIN" disconnect "$ADB_TARGET" >> "$IMG_STATE/adb-connect.log" 2>&1 || true
  local deadline=$((SECONDS + BOOT_WAIT_TIMEOUT))
  while (( SECONDS < deadline )); do
    kill -0 "$vm_pid" 2>/dev/null || { echo "FAIL: QEMU 启动后退出，见 $LOG"; return 1; }
    state="$(adb_state)"
    if [[ "$state" == "device" ]]; then
      boot_id="$("$ADB_BIN" -s "$ADB_TARGET" shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r\n')"
      boot_completed="$("$ADB_BIN" -s "$ADB_TARGET" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')"
      if [[ "$boot_id" =~ ^[0-9a-f-]{36}$ && "$boot_completed" == "1" ]]; then
        if [[ "$require_new" == "1" ]]; then
          [[ "$boot_id" != "$previous_boot_id" ]] || { echo "FAIL: 检测到旧 boot_id=$boot_id，拒绝拼接代际证据"; return 1; }
        fi
        [[ "$boot_id" == "$("$ADB_BIN" -s "$ADB_TARGET" shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r\n')" ]] || { echo "FAIL: 启动验证期间 boot_id 发生变化"; return 1; }
        printf '%s\n' "$boot_id" > "$IMG_STATE/boot-id.txt"
        {
          printf 'wrapper_pid=%s\nboot_id=%s\nsys.boot_completed=1\n' "$vm_pid" "$boot_id"
          pgrep -fl '[q]emu-system-x86_64' || true
          "$ADB_BIN" -s "$ADB_TARGET" shell 'cat /proc/uptime; getprop ro.build.version.sdk; getprop ro.hardware.vulkan; getprop ro.dalvik.vm.native.bridge'
        } > "$IMG_STATE/boot-info.txt"
        echo "[gfx30] 同代际启动确认: boot_id=$boot_id"
        return 0
      fi
    elif [[ "$state" != "offline" ]] && (( SECONDS >= next_connect )); then
      "$ADB_BIN" connect "$ADB_TARGET" >> "$IMG_STATE/adb-connect.log" 2>&1 || true
      next_connect=$((SECONDS + 10))
    fi
    sleep 2
  done
  echo "FAIL: ${BOOT_WAIT_TIMEOUT}s 内未确认新 boot_id + sys.boot_completed=1；ADB=${state:-absent}，VM 保持运行"
  return 1
}

case "$cmd" in
  wait)
    [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null || { echo "FAIL: QEMU 未运行"; exit 1; }
    wait_for_boot "$(cat "$PIDFILE")" 0
    ;;
  stop)
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      ADB_BIN="${ADB_BIN:-$REPO_ROOT/tools/platform-tools/adb}"
      [[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
      [[ -n "$ADB_BIN" ]] || { echo "FAIL: 无 adb，无法先执行 Guest sync；VM 保持运行"; exit 1; }
      adb_state="$("$ADB_BIN" devices 2>/dev/null | awk -v target="$ADB_TARGET" '$1 == target {print $2}')"
      if [[ "$adb_state" != "device" ]]; then
        [[ "$adb_state" != "offline" ]] || { echo "FAIL: ADB offline，禁止重连风暴；先恢复取证通道，VM 保持运行"; exit 1; }
        "$ADB_BIN" connect "$ADB_TARGET" >/dev/null 2>&1 || true
      fi
      if [[ -f "$IMG_STATE/boot-id.txt" ]]; then
        current_boot_id="$("$ADB_BIN" -s "$ADB_TARGET" shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r\n')"
        [[ "$current_boot_id" == "$(cat "$IMG_STATE/boot-id.txt")" ]] || { echo "FAIL: Guest boot_id 与本代际记录不一致，VM 保持运行"; exit 1; }
      fi
      "$ADB_BIN" -s "$ADB_TARGET" shell sync >/dev/null 2>&1 || { echo "FAIL: Guest sync 未成功，VM 保持运行；恢复 ADB 后重试"; exit 1; }
      [[ -S "$QMP_SOCK" ]] || { echo "FAIL: QMP socket 不存在，VM 保持运行"; exit 1; }
      qmp_reply="$(printf '{"execute":"qmp_capabilities"}\n{"execute":"quit"}\n' | nc -U -w 10 "$QMP_SOCK")" || { echo "FAIL: QMP quit 未确认，VM 保持运行"; exit 1; }
      [[ "$qmp_reply" == *'"return": {}'* ]] || { echo "FAIL: QMP quit 未返回成功，VM 保持运行"; exit 1; }
      for _ in {1..60}; do
        kill -0 "$(cat "$PIDFILE")" 2>/dev/null || break
        sleep 0.5
      done
      kill -0 "$(cat "$PIDFILE")" 2>/dev/null && { echo "FAIL: QEMU 尚未退出，保留现场"; exit 1; }
    fi
    rm -f "$PIDFILE"
    record_backing_state after-stop
    echo "[gfx30] 已停止"
    ;;
  status)
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "[gfx30] 运行中 (pid $(cat "$PIDFILE"))"
    else
      echo "[gfx30] 未运行"
    fi
    ;;
  shot)
    ts="$(date +%Y%m%d-%H%M%S)"
    ppm="$IMG_STATE/screen-$ts.ppm"; png="$IMG_STATE/screen-$ts.png"
    echo "screendump $ppm" | nc -U -w 2 "$MON_SOCK" >/dev/null
    sleep 1
    sips -s format png "$ppm" --out "$png" >/dev/null && rm -f "$ppm"
    echo "[gfx30] 截图: $png"
    ;;
  boot|gui)
    [[ "$(sysctl -n kern.hv_support)" == "1" ]] || { echo "FAIL: HVF 不可用"; exit 1; }
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "已在运行 (pid $(cat "$PIDFILE"))"; exit 0
    fi
    if pgrep -f '[q]emu-system-x86_64' >/dev/null; then
      if [[ "${REKINDLE_ALLOW_PARALLEL_CANDIDATE:-0}" != "1" ]]; then
        echo "FAIL: 已有 QEMU 实例，按单实例铁律拒绝启动"
        pgrep -fl '[q]emu-system-x86_64' || true
        exit 1
      fi
      echo "[gfx30] 并行候选模式：保留现有正式 QEMU，仅启动隔离候选"
    fi
    if [[ ! -x "$QEMU_IMG" ]]; then
      QEMU_IMG="$(command -v qemu-img || true)"
    fi
    [[ -n "$QEMU_IMG" && -x "$QEMU_IMG" ]] || { echo "FAIL: 无可用 qemu-img，拒绝直写原始盘"; exit 1; }
    for f in "$KERNEL" "$INITRD" "$RUNTIME_IMAGES/system-work.img" "$RUNTIME_IMAGES/vendor-work.img" \
             "$RUNTIME_IMAGES/product.img" "$RUNTIME_IMAGES/system_ext-work.img" "$RUNTIME_IMAGES/userdata-rekindle.img"; do
      [[ -f "$f" ]] || { echo "FAIL: 缺文件 $f"; exit 1; }
    done
    mkdir -p "$OVERLAY_DIR"
    prepare_overlay system "$RUNTIME_IMAGES/system-work.img"
    prepare_overlay vendor "$RUNTIME_IMAGES/vendor-work.img"
    prepare_overlay product "$RUNTIME_IMAGES/product.img"
    prepare_overlay system_ext "$RUNTIME_IMAGES/system_ext-work.img"
    prepare_overlay userdata "$RUNTIME_IMAGES/userdata-rekindle.img"
    record_backing_state before-boot
    if [[ "$cmd" == "gui" ]]; then
      DISPLAY_OPT="${REKINDLE_DISPLAY:-sdl}"
    else
      DISPLAY_OPT="none"
    fi
    rm -f "$MON_SOCK" "$SERIAL_SOCK" "$QMP_SOCK"
    : > "$LOG"
    # MoltenVK AMD MTLHeap 坑：MVK_CONFIG_USE_MTLHEAP=2 放行（否则 ColorBuffer 内存类型探测失败）
    export MVK_CONFIG_USE_MTLHEAP="${MVK_CONFIG_USE_MTLHEAP:-2}"
    # 五块原始 API30 盘只作 raw backing；所有 Guest 写入均进入独立 QCOW2 overlay。
    # cmdline：androidboot.hardware=rekindle 加载 init.rekindle.rc；首验 selinux=permissive；
    # system-as-root 由 first-stage init 读取 ramdisk 中的 fstab.rekindle。
    # 后台包装曾触发 macOS QoS 压制并导致 QEMU 静默退出，默认保持前台 exec。
    # 续行链内禁止插入注释行，避免 QEMU 以截断参数启动。
    launch() {
      printf '%q ' "$@" > "$IMG_STATE/command.txt"
      printf '\nMVK_CONFIG_USE_MTLHEAP=%q\n' "$MVK_CONFIG_USE_MTLHEAP" >> "$IMG_STATE/command.txt"
      if [[ -f "$IMG_STATE/boot-id.txt" ]]; then
        mv "$IMG_STATE/boot-id.txt" "$IMG_STATE/previous-boot-id.txt"
      fi
      if [[ "${REKINDLE_FG:-1}" == "1" ]]; then
        echo "[gfx30] 前台运行 display=${DISPLAY_OPT} 日志: ${LOG}（结束进程即关 VM）"
        echo $$ > "$PIDFILE"
        exec "$@" </dev/null >>"$LOG" 2>&1
      fi
      nohup "$@" </dev/null >>"$LOG" 2>&1 &
      echo $! > "$PIDFILE"
    }
    launch "$QEMU_BIN" \
      -name rekindle-gfx30 \
      -L "${QEMU_DATADIR:-$REPO_ROOT/tools/qemu/share/qemu}" \
      -machine q35 \
      -accel hvf \
      -cpu host,pmu=off \
      -smp "${REKINDLE_SMP:-4}" \
      -m "${REKINDLE_MEM:-8192}" \
      -kernel "$KERNEL" \
      -initrd "$INITRD" \
      -append "qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.adb.tcp.port=5555 androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0${REKINDLE_APPEND:+ ${REKINDLE_APPEND}}" \
      -chardev "socket,id=ser0,path=$SERIAL_SOCK,server=on,wait=off,logfile=$IMG_STATE/serial.log" \
      -serial chardev:ser0 \
      -serial "file:$IMG_STATE/logcat-serial.log" \
      -drive file="$OVERLAY_DIR/system.qcow2",format=qcow2,if=none,id=vda \
      -device virtio-blk-pci,drive=vda \
      -drive file="$OVERLAY_DIR/vendor.qcow2",format=qcow2,if=none,id=vdb \
      -device virtio-blk-pci,drive=vdb \
      -drive file="$OVERLAY_DIR/product.qcow2",format=qcow2,if=none,id=vdc \
      -device virtio-blk-pci,drive=vdc \
      -drive file="$OVERLAY_DIR/system_ext.qcow2",format=qcow2,if=none,id=vdd \
      -device virtio-blk-pci,drive=vdd \
      -drive file="$OVERLAY_DIR/userdata.qcow2",format=qcow2,if=none,id=vde \
      -device virtio-blk-pci,drive=vde \
      -device "virtio-vga-rutabaga,romfile=,hostmem=${REKINDLE_RUTABAGA_HOSTMEM:-4G},gfxstream-vulkan=${REKINDLE_GFXSTREAM_VULKAN:-on},x-gfxstream-gles=${REKINDLE_GFXSTREAM_GLES:-on},x-gfxstream-composer=${REKINDLE_GFXSTREAM_COMPOSER:-on},wsi=surfaceless,xres=${REKINDLE_WIDTH:-1920},yres=${REKINDLE_HEIGHT:-1080}" \
      -device virtio-net-pci,netdev=n0 \
      -netdev "user,id=n0,hostfwd=tcp:${ADB_BIND_HOST}:${ADB_PORT}-:5555" \
      -device virtio-tablet-pci \
      -device virtio-keyboard-pci \
      -chardev socket,id=qmp0,path="$QMP_SOCK",server=on,wait=off \
      -mon chardev=qmp0,mode=control \
      -monitor unix:"$MON_SOCK",server,nowait \
      ${REKINDLE_TRACE:+-trace "$REKINDLE_TRACE"} \
      -display "$DISPLAY_OPT" \
      -D "$LOG"
    disown 2>/dev/null || true
    sleep 2
    kill -0 "$(cat "$PIDFILE")" 2>/dev/null || { echo "FAIL: QEMU 启动即退出，见 $LOG"; tail -20 "$LOG"; exit 1; }
    echo "[gfx30] 已启动 (pid $(cat "$PIDFILE")) display=$DISPLAY_OPT"
    echo "[gfx30] 串口: nc -U $SERIAL_SOCK   日志: $LOG"
    wait_for_boot "$(cat "$PIDFILE")" 1
    ;;
  *) usage ;;
esac
