#!/bin/zsh
# Candidate-only Android 11 diagnostic patch.
# Enlarges libbinder's ProcessState mmap from 1 MiB to 4 MiB in an isolated
# ext4 system raw. Never point this at a formal Android 11 or Android 9 disk.
set -euo pipefail

raw="${1:?usage: $0 <isolated-system.raw> [bytes] }"
size="${2:-0x400000}"
debugfs_bin="${DEBUGFS_BIN:-/usr/local/Cellar/e2fsprogs/1.47.4/sbin/debugfs}"
[[ -f "$raw" && -x "$debugfs_bin" ]] || { print -u2 "missing raw or debugfs"; exit 2; }

# The Android 11 x86_64 libbinder build has the mmap immediate at file offset
# 0x8082e (VA 0x8182e; PT_LOAD file offset is 0x1000). Verify the original
# instruction before changing it so the script cannot silently patch another
# build.
stat="$($debugfs_bin -R 'stat /system/lib64/libbinder.so' "$raw" 2>/dev/null)"
start_block="$(print -r -- "$stat" | sed -nE 's/^\(0-.*\):([0-9]+)-.*$/\1/p' | head -1)"
[[ -n "$start_block" ]] || { print -u2 "libbinder extent not found"; exit 3; }
file_offset=$((start_block * 4096 + 0x8082e))
old="$(dd if="$raw" bs=1 skip="$file_offset" count=5 2>/dev/null | od -An -tx1 | tr -d ' \n')"
[[ "$old" == "be00001000" ]] || { print -u2 "unexpected libbinder immediate: $old"; exit 4; }

value=$((size))
(( value > 0 && value <= 0x10000000 )) || { print -u2 "invalid binder mmap size"; exit 5; }
hex=$(printf '%02x%02x%02x%02x' \
  $((value & 0xff)) $(((value >> 8) & 0xff)) $(((value >> 16) & 0xff)) $(((value >> 24) & 0xff)))
bytes=$(printf '%b' "\\xbe\\x${hex:0:2}\\x${hex:2:2}\\x${hex:4:2}\\x${hex:6:2}")
print -n -- "$bytes" | dd of="$raw" bs=1 seek="$file_offset" conv=notrunc status=none
print "patched libbinder mmap: offset=$file_offset old=$old size=$size"
