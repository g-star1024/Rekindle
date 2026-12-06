# Rekindle 配置加载器（通用安卓模拟器 · M4 配置后端）
# 被 scripts/run.sh、scripts/up.sh source；加载完成后所有 REKINDLE_* 旋钮就绪。
#
# 优先级（高 → 低）：
#   1) 环境变量（调用方显式 export，最高优先）
#   2) config/emulator.conf          —— 用户主配置面板
#   3) config/presets/<REKINDLE_PRESET>.conf —— 预设档位
#   4) 本文件末尾的内置兜底值
#
# 实现约定：conf 文件一律写 REKINDLE_X="${REKINDLE_X:-值}" 形式（不覆盖已有值），
# 加载顺序即优先级：emulator.conf → preset → 内置兜底。
# bash 3.2 兼容（macOS 自带）：不用关联数组/mapfile。

_REK_CONF_DIR="${REPO_ROOT}/config"

# 预设档位选择：环境变量优先，其次 emulator.conf，默认 balanced
REKINDLE_PRESET="${REKINDLE_PRESET:-balanced}"
if [[ -f "${_REK_CONF_DIR}/emulator.conf" ]]; then
  source "${_REK_CONF_DIR}/emulator.conf"
fi
if [[ -f "${_REK_CONF_DIR}/presets/${REKINDLE_PRESET}.conf" ]]; then
  source "${_REK_CONF_DIR}/presets/${REKINDLE_PRESET}.conf"
else
  echo "[libconf] WARN: 预设 ${REKINDLE_PRESET} 不存在，回落内置默认" >&2
fi

# ---------- 内置兜底（最小安全值；任何旋钮最终都保证有值） ----------
# 硬件资源
export REKINDLE_MEM="${REKINDLE_MEM:-4096}"     # guest RAM (MB)
export REKINDLE_SMP="${REKINDLE_SMP:-4}"        # vCPU 核数
# 显示/渲染
export REKINDLE_VGA="${REKINDLE_VGA:-std}"      # virgl(GPU加速) | std | virtio | vmware
export REKINDLE_VIDEO="${REKINDLE_VIDEO:-}"     # <宽>x<高>，空 = 不钉 video=/wm size
export REKINDLE_DPI="${REKINDLE_DPI:-}"         # 像素密度，空 = 不钉 wm density
# 音频
export REKINDLE_AUDIO="${REKINDLE_AUDIO:-nodev}"       # nodev | coreaudio | none
export REKINDLE_AUDIO_CARD="${REKINDLE_AUDIO_CARD:-ac97}"
# ART/Dalvik 地址空间预算（32 位进程 4GB 天花板治理；经 cmdline → guest init.sh setprop）
export REKINDLE_DALVIK_HEAPSIZE="${REKINDLE_DALVIK_HEAPSIZE:-}"          # dalvik.vm.heapsize
export REKINDLE_DALVIK_HEAPGROWTHLIMIT="${REKINDLE_DALVIK_HEAPGROWTHLIMIT:-}"
export REKINDLE_PRESET
