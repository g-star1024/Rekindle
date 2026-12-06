#!/bin/zsh
set -euo pipefail
repo="/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo"
state="${R11_STATE_DIR:-$repo/images/android11/state}"
mkdir -p "$state"
initrd="${R11_INITRD:-$repo/images/runtime/api30/ramdisk-rekindle.img}"
qemu="${R11_QEMU:-$repo/tools/qemu-gfxstream/bin/qemu-system-x86_64}"
snapshot_args=()
[[ "${R11_SNAPSHOT:-0}" == "1" ]] && snapshot_args=(-snapshot)
vulkan_mode=${R11_GFX_VULKAN_MODE:-on}
gles_mode=${R11_GFX_GLES_MODE:-on}
composer_mode=${R11_GFX_COMPOSER_MODE:-on}
xres=${R11_XRES:-1920}
yres=${R11_YRES:-1080}
host_port=${R11_HOST_PORT:-15555}
net_nooffload=${R11_NET_NOOFFLOAD:-1}
system_disk=${R11_SYSTEM_DISK:-/tmp/RekindleAppSupport/images/android11/takeover/disks/system-fcm5.qcow2}
vendor_disk=${R11_VENDOR_DISK:-/tmp/RekindleAppSupport/images/android11/takeover/disks/vendor-reflection.raw}
product_disk=${R11_PRODUCT_DISK:-/tmp/RekindleAppSupport/images/android11/takeover/disks/product.qcow2}
system_ext_disk=${R11_SYSTEM_EXT_DISK:-/tmp/RekindleAppSupport/images/android11/takeover/disks/system_ext.qcow2}
userdata_disk=${R11_USERDATA_DISK:-/tmp/RekindleAppSupport/images/android11/takeover/disks/userdata.qcow2}
vendor_format=${R11_VENDOR_FORMAT:-raw}
# The desktop takeover directory is optional and may be absent after cleanup
# or a cold restart.  Fall back to the retained Android 11 overlays rather
# than failing before QEMU starts; explicit R11_*_DISK values still win.
if [[ ! -e "$system_disk" ]]; then
  system_disk="$repo/images/android11/overlays/system.qcow2"
fi
if [[ ! -e "$vendor_disk" ]]; then
  vendor_disk="$repo/images/android11/overlays/vendor.qcow2"
  vendor_format=qcow2
fi
if [[ ! -e "$product_disk" ]]; then
  product_disk="$repo/images/android11/overlays/product.qcow2"
fi
if [[ ! -e "$system_ext_disk" ]]; then
  system_ext_disk="$repo/images/android11/overlays/system_ext.qcow2"
fi
if [[ ! -e "$userdata_disk" ]]; then
  userdata_disk="$repo/images/android11/overlays/userdata.qcow2"
fi
gpu_device="virtio-vga-rutabaga,romfile=,hostmem=4G,gfxstream-vulkan=${vulkan_mode},x-gfxstream-gles=${gles_mode},x-gfxstream-composer=${composer_mode},wsi=surfaceless,xres=${xres},yres=${yres}"
[[ "${R11_OMIT_GFX_FEATURES:-0}" != "1" ]] && gpu_device+=',gfxstream-features=GlProgramBinaryLinkStatus:enabled'
export GFXSTREAM_R11_COMPOSITOR_DIAG=0
export DYLD_LIBRARY_PATH="${R11_GFX_LIB:-$repo/tools/qemu-gfxstream/lib/r11-patched}"
export DYLD_FALLBACK_LIBRARY_PATH="/usr/lib:/usr/local/lib"

# Android 11 ADB/game input becomes intermittently offline under HVF+slirp when
# virtio-net advertises TSO/GSO/checksum offload.  Keep the stable value on by
# default; set R11_NET_NOOFFLOAD=0 only for an explicit rollback A/B run.
net_suffix=""
if [[ "$net_nooffload" == "1" ]]; then
  net_suffix=",mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off,csum=off"
fi
if [[ "${R11_SKIP_PAIR_CHECK:-0}" != "1" ]]; then
  "$repo/work/verify-r11-build-pair.sh"
fi
# Allow the guest's journal-recovery reset to self-heal after a forced stop;
# -no-reboot would turn that reset into a silent host exit.
exec "$qemu" \
  -name rekindle-android11 -L "$repo/tools/qemu-gfxstream/share/qemu" \
  -machine q35 -accel hvf -cpu host,pmu=off -smp "${R11_SMP:-8}" -m 12288 \
  -kernel "$repo/images/runtime/api30/bzImage-6.1.190-rekindle" \
  -initrd "$initrd" \
  -append 'qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.adb.tcp.port=5555 androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0 noapic' \
  -device "$gpu_device" \
  -display none -chardev "file,id=ser0,path=$state/serial.log" -serial chardev:ser0 \
  -chardev "socket,id=ser1,path=$state/serial.sock,server=on,wait=off" -serial chardev:ser1 \
  -monitor "unix:$state/monitor.sock,server=on,wait=off" -qmp "unix:$state/qmp.sock,server=on,wait=off" \
  -drive "if=none,id=system,format=qcow2,cache=writeback,file=${system_disk}" -device 'virtio-blk-pci,drive=system,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=vendor,format=${vendor_format},cache=writeback,file=${vendor_disk}" -device 'virtio-blk-pci,drive=vendor,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=product,format=qcow2,cache=writeback,file=${product_disk}" -device 'virtio-blk-pci,drive=product,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=system_ext,format=qcow2,cache=writeback,file=${system_ext_disk}" -device 'virtio-blk-pci,drive=system_ext,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=userdata,format=qcow2,cache=writeback,file=${userdata_disk}" -device 'virtio-blk-pci,drive=userdata,disable-modern=off,disable-legacy=on' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${host_port}-:5555" -device "virtio-net-pci,netdev=n0${net_suffix}" \
  -device virtio-tablet-pci -device virtio-keyboard-pci -audiodev coreaudio,id=snd0 -device intel-hda -device hda-output,audiodev=snd0 \
  -device vmgenid,guid=bfd54ee0-e910-4019-bfbf-437b8f312e6c "${snapshot_args[@]}" -D "$state/qemu.log"
