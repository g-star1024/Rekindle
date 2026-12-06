#!/usr/bin/env bash
# REKINDLE-DG1: userdata 动态扩容
# 用法: bash scripts/resize-userdata.sh [目标大小]   # 例 60G / 100G，默认 60G
# 机制: 停 VM -> truncate 稀疏扩容 raw 镜像 -> host 离线 e2fsck + resize2fs -> 重启 VM
# 注意: raw 稀疏文件按实际写入增长（APFS 上 60G 镜像物理占用 ≈ 数据量）；
#       guest /data 不足时（INSTALL_FAILED_INSUFFICIENT_STORAGE / 游戏资源下载失败）调大重跑即可。
set -euo pipefail

SIZE="${1:-60G}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GBUILD="${GSTACK:-/tmp/guest-stack}/guest-build"
IMG="$GBUILD/userdata-rekindle.img"
E2FSCK="/usr/local/opt/e2fsprogs/sbin/e2fsck"
RESIZE2FS="/usr/local/opt/e2fsprogs/sbin/resize2fs"

[ -f "$IMG" ] || { echo "镜像不存在: $IMG" >&2; exit 1; }

echo "[dg1] 目标大小: $SIZE"
echo "[dg1] 停止 VM ..."
bash "$REPO_ROOT/scripts/run-gfxstream.sh" stop >/dev/null 2>&1 || true

echo "[dg1] 稀疏扩容 $IMG -> $SIZE ..."
truncate -s "$SIZE" "$IMG"

echo "[dg1] e2fsck ..."
"$E2FSCK" -fy "$IMG" | tail -2

echo "[dg1] resize2fs ..."
"$RESIZE2FS" "$IMG" | tail -2

echo "[dg1] 重启 VM ..."
bash "$REPO_ROOT/scripts/run-gfxstream.sh" boot | tail -1

echo "[dg1] 完成。guest 内验证: adb shell df -h /data"
