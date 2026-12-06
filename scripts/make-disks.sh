#!/usr/bin/env bash
# Rekindle · W3 镜像三盘化改造：ISO → boot.raw / system.qcow2 / data.qcow2
# 设计依据 docs/技术文档.md §2.7；客系统 = Android-x86 9.0-r2（W2 选型决定）
#
# 三盘映射（virtio-blk 顺序即 /dev/vda/vdb/vdc）：
#   vda boot.raw       只读：kernel/initrd/ramdisk 信息盘（当前内核经 -kernel/-initrd 直载）
#   vdb system.qcow2   可写 overlay，backing=system-base.raw（ext4: 改造 ramdisk.img + system.img）
#                      客系统对 /system 的写入全部落进 overlay，基盘不可变 → 换基盘即升级
#   vdc data.qcow2     可写稀疏：ext4，经内核 cmdline DATA=vdc 挂为 /data → 用户数据持久化
#
# 客系统自动化补丁（免 M0 手动网络三连）注入二级 ramdisk：
#   default.prop            + service.adb.tcp.port=5555（adbd 开机即监听 TCP）
#   init.android_x86_64.rc  + boot_completed 触发 rekindle-net.sh（init 域执行，SELinux 安全）
#   /rekindle-net.sh        + wifi_eth 静态 IP + main 表路由规则（M0 排障结论固化）
#
# 用法：scripts/make-disks.sh [--force]   （幂等：产物已存在则跳过，--force 重建）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ISO="${REPO_ROOT}/images/android-x86_64-9.0-r2.iso"
STAGE="${REPO_ROOT}/images/staging"
DISKS="${REPO_ROOT}/images/disks"
FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

need() { command -v "$1" >/dev/null 2>&1 || { echo "FAIL: 缺工具 $1（brew install squashfs e2fsprogs）"; exit 1; }; }
need bsdtar; need unsquashfs; need mke2fs

[[ -f "$ISO" ]] || { echo "FAIL: ISO 不存在: $ISO"; exit 1; }
mkdir -p "$STAGE" "$DISKS"

# ---------- 1. 提取 ISO 组件 ----------
echo "[1/5] 提取 ISO 组件 …"
for f in kernel initrd.img ramdisk.img system.sfs; do
  [[ -f "$STAGE/$f" && $FORCE -eq 0 ]] || bsdtar -xf "$ISO" -C "$STAGE" "$f"
done
if [[ ! -f "$STAGE/system.img" || $FORCE -eq 1 ]]; then
  echo "[1/5] 解包 system.sfs（squashfs → ext4 镜像）…"
  rm -rf "$STAGE/system_unsquashed"
  unsquashfs -no-progress -d "$STAGE/system_unsquashed" "$STAGE/system.sfs" >/dev/null
  mv -f "$STAGE/system_unsquashed/system.img" "$STAGE/system.img"
  rm -rf "$STAGE/system_unsquashed"
fi

# ---------- 2. 改造二级 ramdisk（网络/adb 自启动） ----------
echo "[2/5] 改造二级 ramdisk.img …"
RD="$STAGE/ramdisk2"
if [[ $FORCE -eq 1 || ! -f "$DISKS/ramdisk.img" ]]; then
  rm -rf "$RD"; mkdir -p "$RD"
  (cd "$RD" && gzip -dc "$STAGE/ramdisk.img" | cpio -idm --quiet)
  # 2a. adbd 开机即监听 TCP 5555
  grep -q 'service.adb.tcp.port' "$RD/default.prop" || \
    echo 'service.adb.tcp.port=5555' >> "$RD/default.prop"
  # 2a'. W4：强制 SwiftShader EGL（ro.* 先设先得；default.prop 先于 build.prop 加载）
  #      注：对 metal+virtio-gpu 路线无效（真根因是 allocator HAL/GBM 链，见 docs/w4 §5），
  #      cocoa 路径回归验证无副作用（SF 稳定），保留作为纯软件渲染 EGL 选择。
  grep -q 'ro.hardware.egl' "$RD/default.prop" || \
    echo 'ro.hardware.egl=swiftshader' >> "$RD/default.prop"
  # 2b. 开机网络脚本（M0 三连坑固化：真实 L2 接口 wifi_eth、静态 IP、main 表规则）
  cat > "$RD/rekindle-net.sh" <<'NET'
#!/system/bin/sh
# Rekindle guest 网络自举（幂等；boot_completed 后 init 域执行）
IF=""
for c in wifi_eth eth0 wlan0; do
  [ -e "/sys/class/net/$c" ] && IF=$c && break
done
[ -n "$IF" ] || exit 0
ip link set "$IF" up 2>/dev/null || true
ip addr flush dev "$IF" 2>/dev/null || true
ip addr add 10.0.2.15/24 dev "$IF" 2>/dev/null || true
ip route replace default via 10.0.2.2 dev "$IF" 2>/dev/null || true
ip rule list 2>/dev/null | grep -q 'lookup main' || ip rule add pref 5000 lookup main
# 值守期固化（M2 收官）：静态 ARP + DNS。slirp 网关 MAC 固定 52:55:0a:00:02:02，
# 免 ARP 解析在高负载下超时；DNS 走 slirp 内建 10.0.2.3
ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 nud permanent dev "$IF" 2>/dev/null || true
setprop net.dns1 10.0.2.3
setprop service.adb.tcp.port 5555
NET
  # 2c. init.rc 挂钩：boot_completed 触发（init 域 u:r:init:s0，不受 SELinux 应用域限制）
  grep -q 'rekindle-net' "$RD/init.android_x86_64.rc" || cat >> "$RD/init.android_x86_64.rc" <<'RC'

# Rekindle: auto network + adb bootstrap after boot
on property:sys.boot_completed=1
    exec u:r:init:s0 -- /system/bin/sh /rekindle-net.sh
RC
  # 2d. 重打包（newc cpio + gzip，属主归 root，与官方 ramdisk.img 一致）
  (cd "$RD" && bsdtar --format newc --uid 0 --gid 0 --uname root --gname root -cf - . \
    | gzip -n > "$DISKS/ramdisk.img")
fi

# ---------- 3. 组盘内容目录 ----------
echo "[3/5] 制作 ext4 基盘（mke2fs -d；禁 orphan_file，客内核 4.19 不支持）…"
MKFS=(mke2fs -q -F -t ext4 -O "^orphan_file")
# boot 盘：kernel + initrd + ramdisk（信息盘，未来 grub 引导用）
BOOTC="$STAGE/content-boot"; SYS_C="$STAGE/content-system"
rm -rf "$BOOTC" "$SYS_C"; mkdir -p "$BOOTC" "$SYS_C"
cp "$STAGE/kernel" "$STAGE/initrd.img" "$DISKS/ramdisk.img" "$BOOTC/"
cp "$STAGE/system.img" "$DISKS/ramdisk.img" "$SYS_C/"
chmod -R a+rX "$BOOTC" "$SYS_C"

[[ -f "$DISKS/boot.raw" && $FORCE -eq 0 ]] || { rm -f "$DISKS/boot.raw"; "${MKFS[@]}" -d "$BOOTC" "$DISKS/boot.raw" 32M; }
SYS_IMG_SIZE=$(stat -f %z "$STAGE/system.img")
SYS_MB=$(( (SYS_IMG_SIZE / 1048576) + 160 ))   # system.img + ramdisk + ext4 元数据余量（无日志）
[[ -f "$DISKS/system-base.raw" && $FORCE -eq 0 ]] || { rm -f "$DISKS/system-base.raw"; mke2fs -q -F -t ext4 -O "^orphan_file,^has_journal" -d "$SYS_C" "$DISKS/system-base.raw" "${SYS_MB}M"; }
[[ -f "$DISKS/data-base.raw" && $FORCE -eq 0 ]] || { rm -f "$DISKS/data-base.raw"; mkdir -p "$STAGE/content-data"; chmod 0771 "$STAGE/content-data"; "${MKFS[@]}" -d "$STAGE/content-data" "$DISKS/data-base.raw" 2G; }

# ---------- 4. qcow2 化（自研 qcow2.py，替代 qemu-img） ----------
echo "[4/5] 生成 qcow2 …"
SYS_SIZE=$(stat -f %z "$DISKS/system-base.raw")
[[ -f "$DISKS/system.qcow2" && $FORCE -eq 0 ]] || \
  python3 "$SCRIPT_DIR/qcow2.py" create --out "$DISKS/system.qcow2" \
    --size "$SYS_SIZE" --backing system-base.raw
[[ -f "$DISKS/data.qcow2" && $FORCE -eq 0 ]] || \
  python3 "$SCRIPT_DIR/qcow2.py" convert --raw "$DISKS/data-base.raw" --out "$DISKS/data.qcow2"

# ---------- 4b. data.raw（W12→P0 变迁：曾为生产盘，现为生产 data.qcow2 的 backing 基盘） ----------
# 铁律：绝不重建/删除！生产 data.qcow2（含主界面快照 game-main-v2）以它为 backing，
# FORCE=1 重建会让 backing 链指向全新空盘 → 用户数据静默损毁。全新部署不需要它
#（上一步 convert 产出的独立 data.qcow2 自足）；本块只为兼容历史布局保留防御性检查。
if [[ -f "$DISKS/data.qcow2" && ! -f "$DISKS/data.raw" ]] && \
   python3 -c "import struct,sys; h=open('$DISKS/data.qcow2','rb').read(0x48); sys.exit(0 if struct.unpack('>I',h[0x10:0x14])[0]==0 else 1)"; then
  : # 独立无 backing，安全
elif [[ -f "$DISKS/data.qcow2" && ! -f "$DISKS/data.raw" ]]; then
  echo "WARN: data.qcow2 带 backing 但 data.raw 缺失——若为生产盘请立即恢复备份"
fi

# ---------- 5. 汇总 ----------
echo "[5/5] 产物清单："
ls -lh "$DISKS" | tail -n +2
echo ""
echo "完成。一键启动：scripts/run.sh boot"
