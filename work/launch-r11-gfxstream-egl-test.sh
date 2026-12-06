#!/bin/zsh
set -euo pipefail

root='/Users/huluobo/Library/Application Support/Rekindle-Android11-Test'
# Every graphics candidate must run with its own state and ADB endpoint.  The
# production-like SwiftShader instance is intentionally the default; callers
# opt in to an isolated runtime by supplying both variables below.
trial="${R11_TRIAL:-/tmp/r11gles-only-grRU1d}"
adb_port="${R11_ADB_PORT:-15557}"
vulkan_icd="${R11_VK_ICD_FILENAMES:-$root/tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json}"
vendor_image="${R11_VENDOR_IMAGE:-$trial/overlays/vendor.qcow2}"
vendor_format="${R11_VENDOR_FORMAT:-qcow2}"
system_image="${R11_SYSTEM_IMAGE:-$trial/overlays/system.qcow2}"
system_format="${R11_SYSTEM_FORMAT:-qcow2}"
product_image="${R11_PRODUCT_IMAGE:-$trial/overlays/product.qcow2}"
product_format="${R11_PRODUCT_FORMAT:-qcow2}"
system_ext_image="${R11_SYSTEM_EXT_IMAGE:-$trial/overlays/system_ext.qcow2}"
system_ext_format="${R11_SYSTEM_EXT_FORMAT:-qcow2}"
userdata_image="${R11_USERDATA_IMAGE:-$trial/overlays/userdata.qcow2}"
userdata_format="${R11_USERDATA_FORMAT:-qcow2}"
qemu="${R11_QEMU_BIN:-$root/tools/qemu-gfxstream/bin/qemu-system-x86_64}"
memory_mib="${R11_MEMORY_MIB:-8192}"
smp="${R11_SMP:-4}"
hostmem="${R11_HOSTMEM:-4G}"
accel="${R11_ACCEL:-hvf}"
cpu="${R11_CPU:-host,pmu=off}"
gfxstream_features="${R11_GFXSTREAM_FEATURES:-}"
gfxstream_vulkan="${R11_GFXSTREAM_VULKAN:-on}"
gfxstream_gles="${R11_GFXSTREAM_GLES:-on}"
gfxstream_composer="${R11_GFXSTREAM_COMPOSER:-on}"
gpu_ioeventfd=""
rkfb_args=()
if [[ "${R11_RKFB:-off}" == on ]]; then
  # Candidate-only virtio-gpu/KMS frame-source path. The Android 11 guest
  # agent maps the active DRM framebuffer and sends RKFB tiles over this
  # virtio-serial port; the retained runtime remains HMP-only.
  rkfb_args=(-device virtio-serial-pci
             -chardev "socket,id=rkfb0,host=127.0.0.1,port=18999,server=off,reconnect-ms=1000,nodelay=on"
             -device virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb)
fi
# Keep the conservative virtio notification path as the default.  The
# ioeventfd path is a separate, isolated performance experiment: it bypasses
# an MMIO-exit for guest queue kicks, but is never enabled for a retained VM
# without a cold-boot and rendering regression.
if [[ "${R11_GPU_IOEVENTFD:-off}" == on ]]; then
  gpu_ioeventfd=",ioeventfd=on"
fi
if [[ -n "$gfxstream_features" ]]; then
  # QEMU uses comma as its device-property separator; double embedded commas
  # so gfxstream receives a single comma-delimited feature list.
  gfxstream_features="${gfxstream_features//,/,,}"
  gfxstream_features=",gfxstream-features=$gfxstream_features"
fi
fixed_res=",fixed-res=on"
if [[ "${R11_FIXED_RES:-on}" != on ]]; then
  fixed_res=""
fi
# The production Android 11 launch path permits an in-guest reboot during
# first-stage initialization.  Keep QEMU's old diagnostic no-reboot behavior
# available, but do not force it for cold-boot compatibility experiments.
reboot_args=(-no-reboot)
if [[ "${R11_NO_REBOOT:-on}" != on ]]; then
  reboot_args=()
fi
display_width="${R11_DISPLAY_WIDTH:-1920}"
display_height="${R11_DISPLAY_HEIGHT:-1080}"
# High-volume kernel/audit output can itself dominate the HVF vCPU when the
# serial stream is persisted on every write.  Keep the evidence log by
# default, but allow an isolated performance run to discard serial bytes.
serial_path="${R11_SERIAL_PATH:-$trial/state/serial.log}"
overcommit_args=()
# HVF can otherwise busy-poll guest vCPUs while Android reports them idle.
# Keep this opt-in until a cold-boot and game-scene regression proves it does
# not change timing, graphics, or network behavior.
if [[ "${R11_CPU_PM:-off}" == on ]]; then
  overcommit_args=(-overcommit cpu-pm=on)
fi
net_restrict=""
if [[ "${R11_NET_RESTRICT:-off}" == on ]]; then
  # Candidate-only diagnostic: keep ADB host forwarding available while
  # suppressing guest user-mode DNS/network traffic. This isolates graphics
  # timing from a runaway DNS/event-loop workload and is never enabled for
  # the retained Android 11 or Android 9 instances.
  net_restrict=",restrict=on"
fi
# A/B evidence (2026-12-01): disabling virtio-net TSO/GSO/CSUM makes the
# guest's 5555 protocol response timing unstable, but is not by itself the
# complete RenderChannel/TransferFromHost root cause. Preserve the previously
# retained candidate default; callers can set R11_NET_NOOFFLOAD=0 for an
# explicit offload control run.
net_offload=""
if [[ "${R11_NET_NOOFFLOAD:-1}" == "1" ]]; then
  net_offload=",mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off,csum=off"
fi
machine_extra=()
if [[ -n "${R11_PCI_HOLE64_SIZE:-}" ]]; then
  machine_extra=(-global "q35-pcihost.pci-hole64-size=${R11_PCI_HOLE64_SIZE}")
fi
runtime="$root/images/runtime/api30"
initrd_image="${R11_INITRD:-$runtime/ramdisk-rekindle.img}"
label="${R11_LAUNCH_LABEL:-cc.rekindle.android11test.gfxstreamegl}"
# `noapic` is part of the verified HVF Android 11 baseline: without it, the
# otherwise identical isolated graphics candidates can hang in early init
# while linkerconfig is running.  It remains overridable for a targeted
# kernel/interrupt experiment, but must be present in normal cold-boot and
# graphics-validation runs.
kernel_append="${R11_KERNEL_APPEND:-qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0 noapic}"

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
launchctl setenv DYLD_FALLBACK_LIBRARY_PATH "$root/tools/qemu-gfxstream/lib"
export DYLD_FALLBACK_LIBRARY_PATH="$root/tools/qemu-gfxstream/lib"
if [[ -n "${R11_EXTRA_LIB_PATH:-}" ]]; then
  launchctl setenv DYLD_LIBRARY_PATH "$R11_EXTRA_LIB_PATH"
  export DYLD_LIBRARY_PATH="$R11_EXTRA_LIB_PATH"
else
  launchctl unsetenv DYLD_LIBRARY_PATH
  unset DYLD_LIBRARY_PATH
fi
if [[ -n "${R11_DYLD_INSERT_LIBRARIES:-}" ]]; then
  launchctl setenv DYLD_INSERT_LIBRARIES "$R11_DYLD_INSERT_LIBRARIES"
  export DYLD_INSERT_LIBRARIES="$R11_DYLD_INSERT_LIBRARIES"
else
  launchctl unsetenv DYLD_INSERT_LIBRARIES
  unset DYLD_INSERT_LIBRARIES
fi
launchctl setenv MVK_CONFIG_USE_MTLHEAP 2
export MVK_CONFIG_USE_MTLHEAP=2
launchctl setenv VK_ICD_FILENAMES "$vulkan_icd"
export VK_ICD_FILENAMES="$vulkan_icd"
if [[ -n "${R11_RENDERER:-}" ]]; then
  launchctl setenv ANDROID_EMU_RENDERER "$R11_RENDERER"
  export ANDROID_EMU_RENDERER="$R11_RENDERER"
else
  launchctl unsetenv ANDROID_EMU_RENDERER
  unset ANDROID_EMU_RENDERER
fi
if [[ "${R11_GFXSTREAM_EGL:-off}" == on ]]; then
  launchctl setenv ANDROID_GFXSTREAM_EGL 1
  export ANDROID_GFXSTREAM_EGL=1
else
  launchctl unsetenv ANDROID_GFXSTREAM_EGL
  unset ANDROID_GFXSTREAM_EGL
fi
if [[ "${R11_INTERNAL_EGL:-off}" == on ]]; then
  # Candidate-only: ignore the QEMU USE_EGL_BIT and use gfxstream's internal
  # Metal-aware glestranslator display. Never enable this for retained baselines.
  launchctl setenv GFXSTREAM_R11_INTERNAL_EGL 1
  export GFXSTREAM_R11_INTERNAL_EGL=1
else
  launchctl unsetenv GFXSTREAM_R11_INTERNAL_EGL
  unset GFXSTREAM_R11_INTERNAL_EGL
fi
if [[ "${R11_LINEAR_TRANSFER_DST:-off}" == on ]]; then
  launchctl setenv GFXSTREAM_R11_LINEAR_TRANSFER_DST 1
  export GFXSTREAM_R11_LINEAR_TRANSFER_DST=1
else
  launchctl unsetenv GFXSTREAM_R11_LINEAR_TRANSFER_DST
  unset GFXSTREAM_R11_LINEAR_TRANSFER_DST
fi
if [[ "${R11_VK_DISABLE_DEFERRED_COMMANDS:-off}" == on ]]; then
  # Isolated Vulkan queue-latency experiment.  gfxstream normally defers host
  # Vulkan commands; disable that batching only in a candidate after proving
  # cold boot, rendering and game stability independently.
  launchctl setenv ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS 1
  export ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS=1
else
  launchctl unsetenv ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS
  unset ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS
fi
if [[ -n "${R11_ACQUIRE_TIMEOUT_NS:-}" ]]; then
  # Candidate-only bounded swapchain acquire. Keep unset for the original
  # UINT64_MAX behavior used by the retained Android 11 baseline.
  launchctl setenv GFXSTREAM_R11_ACQUIRE_TIMEOUT_NS "$R11_ACQUIRE_TIMEOUT_NS"
  export GFXSTREAM_R11_ACQUIRE_TIMEOUT_NS
else
  launchctl unsetenv GFXSTREAM_R11_ACQUIRE_TIMEOUT_NS
  unset GFXSTREAM_R11_ACQUIRE_TIMEOUT_NS
fi
for knob in \
  REKINDLE_R11_QEMU_RETRY_TRANSFER_READ \
  REKINDLE_R11_QEMU_RETRY_COLORBUFFER \
  REKINDLE_R11_QEMU_RETRY_DELAY_MS \
  REKINDLE_R11_QEMU_RETRY_MAX \
  REKINDLE_R11_QEMU_RETRY_CONTINUE \
  REKINDLE_R11_QEMU_ASYNC_TRANSFER_READ \
  REKINDLE_R11_QEMU_ASYNC_PIPE_READ \
  REKINDLE_R11_QEMU_ASYNC_ROTATE \
  REKINDLE_R11_QEMU_ASYNC_WORKERS \
  REKINDLE_R11_QEMU_ASYNC_QUEUE_MAX \
  REKINDLE_R11_QEMU_DEFER_PIPE_READ \
  REKINDLE_R11_QEMU_CMDQ_BUDGET \
  REKINDLE_R11_QEMU_ASYNC_RESOURCE_FLUSH; do
  eval "value=\${${knob}:-}"
  if [[ -n "$value" ]]; then
    launchctl setenv "$knob" "$value"
    export "$knob=$value"
  else
    launchctl unsetenv "$knob"
    unset "$knob"
  fi
done
for knob in REKINDLE_R11_QEMU_BQL_READ_RELEASE REKINDLE_R11_QEMU_BQL_READ_RELEASE_MIN_BYTES; do
  eval "value=\${${knob}:-}"
  if [[ -n "$value" ]]; then
    launchctl setenv "$knob" "$value"
    export "$knob=$value"
  else
    launchctl unsetenv "$knob"
    unset "$knob"
  fi
done
for knob in GFXSTREAM_R11_NATIVE_COMPOSITION GFXSTREAM_R11_COMPOSITION_ONLY \
  GFXSTREAM_R11_PRESENT_MODE GFXSTREAM_R11_METAL_TEXTURE_PROBE GFXSTREAM_R11_METAL_TEXTURE_BRIDGE GFXSTREAM_R11_METAL_EXPORT_DIAG GFXSTREAM_R11_FORCE_VSYNC GFXSTREAM_R11_PIPE_NONBLOCK GFXSTREAM_R11_PIPE_POLL \
  GFXSTREAM_R11_PIPE_POLL_SLEEP_US \
  GFXSTREAM_R11_PIPE_READ_TIMEOUT_US \
  GFXSTREAM_R11_PIPE_READ_YIELD GFXSTREAM_R11_PIPE_READ_YIELD_POLLS \
  GFXSTREAM_R11_PIPE_READ_YIELD_MIN_BYTES; do
  eval "value=\${${knob}:-}"
  if [[ -n "$value" ]]; then
    launchctl setenv "$knob" "$value"
    export "$knob=$value"
  else
    launchctl unsetenv "$knob"
    unset "$knob"
  fi
done
for knob in GFXSTREAM_R11_UNLOCK_READBACK GFXSTREAM_R11_DEDICATED_READBACK GFXSTREAM_R11_READBACK_TRYLOCK GFXSTREAM_R11_RESOURCE_TRYLOCK GFXSTREAM_R11_CLOSE_TRYLOCK GFXSTREAM_R11_DEFER_RESOURCE_DESTROY GFXSTREAM_R11_DEDUP_EGL_FENCE_WAIT GFXSTREAM_R11_PACK_READBACK_NATIVE GFXSTREAM_R11_PREFER_VK_READBACK GFXSTREAM_R11_READBACK_GENERATION_CACHE GFXSTREAM_R11_READBACK_PREFETCH GFXSTREAM_R11_COLORBUFFER_CREATE_TIMING GFXSTREAM_R11_PARTIAL_READBACK GFXSTREAM_R11_FAST_READBACK_TYPE; do
  eval "value=\${${knob}:-}"
  if [[ -n "$value" ]]; then
    launchctl setenv "$knob" "$value"
    export "$knob=$value"
  else
    launchctl unsetenv "$knob"
    unset "$knob"
  fi
done
if [[ "${R11_MVK_ARGUMENT_BUFFERS:-off}" == on ]]; then
  # Isolated native-compositor probe. This changes only MoltenVK descriptor
  # binding mode and is kept off until boot, rendering, and stability pass.
  launchctl setenv GFXSTREAM_R11_MVK_ARGUMENT_BUFFERS 1
  export GFXSTREAM_R11_MVK_ARGUMENT_BUFFERS=1
else
  launchctl unsetenv GFXSTREAM_R11_MVK_ARGUMENT_BUFFERS
  unset GFXSTREAM_R11_MVK_ARGUMENT_BUFFERS
fi
if [[ "${R11_DISABLE_DYNAMIC_RENDERING:-off}" == on ]]; then
  # Isolated MoltenVK compatibility diagnostic.  This is intentionally opt-in:
  # it hides the extension only when the paired trial also caps guest Vulkan
  # below 1.3, leaving every normal Android runtime unaffected.
  launchctl setenv GFXSTREAM_R11_DISABLE_DYNAMIC_RENDERING 1
  export GFXSTREAM_R11_DISABLE_DYNAMIC_RENDERING=1
else
  launchctl unsetenv GFXSTREAM_R11_DISABLE_DYNAMIC_RENDERING
  unset GFXSTREAM_R11_DISABLE_DYNAMIC_RENDERING
fi
if [[ "${R11_RENAME_SAMPLER:-off}" == on ]]; then
  # Work around the verified MoltenVK MSL identifier collision in the isolated
  # native ES3 trial only. It rewrites only a debug-name string in SPIR-V.
  launchctl setenv GFXSTREAM_R11_RENAME_SAMPLER 1
  export GFXSTREAM_R11_RENAME_SAMPLER=1
else
  launchctl unsetenv GFXSTREAM_R11_RENAME_SAMPLER
  unset GFXSTREAM_R11_RENAME_SAMPLER
fi
if [[ "${R11_ES3_TF_CAP:-off}" == on ]]; then
  # Scoped Chromium/WebView compatibility experiment: only the host GLES
  # translator's ES3 transform-feedback capability query is adjusted.
  launchctl setenv GFXSTREAM_R11_ES3_TF_CAP 1
  export GFXSTREAM_R11_ES3_TF_CAP=1
else
  launchctl unsetenv GFXSTREAM_R11_ES3_TF_CAP
  unset GFXSTREAM_R11_ES3_TF_CAP
fi
if [[ "${R11_READBACK_DIAG:-off}" == on ]]; then
  # Bounded host-side trace of color-buffer readbacks. It is diagnostic only
  # and does not alter display, transfer, or synchronization behavior.
  launchctl setenv GFXSTREAM_R11_READBACK_DIAG 1
  export GFXSTREAM_R11_READBACK_DIAG=1
else
  launchctl unsetenv GFXSTREAM_R11_READBACK_DIAG
  unset GFXSTREAM_R11_READBACK_DIAG
fi
if [[ "${R11_VK_GL_FLUSH_DIAG:-off}" == on ]]; then
  # Bounded trace of the fallback Vulkan-to-GL color-buffer synchronization.
  # Diagnostic only: it never changes release, copy, or presentation behavior.
  launchctl setenv GFXSTREAM_R11_VK_GL_FLUSH_DIAG 1
  export GFXSTREAM_R11_VK_GL_FLUSH_DIAG=1
else
  launchctl unsetenv GFXSTREAM_R11_VK_GL_FLUSH_DIAG
  unset GFXSTREAM_R11_VK_GL_FLUSH_DIAG
fi
if [[ "${R11_SHADOW_SCANOUT_STRIDE:-off}" == on ]]; then
  # Isolated virtual-linear scanout experiment. It aligns the private shadow
  # image row pitch with minigbm's guest allocation; it is not enabled for
  # stable baselines until screenshot and soak validation pass.
  launchctl setenv GFXSTREAM_R11_SHADOW_SCANOUT_STRIDE 1
  export GFXSTREAM_R11_SHADOW_SCANOUT_STRIDE=1
else
  launchctl unsetenv GFXSTREAM_R11_SHADOW_SCANOUT_STRIDE
  unset GFXSTREAM_R11_SHADOW_SCANOUT_STRIDE
fi
if [[ "${R11_SHADOW_UPLOAD_OWNS:-off}" == on ]]; then
  # Isolated ownership experiment: direct guest buffer-to-image uploads make
  # the optimal side newer than the shared linear shadow, so avoid a stale
  # synthetic acquire overwriting it.
  launchctl setenv GFXSTREAM_R11_SHADOW_UPLOAD_OWNS 1
  export GFXSTREAM_R11_SHADOW_UPLOAD_OWNS=1
else
  launchctl unsetenv GFXSTREAM_R11_SHADOW_UPLOAD_OWNS
  unset GFXSTREAM_R11_SHADOW_UPLOAD_OWNS
fi
if [[ "${R11_SHADOW_BUFFER_COPY:-off}" == on ]]; then
  # Isolated scanout experiment: use stride-explicit buffer/image transfers
  # instead of relying on MoltenVK LINEAR image copy layout semantics.
  launchctl setenv GFXSTREAM_R11_SHADOW_BUFFER_COPY 1
  export GFXSTREAM_R11_SHADOW_BUFFER_COPY=1
else
  launchctl unsetenv GFXSTREAM_R11_SHADOW_BUFFER_COPY
  unset GFXSTREAM_R11_SHADOW_BUFFER_COPY
fi
if [[ "${R11_SHADOW_FORCE_SYNC:-off}" == on ]]; then
  # Correctness diagnostic for the guest-visible shadow release: wait for the
  # host GPU write and invalidate the CPU mapping before the guest compositor
  # can consume it.  Never enable this in a performance baseline.
  launchctl setenv GFXSTREAM_R11_SHADOW_FORCE_SYNC 1
  export GFXSTREAM_R11_SHADOW_FORCE_SYNC=1
else
  launchctl unsetenv GFXSTREAM_R11_SHADOW_FORCE_SYNC
  unset GFXSTREAM_R11_SHADOW_FORCE_SYNC
fi
if [[ "${R11_SHADOW_COLORBUFFER_IMAGE:-off}" == on ]]; then
  # Experimental correctness path: copy a retryC shadow directly into the
  # existing ColorBuffer scanout image instead of creating an incompatible
  # second image alias for the same imported allocation.
  launchctl setenv GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE 1
  export GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE=1
else
  launchctl unsetenv GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE
  unset GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE
fi

if [[ "${R11_COMPOSITOR_DIAG:-off}" == on ]]; then
  # Bounded, metadata-only native-compositor trace for isolated WebView surface
  # diagnosis. It never changes image ownership, fences, or draw submission.
  launchctl setenv GFXSTREAM_R11_COMPOSITOR_DIAG 1
  export GFXSTREAM_R11_COMPOSITOR_DIAG=1
else
  launchctl unsetenv GFXSTREAM_R11_COMPOSITOR_DIAG
  unset GFXSTREAM_R11_COMPOSITOR_DIAG
fi

if [[ "${R11_DIRECT:-0}" == 1 ]]; then
  launcher=("$qemu")
elif [[ -n "${R11_STDERR_FILE:-}" ]]; then
  # launchctl normally discards the host backend's stderr, which hides the
  # exact Vulkan/MoltenVK failure returned to gfxstream.  Keep this strictly
  # opt-in and scoped to an isolated trial so diagnostics never alter the
  # normal Android 11 or Android 9 launch behavior.
  launchctl setenv R11_STDERR_FILE "$R11_STDERR_FILE"
  export R11_STDERR_FILE
  launcher=(launchctl submit -l "$label" -- /bin/zsh -c 'exec "$@" >> "$R11_STDERR_FILE" 2>&1' r11-stderr "$qemu")
else
  launcher=(launchctl submit -l "$label" -- "$qemu")
fi
"${launcher[@]}" \
  -name rekindle-android11-gfxstream-egl \
  -L "$root/tools/qemu-gfxstream/share/qemu" \
  -machine q35 "${machine_extra[@]}" -accel "$accel" -cpu "$cpu" -smp "$smp" -m "$memory_mib" "${overcommit_args[@]}" \
  -kernel "$runtime/bzImage-6.1.190-rekindle" \
  -initrd "$initrd_image" \
  -append "$kernel_append" \
  -device "virtio-vga-rutabaga,romfile=,hostmem=$hostmem,gfxstream-vulkan=$gfxstream_vulkan,x-gfxstream-gles=$gfxstream_gles,x-gfxstream-composer=$gfxstream_composer${gfxstream_features},wsi=surfaceless,xres=$display_width,yres=$display_height${fixed_res}${gpu_ioeventfd}" \
  -display none \
  -chardev "file,id=ser0,path=$serial_path" -serial chardev:ser0 \
  -chardev "socket,id=ser1,path=$trial/state/serial.sock,server=on,wait=off" -serial chardev:ser1 \
  -monitor "unix:$trial/state/monitor.sock,server=on,wait=off" \
  -qmp "unix:$trial/state/qmp.sock,server=on,wait=off" \
  -drive "if=none,id=vda,format=$system_format,cache=writeback,file=$system_image" -device virtio-blk-pci,drive=vda,disable-modern=off,disable-legacy=on \
  -drive "if=none,id=vdb,format=$vendor_format,cache=writeback,file=$vendor_image" -device virtio-blk-pci,drive=vdb,disable-modern=off,disable-legacy=on \
  -drive "if=none,id=vdc,format=$product_format,cache=writeback,file=$product_image" -device virtio-blk-pci,drive=vdc,disable-modern=off,disable-legacy=on \
  -drive "if=none,id=vdd,format=$system_ext_format,cache=writeback,file=$system_ext_image" -device virtio-blk-pci,drive=vdd,disable-modern=off,disable-legacy=on \
  -drive "if=none,id=vde,format=$userdata_format,cache=writeback,file=$userdata_image" -device virtio-blk-pci,drive=vde,disable-modern=off,disable-legacy=on \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$adb_port-:5555${net_restrict}" -device "virtio-net-pci,netdev=n0${net_offload}" \
  "${rkfb_args[@]}" \
  -device virtio-tablet-pci -device virtio-keyboard-pci \
  -audiodev coreaudio,id=snd0 -device intel-hda -device hda-output,audiodev=snd0 \
  -device vmgenid,guid=bfd54ee0-e910-4019-bfbf-437b8f312e6c "${reboot_args[@]}" \
  -D "$trial/state/qemu.log"
