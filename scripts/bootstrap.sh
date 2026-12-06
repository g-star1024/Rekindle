#!/usr/bin/env bash
# Rekindle · 开发环境一键引导（Intel Mac / macOS）
# 用法：scripts/bootstrap.sh
set -euo pipefail

echo "==> 1/5 架构检查（要求 Intel x86_64）"
[[ "$(uname -m)" == "x86_64" ]] || { echo "FAIL: 仅支持 Intel Mac"; exit 1; }

echo "==> 2/5 HVF 检查（Hypervisor.framework，项目铁律 0：无 kext）"
[[ "$(sysctl -n kern.hv_support)" == "1" ]] || { echo "FAIL: HVF 不可用"; exit 1; }

echo "==> 3/5 Homebrew 依赖安装"
command -v brew >/dev/null || { echo "FAIL: 请先安装 Homebrew: https://brew.sh"; exit 1; }
brew install qemu ninja meson create-dmg
brew install --cask android-platform-tools

echo "==> 4/5 工具链验证"
qemu-system-x86_64 --version | head -1
ninja --version
meson --version
adb version | head -1

echo "==> 5/5 客系统镜像检查"
ISO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/images/android-x86_64-9.0-r2.iso"
if [[ -f "$ISO" ]]; then
  echo "ISO 就位: $ISO ($(du -h "$ISO" | cut -f1 | tr -d ' '))"
else
  echo "ISO 缺失，请下载: https://www.fosshub.com/Android-x86.html → 放入 images/"
fi

echo "==> 完成。下一步: scripts/start-vm.sh boot"
