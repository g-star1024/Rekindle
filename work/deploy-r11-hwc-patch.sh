#!/bin/zsh
# Deploy the previously validated API 30 HWC fix into the isolated Android 11
# system overlay. This script deliberately refuses any unexpected guest or HWC.
set -euo pipefail

adb_target="${R11_ADB_TARGET:-127.0.0.1:15557}"
qemu_pid="${R11_QEMU_PID:?set R11_QEMU_PID to the isolated Android 11 QEMU PID}"
repo_root="${0:A:h:h}"
library="$repo_root/images/staging/hwcomposer.drm_minigbm.so"
init_rc="$repo_root/scripts/rekindle-hwc.rc"
expected_original="09490dedf3490a4f260d45d73bae744c7d4a20421ade4f69407efa85b17b3971"
expected_patched="796f577d86c76a5061aa2b759fbe9d3a9a975e55ce63bfc3611f5aca3017c263"

[[ "$(shasum -a 256 "$library" | awk '{print $1}')" == "$expected_patched" ]] || {
  print -u2 'refusing: staged HWC hash is not the verified patched artifact'
  exit 1
}
ps -p "$qemu_pid" -o command= | rg -q 'qemu-system-x86_64.*rekindle-android11-gfxstream-egl' || {
  print -u2 'refusing: supplied PID is not the isolated Android 11 QEMU'
  exit 1
}

adb() { command adb -s "$adb_target" "$@"; }
[[ "$(adb shell getprop ro.build.version.sdk | tr -d '\r')" == 30 ]] || {
  print -u2 'refusing: target is not Android API 30'
  exit 1
}
[[ "$(adb shell getprop ro.hardware.egl | tr -d '\r')" == swiftshader ]] || {
  print -u2 'refusing: target is not the isolated SwiftShader test guest'
  exit 1
}
[[ "$(adb shell sha256sum /vendor/lib64/hw/hwcomposer.drm_minigbm.so | awk '{print $1}')" == "$expected_original" ]] || {
  print -u2 'refusing: active HWC is not the expected unpatched baseline'
  exit 1
}

adb push "$library" /data/local/tmp/r11-hwcomposer-patched.so >/dev/null
adb push "$init_rc" /data/local/tmp/r11-hwc.rc >/dev/null
adb shell 'su 0 mount -o remount,rw /'
adb shell 'su 0 mkdir -p /system/etc/rekindle'
adb shell 'su 0 cp /data/local/tmp/r11-hwcomposer-patched.so /system/etc/rekindle/hwcomposer.drm_minigbm.so'
adb shell 'su 0 cp /data/local/tmp/r11-hwc.rc /system/etc/init/rekindle-hwc.rc'
adb shell 'su 0 chown 0:0 /system/etc/rekindle /system/etc/rekindle/hwcomposer.drm_minigbm.so /system/etc/init/rekindle-hwc.rc'
adb shell 'su 0 chmod 0755 /system/etc/rekindle'
adb shell 'su 0 chmod 0644 /system/etc/rekindle/hwcomposer.drm_minigbm.so /system/etc/init/rekindle-hwc.rc'
adb shell 'su 0 sync'
adb shell 'su 0 mount -o remount,ro /'

[[ "$(adb shell 'su 0 sha256sum /system/etc/rekindle/hwcomposer.drm_minigbm.so' | awk '{print $1}')" == "$expected_patched" ]] || {
  print -u2 'deployment failed: persisted HWC hash mismatch'
  exit 1
}
print "patched HWC persisted for next Android 11 cold boot: $expected_patched"
