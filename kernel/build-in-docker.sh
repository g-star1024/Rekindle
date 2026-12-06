#!/bin/bash
# Rekindle guest 内核编译脚本（在 ubuntu:24.04 容器内执行）
#
# 用法（host 侧，需先下载内核 tar 包）:
#   curl -LO https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.1.190.tar.xz
#   docker run --rm -v <repo>/kernel:/src -v <tar 目录>:/tarball \
#       -v <repo>/images/patches/api30:/matrix:ro ubuntu:24.04 \
#       bash /src/build-in-docker.sh
# 产物: <repo>/kernel/bzImage-6.1.190-rekindle（部署到 images/staging/）
#
# 设计要点:
# 1. 源码在容器本地 ext4 从 tar 解压——macOS 大小写不敏感卷会把
#    net/netfilter 下仅大小写不同的文件对（xt_TCPMSS.c/xt_tcpmss.c）合并成
#    同 inode，挂载进容器后 readdir 只剩一个，make 报 No rule to make target。
# 2. ashmem backport（6.1 主线已删该驱动，API30 userspace 硬依赖 /dev/ashmem）
#    从 /src/backport/ 覆盖进构建树，不依赖任何 host 侧工作树。
set -euo pipefail

KSRC_TAR=/tarball/linux-6.1.190.tar.xz
FRAG=/src/rekindle.fragment
JOBS=$(nproc)

export DEBIAN_FRONTEND=noninteractive
# 换 aliyun 源（archive/security.ubuntu.com 被出口网关 502）
rm -f /etc/apt/sources.list.d/ubuntu.sources
cat > /etc/apt/sources.list <<'EOF'
deb https://mirrors.aliyun.com/ubuntu/ noble main restricted universe multiverse
deb https://mirrors.aliyun.com/ubuntu/ noble-updates main restricted universe multiverse
deb https://mirrors.aliyun.com/ubuntu/ noble-security main restricted universe multiverse
EOF
# 基础镜像无 ca-certificates；关 TLS peer 校验（InRelease 仍有 GPG 签名把关）
echo 'Acquire::https::Verify-Peer "false"; Acquire::https::Verify-Host "false";' > /etc/apt/apt.conf.d/99noverify
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    build-essential bc bison flex libssl-dev libelf-dev \
    kmod cpio xz-utils python3 rsync file patch clang-18 lld-18 llvm-18 > /dev/null
export PATH=/usr/lib/llvm-18/bin:$PATH
clang --version
test "$(clang -dumpversion | cut -d. -f1)" = 18

BLD=/build
mkdir -p "$BLD"
tar -xf "$KSRC_TAR" -C "$BLD"
# ashmem backport: drivers/staging/android/ 整目录 + staging Kconfig/Makefile
cp -r /src/backport/drivers/staging/android "$BLD/linux-6.1.190/drivers/staging/"
cp /src/backport/drivers/staging/Kconfig /src/backport/drivers/staging/Makefile \
   "$BLD/linux-6.1.190/drivers/staging/"
# REKINDLE-BS1: virtio-gpu framebuffer 格式白名单扩展（黑屏根治）
patch -p1 -d "$BLD/linux-6.1.190" < /src/virtgpu-fb-formats.patch
# 恢复主线已删除的 CONFIG_ANDROID 总开关，Binder 等驱动真实受其门控。
patch -p1 -d "$BLD/linux-6.1.190" < /src/android-config-symbol.patch
# AOSP android14-6.1 的真实最小 backport：quota2、UID stats、USB accessory/audio/uevent。
patch -p1 -d "$BLD/linux-6.1.190" < /src/fcm5-android14-6.1.patch
cd "$BLD/linux-6.1.190"

# 基线: x86_64 defconfig
make LLVM=1 defconfig

# 合并 rekindle fragment（virtio/binderfs/ashmem/udmabuf/IA32/NET_KEY 等）
scripts/kconfig/merge_config.sh -m .config "$FRAG"
make LLVM=1 olddefconfig
python3 /src/check-fcm5.py \
    --config .config \
    --matrix /matrix/compatibility_matrix.5.xml \
    --kernel-version 6.1.190 --level 5

# 全 =y 内置，无 modules，一把出 bzImage；CFI_CLANG 需要 Clang kCFI。
make LLVM=1 -j"$JOBS" bzImage
python3 /src/check-fcm5.py \
    --config .config \
    --matrix /matrix/compatibility_matrix.5.xml \
    --kernel-version 6.1.190 --level 5

# 产物落盘；最终配置用于 VINTF 清单生成与审计。
cp arch/x86/boot/bzImage /src/bzImage-6.1.190-rekindle
cp .config /src/config-6.1.190-rekindle
grep -x 'CONFIG_ANDROID=y' /src/config-6.1.190-rekindle
grep -x 'CONFIG_CFI_CLANG=y' /src/config-6.1.190-rekindle
grep -x 'CONFIG_IKCONFIG=y' /src/config-6.1.190-rekindle
grep -x 'CONFIG_IKCONFIG_PROC=y' /src/config-6.1.190-rekindle
echo "=== BUILD OK ==="
ls -l /src/bzImage-6.1.190-rekindle /src/config-6.1.190-rekindle
file /src/bzImage-6.1.190-rekindle
