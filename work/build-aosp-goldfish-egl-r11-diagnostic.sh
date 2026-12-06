#!/bin/zsh
set -euo pipefail

# Reproducible compile probe for the Android 11 goldfish guest EGL diagnostic.
# This intentionally produces relocatable objects only; it never modifies a
# guest image or the formal Android 11 instance.

repo="${REKINDLE_REPO:-/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo}"
tree="${AOSP_GOLDFISH_EGL_TREE:-/private/tmp/aosp-goldfish-opengl-android11-1795871727}"
native="${AOSP_NATIVE_HEADERS:-/private/tmp/r11-hwc-import-diag-build/repro/src/frameworks-native}"
core="${AOSP_SYSTEM_CORE_HEADERS:-/private/tmp/r11-hwc-import-diag-build/repro/src/system-core}"
platform="${AOSP_PLATFORM_HEADERS:-/private/tmp/aosp-native-headers-r11}"
android_headers="${AOSP_ANDROID_HEADERS:-/private/tmp/r11-native-clean-src-20261128/third_party/android/include}"
libcxx="${R11_PLATFORM_LIBCXX:-/Users/huluobo/Library/Android/sdk/ndk/26.3.11579264/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/include/c++/v1}"
libcxx_abi_override="${R11_LIBCPP_ABI_OVERRIDE:-/private/tmp/r11-libcxx-abi-override-20261130}"
ndk="${ANDROID_NDK_ROOT:-/Users/huluobo/Library/Android/sdk/ndk/26.3.11579264}"
platform_sdk_version="${R11_PLATFORM_SDK_VERSION:-30}"
out="${R11_GUEST_EGL_OBJECTS:-/private/tmp/r11-guest-egl-objects-20261128}"
guest_libs="${R11_GUEST_EGL_LINK_LIBS:-}"
exports_map="${R11_GUEST_EGL_EXPORTS_MAP:-$repo/work/r11-guest-egl-exports.map}"
glclientstate_compat="${R11_GUEST_EGL_GLCLIENTSTATE_COMPAT:-1}"
clang="$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang++"
sysroot="$ndk/toolchains/llvm/prebuilt/darwin-x86_64/sysroot"

[[ -x "$clang" ]]
[[ -f "$exports_map" ]] || { print -u2 "missing guest EGL export map: $exports_map"; exit 2; }
for required in "$native/libs/ui/include" "$core/liblog/include" "$platform/system/window.h" "$libcxx"; do
  [[ -e "$required" ]] || { print -u2 "missing guest EGL input: $required"; exit 2; }
done
mkdir -p "$out"

common=(
  -std=gnu++14 -DANDROID -DPLATFORM_SDK_VERSION="$platform_sdk_version" -DWITH_GLES2
  # The formal Android 11 guest libc++.so exports the platform __1 ABI. The
  # standalone NDK defaults to __ndk1; force the platform ABI for guest links.
  -nostdinc++
  -I"$libcxx_abi_override"
  -isystem "$libcxx"
  -isystem "$sysroot/usr/include/c++/v1"
  -DEGL_EGLEXT_PROTOTYPES -DGL_GLEXT_PROTOTYPES
  -DREKINDLE_R11_GUEST_EGL_TIMING
  -DREKINDLE_R11_GUEST_EGL_ACCEPT_SWAP_BEHAVIOR
  -I"$core/liblog/include" -I"$core/libutils/include"
  -I"$core/libcutils/include" -I/private/tmp/r11-mesa-sysroot/include
  -I"$platform"
  # Keep NDK's API-level header ahead of the extracted compatibility headers;
  # the latter's api-level.h advertises 10000 and incorrectly enables API-30
  # libc++ paths when targeting the Android 11 (API 29) guest.
  -idirafter "$android_headers"
  -I"$native/libs/ui/include" -I"$native/libs/nativebase/include"
  -I"$tree/fuchsia/include" -I"$tree/system/OpenglSystemCommon/bionic-include"
  -I"$tree/system/OpenglSystemCommon" -I"$tree/bionic/libc/private"
  -I"$tree/bionic/libc/platform" -I"$tree/system/vulkan_enc"
  -I"$tree/android-emu" -I"$tree/shared/gralloc_cb/include"
  -I"$tree/shared/GoldfishAddressSpace/include"
  -I"$tree/system/renderControl_enc" -I"$tree/system/GLESv2_enc"
  -I"$tree/system/GLESv1_enc" -I"$tree/shared/OpenglCodecCommon"
  -I"$tree/shared/qemupipe/include-types" -I"$tree/shared/qemupipe/include"
  -I"$tree/host/include/libOpenglRender" -I"$tree/system/include"
  -I"$tree/external/qemu/android/android-emugl/guest"
  -include "$platform/system/window.h"
  -include "$native/libs/ui/include/ui/PixelFormat.h"
  -include unistd.h -include sys/ioctl.h
)

if [[ "${R11_GUEST_EGL_VULKAN:-1}" == 1 ]]; then
  common+=( -DGOLDFISH_VULKAN )
fi

for spec in \
  "x86_64-linux-android${platform_sdk_version}|egl-x86_64-linux-android${platform_sdk_version}.o" \
  "i686-linux-android${platform_sdk_version}|egl-i686-linux-android${platform_sdk_version}.o"; do
  triple="${spec%%|*}"
  obj="${spec#*|}"
  "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
    "${common[@]}" "$tree/system/egl/egl.cpp" -o "$out/$obj"
  arch="${triple%%-*}"
  "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
    "${common[@]}" "$tree/system/egl/eglDisplay.cpp" -o "$out/eglDisplay-$arch.o"
  "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
    "${common[@]}" "$tree/system/egl/ClientAPIExts.cpp" -o "$out/ClientAPIExts-$arch.o"
  compat_args=()
  compat_objects=()
  if [[ "$glclientstate_compat" == 1 ]]; then
    "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
      "${common[@]}" "$repo/work/r11-guest-glclientstate-compat.cpp" \
      -o "$out/GLClientStateCompat-$arch.o"
    compat_objects=("$out/GLClientStateCompat-$arch.o")
  fi
  pipe_args=(
    -nostdinc++
    -I"$libcxx_abi_override"
    -isystem "$libcxx"
    -isystem "$sysroot/usr/include/c++/v1"
    -I"$tree/shared/qemupipe/include"
    -I"$tree/shared/qemupipe/include-types"
    -I"$core/liblog/include"
    -I"$core/libutils/include"
    -I"$core/libcutils/include"
    -I/private/tmp/r11-mesa-sysroot/include
  )
  "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
    "${pipe_args[@]}" "$tree/shared/qemupipe/qemu_pipe_guest.cpp" \
    -o "$out/qemu_pipe_guest-$arch.o"
  "$clang" --target="$triple" --sysroot="$sysroot" -fPIC -c \
    "${pipe_args[@]}" "$tree/shared/qemupipe/qemu_pipe_common.cpp" \
    -o "$out/qemu_pipe_common-$arch.o"
  if [[ -n "$guest_libs" && -d "$guest_libs/$([[ "$arch" == x86_64 ]] && echo 64 || echo 32)" ]]; then
    libdir="$guest_libs/$([[ "$arch" == x86_64 ]] && echo 64 || echo 32)"
    "$clang" --target="$triple" --sysroot="$sysroot" -shared \
      -Wl,--allow-shlib-undefined -Wl,--no-as-needed \
      -Wl,-soname,libEGL_emulation.so -L"$libdir" \
      -Wl,--version-script="$exports_map" \
      -o "$out/libEGL_emulation-$arch.so" \
      "$out/$obj" "$out/eglDisplay-$arch.o" "$out/ClientAPIExts-$arch.o" \
      "${compat_objects[@]}" \
      "$out/qemu_pipe_guest-$arch.o" "$out/qemu_pipe_common-$arch.o" \
      -Wl,-l:libOpenglSystemCommon.so -Wl,-l:libvulkan_enc.so \
      -Wl,-l:libandroidemu.so -Wl,-l:libsync.so -Wl,-l:libnativewindow.so \
      -Wl,-l:lib_renderControl_enc.so -Wl,-l:libGLESv2_enc.so \
      -Wl,-l:libGLESv1_enc.so -Wl,-l:libOpenglCodecCommon.so \
      -Wl,-l:libcutils.so -Wl,-l:libutils.so -Wl,-l:liblog.so -Wl,-l:libdrm.so
  fi
done

file "$out"/*.o
