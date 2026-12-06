#!/usr/bin/env bash
set -euo pipefail

# Android 11 only.  This deliberately never touches the Android 9 instance.
# It is a reversible scheduler guard for the Houdini renderer while the
# gfxstream VK->CPU->GL readback path is being optimized.
ADB_TARGET="${REKINDLE_ADB_TARGET:-127.0.0.1:15555}"
GAME_PKG="${REKINDLE_GAME_PACKAGE:-com.netease.dhxy.qihoo}"
INTERVAL="${REKINDLE_MONITOR_INTERVAL:-5}"
OUT="${REKINDLE_MONITOR_LOG:-$PWD/images/android11/state/render-monitor.jsonl}"
mkdir -p "$(dirname "$OUT")"

adb_cmd() { adb -s "$ADB_TARGET" "$@" 2>/dev/null; }
json_escape() { python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().rstrip()))'; }

while :; do
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  state="$(adb_cmd get-state || true)"
  pid="$(adb_cmd shell pidof "$GAME_PKG" | tr -d '\r' | awk '{print $1}' || true)"
  if [[ "$state" == "device" && -n "$pid" ]]; then
    # Toybox top is stable across the API30 image; identify only the three
    # same-name render workers (Thread-20/21 varies by game session) that are
    # actually burning a core.
    hot="$(adb_cmd shell "top -H -b -n 1 -p $pid" | awk '$1 ~ /^[0-9]+$/ && ($12 == "Thread-20" || $12 == "Thread-21") && $9+0 >= 70 {printf "%s ",$1}' | tr -d '\r' || true)"
    if [[ -n "$hot" ]]; then
      # NI -4 is needlessly aggressive for this busy readback path.  +4 is
      # reversible (the game can recreate threads; the next sample reapplies).
      adb_cmd shell "renice -n 4 -p $hot" >/dev/null || true
    fi
    cpu="$(adb_cmd shell dumpsys cpuinfo | awk -v p="$pid" '$2 ~ "^"p"/" {print $1; exit}' | tr -d '\r' || true)"
    anr="$(adb_cmd shell dumpsys activity processes | rg -ci 'not responding|ANR' || true)"
    printf '{"ts":"%s","adb":"device","pid":%s,"hot":"%s","cpu":"%s","anr":%s}\n' \
      "$now" "$pid" "${hot% }" "$cpu" "$anr" >> "$OUT"
  else
    printf '{"ts":"%s","adb":%s,"pid":null}\n' "$now" "$(printf '%s' "$state" | json_escape)" >> "$OUT"
  fi
  sleep "$INTERVAL"
done
