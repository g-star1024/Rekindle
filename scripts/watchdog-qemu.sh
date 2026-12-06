#!/bin/bash
# REKINDLE-WD1: QEMU 看门狗——静默死亡自动拉起（测试期保活）
# 用法: 后台运行 bash watchdog-qemu.sh；停止: touch /tmp/guest-stack/guest-build/state/wd.stop
R=/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo/images/runtime/api30; G=/tmp/guest-stack/guest-build; S=$G/state
K=/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo/images/staging/bzImage-6.1.190-rekindle
export MVK_CONFIG_USE_MTLHEAP=2
rm -f $S/wd.stop
while [[ ! -f $S/wd.stop ]]; do
  if ! pgrep -f "build-gfx/qemu-system" >/dev/null 2>&1; then
    echo "[wd] $(date '+%H:%M:%S') QEMU 不在，拉起 ..."
    rm -f $S/serial.log
    # HD3: 退出取证包装（同 run-gfxstream.sh）
    nohup bash -c '
      LOG="'"$S"'/qemu-exit.log"
      "$@" & cpid=$!
      trap "kill $cpid 2>/dev/null" TERM INT
      wait $cpid; ec=$?
      echo "[qemu-exit] $(date "+%F %T") exit=$ec" >> "$LOG"
    ' _ /tmp/qemu-src/build-gfx/qemu-system-x86_64 -name rekindle-gfx30 -machine q35 -accel hvf -cpu host,pmu=off -smp 4 -m 4096 \
      -kernel $K -initrd $R/ramdisk-rekindle.img \
      -append "qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0" \
      -chardev "socket,id=ser0,path=$S/serial.sock,server=on,wait=off,logfile=$S/serial.log" \
      -serial chardev:ser0 -serial "file:$S/logcat-serial.log" \
      -drive file=$R/system-work.img,format=raw,if=none,id=vda -device virtio-blk-pci,drive=vda \
      -drive file=$R/vendor-work.img,format=raw,if=none,id=vdb -device virtio-blk-pci,drive=vdb \
      -drive file=$R/product.img,format=raw,if=none,id=vdc,snapshot=on -device virtio-blk-pci,drive=vdc \
      -drive file=$R/system_ext-work.img,format=raw,if=none,id=vdd -device virtio-blk-pci,drive=vdd \
      -drive file=$R/userdata-rekindle.img,format=raw,if=none,id=vde -device virtio-blk-pci,drive=vde \
      -device "virtio-vga-rutabaga,romfile=,hostmem=4G,gfxstream-vulkan=on,x-gfxstream-gles=on,x-gfxstream-composer=on,wsi=surfaceless" \
      -device virtio-net-pci,netdev=n0 -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:15555-:5555" \
      -device virtio-tablet-pci -device virtio-keyboard-pci \
      -display none -D $S/qemu.log -monitor unix:$S/monitor.sock,server,nowait \
      -chardev socket,id=qmp0,path=$S/qmp.sock,server=on,wait=off -mon chardev=qmp0,mode=control \
      </dev/null >>$S/qemu.log 2>&1 &
    echo $! > $S/qemu.pid
    disown 2>/dev/null || true
  fi
  sleep 5
done
echo "[wd] 退出"
