#!/usr/bin/env bash
# Rekindle · W3 一键启动：三盘挂载 + HVF + 客系统自举（免手动网络补丁）
# 前置：scripts/make-disks.sh 已生成 images/disks/
# 用法：
#   scripts/run.sh boot   后台启动（无头；monitor screendump 取证）
#   scripts/run.sh gui    后台启动 + 真机显示窗口（Metal 上屏；REKINDLE_DISPLAY=cocoa 可回退）
#   scripts/run.sh resume [快照名]  冷启动 QEMU 并立即 -loadvm 恢复快照（默认 game-main-v2）
#   scripts/run.sh shot   经 QEMU monitor 抓屏（PNG 到 images/）
#   scripts/run.sh adb    adb connect + 就绪检查
#   scripts/run.sh wake   唤醒客系统屏幕（空闲熄屏后窗口黑屏时用）
#   scripts/run.sh stop   停止虚拟机
set -euo pipefail

usage() {
  cat <<'EOF'
用法：
  scripts/run.sh boot             后台无头启动
  scripts/run.sh gui              后台启动并显示窗口
  scripts/run.sh resume [快照名]  冷启动并恢复快照
  scripts/run.sh shot             抓取 QEMU monitor 截图
  scripts/run.sh adb              连接 ADB 并检查就绪状态
  scripts/run.sh wake             唤醒客系统屏幕
  scripts/run.sh stop             停止虚拟机
  scripts/run.sh --help           显示本帮助
EOF
}

fail_usage() {
  echo "FAIL: $*" >&2
  usage >&2
  exit 2
}

# 参数路径必须早于 QEMU/配置探测，保证帮助与错误零副作用。
case "${1:-boot}" in
  -h|--help)
    [[ "$#" -eq 1 ]] || fail_usage "--help 不接受额外参数"
    usage
    exit 0
    ;;
  boot|gui|shot|adb|wake|stop)
    [[ "$#" -le 1 ]] || fail_usage "$1 不接受额外参数"
    ;;
  resume)
    [[ "$#" -le 2 ]] || fail_usage "resume 最多接受一个快照名"
    ;;
  *) fail_usage "未知命令: ${1:-}" ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DISKS="${REPO_ROOT}/images/disks"
KERNEL="${REPO_ROOT}/images/staging/kernel"
INITRD="${REPO_ROOT}/images/staging/initrd.img"
MON_SOCK="${REPO_ROOT}/images/m1-monitor.sock"
QMP_SOCK="${REPO_ROOT}/images/m1-qmp.sock"
PIDFILE="${REPO_ROOT}/images/m1-qemu.pid"
BOOT_TS="${REPO_ROOT}/images/m1-boot-ts"
LOG="${REPO_ROOT}/images/m1-qemu.log"

# QEMU 二进制：优先环境变量 → 仓库自带预编译版 → 系统 PATH
QEMU_BIN="${QEMU_BIN:-}"
if [[ -z "$QEMU_BIN" ]]; then
  if [[ -x "${REPO_ROOT}/tools/qemu/bin/qemu-system-x86_64" ]]; then
    QEMU_BIN="${REPO_ROOT}/tools/qemu/bin/qemu-system-x86_64"
  elif [[ -x /Applications/BOX.app/Contents/MacOS/qemu-system-x86_64 ]]; then
    QEMU_BIN=/Applications/BOX.app/Contents/MacOS/qemu-system-x86_64
  else
    QEMU_BIN="qemu-system-x86_64"
  fi
fi
QEMU_DATADIR="${QEMU_DATADIR:-}"
if [[ -z "$QEMU_DATADIR" && "$QEMU_BIN" == /Applications/BOX.app/* ]]; then
  QEMU_DATADIR="/Applications/BOX.app/Contents/Resources/qemu"
fi
# M3-2 固化栈：BIOS/固件数据文件同样自闭包（/tmp 源树会漂移，不可依赖）
if [[ -z "$QEMU_DATADIR" && "$QEMU_BIN" == "${REPO_ROOT}/tools/qemu/"* ]]; then
  QEMU_DATADIR="${REPO_ROOT}/tools/qemu/share/qemu"
fi
# M3-2 固化栈：仓库自带 tools/qemu 已 @rpath 自闭包；DYLD_LIBRARY_PATH 兜底
# epoxy 在 darwin 裸名 dlopen("libEGL.dylib") 的极端路径（正常由 libepoxy 自身
# LC_RPATH=@loader_path 命中 ANGLE；此处仅保险，不依赖外部 /tmp 或 brew）。
case "$QEMU_BIN" in
  "${REPO_ROOT}/tools/qemu/"*) export DYLD_LIBRARY_PATH="${REPO_ROOT}/tools/qemu/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" ;;
esac
L_FLAG=()
[[ -n "$QEMU_DATADIR" ]] && L_FLAG=(-L "$QEMU_DATADIR")

# M4 通用配置后端：config/emulator.conf + presets 预设档位（环境变量 > 主配置 > 预设 > 内置）
source "${REPO_ROOT}/scripts/libconf.sh"

cmd="${1:-boot}"
# resume [快照名]：冷启动 QEMU 后立即 loadvm 恢复主界面快照（默认 game-main-v2）
if [[ "$cmd" == "resume" ]]; then
  REKINDLE_LOADVM="${2:-game-main-v2}"
  cmd=boot
fi

# W11：显示设备可选。std=bochs-drm（fb 在模拟 VRAM，guest 读 ~80ms/3MB，WC 映射）；
# virtio=virtio-vga（fb 在 guest RAM，agent 轮询帧源的前提，见 docs/w11）
# virgl=virtio-vga-gl（M3-2：virtio-gpu + host VirGL 3D 加速，需自编译 QEMU + gl 显示后端）
VGA_MODE="${REKINDLE_VGA:-std}"
# virtio 下 gralloc.gbm（minigbm）与 gralloc.drm 均无 virtio_gpu 后端（logcat 实锤
# GRALLOC-DRM: unsupported driver: virtio_gpu）→ SF 起不来。REKINDLE_GRALLOC 覆盖默认值，
# 经 cmdline → initrd init 导出 SET_GRALLOC → init.sh 生效。default=gralloc.default.so 软件分配器。
# M3-2 翻案前提：gbm 死刑是"无 host virgl 必死"（megadriver 有 virtio_gpu 入口）；
# host 挂 virglrenderer 后 gbm 为 virgl 模式默认，REKINDLE_GRALLOC 仍可覆盖回 default 作对照。
GRALLOC_VAL="${REKINDLE_GRALLOC:-default}"
if [[ "$VGA_MODE" == "virgl" && -z "${REKINDLE_GRALLOC:-}" ]]; then
  GRALLOC_VAL="gbm"
fi
GRALLOC_APPEND=""
# REKINDLE_XRES/REKINDLE_YRES：std VGA 模式下注入 xres/yres（QEMU 11.1 VGA 设备属性），
# 用于把 guest 显示模式钉成任意分辨率（M2 画面错位实验：1440x1080）。
case "$VGA_MODE" in
  std)
    if [[ -n "${REKINDLE_XRES:-}" && -n "${REKINDLE_YRES:-}" ]]; then
      VGA_OPT=(-device "VGA,xres=${REKINDLE_XRES},yres=${REKINDLE_YRES}")
    else
      VGA_OPT=(-vga std)
    fi
    ;;
  virtio)
    if [[ -n "${REKINDLE_XRES:-}" && -n "${REKINDLE_YRES:-}" ]]; then
      VGA_OPT=(-device "virtio-vga,xres=${REKINDLE_XRES},yres=${REKINDLE_YRES}")
    else
      VGA_OPT=(-device virtio-vga)
    fi
    GRALLOC_APPEND=" GRALLOC=$GRALLOC_VAL"
    ;;
  # vmware=vmware-svga：vmwgfx 内核模块（CONFIG_DRM_VMWGFX=m）驱动，modeset 走 SVGA FIFO
  # 不碰 VGA VRAM remap → 绕开 HVF 页对齐断言（M2 画面错位实验：video=1440x1080 的
  # 唯一存活路径。std 触发断言，virtio fbdev 黑屏）。
  vmware)
    # romfile= 置空：-kernel 直接引导不需要 VGABIOS，且 BOX.app 未捆绑 vgabios-vmware.bin
    VGA_OPT=(-device vmware-svga,romfile=)
    # vmware 同 virtio：gralloc.drm 不支持 vmwgfx（SF crash loop 实锤），必须钉
    # GRALLOC=default（fbdev 软件分配器，donor 时代 game-main 快照的可见栈）。
    GRALLOC_APPEND=" GRALLOC=$GRALLOC_VAL"
    ;;
  virgl)
    # M3-2：virtio-vga-gl（VGA 兼容 + GL）。-kernel 直引不需要 VGABIOS，romfile= 置空
    # 免去 QEMU_DATADIR 依赖。virgl 栈已固化 tools/qemu（@rpath 自闭包 + run.sh
    # DYLD_LIBRARY_PATH 兜底，见上文），sdl,gl=on 显示后端由 display 段强制。
    VGA_OPT=(-device virtio-vga-gl,romfile=)
    GRALLOC_APPEND=" GRALLOC=$GRALLOC_VAL"
    ;;
  rutabaga)
    # 路线B（gfxstream 根治，对标 BlueStacks/MuMu/Google Emulator）：guest 序列化
    # GLES/Vulkan 命令流 → host gfxstream 独立渲染，guest 32 位地址空间不背 gpu buffer
    # （根治 virgl 非 blob 模式 gpu_bo mmap 单调累积撞穿 4GB 的崩溃）。
    # hostmem=4G 独立 PCI BAR（rutabaga 必填，不是 guest RAM）；
    # gfxstream 的 Android 11 EGL 驱动通过 Vulkan capset 提供 GLES 服务，
    # 因此三 capset 均保持开启；由 vendor init 选择 gfxstream EGL。
    # wsi=surfaceless 离屏渲染（QEMU 2D 扫描缓冲上屏，display 无需 gl=on）。
    # realize 自动置 BLOB/CONTEXT_INIT flag，无需手动 blob=on。
    # 限制：rutabaga 设备挂 migration_blocker，savevm/loadvm/resume 不可用。
    VGA_OPT=(-device "virtio-vga-rutabaga,romfile=,hostmem=${REKINDLE_RUTABAGA_HOSTMEM:-4G},gfxstream-vulkan=${REKINDLE_GFXSTREAM_VULKAN:-on},x-gfxstream-gles=on,x-gfxstream-composer=on,wsi=surfaceless")
    GRALLOC_APPEND=" GRALLOC=$GRALLOC_VAL"
    ;;
  *) echo "FAIL: REKINDLE_VGA 仅支持 std|virtio|vmware|virgl|rutabaga"; exit 1 ;;
esac

# 路线B：MoltenVK 对 AMD GPU 默认禁用 MTLHeap（MVKDevice.mm "AMD support for MTLHeap
# is buggy"，vendorID==AMD 时仅 ALWAYS 放行）→ placementHeaps=false → MTLHEAP 外存
# compatibleHandleTypes=0 → gfxstream vkCreateImage 报 VK_ERROR_FEATURE_NOT_PRESENT
# → GFXSTREAM_FATAL（冒烟 exit 134 实锤）。ALWAYS(2) 强制放行后初始化成功。
# 非 AMD GPU 默认即启用 placement heaps，设 2 无害。REKINDLE_MVK_MTLHEAP=0 可关。
if [[ "$VGA_MODE" == "rutabaga" ]]; then
  export MVK_CONFIG_USE_MTLHEAP="${REKINDLE_MVK_MTLHEAP:-2}"
fi

# 网络后端：user=slirp 用户态（默认，免 root，但实测吞吐病态 ~1.5MB/s）；
# vmnet=vmnet-shared（macOS 原生共享网络，需 root 或 vmnet entitlement，满速内核通路）
NET_MODE="${REKINDLE_NET:-user}"

# serial console 取证（M2 崩溃排查）：默认开启。unix socket 后端，配 scripts/serial-bridge.py
# 双向桥（guest 输出→m1-serial.log；m1-serial.in FIFO→guest shell，adb 死时兜底）。
# 开启时去掉 quiet 保全部 printk。REKINDLE_SERIAL=0 可关闭。
SERIAL_LOG="${REPO_ROOT}/images/m1-serial.log"
SERIAL_SOCK="${REPO_ROOT}/images/m1-serial.sock"
SERIAL_OPT=()
APPEND_EXTRA=""
if [[ "${REKINDLE_SERIAL:-1}" == "1" ]]; then
  SERIAL_OPT=(-serial "unix:$SERIAL_SOCK,server=on,wait=off")
  APPEND_EXTRA=" console=ttyS0"
else
  APPEND_EXTRA=" quiet"
fi
# REKINDLE_VIDEO：注入 video=<WxH> 内核 cmdline。4.19 DRM fb_helper 对 cmdline 指定且
# 模式表不存在的分辨率会现场创建 CVT 模式（drm_connector_pick_cmdline_mode），
# M2 画面错位实验：video=1440x1080 钉住 fb/SF 显示分辨率。
if [[ -n "${REKINDLE_VIDEO:-}" ]]; then
  APPEND_EXTRA="${APPEND_EXTRA} video=${REKINDLE_VIDEO}"
fi
# REKINDLE_APPEND：任意追加内核 cmdline。M2 画面错位取证：DEBUG=1 使 initrd init
# 在 detect_hardware 前停进 debug shell（console=ttyS0 可交互），便于手动 modprobe 定位 probe 挂死点。
if [[ -n "${REKINDLE_APPEND:-}" ]]; then
  APPEND_EXTRA="${APPEND_EXTRA} ${REKINDLE_APPEND}"
fi
# M4 通用配置：ART/Dalvik 地址空间预算注入（config/emulator.conf → cmdline →
# guest /vendor/etc/init.sh 于 on post-fs setprop，早于 zygote 启动生效）。
# 治理目标：32 位进程（houdini 翻译链）4GB 虚拟地址空间天花板，非游戏侧改动。
DALVIK_APPEND=""
[[ -n "${REKINDLE_DALVIK_HEAPSIZE:-}" ]] && DALVIK_APPEND="${DALVIK_APPEND} DALVIK_HEAPSIZE=${REKINDLE_DALVIK_HEAPSIZE}"
[[ -n "${REKINDLE_DALVIK_HEAPGROWTHLIMIT:-}" ]] && DALVIK_APPEND="${DALVIK_APPEND} DALVIK_HEAPGROWTHLIMIT=${REKINDLE_DALVIK_HEAPGROWTHLIMIT}"

# M2 崩溃取证/规避三件套（docs/m2-crash-analysis-subagent.md H1）：
#  pmu=off     guest 本无此 CPU PMU 驱动（serial 日志实锤），砍掉 HVF 仿真不全特性（NetBSD PR 60284 记载可修 qemu+hvf panic）
#  （-no-reboot 已移除：会吞掉 guest reset 让整机退出）
CPU_MODEL="${REKINDLE_CPU:-host,pmu=off}"
# B6 A/B：q35→pc(i440fx) 换芯片组仿真，验证 q35 特有缺陷嫌疑（默认 q35）
MACHINE_TYPE="${REKINDLE_MACHINE:-q35}"
# 取证:guest_errors 记录 guest 异常细节到 -D 日志
# 注意:勿加 -no-reboot——已实锤游戏「暂停焕新下载」等路径会触发 guest reset(QMP SHUTDOWN guest-reset),
#      默认让 QEMU 透明重启自愈;-no-reboot 会把 reset 变成整机退出(此前"VM 静默消失"真凶)
FORENSIC_OPT=(-d guest_errors)
case "$NET_MODE" in
  user)  NETDEV_OPT=(-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:15555-:5555") ;;
  vmnet) NETDEV_OPT=(-netdev "vmnet-shared,id=n0") ;;
  *) echo "FAIL: REKINDLE_NET 仅支持 user|vmnet"; exit 1 ;;
esac
# vmnet 下无 hostfwd，adb 直连 guest IP（dhcpd_leases 按 MAC 52:54:00:12:34:56 查）
ADB_TARGET="${REKINDLE_ADB_TARGET:-127.0.0.1:15555}"

# 值守期固化（M2 收官）：
# 1) virtio-net 全卸载默认关闭（adb offline 根治：TSO/GSO/csum offload 在 slirp+HVF
#    高负载下触发 adbd 流紊乱 → offline。REKINDLE_NET_NOOFFLOAD=0 可回退）
NET_NOOFFLOAD="${REKINDLE_NET_NOOFFLOAD:-1}"
if [[ "$NET_NOOFFLOAD" == "1" ]]; then
  NOOFFLOAD_SUFFIX=",mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off,csum=off"
else
  NOOFFLOAD_SUFFIX=""
fi
# 2) 音频默认 nodev（不挂声卡：guest ALSA 无 card → audio.primary 打开失败 → AF 回退
#    audio.stub.default，audioserver/audio-service 空转 0%，游戏 createTrack 一次性
#    -38 优雅跳过；实测游戏无声卡全耐受，见验证记录续九）
#    REKINDLE_AUDIO=none = 哑后端（HDA 保留，audioserver 空转 ~23% CPU——旧标配）
#    REKINDLE_AUDIO=coreaudio = 真声卡输出。M3 翻案（续十二）：
#      HDA+coreaudio 死刑（时钟错配 underrun 洪泛 + audio-service ~60% CPU）；
#      **AC97+coreaudio 全胜**（固定 48kHz 硬件时钟吸收错配：underrun≈0、
#      audio-service 3.9%、PCM RUNNING 真出声）——up.sh 新标配 game-main-v5。
#    REKINDLE_AUDIO_CARD=ac97|intel-hda；REKINDLE_AUDIO_OPTS 追加 audiodev 参数。
AUDIO_BACKEND="${REKINDLE_AUDIO:-nodev}"
# 声卡型号：intel-hda（默认）/ ac97（固定 48kHz 硬件时钟，错配路径不同）
AUDIO_CARD="${REKINDLE_AUDIO_CARD:-intel-hda}"
if [[ "$AUDIO_BACKEND" == "nodev" ]]; then
  AUDIO_OPT=()
else
  if [[ "$AUDIO_CARD" == "ac97" ]]; then
    AUDIO_OPT=(-audiodev "$AUDIO_BACKEND,id=snd0${REKINDLE_AUDIO_OPTS:-}" -device AC97,audiodev=snd0)
  else
    AUDIO_OPT=(-audiodev "$AUDIO_BACKEND,id=snd0${REKINDLE_AUDIO_OPTS:-}" -device intel-hda -device hda-output,audiodev=snd0)
  fi
fi

case "$cmd" in
  boot|gui)
    for d in boot.raw system.qcow2 data.qcow2; do
      [[ -f "$DISKS/$d" ]] || { echo "FAIL: 缺 $DISKS/$d，先跑 scripts/make-disks.sh"; exit 1; }
    done
    [[ -f "$KERNEL" && -f "$INITRD" ]] || { echo "FAIL: 缺 kernel/initrd，先跑 scripts/make-disks.sh"; exit 1; }
    [[ "$(sysctl -n kern.hv_support)" == "1" ]] || { echo "FAIL: HVF 不可用"; exit 1; }
    if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "已在运行 (pid $(cat "$PIDFILE"))"; exit 0
    fi
    # W4：gui = Metal 显示上屏（REKINDLE_DISPLAY=cocoa 回退）；boot = 无头 monitor 取证
    # M3-2 virgl：必须 GL 显示后端（virglrenderer 要 GL 上下文）。macOS 实锤（ui/egl-helpers.c
    # egl_init 仅 WIN32/CONFIG_GBM 有初始化分支）：egl-headless 是 Linux(GBM) 专属，
    # cocoa.m 无 OpenGL 支持 → 唯一活路 sdl,gl=on（SDL2 NSOpenGL），boot 也得带窗。
    if [[ "$VGA_MODE" == "virgl" ]]; then
      DISPLAY_OPT="${REKINDLE_DISPLAY:-sdl},gl=on"
    elif [[ "$VGA_MODE" == "rutabaga" ]]; then
      # 路线B：gfxstream host 离屏渲染（wsi=surfaceless），host 无需 GL 显示后端，
      # QEMU 走 2D 扫描缓冲 pixman 上屏——gui 默认 sdl，boot 无头 none。
      if [[ "$cmd" == "gui" ]]; then
        DISPLAY_OPT="${REKINDLE_DISPLAY:-sdl}"
      else
        DISPLAY_OPT="${REKINDLE_DISPLAY:-none}"
      fi
    elif [[ "$cmd" == "gui" ]]; then
      DISPLAY_OPT="${REKINDLE_DISPLAY:-metal}"
    else
      DISPLAY_OPT="${REKINDLE_DISPLAY:-none}"
    fi
    rm -f "$MON_SOCK" "$QMP_SOCK"
    : > "$LOG"   # 每次启动清空日志，避免历史 corrupt 信息干扰判读
    date +%s > "$BOOT_TS"
    # REKINDLE_LOADVM：冷启动后立即恢复 QEMU 快照（resume 命令注入；快照记录存于
    # system.qcow2 + data.qcow2 双盘）。注意 loadvm 回滚磁盘状态，快照后 guest 改动丢失，
    # 启动链（up.sh）负责重放 ARP 固化/wm size 等易失配置。
    LOADVM_OPT=()
    if [[ -n "${REKINDLE_LOADVM:-}" && "$VGA_MODE" == "rutabaga" ]]; then
      echo "WARN: rutabaga 设备挂 migration_blocker，不支持快照，忽略 loadvm=$REKINDLE_LOADVM"
    elif [[ -n "${REKINDLE_LOADVM:-}" ]]; then
      LOADVM_OPT=(-loadvm "$REKINDLE_LOADVM")
    fi
    echo "[rekindle] 三盘启动 (display=$DISPLAY_OPT${REKINDLE_LOADVM:+, loadvm=$REKINDLE_LOADVM}) … ADB: adb connect 127.0.0.1:15555（开机自动就绪）"
    # 坑（M0 固化）：hostfwd 必须 15555，adb emulator scanner 抢扫 5554-5682
    # cmdline：DATA=vdc → 一级 init 把 vdc 挂 /data（持久化）
    #          SETUPWIZARD=0 → init 写 ro.setupwizard.mode=DISABLED（跳过向导）
    #          网络/adb 自举由改造 ramdisk 的 boot_completed 钩子完成
    # setsid 新会话：终端/会话被回收时 IDE 若按进程组 SIGKILL，QEMU 在独立会话中不受牵连
    # （裸 nohup+disown 只防 SIGHUP，防不了进程组 SIGKILL——82300 实例 7 分钟被带走即此因）
    nohup python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$QEMU_BIN" \
      ${L_FLAG[@]+"${L_FLAG[@]}"} \
      -name rekindle-m1 \
      -machine "$MACHINE_TYPE" \
      -accel hvf \
      -cpu "$CPU_MODEL" \
      ${FORENSIC_OPT[@]+"${FORENSIC_OPT[@]}"} \
      -smp "${REKINDLE_SMP:-4}" \
      -m "${REKINDLE_MEM:-4096}" \
      -kernel "$KERNEL" \
      -initrd "$INITRD" \
      -append "root=/dev/ram0 androidboot.hardware=android_x86_64 SETUPWIZARD=0 DATA=vdc${GRALLOC_APPEND}${APPEND_EXTRA}${DALVIK_APPEND}" \
      ${SERIAL_OPT[@]+"${SERIAL_OPT[@]}"} \
      -drive file="$DISKS/boot.raw",format=raw,if=none,id=hd0,readonly=on \
      -device virtio-blk-pci,drive=hd0 \
      -drive file="$DISKS/system.qcow2",format=qcow2,if=none,id=hd1 \
      -device virtio-blk-pci,drive=hd1 \
      -drive file="$DISKS/data.qcow2",format=qcow2,if=none,id=hd2 \
      -device virtio-blk-pci,drive=hd2 \
      ${LOADVM_OPT[@]+"${LOADVM_OPT[@]}"} \
      -device virtio-net-pci,netdev=n0${NOOFFLOAD_SUFFIX} \
      "${NETDEV_OPT[@]}" \
      ${AUDIO_OPT[@]+"${AUDIO_OPT[@]}"} \
      ${VGA_OPT[@]+"${VGA_OPT[@]}"} \
      -device virtio-tablet-pci \
      -device virtio-keyboard-pci \
      -chardev socket,id=qmp0,path="$QMP_SOCK",server=on,wait=off \
      -mon chardev=qmp0,mode=control \
      -monitor unix:"$MON_SOCK",server,nowait \
      -display "$DISPLAY_OPT" \
      -D "$LOG" \
      </dev/null >>"$LOG" 2>&1 &
    # 注：不能用 -daemonize——fork 与 CoreAudio 后端的 ObjC 初始化冲突（objc fork crash）
    # nohup+disown：终端/会话被回收时 QEMU 不收 SIGHUP（此前 VM 运行 ~25-40min 静默死亡根因）
    disown 2>/dev/null || true
    echo $! > "$PIDFILE"
    sleep 2
    kill -0 "$(cat "$PIDFILE")" 2>/dev/null || { echo "FAIL: QEMU 启动即退出，见 $LOG"; tail -20 "$LOG"; exit 1; }
    if [[ "$cmd" == "gui" ]]; then
      osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $(cat "$PIDFILE")) to true" 2>/dev/null || true
    fi
    echo "[rekindle] 已启动 (pid $(cat "$PIDFILE")) display=$DISPLAY_OPT"
    ;;
  shot)
    [[ -S "$MON_SOCK" ]] || { echo "FAIL: monitor socket 不存在，VM 未启动"; exit 1; }
    ts="$(date +%Y%m%d-%H%M%S)"
    ppm="${REPO_ROOT}/images/m1-screen-${ts}.ppm"
    png="${REPO_ROOT}/images/m1-screen-${ts}.png"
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
    "$ADB_BIN" connect "$ADB_TARGET"
    "$ADB_BIN" -s "$ADB_TARGET" shell getprop sys.boot_completed
    ;;
  wake)
    # 坑（W4）：guest 空闲超时熄屏 → 显示窗口黑屏，非渲染故障；KEYCODE_WAKEUP 唤醒
    # 铁律（M2 事故实锤）：禁用 keyevent 26（POWER）——Android-x86 guest 会执行 ACPI 关机，QEMU 直接退出
    ADB_BIN="${REPO_ROOT}/tools/platform-tools/adb"
    [[ -x "$ADB_BIN" ]] || ADB_BIN="$(command -v adb || true)"
    [[ -n "$ADB_BIN" ]] || { echo "FAIL: adb 未找到"; exit 1; }
    "$ADB_BIN" connect "$ADB_TARGET" >/dev/null
    "$ADB_BIN" -s "$ADB_TARGET" shell input keyevent 224
    echo "[rekindle] 已唤醒客系统屏幕"
    ;;
  stop)
    [[ -f "$PIDFILE" ]] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE" "$MON_SOCK" "$QMP_SOCK" "$BOOT_TS"
    echo "[rekindle] 已停止"
    ;;
  *) fail_usage "未知命令: $cmd" ;;
esac
