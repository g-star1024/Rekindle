#!/bin/zsh
# Read-only Android 11 long-run health monitor. It never restarts the VM or app.
set -euo pipefail

adb_target="${R11_ADB_TARGET:-127.0.0.1:15557}"
game_package="${R11_GAME_PACKAGE:-com.netease.dhxy.qihoo}"
interval_seconds="${R11_MONITOR_INTERVAL_SECONDS:-60}"
sample_limit="${R11_MONITOR_SAMPLES:-0}" # 0 means run until interrupted.
output_dir="${R11_MONITOR_OUTPUT_DIR:-/tmp/r11-game-health-$(date +%Y%m%d-%H%M%S)}"
min_frame_png_bytes="${R11_MIN_FRAME_PNG_BYTES:-20000}"
visual_interval="${R11_VISUAL_SAMPLE_SECONDS:-0}"
[[ "$visual_interval" == <-> ]] || { echo "R11_VISUAL_SAMPLE_SECONDS requires a nonnegative integer" >&2; exit 2; }
next_visual_sample=0

diagnostics="${R11_MONITOR_DIAGNOSTICS:-full}"
case "$diagnostics" in full|metrics) ;; *) echo "R11_MONITOR_DIAGNOSTICS must be full or metrics" >&2; exit 2 ;; esac
umask 077
mkdir -p "$output_dir"
report="$output_dir/health.tsv"
header=$'timestamp\tboot_id\tuptime_seconds\tdisplay_resolution\tboot\tsurfaceflinger\tsystem_server\tgame\tgame_resumed\tvirtio_gpu_control_irq\tframe_png_bytes\tframe_low_entropy\tresumed\tactivity_response\teffective_resolution\tqemu_pid\tqemu_cpu_pct\tqemu_rss_kib\tobserved_anrs_this_boot\tobserved_crashes_this_boot\tobserved_deaths_this_boot'
header+=$'\tpresent_latest_ns\tpresent_count\tpresent_gap_p50_ms\tpresent_gap_p95_ms'
if [[ -s "$report" ]]; then
  IFS= read -r existing_header < "$report" || true
  if [[ "$existing_header" != "$header" ]]; then
    previous_report="$(mktemp "$output_dir/health.previous.XXXXXX")"
    mv "$report" "$previous_report"
  fi
fi
if [[ ! -s "$report" ]]; then printf '%s\n' "$header" > "$report"; fi

# Full-mode diagnostics can be requested when the Android services are wedged.
# Bound the host adb client as well as the guest dumpsys/screencap process.
diagnostic_adb() {
  python3 -c '
import subprocess, sys
try:
    sys.exit(subprocess.run(["adb", *sys.argv[1:]], timeout=12).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
except OSError:
    sys.exit(127)
' -s "$adb_target" "$@"
}

sample=0
previous_activity_response=unknown
previous_incident_key=""
present_cursor=""
present_sample_time=""
ready_cursor=""
ready_sample_time=""
while (( sample_limit == 0 || sample < sample_limit )); do
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  qemu_pid=""
  qemu_cpu=""
  qemu_rss=""
  if [[ "$adb_target" == 127.0.0.1:<-> ]] && command -v lsof >/dev/null; then
    # Match the QEMU listening on this instance's forwarded ADB port on every
    # sample so a restart or recycled process ID cannot mix host measurements.
    qemu_pid="$(lsof -nP -Fpc -iTCP@"$adb_target" -sTCP:LISTEN 2>/dev/null |
      awk '/^p[0-9]+$/ {pid=substr($0,2)} /^cqemu-system-/ {print pid; exit}' || true)"
    if [[ -n "$qemu_pid" ]]; then
      read -r qemu_cpu qemu_rss <<< "$(LC_ALL=C ps -p "$qemu_pid" -o pcpu=,rss= 2>/dev/null || true)"
    fi
  fi
  typeset -A guest
  guest=()
  qemu_state=unknown
  if [[ -n "${R11_MONITOR_QMP_SOCKET:-}" && -n "$qemu_pid" ]]; then
    qemu_state="$(python3 "${0:A:h}/check-r11-qemu-state.py" "$R11_MONITOR_QMP_SOCKET" "$qemu_pid")"
  fi
  if [[ "$qemu_state" != paused ]]; then
    while IFS=$'\t' read -r key value; do
      [[ -n "$key" ]] && guest[$key]="$value"
    done < <(R11_PREVIOUS_PRESENT="$present_cursor" R11_PREVIOUS_READY="$ready_cursor" python3 "${0:A:h}/read-r11-guest-health.py" "$adb_target" "$game_package" "$output_dir/game-events.sqlite" "$qemu_pid")
    # The machine can pause while an ADB snapshot is in flight.
    if [[ -z "${guest[boot_id]:-}" && "$qemu_state" == running ]]; then
      qemu_state="$(python3 "${0:A:h}/check-r11-qemu-state.py" "$R11_MONITOR_QMP_SOCKET" "$qemu_pid")"
    fi
  fi
  boot_id="${guest[boot_id]:-}"
  uptime_seconds="${guest[uptime_seconds]:-}"
  display_resolution="${guest[display_resolution]:-}"
  effective_resolution="${guest[effective_resolution]:-}"
  boot="${guest[boot]:-}"
  surfaceflinger="${guest[surfaceflinger]:-}"
  system_server="${guest[system_server]:-}"
  game="${guest[game]:-}"
  resumed="${guest[resumed]:-}"
  virtio_gpu_control_irq="${guest[virtio_gpu_control_irq]:-}"
  frame_path="$output_dir/latest-frame.png"
  frame_png_bytes=0
  frame_low_entropy=unknown
  if [[ "$diagnostics" == full && -n "$boot_id" ]] && diagnostic_adb exec-out timeout 8 screencap -p > "$frame_path" 2>/dev/null; then
    frame_png_bytes="$(wc -c < "$frame_path" | tr -d ' ')"
  fi
  # This is deliberately a candidate-specific low-entropy signal, not a
  # generic visual assertion.  Known frozen-near-black frames are 6.7 KiB at
  # 1280x720 and about 14 KiB at 1920x1080, while visible protocol UI frames
  # are hundreds of KiB or larger.
  if (( frame_png_bytes > 0 )); then
    frame_low_entropy=no
    if (( frame_png_bytes < min_frame_png_bytes )); then frame_low_entropy=yes; fi
  fi
  game_resumed=no
  activity_response=not-foreground
  if [[ "$qemu_state" == paused ]]; then
    game_resumed=unknown
    activity_response=vm-paused
  elif [[ -z "$resumed" ]]; then
    game_resumed=unknown
    activity_response=unknown
  elif [[ "$resumed" == *" $game_package/"* ]]; then
    game_resumed=yes
  fi
  if [[ "$game_resumed" == yes ]]; then
    component="$(printf '%s\n' "$resumed" | awk -v prefix="$game_package/" '{for (i=1;i<=NF;i++) if (index($i,prefix)==1) {print $i; exit}}')"
    activity_response="$(python3 "${0:A:h}/probe-r11-activity.py" "$adb_target" "$component" "$game")"
  fi
  row=("$timestamp" "$boot_id" "$uptime_seconds" "$display_resolution" "$boot"
       "$surfaceflinger" "$system_server" "$game" "$game_resumed" "$virtio_gpu_control_irq"
       "$frame_png_bytes" "$frame_low_entropy" "$resumed" "$activity_response" "$effective_resolution"
       "$qemu_pid" "$qemu_cpu" "$qemu_rss" "${guest[am_anr]:-unknown}" "${guest[am_crash]:-unknown}"
       "${guest[am_proc_died]:-unknown}" "${guest[present_latest_ns]:-}" "${guest[present_count]:-}"
       "${guest[present_gap_p50_ms]:-}" "${guest[present_gap_p95_ms]:-}")
  print -r -- "${(pj:\t:)row}" >> "$report"
  if [[ "${R11_MONITOR_PRESENT_PROGRESS:-0}" == 1 ]]; then
    present_report="$output_dir/presentation.tsv"
    if [[ ! -s "$present_report" ]]; then
      printf '%s\n' $'timestamp\tboot_id\tgame_pid\tlayer\tprogress\tprevious_sample\tnew_presents' > "$present_report"
    fi
    progress="${guest[present_progress]:-unavailable}"
    [[ "$qemu_state" != paused ]] || progress=vm-paused
    case "$progress" in baseline|unavailable|vm-paused) present_sample_time="" ;; esac
    present_row=("$timestamp" "$boot_id" "$game" "${guest[present_layer]:-}" "$progress" "$present_sample_time" "${guest[new_presents]:-}")
    print -r -- "${(pj:\t:)present_row}" >> "$present_report"
    present_cursor="${guest[present_cursor]:-}"
    present_sample_time="$timestamp"
    ready_report="$output_dir/buffer-readiness.tsv"
    if [[ ! -s "$ready_report" ]]; then
      printf '%s\n' $'timestamp\tboot_id\tgame_pid\tlayer\tprogress\tprevious_sample\tnew_ready_timestamps' > "$ready_report"
    fi
    ready_progress="${guest[ready_progress]:-unavailable}"
    [[ "$qemu_state" != paused ]] || ready_progress=vm-paused
    case "$ready_progress" in baseline|unavailable|vm-paused) ready_sample_time="" ;; esac
    ready_row=("$timestamp" "$boot_id" "$game" "${guest[present_layer]:-}" "$ready_progress" "$ready_sample_time" "${guest[new_ready_timestamps]:-}")
    print -r -- "${(pj:\t:)ready_row}" >> "$ready_report"
    ready_cursor="${guest[ready_cursor]:-}"
    ready_sample_time="$timestamp"
  fi
  if [[ "${R11_MONITOR_MEMORY:-0}" == 1 ]]; then
    memory_report="$output_dir/memory.tsv"
    if [[ ! -s "$memory_report" ]]; then
      printf '%s\n' $'timestamp\tboot_id\tqemu_pid\tgame_pid\tqemu_resident_kib\tqemu_footprint_kib\tguest_available_kib\tguest_swap_total_kib\tguest_swap_free_kib\tgame_rss_kib\tgame_anon_rss_kib\tgame_swap_kib' > "$memory_report"
    fi
    memory_row=("$timestamp" "$boot_id" "$qemu_pid" "$game" "${guest[qemu_resident_kib]:-}"
                "${guest[qemu_footprint_kib]:-}" "${guest[guest_available_kib]:-}" "${guest[guest_swap_total_kib]:-}"
                "${guest[guest_swap_free_kib]:-}" "${guest[game_rss_kib]:-}" "${guest[game_anon_rss_kib]:-}" "${guest[game_swap_kib]:-}")
    print -r -- "${(pj:\t:)memory_row}" >> "$memory_report"
  fi
  if [[ "${R11_MONITOR_SHADER_EVENTS:-0}" == 1 ]]; then
    shader_report="$output_dir/shader-events.tsv"
    if [[ ! -s "$shader_report" ]]; then
      printf '%s\n' $'timestamp\tboot_id\tgame_pid\tobserved_shader_compile_errors\tobserved_program_binary_errors\tobserved_shader_link_errors' > "$shader_report"
    fi
    shader_row=("$timestamp" "$boot_id" "$game" "${guest[shader_compile_error]:-unknown}"
                "${guest[program_binary_error]:-unknown}" "${guest[shader_link_error]:-unknown}")
    print -r -- "${(pj:\t:)shader_row}" >> "$shader_report"
  fi
  if (( visual_interval > 0 && SECONDS >= next_visual_sample )) &&
     [[ "$game_resumed" == yes && -n "$boot_id" && "$game" == <-> ]]; then
    visual_report="$output_dir/visual.tsv"
    if [[ ! -s "$visual_report" ]]; then
      printf '%s\n' $'timestamp\tboot_id\tgame_pid\tall_regions_dark\tleft_lit_fraction\tleft_colors\tright_lit_fraction\tright_colors\tupper_lit_fraction\tupper_colors' > "$visual_report"
    fi
    visual="$(python3 "${0:A:h}/sample-r11-game-regions.py" "$adb_target" "$game_package" "$boot_id" "$game")"
    printf '%s\t%s\t%s\t%s\n' "$timestamp" "$boot_id" "$game" "$visual" >> "$visual_report"
    next_visual_sample=$(( SECONDS + visual_interval ))
  fi
  if [[ "$activity_response" == client-timeout && "$previous_activity_response" != client-timeout ]]; then
    printf '%s\t%s\t%s\t%s\n' "$timestamp" "$game" "$component" "$activity_response" >> "$output_dir/activity-incidents.tsv"
  fi
  previous_activity_response="$activity_response"

  incident_key="$boot_id/$boot/$surfaceflinger/$system_server/$game/$frame_low_entropy"
  if [[ "$diagnostics" == full && "$qemu_state" != paused && "$previous_incident_key" != "$incident_key" &&
        ( "$boot" != 1 || -z "$surfaceflinger" || -z "$system_server" || -z "$game" || "$frame_low_entropy" == yes ) ]]; then
    incident="$output_dir/incident-${sample}-${timestamp//:/}.txt"
    # Keep the exact black-frame candidate beside its state dump.  `latest-frame`
    # is deliberately still overwritten each iteration so this adds storage only
    # for actionable incidents.
    if [[ "$frame_low_entropy" == yes && -s "$frame_path" ]]; then
      cp "$frame_path" "$output_dir/frame-${sample}-${timestamp//:/}.png"
    fi
    {
      printf 'timestamp=%s\n' "$timestamp"
      printf 'frame_png_bytes=%s\nframe_low_entropy=%s\n' "$frame_png_bytes" "$frame_low_entropy"
      if [[ -n "$boot_id" ]]; then
        diagnostic_adb shell 'getprop; pidof surfaceflinger; pidof system_server; ps -A' 2>&1 || true
        # Captured only on an incident: this distinguishes an app that stopped
        # queueing buffers from SurfaceFlinger/HWC composition failure.
        diagnostic_adb shell dumpsys -t 5 SurfaceFlinger 2>&1 || true
        diagnostic_adb shell "dumpsys -t 5 gfxinfo $game_package" 2>&1 || true
        diagnostic_adb logcat -d -t 300 -v threadtime 2>&1 || true
        diagnostic_adb shell 'ls -lt /data/anr /data/tombstones 2>/dev/null | head -40' 2>&1 || true
      else
        printf 'guest_snapshot=unavailable\n'
      fi
    } > "$incident"
  fi

  if [[ "$qemu_state" != paused ]]; then previous_incident_key="$incident_key"; fi

  (( sample += 1 ))
  (( sample_limit == 0 || sample < sample_limit )) && sleep "$interval_seconds"
done

printf '%s\n' "$output_dir"
