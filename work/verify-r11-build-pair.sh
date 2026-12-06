#!/bin/zsh
set -euo pipefail

# Read-only guard for isolated Android 11 experiments.  It intentionally
# does not start QEMU or touch any Android 9 artifacts.
qemu="${R11_QEMU:-/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo/tools/qemu-gfxstream/bin/qemu-system-x86_64}"
gfx_dir="${R11_GFX_LIB:-/Users/huluobo/WorkBuddy/anzhuomoniqi/Rekindle-repo/tools/qemu-gfxstream/lib/r11-patched}"

[[ -x "$qemu" ]] || { print -u2 "R11 pair check: QEMU not executable: $qemu"; exit 2; }
[[ -d "$gfx_dir" ]] || { print -u2 "R11 pair check: gfx dir missing: $gfx_dir"; exit 2; }

print "R11 pair check: qemu=$qemu"
print "R11 pair check: gfx=$gfx_dir"

qemu_libs=$(otool -L "$qemu")
if ! print -r -- "$qemu_libs" | grep -q 'libslirp'; then
  print -u2 "R11 pair check: QEMU has no libslirp dependency"
  exit 3
fi

slirp_path=$(print -r -- "$qemu_libs" | awk '/libslirp/{print $1; exit}')
if [[ "$slirp_path" == "@rpath/libslirp.0.dylib" && ! -f "$gfx_dir/libslirp.0.dylib" ]]; then
  print -u2 "R11 pair check: @rpath libslirp missing beside gfx libraries"
  exit 3
fi
if [[ "$slirp_path" == /* && ! -e "$slirp_path" ]]; then
  print -u2 "R11 pair check: missing slirp dylib: $slirp_path"
  exit 3
fi

rutabaga_path=$(print -r -- "$qemu_libs" | awk '/librutabaga_gfx_ffi/{print $1; exit}')
if [[ "$rutabaga_path" == "@rpath/librutabaga_gfx_ffi.dylib" && ! -f "$gfx_dir/librutabaga_gfx_ffi.dylib" ]]; then
  print -u2 "R11 pair check: @rpath rutabaga dylib missing beside gfx libraries"
  exit 3
fi
if [[ "$rutabaga_path" == /* && ! -e "$rutabaga_path" ]]; then
  print -u2 "R11 pair check: missing rutabaga dylib: $rutabaga_path"
  exit 3
fi

for lib in libgfxstream_backend.dylib libEGL.dylib libGLESv2.dylib librutabaga_gfx_ffi.dylib; do
  [[ -f "$gfx_dir/$lib" ]] || {
    print -u2 "R11 pair check: missing gfx library: $gfx_dir/$lib"
    exit 3
  }
done

print "R11 pair check: required gfx libraries present"
print "R11 pair check: PASS (dependency paths are inspectable; runtime still requires isolated boot test)"
