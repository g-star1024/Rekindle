#!/usr/bin/env python3
"""Take one bounded Android 11 snapshot and retain only classified game events."""

import contextlib
import os
from pathlib import Path
import re
import math
import sqlite3
import subprocess
import sys


TAGS = ("am_anr", "am_crash", "am_proc_died")
EVENT = re.compile(
    r"^\s*(\d+)\.(\d{6})\s+\d+\s+\d+\s+[VDIWEFA]\s+"
    r"(am_anr|am_crash|am_proc_died)\s*:\s*\[\d+,(\d+),([^,\]]+)(?:,|\])"
)
BOOT_ID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
MEMORY_SCRIPT = r"""
awk '$3 == "kB" && ($1 == "MemAvailable:" || $1 == "SwapFree:" || $1 == "SwapTotal:") {
    print "memory_guest", substr($1,1,length($1)-1), $2
}' /proc/meminfo
case "$game_pid" in
    ''|*[!0-9]*) ;;
    *)
        if memory=$(awk '$3 == "kB" && ($1 == "VmRSS:" || $1 == "RssAnon:" || $1 == "VmSwap:") {
                print "memory_game", substr($1,1,length($1)-1), $2
            }' "/proc/$game_pid/status" 2>/dev/null) && [ "$(r11_game_pid __GAME_PACKAGE__)" = "$game_pid" ]; then
            printf '%s\n' "$memory"
        fi
        ;;
esac
"""
MEMORY_FIELDS = {"memory_guest MemAvailable": "guest_available_kib", "memory_guest SwapFree": "guest_swap_free_kib",
                 "memory_guest SwapTotal": "guest_swap_total_kib", "memory_game VmRSS": "game_rss_kib",
                 "memory_game RssAnon": "game_anon_rss_kib", "memory_game VmSwap": "game_swap_kib"}
SHADER_TAGS = ("shader_compile_error", "program_binary_error", "shader_link_error")
# Filter at the device. Only time, PID and a fixed category leave the guest.
SHADER_SCRIPT = r"""
shader_pid=$game_pid
case "$shader_pid" in
    ''|*[!0-9]*) ;;
    *)
        echo "BEGIN_SHADERS $shader_pid"
        if (set -o pipefail
            read_log __SHADER_CURSOR__ "$shader_pid" -b main -v epoch -v usec --pid="$shader_pid" '*:E' |
            awk '
            $1 ~ /^[0-9]+[.][0-9]+$/ && $2 ~ /^[0-9]+$/ {
                line=tolower($0)
                category=""
                if (line ~ /compile (vertex|fragment|pixel|compute) shader error|shader compilation failed|failed to compile (vertex |fragment |pixel |compute )?shader|glsl es 3[.]00.*not supported/) category="shader_compile_error"
                else if (line ~ /gl::programbinary error/) category="program_binary_error"
                else if (line ~ /program link failed|failed to link program/) category="shader_link_error"
                if (category!="") print $1, $2, category
            }')
        then
            [ "$(r11_game_pid __GAME_PACKAGE__)" = "$shader_pid" ] && echo "END_SHADERS $shader_pid"
        fi
        ;;
esac
"""
SCRIPT = r"""
read -r sample_boot < /proc/sys/kernel/random/boot_id || exit 1
printf '%s\n' "$sample_boot"
getprop ro.build.version.sdk
read -r uptime_fraction rest < /proc/uptime || exit 1
printf 'uptime_seconds\t%s\n' "$uptime_fraction"
uptime_sec=${uptime_fraction%%.*}
scan_epoch=$(date +%s)
printf 'scan_clock\t%s %s\n' "$scan_epoch" "$uptime_sec"
# A checkpoint precedes the scan. Reread its boundary to cover timestamp
# rounding and small wall-clock adjustments. A discontinuity forces a full scan.
read_log() {
    local saved_boot="$1" saved_pid="$2" saved_epoch="$3" saved_uptime="$4" current_pid="$5"
    shift 5
    if [ "$sample_boot" = "$saved_boot" ] && [ "$saved_pid" = "$current_pid" ] &&
       [ "$uptime_sec" -ge "$saved_uptime" ] && [ "$scan_epoch" -ge "$saved_epoch" ]; then
        local drift=$((scan_epoch - saved_epoch - uptime_sec + saved_uptime))
        if [ "$drift" -ge -2 ] && [ "$drift" -le 2 ]; then
            timeout 6 logcat -d -T "$((saved_epoch - 4)).000000" "$@"
            return $?
        fi
    fi
    timeout 9 logcat -d "$@"
}
timeout 2 wm size
printf 'boot\t%s\n' "$(getprop sys.boot_completed)"
printf 'surfaceflinger\t%s\n' "$(pidof surfaceflinger)"
printf 'system_server\t%s\n' "$(pidof system_server)"
game_pid=$(r11_game_pid __GAME_PACKAGE__)
printf 'game\t%s\n' "$game_pid"
__MEMORY_SCRIPT__
resumed=$(r11_resumed_activity "__GAME_PACKAGE__")
printf '%s\n' "$resumed"
component=$(printf '%s\n' "$resumed" | awk '{for (i=1;i<=NF;i++) if (index($i,"__GAME_PACKAGE__/")==1) {print $i; exit}}')
if [ -n "$component" ]; then
    layer=$(dumpsys -t 2 SurfaceFlinger --list | awk -v prefix="SurfaceView - $component#" '
        index($0,prefix)==1 && substr($0,length(prefix)+1) ~ /^[0-9]+$/ {name=$0; n++}
        END {if (n==1) print name}')
    if [ -n "$layer" ]; then
        printf 'present_layer\t%s\n' "$layer"
        printf 'BEGIN_PRESENT\n'
        dumpsys -t 2 SurfaceFlinger --latency "$layer"
        printf 'END_PRESENT\n'
    fi
fi
awk '$NF == "virtio0-control" {s=0; for(i=2;i<NF;i++) s+=$i; printf "virtio_gpu_control_irq\t%d\n", s}' /proc/interrupts
printf 'END_CORE %s\n' "$(cat /proc/sys/kernel/random/boot_id)"
__SHADER_SCRIPT__
echo BEGIN_EVENTS
if read_log __EVENT_CURSOR__ 0 -b events -v epoch -v usec am_anr:I am_crash:I am_proc_died:I '*:S'; then
    echo END_EVENTS
fi
cat /proc/sys/kernel/random/boot_id
"""


def saved_log_cursors(database, package):
    defaults = {"shaders": "- 0 0 0", "events": "- 0 0 0"}
    if not Path(database).is_file():
        return defaults
    try:
        with contextlib.closing(sqlite3.connect(database, timeout=1)) as db:
            entries = db.execute("SELECT stream, boot_id, pid, epoch, uptime FROM log_cursor WHERE package=?",
                                 (package,)).fetchall()
    except sqlite3.Error:
        return defaults
    for stream, boot, pid, epoch, uptime in entries:
        if (stream in defaults and isinstance(boot, str) and BOOT_ID.fullmatch(boot)
                and all(type(v) is int and 0 <= v <= 2**53 for v in (pid, epoch, uptime)) and epoch > 4):
            defaults[stream] = f"{boot} {pid} {epoch} {uptime}"
    return defaults


def observed_counts(database, boot_id, package, lines, clock=None):
    rows = []
    for line in lines:
        m = EVENT.match(line)
        if m and m[5] == package:
            timestamp = int(m[1]) * 1_000_000 + int(m[2])
            rows.append((boot_id, package, timestamp, m[3], int(m[4])))

    return persist_counts(database, boot_id, package, rows, TAGS, clock=clock)


def shader_counts(database, boot_id, package, pid, lines, clock=None):
    if not pid.isdecimal():
        return {}
    start, end = f"BEGIN_SHADERS {pid}", f"END_SHADERS {pid}"
    if start not in lines or end not in lines or lines.index(end) <= lines.index(start):
        return {}
    rows = []
    for line in lines[lines.index(start) + 1:lines.index(end)]:
        fields = line.split()
        if len(fields) != 3 or fields[1] != pid or fields[2] not in SHADER_TAGS:
            continue
        stamp = re.fullmatch(r"(\d+)[.](\d{6})", fields[0])
        if stamp:
            rows.append((boot_id, package, int(stamp[1]) * 1_000_000 + int(stamp[2]), fields[2], int(pid)))
    return dict(zip(SHADER_TAGS, persist_counts(database, boot_id, package, rows, SHADER_TAGS, int(pid), clock)))


def persist_counts(database, boot_id, package, rows, tags, pid=None, clock=None):
    connection = sqlite3.connect(database, timeout=2)
    try:
        with connection:
            connection.execute("""CREATE TABLE IF NOT EXISTS events (
                boot_id TEXT, package TEXT, guest_epoch_us INTEGER, event TEXT, pid INTEGER,
                PRIMARY KEY (boot_id, package, guest_epoch_us, event, pid)
            ) WITHOUT ROWID""")
            connection.executemany("INSERT OR IGNORE INTO events VALUES (?, ?, ?, ?, ?)", rows)
            if clock is not None:
                connection.execute("""CREATE TABLE IF NOT EXISTS log_cursor (
                    package TEXT, stream TEXT, boot_id TEXT, pid INTEGER, epoch INTEGER, uptime INTEGER,
                    PRIMARY KEY (package, stream)
                ) WITHOUT ROWID""")
                connection.execute("""INSERT INTO log_cursor VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(package, stream) DO UPDATE SET boot_id=excluded.boot_id, pid=excluded.pid,
                    epoch=excluded.epoch, uptime=excluded.uptime WHERE log_cursor.boot_id != excluded.boot_id
                    OR excluded.uptime >= log_cursor.uptime""",
                    (package, "events" if pid is None else "shaders", boot_id, pid or 0, *clock))
            query = "SELECT event, count(*) FROM events WHERE boot_id=? AND package=?"
            args = (boot_id, package)
            if pid is not None:
                query += " AND pid=?"
                args += (pid,)
            counts = dict(connection.execute(query + " GROUP BY event", args))
    finally:
        connection.close()
    return tuple(counts.get(tag, 0) for tag in tags)


def layer_timestamps(lines, column):
    """Extract signaled timestamps from one column of the SurfaceFlinger ring."""
    times = set()
    for line in lines:
        fields = line.split()
        if len(fields) == 3 and all(f.isdecimal() for f in fields):
            timestamp = int(fields[column])
            if 0 < timestamp < 2**63 - 1:
                times.add(timestamp)
    return sorted(times)


def present_timestamps(lines):
    return layer_timestamps(lines, 1)


def present_metrics(lines, progress_state=None, previous=""):
    ordered = present_timestamps(lines)
    if not ordered:
        return {}
    metrics = {"present_latest_ns": ordered[-1], "present_count": len(ordered)}
    # The SurfaceFlinger ring survives boot and app relaunches.  Percentiles
    # over the entire ring can therefore mistake the quiet interval before
    # the first game frame (or a previous launch) for a current present stall.
    # Use the most recent 32 intervals for the live latency gate while keeping
    # the full count/latest timestamp for continuity diagnostics.
    all_gaps = [(b - a) / 1_000_000 for a, b in zip(ordered, ordered[1:])]
    gaps = sorted(all_gaps[-32:])
    for percentile in (50, 95):
        if gaps:
            value = gaps[math.ceil(len(gaps) * percentile / 100) - 1]
            metrics[f"present_gap_p{percentile}_ms"] = f"{value:.2f}"
    if progress_state is not None:
        metrics.update(present_progress(ordered, progress_state, previous))
    return metrics


def present_progress(ordered, state, previous, *, ready=False):
    layer = state.get("present_layer", "")
    if (not ordered or not layer.startswith("SurfaceView - ") or "|" in layer
            or not all(state.get(key, "").isdecimal() for key in ("game", "surfaceflinger"))):
        return {}
    identity = "|".join(state[key] for key in ("boot_id", "surfaceflinger", "game", "present_layer"))
    prior_identity, _, stamp = previous.rpartition("|")
    prefix = "ready" if ready else "present"
    result = {f"{prefix}_cursor": f"{identity}|{ordered[-1]}", f"{prefix}_progress": "baseline"}
    if prior_identity != identity or not stamp.isascii() or not stamp.isdecimal():
        return result
    prior = int(stamp)
    if prior > ordered[-1]:
        return result
    count = sum(t > prior for t in ordered)
    if count == 0:
        status = "unchanged"
    elif prior in ordered:
        status = "advanced"
    else:
        status = "advanced-lower-bound"
    result[f"{prefix}_progress"] = status
    result["new_ready_timestamps" if ready else "new_presents"] = count
    return result


def host_memory_kib(pid):
    if sys.platform != "darwin" or not pid.isascii() or not pid.isdecimal() or not 0 < int(pid) < 2**31:
        return {}
    import ctypes

    # rusage_info_v0 in the Darwin SDK's sys/resource.h.
    class ProcessUsage(ctypes.Structure):
        _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
            (field, ctypes.c_uint64) for field in ("user_time", "system_time", "pkg_idle_wkups",
                "interrupt_wkups", "pageins", "wired_size", "resident_size", "phys_footprint",
                "proc_start_abstime", "proc_exit_abstime")]

    try:
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        usage = ProcessUsage()
        path = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(int(pid), path, len(path)) <= 0 or not os.path.basename(path.value).startswith(b"qemu-system-"):
            return {}
        if libproc.proc_pid_rusage(int(pid), 0, ctypes.byref(usage)) == 0:
            return {"qemu_resident_kib": usage.resident_size // 1024,
                    "qemu_footprint_kib": usage.phys_footprint // 1024}
    except (AttributeError, OSError):
        pass
    return {}


def reconnect_missing_transport(serial, qemu_pid, stderr):
    socket = os.environ.get("R11_MONITOR_QMP_SOCKET")
    qemu_pid = str(qemu_pid)
    if serial != "127.0.0.1:15654" or not socket or not qemu_pid.isdecimal():
        return False
    errors = {f"error: device '{serial}' not found", "error: device offline"}
    if not any(line.strip() in errors for line in stderr.decode(errors="replace").splitlines()):
        return False
    # A listening TCP port alone does not establish which VM would receive the connection.
    executable = Path(socket).resolve().parent.parent / "bin/qemu-system-x86_64"
    command = subprocess.run(["ps", "-p", qemu_pid, "-o", "command="],
                             capture_output=True, text=True, timeout=4)
    listener = subprocess.run(["lsof", "-nP", "-t", "-iTCP@" + serial, "-sTCP:LISTEN"],
                              capture_output=True, text=True, timeout=4)
    if (not command.stdout.strip().startswith(str(executable) + " ") or
            listener.stdout.split() != [qemu_pid]):
        return False
    check = Path(__file__).with_name("check-r11-qemu-state.py")
    state = subprocess.run([sys.executable, str(check), socket, qemu_pid],
                           capture_output=True, text=True, timeout=5)
    if state.stdout.strip() != "running":
        return False
    result = subprocess.run(["adb", "connect", serial], capture_output=True, text=True, timeout=8)
    return result.returncode == 0 and result.stdout.strip() in {
        "connected to " + serial, "already connected to " + serial}


def snapshot(serial, package, database, qemu_pid=""):
    if not re.fullmatch(r"[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+", package):
        raise ValueError("Invalid Android package name")
    shaders = os.getenv("R11_MONITOR_SHADER_EVENTS") == "1"
    memory = os.getenv("R11_MONITOR_MEMORY") == "1"
    progress = os.getenv("R11_MONITOR_PRESENT_PROGRESS") == "1"
    script = SCRIPT.replace("__SHADER_SCRIPT__", SHADER_SCRIPT if shaders else "")
    script = script.replace("__MEMORY_SCRIPT__", MEMORY_SCRIPT if memory else "")
    cursors = saved_log_cursors(database, package)
    script = script.replace("__SHADER_CURSOR__", cursors["shaders"]).replace("__EVENT_CURSOR__", cursors["events"])
    command = ["adb", "-s", serial, "shell", "-T", "sh"]
    pid_lookup = Path(__file__).with_name("android11-game-pid.sh").read_text()
    resumed_lookup = Path(__file__).with_name("android11-resumed-activity.sh").read_text()
    payload = (pid_lookup + "\n" + resumed_lookup + "\n" + script.replace("__GAME_PACKAGE__", package)).encode()
    timeout = 26 if shaders else 18
    reconnected = False
    try:
        result = subprocess.run(command, input=payload, capture_output=True, timeout=timeout)
        reconnected = bool(result.returncode and reconnect_missing_transport(serial, qemu_pid, result.stderr))
        if reconnected:
            result = subprocess.run(command, input=payload, capture_output=True, timeout=timeout)
        lines = result.stdout.decode(errors="replace").splitlines()
        finished = result.returncode == 0
    except subprocess.TimeoutExpired as exc:
        lines = (exc.stdout or b"").decode(errors="replace").splitlines()
        finished = False
    if len(lines) < 4 or not BOOT_ID.fullmatch(lines[0]) or lines[1] != "30":
        return {}
    core_end = "END_CORE " + lines[0]
    if core_end not in lines:
        return {}
    if BOOT_ID.fullmatch(lines[-1]) and lines[-1] != lines[0]:
        return {}
    full = finished and lines[-1] == lines[0] and "BEGIN_EVENTS" in lines
    if not full:
        # Only the identity-bracketed core was confirmed. Leave event coverage
        # unknown and both cursors intact until a complete sample is available.
        lines = lines[:lines.index(core_end) + 1]
        print("Incomplete Android 11 diagnostics after the core snapshot", file=sys.stderr)
    separator = lines.index("BEGIN_EVENTS") if full else len(lines)
    clock = None
    for line in lines[2:lines.index(core_end)]:
        match = re.fullmatch(r"scan_clock\t([0-9]{1,12}) ([0-9]{1,12})", line)
        if match and int(match[1]) > 4:
            clock = (int(match[1]), int(match[2]))
            break
    state = {"boot_id": lines[0]}
    if reconnected:
        print(f"Restored Android 11 ADB transport for PID {qemu_pid}, boot {lines[0]}", file=sys.stderr)
    if memory:
        state.update(host_memory_kib(qemu_pid))
    for line in lines[2:separator]:
        if memory and line.startswith(("memory_game ", "memory_guest ")):
            label, _, number = line.rpartition(" ")
            if label in MEMORY_FIELDS and number.isascii() and number.isdecimal():
                state[MEMORY_FIELDS[label]] = int(number)
            continue
        key, tab, value = line.partition("\t")
        if tab and (key in ("uptime_seconds", "surfaceflinger", "system_server", "game",
                            "boot", "virtio_gpu_control_irq") or (progress and key == "present_layer")):
            state[key] = value
        elif line.startswith("Physical size: "):
            state["display_resolution"] = line.split()[-1]
        elif line.startswith("Override size: "):
            state["effective_resolution"] = line.split()[-1]
        elif line.lstrip().startswith("mResumedActivity:"):
            state.setdefault("resumed", line.replace("\t", " "))
    if "BEGIN_PRESENT" in lines[:separator] and "END_PRESENT" in lines[:separator]:
        ring = lines[lines.index("BEGIN_PRESENT") + 1:lines.index("END_PRESENT")]
        state.update(present_metrics(ring, state if progress else None, os.getenv("R11_PREVIOUS_PRESENT", "")))
        if progress:
            state.update(present_progress(layer_timestamps(ring, 2), state,
                                          os.getenv("R11_PREVIOUS_READY", ""), ready=True))
    state.setdefault("effective_resolution", state.get("display_resolution", ""))
    if full and shaders:
        try:
            state.update(shader_counts(database, lines[0], package, state.get("game", ""), lines[:separator], clock))
        except sqlite3.Error as exc:
            print(f"Could not record shader event counts: {exc}", file=sys.stderr)
    if full and lines[-2] == "END_EVENTS":
        try:
            counts = observed_counts(database, lines[0], package, lines[separator + 1:-2], clock)
            state.update(zip(TAGS, counts))
        except sqlite3.Error as exc:
            print(f"Could not record lifecycle event counts: {exc}", file=sys.stderr)
    return state


if __name__ == "__main__":
    try:
        for name, value in snapshot(*sys.argv[1:]).items():
            print(f"{name}\t{value}")
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"Guest snapshot unavailable: {type(exc).__name__}", file=sys.stderr)
