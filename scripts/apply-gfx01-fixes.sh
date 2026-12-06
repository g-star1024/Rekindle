#!/bin/bash
# 将 GFX-01 的 VINTF 与 Houdini exec64 修复写入当前 system QCOW2 overlay。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GSTACK="${REKINDLE_GSTACK:-/tmp/guest-stack}"
IMG_STATE="${REKINDLE_STATE_DIR:-$GSTACK/guest-build/state}"
ADB_BIN="${ADB_BIN:-$REPO_ROOT/tools/platform-tools/adb}"
ADB_TARGET="${ADB_TARGET:-127.0.0.1:15555}"
MATRIX="$REPO_ROOT/images/patches/api30/compatibility_matrix.5.xml"
HWC="$REPO_ROOT/images/staging/hwcomposer.drm_minigbm.so"
HWC_RC="$REPO_ROOT/scripts/rekindle-hwc.rc"
PIDFILE="$IMG_STATE/qemu.pid"
COMMAND_FILE="$IMG_STATE/command.txt"

[[ -x "$ADB_BIN" ]] || { echo "FAIL: adb 不可执行"; exit 1; }
[[ -s "$MATRIX" ]] || { echo "FAIL: 缺少派生 FCM5: $MATRIX"; exit 1; }
[[ -s "$HWC" ]] || { echo "FAIL: 缺少正式 HWC: $HWC"; exit 1; }
[[ -s "$HWC_RC" ]] || { echo "FAIL: 缺少 HWC init 配置: $HWC_RC"; exit 1; }
[[ -f "$PIDFILE" && -f "$COMMAND_FILE" ]] || { echo "FAIL: 缺少当前实例状态"; exit 1; }
qemu_pid="$(cat "$PIDFILE")"
kill -0 "$qemu_pid" 2>/dev/null || { echo "FAIL: QEMU 未运行"; exit 1; }
ps -p "$qemu_pid" -o command= | grep -q '[q]emu-system-x86_64' || { echo "FAIL: PID 不属于 QEMU"; exit 1; }
launch_command="$(cat "$COMMAND_FILE")"
for disk in system vendor product system_ext userdata; do
  [[ "$launch_command" == *"$disk.qcow2"* ]] || { echo "FAIL: 启动命令未使用 $disk.qcow2，拒绝写盘"; exit 1; }
done
for raw in system-work.img vendor-work.img product.img system_ext-work.img userdata-rekindle.img; do
  [[ "$launch_command" != *"file=$raw"* && "$launch_command" != *"file="*"/$raw"* ]] || { echo "FAIL: 启动命令直接引用原始盘 $raw"; exit 1; }
done

adb_shell() { "$ADB_BIN" -s "$ADB_TARGET" shell "$@"; }
boot_id() { adb_shell cat /proc/sys/kernel/random/boot_id | tr -d '\r\n'; }
initial_boot_id="$(boot_id)"
[[ "$initial_boot_id" =~ ^[0-9a-f-]{36}$ ]] || { echo "FAIL: 无法读取 Guest boot_id"; exit 1; }
[[ "$(adb_shell getprop ro.build.version.sdk | tr -d '\r\n')" == "30" ]] || { echo "FAIL: 目标不是 API30"; exit 1; }
[[ "$(adb_shell getprop ro.hardware.vulkan | tr -d '\r\n')" == "gfxstream" ]] || { echo "FAIL: 目标不是 gfxstream 实验机"; exit 1; }
check_generation() {
  [[ "$(boot_id)" == "$initial_boot_id" ]] || { echo "FAIL: 写盘期间 Guest 代际变化"; exit 1; }
}

work_dir="$(mktemp -d /tmp/rekindle-gfx01-fixes.XXXXXX)"
cleanup() {
  adb_shell 'su 0 mount -o remount,ro /' >/dev/null 2>&1 || true
  adb_shell 'su 0 rm -f /data/local/tmp/rekindle-fcm5.xml /data/local/tmp/rekindle-prop.default /data/local/tmp/rekindle-hwcomposer.so /data/local/tmp/rekindle-hwc.rc' >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

adb_shell 'su 0 cp /system/etc/prop.default /data/local/tmp/rekindle-prop.default'
adb_shell 'su 0 chmod 0644 /data/local/tmp/rekindle-prop.default'
"$ADB_BIN" -s "$ADB_TARGET" pull /data/local/tmp/rekindle-prop.default "$work_dir/prop.default" >/dev/null
if grep -q '^ro\.enable\.native\.bridge\.exec64=' "$work_dir/prop.default"; then
  grep -q '^ro\.enable\.native\.bridge\.exec64=1$' "$work_dir/prop.default" || { echo "FAIL: exec64 存在冲突配置"; exit 1; }
else
  printf '\n# Rekindle: register ARM64 ELF through WSA Houdini.\nro.enable.native.bridge.exec64=1\n' >> "$work_dir/prop.default"
fi

"$ADB_BIN" -s "$ADB_TARGET" push "$MATRIX" /data/local/tmp/rekindle-fcm5.xml >/dev/null
"$ADB_BIN" -s "$ADB_TARGET" push "$work_dir/prop.default" /data/local/tmp/rekindle-prop.default >/dev/null
"$ADB_BIN" -s "$ADB_TARGET" push "$HWC" /data/local/tmp/rekindle-hwcomposer.so >/dev/null
"$ADB_BIN" -s "$ADB_TARGET" push "$HWC_RC" /data/local/tmp/rekindle-hwc.rc >/dev/null
check_generation
adb_shell 'su 0 mount -o remount,rw /'
adb_shell 'su 0 mkdir -p /system/etc/rekindle'
adb_shell 'su 0 cp /data/local/tmp/rekindle-fcm5.xml /system/etc/vintf/compatibility_matrix.5.xml'
adb_shell 'su 0 cp /data/local/tmp/rekindle-prop.default /system/etc/prop.default'
adb_shell 'su 0 cp /data/local/tmp/rekindle-hwcomposer.so /system/etc/rekindle/hwcomposer.drm_minigbm.so'
adb_shell 'su 0 cp /data/local/tmp/rekindle-hwc.rc /system/etc/init/rekindle-hwc.rc'
adb_shell 'su 0 chown 0:0 /system/etc/vintf/compatibility_matrix.5.xml /system/etc/prop.default /system/etc/rekindle /system/etc/rekindle/hwcomposer.drm_minigbm.so /system/etc/init/rekindle-hwc.rc'
adb_shell 'su 0 chmod 0644 /system/etc/vintf/compatibility_matrix.5.xml /system/etc/prop.default /system/etc/rekindle/hwcomposer.drm_minigbm.so /system/etc/init/rekindle-hwc.rc'
adb_shell 'su 0 chmod 0755 /system/etc/rekindle'
adb_shell 'su 0 restorecon /system/etc/vintf/compatibility_matrix.5.xml /system/etc/prop.default /system/etc/rekindle /system/etc/rekindle/hwcomposer.drm_minigbm.so /system/etc/init/rekindle-hwc.rc' >/dev/null 2>&1 || true
check_generation
adb_shell 'su 0 mount -o remount,ro /'
adb_shell 'su 0 sync'
check_generation

expected_matrix="$(shasum -a 256 "$MATRIX" | awk '{print $1}')"
actual_matrix="$(adb_shell 'su 0 sha256sum /system/etc/vintf/compatibility_matrix.5.xml' | awk '{print $1}')"
[[ "$actual_matrix" == "$expected_matrix" ]] || { echo "FAIL: FCM5 写入后哈希不一致"; exit 1; }
expected_hwc="$(shasum -a 256 "$HWC" | awk '{print $1}')"
actual_hwc="$(adb_shell 'su 0 sha256sum /system/etc/rekindle/hwcomposer.drm_minigbm.so' | awk '{print $1}')"
[[ "$actual_hwc" == "$expected_hwc" ]] || { echo "FAIL: HWC 写入后哈希不一致"; exit 1; }
expected_rc="$(shasum -a 256 "$HWC_RC" | awk '{print $1}')"
actual_rc="$(adb_shell 'su 0 sha256sum /system/etc/init/rekindle-hwc.rc' | awk '{print $1}')"
[[ "$actual_rc" == "$expected_rc" ]] || { echo "FAIL: HWC init 配置写入后哈希不一致"; exit 1; }
[[ "$(adb_shell 'su 0 grep -c "^ro.enable.native.bridge.exec64=1$" /system/etc/prop.default' | tr -d '\r\n')" == "1" ]] || { echo "FAIL: exec64 未唯一固化"; exit 1; }
printf '[gfx30] 已写入当前 overlay，boot_id=%s，hwc_sha256=%s；下一步必须干净停止并冷启动验证。\n' "$initial_boot_id" "$expected_hwc"
