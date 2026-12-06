#!/bin/zsh
set -euo pipefail

repo="/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo"
state="${R11_STATE:-/private/tmp/r11-rkfb-formal-run-20261125}"
lib="/private/tmp/r11-rkfb-formal-lib-20261125"
disks="/private/tmp/r11-clean-formaluser-20261125"
mkdir -p "$state"
rkfb="${R11_RKFB:-on}"
socketMode="${R11_RKFB_SOCKET_MODE:-client}"
rkfbPort="${R11_RKFB_PORT:-18999}"
if [[ "$rkfb" == on ]]; then
  receiver="${R11_RKFB_RECEIVER:-nc}"
  if [[ "$receiver" == none ]]; then
    : # 由外部 hostbench/桌面端监听，候选只负责连接，不抢占端口。
  elif [[ "$receiver" == hostbench && -x /tmp/rkfb-hostbench ]]; then
    if [[ "$socketMode" == server ]]; then
      nohup /tmp/rkfb-hostbench -unix "$state/rkfb.sock" -dump "$state/frame.raw" >"$state/hostbench.out" 2>"$state/hostbench.err" &
    else
      nohup /tmp/rkfb-hostbench -port "$rkfbPort" -dump "$state/frame.raw" >"$state/hostbench.out" 2>"$state/hostbench.err" &
    fi
    echo $! >"$state/receiver.pid"
  else
    nohup nc -lk "$rkfbPort" >"$state/rkfb-host.bin" 2>"$state/nc.err" &
    echo $! >"$state/receiver.pid"
  fi
fi

args=(
  -name r11-rkfb-formal -L "$repo/tools/qemu-gfxstream/share/qemu"
  -machine q35 -accel hvf -cpu host,pmu=off -smp 4 -m 8192
  -kernel "$repo/images/runtime/api30/bzImage-6.1.190-rekindle"
  -initrd "$repo/images/runtime/api30/ramdisk-rekindle.img"
  -append "qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0 noapic"
  -device "virtio-vga-rutabaga,romfile=,hostmem=4G,gfxstream-vulkan=on,x-gfxstream-gles=on,x-gfxstream-composer=on,wsi=surfaceless,xres=1920,yres=1080,gfxstream-features=GlProgramBinaryLinkStatus:enabled"
  -display none
  -chardev "file,id=ser0,path=$state/serial.log" -serial chardev:ser0
  -chardev "socket,id=ser1,path=$state/serial.sock,server=on,wait=off" -serial chardev:ser1
  -monitor "unix:$state/monitor.sock,server=on,wait=off" -qmp "unix:$state/qmp.sock,server=on,wait=off"
  -drive "if=none,id=system,format=raw,cache=writeback,file=$disks/disks/system.raw" -device "virtio-blk-pci,drive=system,disable-modern=off,disable-legacy=on"
  -drive "if=none,id=vendor,format=raw,cache=writeback,file=$disks/disks/vendor.raw" -device "virtio-blk-pci,drive=vendor,disable-modern=off,disable-legacy=on"
  -drive "if=none,id=product,format=raw,cache=writeback,file=$disks/disks/product.raw" -device "virtio-blk-pci,drive=product,disable-modern=off,disable-legacy=on"
  -drive "if=none,id=system_ext,format=raw,cache=writeback,file=$disks/disks/system_ext.raw" -device "virtio-blk-pci,drive=system_ext,disable-modern=off,disable-legacy=on"
  -drive "if=none,id=userdata,format=qcow2,cache=writeback,file=$disks/overlays/userdata.qcow2" -device "virtio-blk-pci,drive=userdata,disable-modern=off,disable-legacy=on"
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:15557-:5555 -device virtio-net-pci,netdev=n0
  -device virtio-tablet-pci -device virtio-keyboard-pci
  -no-reboot -D "$state/qemu.log"
)
if [[ "$rkfb" == serial || "$rkfb" == on ]]; then
  serialDevice="virtio-serial-pci"
  if [[ "${R11_SERIAL_VARIANT:-modern}" == legacy ]]; then
    serialDevice="virtio-serial-pci,disable-modern=on,disable-legacy=off"
  fi
  args+=( -device "$serialDevice" )
fi
if [[ "$rkfb" == on ]]; then
  if [[ "$socketMode" == server ]]; then
    args+=(
      -chardev "socket,id=rkfb0,path=$state/rkfb.sock,server=on,wait=off"
      -device "virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb"
    )
  else
    args+=(
      -chardev "socket,id=rkfb0,host=127.0.0.1,port=$rkfbPort,server=off,reconnect-ms=1000,nodelay=on"
      -device "virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb"
    )
  fi
fi

runner=(nohup)
if [[ "${R11_LLDB:-off}" == on ]]; then
  runner=(lldb --batch -o run -o bt --)
fi
env DYLD_LIBRARY_PATH="$lib" DYLD_FALLBACK_LIBRARY_PATH=/usr/lib:/usr/local/lib \
  ANGLE_DEFAULT_PLATFORM=metal ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS=1 \
  GFXSTREAM_R11_LINEAR_TRANSFER_DST=1 GFXSTREAM_R11_ES3_TF_CAP=1 \
  GFXSTREAM_R11_RENAME_SAMPLER=1 GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE=0 \
  MVK_CONFIG_USE_MTLHEAP=2 \
  VK_ICD_FILENAMES="$repo/tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json" \
  "${runner[@]}" "$repo/tools/qemu-gfxstream/bin/qemu-system-x86_64" "${args[@]}" \
  >"$state/stdout.log" 2>"$state/stderr.log" &
echo $! >"$state/qemu.pid"
echo "candidate pid $(cat "$state/qemu.pid")"
