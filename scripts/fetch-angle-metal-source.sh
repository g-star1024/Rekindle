#!/bin/zsh
set -euo pipefail

# Fetch only the ANGLE Metal sources used to compare the runtime ANGLE binary.
# This never changes the emulator images or the formal Android 11 backend.
commit="${ANGLE_COMMIT:-a6d84ad204060020c0af8afad358b8f935fb6797}"
out="${ANGLE_SOURCE_OUT:-/private/tmp/angle-metal-${commit:0:12}}"
mkdir -p "$out"
for file in FrameBufferMtl.mm DisplayMtl.mm mtl_utils.mm mtl_resources.mm mtl_command_buffer.mm; do
  curl --fail --location --retry 3 --max-time 120 \
    "https://raw.githubusercontent.com/google/angle/${commit}/src/libANGLE/renderer/metal/${file}" \
    -o "$out/$file"
done
printf 'ANGLE commit %s sources in %s\n' "$commit" "$out"
shasum -a 256 "$out"/*.mm
