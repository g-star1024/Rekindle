#!/bin/zsh
set -euo pipefail

repo="/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo"
state="${R11_PARTIAL_STATE:-${R11_STATE:-/private/tmp/r11-partial-flush-candidate-20261125}}"
base="${R11_PARTIAL_BASE:-$repo/images/android11/overlays}"
qemu="${R11_PARTIAL_QEMU:-$repo/tools/qemu-gfxstream/bin/qemu-system-x86_64}"
port="${R11_PARTIAL_PORT:-15558}"
net_mac="${R11_NET_MAC:-}"
net_ipv6=""
if [[ "${R11_NET_IPV6_OFF:-0}" == "1" ]]; then
  # Candidate-only network diagnostic: avoid the guest user-net IPv6 route
  # when update services prefer an unreachable IPv6 address. The formal app
  # keeps QEMU's default dual-stack user networking.
  net_ipv6=",ipv6=off"
fi
xres="${R11_PARTIAL_XRES:-1920}"
yres="${R11_PARTIAL_YRES:-1080}"
display_opt="${R11_DISPLAY:-none}"
smp="${R11_SMP:-4}"
memory="${R11_MEMORY:-8192}"
hostmem="${R11_HOSTMEM:-4G}"
# Resource guard for isolated experiments.  It is deliberately opt-in so the
# historical candidate A/B values remain reproducible, while a guarded run
# cannot accidentally consume the host's memory or dirty a large qcow overlay
# fast enough to make macOS unresponsive.
resource_guard="${R11_RESOURCE_GUARD:-0}"
if [[ "$resource_guard" == "1" ]]; then
  case "$memory" in
    1024|2048|3072|4096) ;;
    *) print -u2 "R11_RESOURCE_GUARD=1 requires R11_MEMORY <= 4096 (MiB); got $memory"; exit 2 ;;
  esac
  case "$hostmem" in
    1G|2G) ;;
    *) print -u2 "R11_RESOURCE_GUARD=1 requires R11_HOSTMEM=1G or 2G; got $hostmem"; exit 2 ;;
  esac
  if [[ "${R11_RKFB:-0}" == "1" && ( "$memory" == "1024" || "$memory" == "2048" ) ]]; then
    print -u2 "R11_RESOURCE_GUARD=1 with RKFB requires R11_MEMORY >= 4096; got $memory"
    exit 2
  fi
fi
# Candidate-only disk cache selector. Keep the historical writeback default,
# but allow isolated image-injection A/B runs to use cache=none so a freshly
# patched raw vendor image cannot be confused with a stale host page cache.
drive_cache="${R11_DRIVE_CACHE:-writeback}"
if [[ "$resource_guard" == "1" ]]; then
  # Avoid writeback dirtying many gigabytes of qcow backing pages during a
  # short diagnostic run.  Callers may still override this explicitly when
  # measuring storage behavior, but the guarded default is conservative.
  drive_cache="${R11_DRIVE_CACHE:-none}"
fi
# QEMU's virtio-vga BAR must be sized to a power-of-two hostmem aperture.
# Reject malformed A/B values early instead of allowing pci_register_bar() to
# abort the whole candidate before Android boot (the 3G experiment hit this).
case "$hostmem" in
  1G|2G|4G|8G|16G) ;;
  *) print -u2 "R11_HOSTMEM must be a power-of-two GiB value (1G, 2G, 4G, 8G, or 16G); got $hostmem"; exit 2 ;;
esac
gfxstream_features="${R11_GFXSTREAM_FEATURES:-}"
append_extra="${R11_APPEND_EXTRA:-}"
kernel="${R11_KERNEL:-$repo/images/runtime/api30/bzImage-6.1.190-rekindle}"
system_disk="${R11_SYSTEM_DISK:-$base/system.qcow2}"
vendor_disk="${R11_VENDOR_DISK:-$base/vendor.qcow2}"
product_disk="${R11_PRODUCT_DISK:-$base/product.qcow2}"
system_ext_disk="${R11_SYSTEM_EXT_DISK:-$base/system_ext.qcow2}"
userdata_disk="${R11_USERDATA_DISK:-$state/userdata.qcow2}"
mkdir -p "$state"

img="$repo/tools/qemu-gfxstream/bin/qemu-img"
if [[ -z "${R11_USERDATA_DISK:-}" && ! -e "$userdata_disk" ]]; then
  "$img" create -f qcow2 -F qcow2 -b "$base/userdata.qcow2" "$userdata_disk" >/dev/null
fi

export GFXSTREAM_R11_PARTIAL_FLUSH="${R11_PARTIAL_FLUSH:-1}"
export GFXSTREAM_R11_PARTIAL_READBACK="${R11_PARTIAL_READBACK:-0}"
export GFXSTREAM_R11_READBACK_TIMING="${R11_READBACK_TIMING:-${GFXSTREAM_R11_READBACK_TIMING:-0}}"
export GFXSTREAM_R11_READBACK_DIAG="${R11_READBACK_DIAG:-${GFXSTREAM_R11_READBACK_DIAG:-0}}"
export GFXSTREAM_R11_COMPOSITOR_DIAG="${R11_COMPOSITOR_DIAG:-0}"
export GFXSTREAM_R11_READBACK_COALESCE_MS="${R11_READBACK_COALESCE_MS:-${GFXSTREAM_R11_READBACK_COALESCE_MS:-0}}"
export GFXSTREAM_R11_READBACK_GLOBAL_COALESCE_US="${R11_READBACK_GLOBAL_COALESCE_US:-${GFXSTREAM_R11_READBACK_GLOBAL_COALESCE_US:-0}}"
export GFXSTREAM_R11_FLUSH_DIAG="${R11_FLUSH_DIAG:-${GFXSTREAM_R11_FLUSH_DIAG:-0}}"
export GFXSTREAM_R11_SYNC_GENERATION="${R11_SYNC_GENERATION:-${GFXSTREAM_R11_SYNC_GENERATION:-0}}"
export GFXSTREAM_R11_READBACK_GENERATION="${R11_READBACK_GENERATION:-${GFXSTREAM_R11_READBACK_GENERATION:-0}}"
export GFXSTREAM_R11_READBACK_PREFETCH="${R11_READBACK_PREFETCH:-${GFXSTREAM_R11_READBACK_PREFETCH:-0}}"
export GFXSTREAM_R11_ASYNC_PREFETCH="${R11_ASYNC_PREFETCH:-${GFXSTREAM_R11_ASYNC_PREFETCH:-0}}"
export GFXSTREAM_R11_PREFETCH_GENERATION="${R11_PREFETCH_GENERATION:-${GFXSTREAM_R11_PREFETCH_GENERATION:-0}}"
export GFXSTREAM_R11_READBACK_GENERATION_CACHE="${R11_READBACK_GENERATION_CACHE:-${GFXSTREAM_R11_READBACK_GENERATION_CACHE:-0}}"
export GFXSTREAM_R11_PACK_READBACK_NATIVE="${R11_PACK_READBACK_NATIVE:-${GFXSTREAM_R11_PACK_READBACK_NATIVE:-0}}"
export GFXSTREAM_R11_DEDICATED_READBACK="${R11_DEDICATED_READBACK:-${GFXSTREAM_R11_DEDICATED_READBACK:-0}}"
export GFXSTREAM_R11_READBACK_TRYLOCK="${R11_READBACK_TRYLOCK:-${GFXSTREAM_R11_READBACK_TRYLOCK:-0}}"
export GFXSTREAM_R11_UNLOCK_READBACK="${R11_UNLOCK_READBACK:-${GFXSTREAM_R11_UNLOCK_READBACK:-0}}"
export GFXSTREAM_R11_ASYNC_DROP_READBACK="${R11_ASYNC_DROP_READBACK:-${GFXSTREAM_R11_ASYNC_DROP_READBACK:-0}}"
export GFXSTREAM_R11_ASYNC_NONBLOCK="${R11_ASYNC_NONBLOCK:-${GFXSTREAM_R11_ASYNC_NONBLOCK:-0}}"
export GFXSTREAM_R11_READBACK_NATIVE_BRIDGE="${R11_READBACK_NATIVE_BRIDGE:-${GFXSTREAM_R11_READBACK_NATIVE_BRIDGE:-0}}"
export GFXSTREAM_R11_READBACK_STRIDE="${R11_READBACK_STRIDE:-${GFXSTREAM_R11_READBACK_STRIDE:-1}}"
export GFXSTREAM_R11_NATIVE_TIMING="${R11_NATIVE_TIMING:-${GFXSTREAM_R11_NATIVE_TIMING:-0}}"
export GFXSTREAM_R11_POST_TRACE="${R11_POST_TRACE:-${GFXSTREAM_R11_POST_TRACE:-0}}"
export GFXSTREAM_R11_ASYNC_POST_FENCE="${R11_ASYNC_POST_FENCE:-${GFXSTREAM_R11_ASYNC_POST_FENCE:-0}}"
export GFXSTREAM_R11_DROP_STALE_PRESENT="${R11_DROP_STALE_PRESENT:-${GFXSTREAM_R11_DROP_STALE_PRESENT:-0}}"
export GFXSTREAM_R11_FORCE_POST_ON_TRANSFER_READ="${R11_FORCE_POST_ON_TRANSFER_READ:-${GFXSTREAM_R11_FORCE_POST_ON_TRANSFER_READ:-0}}"
export GFXSTREAM_R11_METAL_PIXMAN_SCANOUT="${R11_METAL_PIXMAN_SCANOUT:-${GFXSTREAM_R11_METAL_PIXMAN_SCANOUT:-0}}"
export GFXSTREAM_R11_METAL_SCANOUT_TRACE="${R11_METAL_SCANOUT_TRACE:-${GFXSTREAM_R11_METAL_SCANOUT_TRACE:-0}}"
# Keep borrowed native MoltenVK textures alive until the Metal command buffer
# completes.  This is candidate-only; formal/default launchers are untouched.
export REKINDLE_R11_METAL_RETAIN_NATIVE="${R11_METAL_RETAIN_NATIVE:-1}"
export REKINDLE_R11_METAL_NATIVE_SCANOUT="${R11_METAL_NATIVE_SCANOUT:-${REKINDLE_R11_METAL_NATIVE_SCANOUT:-0}}"
export REKINDLE_R11_METAL_RESOURCE_PROBE="${R11_METAL_RESOURCE_PROBE:-${REKINDLE_R11_METAL_RESOURCE_PROBE:-0}}"
export REKINDLE_R11_METAL_NATIVE_SCANOUT_DIAG="${R11_METAL_NATIVE_SCANOUT_DIAG:-${REKINDLE_R11_METAL_NATIVE_SCANOUT_DIAG:-0}}"
export REKINDLE_R11_METAL_POST_DIAG="${R11_METAL_POST_DIAG:-${REKINDLE_R11_METAL_POST_DIAG:-0}}"
export REKINDLE_R11_METAL_TEXTURE_EXPORT="${R11_METAL_TEXTURE_EXPORT:-${REKINDLE_R11_METAL_TEXTURE_EXPORT:-0}}"
export REKINDLE_R11_METAL_IOSURFACE_IMAGE="${R11_METAL_IOSURFACE_IMAGE:-${REKINDLE_R11_METAL_IOSURFACE_IMAGE:-0}}"
export REKINDLE_R11_METAL_IOSURFACE_ZERO_COPY="${R11_METAL_IOSURFACE_ZERO_COPY:-${REKINDLE_R11_METAL_IOSURFACE_ZERO_COPY:-0}}"
export REKINDLE_R11_METAL_TEXTURE_FORCE_HEAP="${R11_METAL_TEXTURE_FORCE_HEAP:-${REKINDLE_R11_METAL_TEXTURE_FORCE_HEAP:-0}}"
export REKINDLE_R11_METAL_TEXTURE_CACHE="${R11_METAL_TEXTURE_CACHE:-${REKINDLE_R11_METAL_TEXTURE_CACHE:-0}}"
export REKINDLE_R11_METAL_NATIVE_COMPOSE_POST="${R11_METAL_NATIVE_COMPOSE_POST:-${REKINDLE_R11_METAL_NATIVE_COMPOSE_POST:-0}}"
export REKINDLE_R11_METAL_GL_SYNC="${R11_METAL_GL_SYNC:-${REKINDLE_R11_METAL_GL_SYNC:-0}}"
export REKINDLE_R11_METAL_GL_WAIT_SYNC="${R11_METAL_GL_WAIT_SYNC:-${REKINDLE_R11_METAL_GL_WAIT_SYNC:-0}}"
export REKINDLE_R11_METAL_GL_SYNC_WAIT_VK="${R11_METAL_GL_SYNC_WAIT_VK:-${REKINDLE_R11_METAL_GL_SYNC_WAIT_VK:-0}}"
export REKINDLE_R11_METAL_TEXTURE_SYNC="${R11_METAL_TEXTURE_SYNC:-${REKINDLE_R11_METAL_TEXTURE_SYNC:-0}}"
export REKINDLE_R11_SUPPRESS_INVALID_FENCE_LOG="${R11_SUPPRESS_INVALID_FENCE_LOG:-${REKINDLE_R11_SUPPRESS_INVALID_FENCE_LOG:-0}}"
export REKINDLE_R11_SUPPRESS_GL_PREERROR_LOG="${R11_SUPPRESS_GL_PREERROR_LOG:-${REKINDLE_R11_SUPPRESS_GL_PREERROR_LOG:-0}}"
export REKINDLE_R11_SUPPRESS_INVALID_GLES_LOG="${R11_SUPPRESS_INVALID_GLES_LOG:-${REKINDLE_R11_SUPPRESS_INVALID_GLES_LOG:-0}}"
export REKINDLE_R11_LINEAR_RGBA8_COMPAT="${R11_LINEAR_RGBA8_COMPAT:-${REKINDLE_R11_LINEAR_RGBA8_COMPAT:-0}}"
export REKINDLE_R11_LINEAR_RGBA8_DIAG="${R11_LINEAR_RGBA8_DIAG:-${REKINDLE_R11_LINEAR_RGBA8_DIAG:-0}}"
export REKINDLE_R11_ACCEPT_SWAP_BEHAVIOR="${R11_ACCEPT_SWAP_BEHAVIOR:-${REKINDLE_R11_ACCEPT_SWAP_BEHAVIOR:-0}}"
export REKINDLE_R11_METAL_TRANSFER_EPOCH_ANY="${R11_METAL_TRANSFER_EPOCH_ANY:-${REKINDLE_R11_METAL_TRANSFER_EPOCH_ANY:-0}}"
export REKINDLE_R11_METAL_TRANSFER_EPOCH="${R11_METAL_TRANSFER_EPOCH:-${REKINDLE_R11_METAL_TRANSFER_EPOCH:-0}}"
export REKINDLE_R11_METAL_ALLOW_PREPOST_NATIVE="${R11_METAL_ALLOW_PREPOST_NATIVE:-${REKINDLE_R11_METAL_ALLOW_PREPOST_NATIVE:-0}}"
export REKINDLE_R11_METAL_TEXTURE_REQUIRE_LAYOUT="${R11_METAL_TEXTURE_REQUIRE_LAYOUT:-${REKINDLE_R11_METAL_TEXTURE_REQUIRE_LAYOUT:-0}}"
export REKINDLE_R11_METAL_NATIVE_SNAPSHOT="${R11_METAL_NATIVE_SNAPSHOT:-${REKINDLE_R11_METAL_NATIVE_SNAPSHOT:-0}}"
export REKINDLE_R11_METAL_NATIVE_PACE_US="${R11_METAL_NATIVE_PACE_US:-${REKINDLE_R11_METAL_NATIVE_PACE_US:-0}}"
export REKINDLE_R11_METAL_LOG="${R11_METAL_LOG:-${REKINDLE_R11_METAL_LOG:-}}"
export REKINDLE_R11_METAL_GL_SYNC_ALWAYS="${R11_METAL_GL_SYNC_ALWAYS:-${REKINDLE_R11_METAL_GL_SYNC_ALWAYS:-0}}"
export REKINDLE_R11_METAL_BINDING_DIAG="${R11_METAL_BINDING_DIAG:-${REKINDLE_R11_METAL_BINDING_DIAG:-0}}"
export REKINDLE_R11_METAL_IDLE_SLEEP_US="${R11_METAL_IDLE_SLEEP_US:-${REKINDLE_R11_METAL_IDLE_SLEEP_US:-0}}"
export REKINDLE_R11_METAL_SKIP_SLEEP_US="${R11_METAL_SKIP_SLEEP_US:-${REKINDLE_R11_METAL_SKIP_SLEEP_US:-1000}}"
export REKINDLE_R11_METAL_FB_TRYLOCK="${R11_METAL_FB_TRYLOCK:-${REKINDLE_R11_METAL_FB_TRYLOCK:-0}}"
export REKINDLE_R11_METAL_FB_TRYLOCK_SKIP="${R11_METAL_FB_TRYLOCK_SKIP:-${REKINDLE_R11_METAL_FB_TRYLOCK_SKIP:-0}}"
export REKINDLE_R11_METAL_FB_TRYLOCK_WARMUP_MS="${R11_METAL_FB_TRYLOCK_WARMUP_MS:-${REKINDLE_R11_METAL_FB_TRYLOCK_WARMUP_MS:-120000}}"
export REKINDLE_R11_METAL_FB_TRYLOCK_ANY="${R11_METAL_FB_TRYLOCK_ANY:-${REKINDLE_R11_METAL_FB_TRYLOCK_ANY:-0}}"
export REKINDLE_R11_METAL_FB_TRYLOCK_BUDGET_US="${R11_METAL_FB_TRYLOCK_BUDGET_US:-${REKINDLE_R11_METAL_FB_TRYLOCK_BUDGET_US:-0}}"
export REKINDLE_R11_METAL_BQL_TRYLOCK="${R11_METAL_BQL_TRYLOCK:-${REKINDLE_R11_METAL_BQL_TRYLOCK:-0}}"
export REKINDLE_R11_METAL_LOW_LATENCY="${R11_METAL_LOW_LATENCY:-${REKINDLE_R11_METAL_LOW_LATENCY:-0}}"
export REKINDLE_R11_METAL_PRESENT_TRYLOCK="${R11_METAL_PRESENT_TRYLOCK:-${REKINDLE_R11_METAL_PRESENT_TRYLOCK:-0}}"
export REKINDLE_R11_METAL_PRESENT_TIMING="${R11_METAL_PRESENT_TIMING:-${REKINDLE_R11_METAL_PRESENT_TIMING:-0}}"
export REKINDLE_R11_METAL_NATIVE_TEXTURE_DIAG="${R11_METAL_NATIVE_TEXTURE_DIAG:-${REKINDLE_R11_METAL_NATIVE_TEXTURE_DIAG:-0}}"
export REKINDLE_R11_TEXTURE_DRAW_DIAG="${R11_TEXTURE_DRAW_DIAG:-${REKINDLE_R11_TEXTURE_DRAW_DIAG:-0}}"
export REKINDLE_R11_FORCE_COMPRESSED_DECODE="${R11_FORCE_COMPRESSED_DECODE:-${REKINDLE_R11_FORCE_COMPRESSED_DECODE:-0}}"
export REKINDLE_R11_ASTC_FORCE_CPU="${R11_ASTC_FORCE_CPU:-${REKINDLE_R11_ASTC_FORCE_CPU:-0}}"
export REKINDLE_R11_COMPRESSED_DIAG="${R11_COMPRESSED_DIAG:-${REKINDLE_R11_COMPRESSED_DIAG:-0}}"
export REKINDLE_R11_DECODER_TEX_TRACE="${R11_DECODER_TEX_TRACE:-${REKINDLE_R11_DECODER_TEX_TRACE:-0}}"
export REKINDLE_R11_SWAP_ERROR_TRACE="${R11_SWAP_ERROR_TRACE:-${REKINDLE_R11_SWAP_ERROR_TRACE:-0}}"
export REKINDLE_R11_QEMU_EXPORT_PROBE="${R11_QEMU_EXPORT_PROBE:-${REKINDLE_R11_QEMU_EXPORT_PROBE:-0}}"
export REKINDLE_R11_QEMU_RESOURCE_TRACE="${R11_QEMU_RESOURCE_TRACE:-${REKINDLE_R11_QEMU_RESOURCE_TRACE:-0}}"
export REKINDLE_R11_EXPORT_DETAIL="${R11_EXPORT_DETAIL:-${REKINDLE_R11_EXPORT_DETAIL:-0}}"
export REKINDLE_R11_INTEROP_DETAIL="${R11_INTEROP_DETAIL:-${REKINDLE_R11_INTEROP_DETAIL:-0}}"
export REKINDLE_R11_FORCE_GLVK_INTEROP="${R11_FORCE_GLVK_INTEROP:-${REKINDLE_R11_FORCE_GLVK_INTEROP:-0}}"
export REKINDLE_R11_QEMU_SCANOUT_TRACE="${R11_QEMU_SCANOUT_TRACE:-${REKINDLE_R11_QEMU_SCANOUT_TRACE:-0}}"
export REKINDLE_R11_SCANOUT_CHAIN_TRACE="${R11_SCANOUT_CHAIN_TRACE:-${REKINDLE_R11_SCANOUT_CHAIN_TRACE:-0}}"
export REKINDLE_R11_QEMU_FORCE_LINEAR_SCANOUT="${R11_QEMU_FORCE_LINEAR_SCANOUT:-${REKINDLE_R11_QEMU_FORCE_LINEAR_SCANOUT:-0}}"
export REKINDLE_R11_QEMU_METAL_PROBE="${R11_QEMU_METAL_PROBE:-${REKINDLE_R11_QEMU_METAL_PROBE:-0}}"
export REKINDLE_R11_QEMU_METAL_READBACK="${R11_QEMU_METAL_READBACK:-${REKINDLE_R11_QEMU_METAL_READBACK:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE="${R11_QEMU_IOSURFACE:-${REKINDLE_R11_QEMU_IOSURFACE:-0}}"
export REKINDLE_R11_IOSURFACE_META="${R11_IOSURFACE_META:-${REKINDLE_R11_IOSURFACE_META:-}}"
export REKINDLE_R11_QEMU_IOSURFACE_COALESCE="${R11_QEMU_IOSURFACE_COALESCE:-${REKINDLE_R11_QEMU_IOSURFACE_COALESCE:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE_KEEP_PIXMAN="${R11_QEMU_IOSURFACE_KEEP_PIXMAN:-${REKINDLE_R11_QEMU_IOSURFACE_KEEP_PIXMAN:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE_STATS="${R11_QEMU_IOSURFACE_STATS:-${REKINDLE_R11_QEMU_IOSURFACE_STATS:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE_INTERVAL_US="${R11_QEMU_IOSURFACE_INTERVAL_US:-${REKINDLE_R11_QEMU_IOSURFACE_INTERVAL_US:-4000}}"
export REKINDLE_R11_IOSURFACE_DEDUP_GENERATION="${R11_IOSURFACE_DEDUP_GENERATION:-${REKINDLE_R11_IOSURFACE_DEDUP_GENERATION:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE_RECT="${R11_QEMU_IOSURFACE_RECT:-${REKINDLE_R11_QEMU_IOSURFACE_RECT:-0}}"
export REKINDLE_R11_QEMU_IOSURFACE_FAST_COALESCE="${R11_QEMU_IOSURFACE_FAST_COALESCE:-${REKINDLE_R11_QEMU_IOSURFACE_FAST_COALESCE:-0}}"
export REKINDLE_R11_COMPRESSED_DRAIN_ERRORS="${R11_COMPRESSED_DRAIN_ERRORS:-${REKINDLE_R11_COMPRESSED_DRAIN_ERRORS:-0}}"
export REKINDLE_R11_TEXTURE_DRAW_DRAIN_ERRORS="${R11_TEXTURE_DRAW_DRAIN_ERRORS:-${REKINDLE_R11_TEXTURE_DRAW_DRAIN_ERRORS:-0}}"
export REKINDLE_R11_DRAIN_TEX_ERRORS="${R11_DRAIN_TEX_ERRORS:-${REKINDLE_R11_DRAIN_TEX_ERRORS:-0}}"
export REKINDLE_R11_POST_TIMING="${R11_POST_TIMING:-${REKINDLE_R11_POST_TIMING:-0}}"
export REKINDLE_R11_GL_POST_TIMING="${R11_GL_POST_TIMING:-${REKINDLE_R11_GL_POST_TIMING:-0}}"
export REKINDLE_R11_DISABLE_PROGRAM_BINARY="${R11_DISABLE_PROGRAM_BINARY:-${REKINDLE_R11_DISABLE_PROGRAM_BINARY:-0}}"
export REKINDLE_R11_DOWNGRADE_ES3_CONTEXT="${R11_DOWNGRADE_ES3_CONTEXT:-${REKINDLE_R11_DOWNGRADE_ES3_CONTEXT:-0}}"
export REKINDLE_R11_METAL_REUSE_NATIVE_SNAPSHOT="${R11_METAL_REUSE_NATIVE_SNAPSHOT:-${REKINDLE_R11_METAL_REUSE_NATIVE_SNAPSHOT:-0}}"
export REKINDLE_R11_METAL_SNAPSHOT_MAX_AGE_US="${R11_METAL_SNAPSHOT_MAX_AGE_US:-${REKINDLE_R11_METAL_SNAPSHOT_MAX_AGE_US:-33000}}"
export REKINDLE_R11_METAL_SNAPSHOT_DIAG="${R11_METAL_SNAPSHOT_DIAG:-${REKINDLE_R11_METAL_SNAPSHOT_DIAG:-0}}"
export REKINDLE_R11_VK_ACQUIRE_TIMEOUT_MS="${R11_VK_ACQUIRE_TIMEOUT_MS:-${REKINDLE_R11_VK_ACQUIRE_TIMEOUT_MS:-0}}"
export REKINDLE_R11_METAL_BLOCKGEN_SKIP="${R11_METAL_BLOCKGEN_SKIP:-${REKINDLE_R11_METAL_BLOCKGEN_SKIP:-0}}"
export REKINDLE_R11_QEMU_MAIN_QOS="${R11_QEMU_MAIN_QOS:-${REKINDLE_R11_QEMU_MAIN_QOS:-0}}"
# Candidate-only Vulkan post-fence publication.  The native Metal presenter
# may opt into the resource ID recorded after DisplayVk's post future instead
# of the submit-time ID; defaults remain unchanged for formal launches.
export GFXSTREAM_R11_POST_RESOURCE_BRIDGE="${R11_POST_RESOURCE_BRIDGE:-${GFXSTREAM_R11_POST_RESOURCE_BRIDGE:-0}}"
export REKINDLE_R11_METAL_POST_AFTER_FENCE="${R11_METAL_POST_AFTER_FENCE:-${REKINDLE_R11_METAL_POST_AFTER_FENCE:-0}}"
export REKINDLE_R11_METAL_FENCE_READY_RESOURCE="${R11_METAL_FENCE_READY_RESOURCE:-${REKINDLE_R11_METAL_FENCE_READY_RESOURCE:-0}}"
export REKINDLE_R11_METAL_NATIVE_FENCE_REQUIRE_EXPORT="${R11_METAL_NATIVE_FENCE_REQUIRE_EXPORT:-${REKINDLE_R11_METAL_NATIVE_FENCE_REQUIRE_EXPORT:-0}}"
export REKINDLE_R11_METAL_POST_GENERATION_GATE="${R11_METAL_POST_GENERATION_GATE:-${REKINDLE_R11_METAL_POST_GENERATION_GATE:-0}}"
export REKINDLE_R11_METAL_EARLY_READY_RESOURCE="${R11_METAL_EARLY_READY_RESOURCE:-${REKINDLE_R11_METAL_EARLY_READY_RESOURCE:-0}}"
export GFXSTREAM_R11_POST_READY_BRIDGE="${R11_POST_READY_BRIDGE:-${GFXSTREAM_R11_POST_READY_BRIDGE:-0}}"
# The QEMU diagnostics use presence checks for historical compatibility.  Do
# not leave a literal "0" in the environment, otherwise every framebuffer
# tick emits error_report() and turns logging into a major CPU/I/O hotspot.
if [[ "${R11_METAL_NATIVE_SCANOUT_DIAG:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_NATIVE_SCANOUT_DIAG
fi
if [[ "${R11_SUPPRESS_INVALID_FENCE_LOG:-0}" != "1" ]]; then
  unset REKINDLE_R11_SUPPRESS_INVALID_FENCE_LOG
fi
if [[ "${R11_METAL_PRESENT_TIMING:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_PRESENT_TIMING
fi
if [[ "${R11_METAL_NATIVE_TEXTURE_DIAG:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_NATIVE_TEXTURE_DIAG
fi
if [[ "${R11_SUPPRESS_GL_PREERROR_LOG:-0}" != "1" ]]; then
  unset REKINDLE_R11_SUPPRESS_GL_PREERROR_LOG
fi
if [[ "${R11_SUPPRESS_INVALID_GLES_LOG:-0}" != "1" ]]; then
  unset REKINDLE_R11_SUPPRESS_INVALID_GLES_LOG
fi
if [[ "${R11_COMPRESSED_DRAIN_ERRORS:-0}" != "1" ]]; then
  unset REKINDLE_R11_COMPRESSED_DRAIN_ERRORS
fi
if [[ "${R11_DRAIN_TEX_ERRORS:-0}" != "1" ]]; then
  unset REKINDLE_R11_DRAIN_TEX_ERRORS
fi
if [[ "${R11_ASTC_FORCE_CPU:-0}" != "1" ]]; then
  unset REKINDLE_R11_ASTC_FORCE_CPU
fi
if [[ "${R11_DECODER_TEX_TRACE:-0}" != "1" ]]; then
  unset REKINDLE_R11_DECODER_TEX_TRACE
fi
if [[ "${R11_SWAP_ERROR_TRACE:-0}" != "1" ]]; then
  unset REKINDLE_R11_SWAP_ERROR_TRACE
fi
if [[ "${R11_QEMU_EXPORT_PROBE:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_EXPORT_PROBE
fi
if [[ "${R11_QEMU_RESOURCE_TRACE:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_RESOURCE_TRACE
fi
if [[ "${R11_EXPORT_DETAIL:-0}" != "1" ]]; then
  unset REKINDLE_R11_EXPORT_DETAIL
fi
if [[ "${R11_INTEROP_DETAIL:-0}" != "1" ]]; then
  unset REKINDLE_R11_INTEROP_DETAIL
fi
if [[ "${R11_FORCE_GLVK_INTEROP:-0}" != "1" ]]; then
  unset REKINDLE_R11_FORCE_GLVK_INTEROP
fi
if [[ "${R11_QEMU_SCANOUT_TRACE:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_SCANOUT_TRACE
fi
if [[ "${R11_QEMU_FORCE_LINEAR_SCANOUT:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_FORCE_LINEAR_SCANOUT
fi
if [[ "${R11_QEMU_METAL_PROBE:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_METAL_PROBE
fi
if [[ "${R11_QEMU_METAL_READBACK:-0}" != "1" ]]; then
  unset REKINDLE_R11_QEMU_METAL_READBACK
fi
if [[ "${R11_POST_TIMING:-0}" != "1" ]]; then
  unset REKINDLE_R11_POST_TIMING
fi
if [[ "${R11_GL_POST_TIMING:-0}" != "1" ]]; then
  unset REKINDLE_R11_GL_POST_TIMING
fi
if [[ "${R11_LINEAR_RGBA8_COMPAT:-0}" != "1" ]]; then
  unset REKINDLE_R11_LINEAR_RGBA8_COMPAT
fi
if [[ "${R11_LINEAR_RGBA8_DIAG:-0}" != "1" ]]; then
  unset REKINDLE_R11_LINEAR_RGBA8_DIAG
fi
if [[ "${R11_ACCEPT_SWAP_BEHAVIOR:-0}" != "1" ]]; then
  unset REKINDLE_R11_ACCEPT_SWAP_BEHAVIOR
fi
if [[ "${R11_METAL_TRANSFER_EPOCH_ANY:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_TRANSFER_EPOCH_ANY
fi
if [[ "${R11_METAL_ALLOW_PREPOST_NATIVE:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_ALLOW_PREPOST_NATIVE
fi
if [[ "${R11_METAL_RESOURCE_PROBE:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_RESOURCE_PROBE
fi
if [[ "${R11_METAL_NATIVE_SCANOUT:-0}" != "1" ]]; then
  # QEMU's native presenter uses a historical presence check. Exporting a
  # literal "0" therefore still enables the path and can enter an incomplete
  # native-texture experiment. Keep the disabled state truly unset.
  unset REKINDLE_R11_METAL_NATIVE_SCANOUT
fi
if [[ "${R11_METAL_NATIVE_FENCE_REQUIRE_EXPORT:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_NATIVE_FENCE_REQUIRE_EXPORT
fi
if [[ "${R11_METAL_POST_GENERATION_GATE:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_POST_GENERATION_GATE
fi
if [[ "${R11_METAL_EARLY_READY_RESOURCE:-0}" != "1" ]]; then
  unset REKINDLE_R11_METAL_EARLY_READY_RESOURCE
fi
export REKINDLE_R11_ASYNC_SCREEN_DUMP="${R11_ASYNC_SCREEN_DUMP:-${REKINDLE_R11_ASYNC_SCREEN_DUMP:-0}}"
export REKINDLE_R11_ASYNC_SCREEN_DUMP_COPY="${R11_ASYNC_SCREEN_DUMP_COPY:-${REKINDLE_R11_ASYNC_SCREEN_DUMP_COPY:-1}}"
export REKINDLE_R11_FAST_PPM="${R11_FAST_PPM:-${REKINDLE_R11_FAST_PPM:-0}}"
export REKINDLE_R11_RAW_PPM="${R11_RAW_PPM:-${REKINDLE_R11_RAW_PPM:-0}}"
export REKINDLE_R11_RAW_SHM="${R11_RAW_SHM:-${REKINDLE_R11_RAW_SHM:-0}}"
export REKINDLE_R11_RAW_SHM_PATH="${R11_RAW_SHM_PATH:-${REKINDLE_R11_RAW_SHM_PATH:-}}"
export REKINDLE_R11_FAST_INPUT="${R11_FAST_INPUT:-${REKINDLE_R11_FAST_INPUT:-0}}"
export REKINDLE_R11_SCREEN_TRACE="${R11_SCREEN_TRACE:-${REKINDLE_R11_SCREEN_TRACE:-0}}"
if [[ "$resource_guard" == "1" ]]; then
  # HMP screendump is synchronous in QEMU's main loop.  A guarded run must
  # not enable diagnostic frame polling by accident; the game/ADB path can be
  # measured independently and a separate, bounded frame sample can be added
  # after boot.
  if [[ "${R11_SCREEN_TRACE:-0}" == "1" || "${R11_ASYNC_SCREEN_DUMP:-0}" == "1" ]]; then
    print -u2 "R11_RESOURCE_GUARD=1 refuses screen-dump polling; disable R11_SCREEN_TRACE/R11_ASYNC_SCREEN_DUMP";
    exit 2
  fi
fi
export GFXSTREAM_R11_DEDUP_EGL_FENCE_WAIT="${R11_DEDUP_EGL_FENCE_WAIT:-${GFXSTREAM_R11_DEDUP_EGL_FENCE_WAIT:-0}}"
export GFXSTREAM_R11_SKIP_EGL_FENCE_READBACK="${R11_SKIP_EGL_FENCE_READBACK:-${GFXSTREAM_R11_SKIP_EGL_FENCE_READBACK:-0}}"
rkfb_args=()
if [[ "${R11_RKFB:-0}" == "1" ]]; then
  # Candidate-only low-latency guest VRAM path.  The production Android 11
  # launcher does not add this device until the isolated gate passes.
  rkfb_args=(
    -device virtio-serial-pci,disable-modern=on,disable-legacy=off
    -chardev "socket,id=rkfb0,host=127.0.0.1,port=${R11_RKFB_HOST_PORT:-18999},server=off,reconnect-ms=1000,nodelay=on"
    -device virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb
  )
fi
audio_args=(-audiodev coreaudio,id=snd0 -device intel-hda -device hda-output,audiodev=snd0)
if [[ "${R11_AUDIO_CARD:-hda}" == "ac97" ]]; then
  # Candidate-only comparison. The repository's performance preset records
  # AC97+CoreAudio as the stable Android audio path; keep HDA as default until
  # the isolated boot/game gate passes.
  audio_args=(-audiodev coreaudio,id=snd0 -device AC97,audiodev=snd0)
fi
if [[ "${R11_AUDIO:-1}" == "0" ]]; then
  # Candidate-only audio bypass. Android 11's guest audio HAL is known to
  # restart repeatedly on the isolated image; omit the host device for an A/B
  # latency/CPU comparison without changing the formal launcher default.
  audio_args=()
fi
export ANGLE_FEATURE_OVERRIDES_ENABLED="${R11_ANGLE_FEATURES_ENABLED:-${ANGLE_FEATURE_OVERRIDES_ENABLED:-}}"
export ANGLE_FEATURE_OVERRIDES_DISABLED="${R11_ANGLE_FEATURES_DISABLED:-${ANGLE_FEATURE_OVERRIDES_DISABLED:-}}"
# Candidate-only backend override. Keep Metal as the default; Vulkan is used
# only for isolated ASTC-emulation A/B experiments.
export ANGLE_DEFAULT_PLATFORM="${R11_ANGLE_PLATFORM:-metal}"
export ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS=1
export GFXSTREAM_R11_LINEAR_TRANSFER_DST=1
export GFXSTREAM_R11_ES3_TF_CAP=1
export GFXSTREAM_R11_RENAME_SAMPLER=1
export GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE="${R11_SHADOW_COLORBUFFER_IMAGE:-${GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE:-0}}"
export MVK_CONFIG_USE_MTLHEAP=2
export VK_ICD_FILENAMES="$repo/tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json"
export DYLD_LIBRARY_PATH="/private/tmp/libslirp-new/build:${R11_GFX_LIB:-/private/tmp/r11-rkfb-formal-lib-20261125}:/tmp/r11-rutabaga-src/target/release/deps:/tmp/r11-rutabaga-prefix/lib"
export DYLD_FALLBACK_LIBRARY_PATH="$DYLD_LIBRARY_PATH:/usr/lib:/usr/local/lib"

qemu_debug_args=()
if [[ -n "${R11_QEMU_DEBUG:-}" ]]; then
  qemu_debug_args=(-d "$R11_QEMU_DEBUG")
fi
serial_args=(-chardev "file,id=ser0,path=$state/serial.log" -serial chardev:ser0)
if [[ -n "${R11_SERIAL_DEV:-}" ]]; then
  # Preserve the guest ttyS0 device/timing but redirect host-side output to a
  # caller-selected sink (e.g. /dev/null) for an isolated I/O-cost A/B.
  serial_args=(-chardev "file,id=ser0,path=${R11_SERIAL_DEV}" -serial chardev:ser0)
fi
if [[ "${R11_SERIAL_NULL:-0}" == "1" ]]; then
  # Candidate-only CPU/latency A/B: Android's ttyS0 is extremely chatty on
  # the Houdini image.  Avoid host file I/O from serial_xmit while retaining
  # the default file-backed console for diagnostics and formal launches.
  serial_args=(-serial null)
fi
if [[ "${R11_SERIAL_SOCKET:-0}" == "1" ]]; then
  # Isolated diagnostic only: expose the kernel console as a controllable
  # UNIX socket while retaining a file copy on a second UART. This avoids
  # modifying Android images just to recover an early-boot shell/property
  # channel. The default formal/candidate path remains file-only.
  serial_args=(
    -chardev "socket,id=ser0,path=$state/serial.sock,server=on,wait=off"
    -serial chardev:ser0
    -chardev "file,id=ser1,path=$state/serial.log"
    -serial chardev:ser1
  )
fi
reboot_args=(-no-reboot)
if [[ "${R11_NO_REBOOT:-on}" != on ]]; then
  # Candidate-only cold-boot experiments may need an in-guest reboot after
  # staging an init bind-mount.  The retained Android 11 launcher keeps the
  # historical no-reboot behavior unless this explicit opt-out is set.
  reboot_args=()
fi
snapshot_args=()
snapshot_drive_suffix=""
if [[ "${R11_SNAPSHOT:-0}" == "1" ]]; then
  snapshot_args=(-snapshot)
  # The formal Android 11 instance may keep the source qcow2 files open.  A
  # candidate is isolated through QEMU's temporary overlay; disable the
  # advisory host lock only for this explicitly read-only experiment.
  snapshot_drive_suffix=",snapshot=on,file.locking=off"
elif [[ "${R11_FILE_LOCKING_OFF:-0}" == "1" ]]; then
  # Isolated qcow overlays may share a formal backing image that is open by
  # the retained Android 11 instance. Disable only the advisory host lock;
  # writes still land in the candidate overlay and no formal disk is changed.
  snapshot_drive_suffix=",file.locking=off"
fi

exec "$qemu" -name r11-partial-flush-candidate \
  -L "$repo/tools/qemu-gfxstream/share/qemu" \
  -machine q35 -accel hvf -cpu host,pmu=off -smp "$smp" -m "$memory" \
  -kernel "$kernel" \
  -initrd "$repo/images/runtime/api30/ramdisk-rekindle.img" \
  -append "qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0 noapic ${append_extra}" \
  -device "virtio-vga-rutabaga,romfile=,hostmem=${hostmem},gfxstream-vulkan=on,x-gfxstream-gles=on,x-gfxstream-composer=on,wsi=surfaceless,xres=${xres},yres=${yres}${gfxstream_features:+,gfxstream-features=${gfxstream_features}}" \
  -display "$display_opt" \
  "${serial_args[@]}" \
  -monitor "unix:$state/monitor.sock,server=on,wait=off" \
  -qmp "unix:$state/qmp.sock,server=on,wait=off" \
  -drive "if=none,id=system,format=${R11_SYSTEM_FORMAT:-raw},cache=${drive_cache},file=$system_disk${snapshot_drive_suffix}" -device 'virtio-blk-pci,drive=system,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=vendor,format=${R11_VENDOR_FORMAT:-raw},cache=${drive_cache},file=$vendor_disk${snapshot_drive_suffix}" -device 'virtio-blk-pci,drive=vendor,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=product,format=${R11_PRODUCT_FORMAT:-raw},cache=${drive_cache},file=$product_disk${snapshot_drive_suffix}" -device 'virtio-blk-pci,drive=product,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=system_ext,format=${R11_SYSTEM_EXT_FORMAT:-raw},cache=${drive_cache},file=$system_ext_disk${snapshot_drive_suffix}" -device 'virtio-blk-pci,drive=system_ext,disable-modern=off,disable-legacy=on' \
  -drive "if=none,id=userdata,format=${R11_USERDATA_FORMAT:-qcow2},cache=${drive_cache},file=$userdata_disk${snapshot_drive_suffix}" -device 'virtio-blk-pci,drive=userdata,disable-modern=off,disable-legacy=on' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${port}-:5555${net_ipv6}" \
  -device "virtio-net-pci,netdev=n0${net_mac:+,mac=${net_mac}}" \
  -device virtio-tablet-pci -device virtio-keyboard-pci \
  "${rkfb_args[@]-}" \
  "${audio_args[@]}" \
  "${reboot_args[@]}" "${snapshot_args[@]}" -D "$state/qemu.log" "${qemu_debug_args[@]}"
