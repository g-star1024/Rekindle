#!/bin/zsh
# Validate an isolated Android 11 gfxstream runtime directory before QEMU use.
# This is read-only: it never changes the formal Android 11 or Android 9 files.
set -euo pipefail

libdir="${1:?usage: $0 <gfx-lib-directory>}"
backend="$libdir/libgfxstream_backend.dylib"
[[ -f "$backend" ]] || { print -u2 "missing $backend"; exit 2; }
for dep in libGLESv2.dylib libEGL.dylib librutabaga_gfx_ffi.dylib; do
  [[ -f "$libdir/$dep" ]] || { print -u2 "missing $libdir/$dep"; exit 3; }
done

exports="$(nm -gU "$backend")"
[[ "$exports" == *"_stream_renderer_flush"* ]] || {
  print -u2 "backend ABI missing stream_renderer_flush"; exit 4;
}

native=0
for sym in _r11_gfxstream_resource_get_metal_texture _r11_gfxstream_last_presented_resource \
           _r11_gfxstream_last_ready_resource; do
  if [[ "$exports" == *"$sym"* ]]; then native=$((native + 1)); fi
done

print "backend=$(shasum -a 256 "$backend" | awk '{print $1}')"
print "gles=$(shasum -a 256 "$libdir/libGLESv2.dylib" | awk '{print $1}')"
print "egl=$(shasum -a 256 "$libdir/libEGL.dylib" | awk '{print $1}')"
print "native_exports=$native/3"
if (( native == 0 )); then
  print "mode=formal-readback-only"
elif (( native == 3 )); then
  print "mode=native-scanout-capable"
else
  print -u2 "partial native export set; reject candidate"; exit 5
fi
