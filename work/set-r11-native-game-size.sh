#!/bin/sh
# Match the Android 11 logical display to the scanout before launching the game.
set -eu
if [ "$#" -ne 1 ] || [ -z "$1" ]; then
    echo "Usage: $0 ANDROID_11_ADB_SERIAL" >&2
    exit 2
fi
adb -s "$1" shell -T sh <<'ANDROID'
set -eu
if [ "$(getprop ro.build.version.sdk)" != 30 ] ||
   [ "$(getprop ro.hardware)" != rekindle ] ||
   [ "$(getprop sys.boot_completed)" != 1 ]; then
    echo "Expected a booted Rekindle Android 11 guest" >&2
    exit 1
fi
size=$(wm size)
physical=$(printf '%s\n' "$size" | sed -n 's/^Physical size: \([0-9][0-9]*x[0-9][0-9]*\)$/\1/p')
if [ -z "$physical" ]; then
    echo "Could not read physical display size" >&2
    exit 1
fi
if printf '%s\n' "$size" | grep -q '^Override size:'; then
    wm size reset
fi
size=$(wm size)
if [ "$size" != "Physical size: $physical" ]; then
    echo "Could not verify native display geometry" >&2
    exit 1
fi
printf '%s\n' "$size"
ANDROID
