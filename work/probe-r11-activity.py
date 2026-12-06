#!/usr/bin/env python3
"""Probe the foreground Activity's UI thread without retaining its view dump."""

import re
import subprocess
import sys


def systemui_anr_has_focus(serial):
    # The game Activity can still respond while a system ANR owns touch input.
    # Read just the default display's focus decision from the guest dispatcher.
    query = """dumpsys -t 2 input | awk '
        $1 == "FocusedWindows:" { windows=1; next }
        windows && $1 !~ /^displayId=/ { exit }
        windows && $1 == "displayId=0," {
            if (index($0, " Application Not Responding: com.android.systemui}")) print "blocked"
            exit
        }'"""
    try:
        result = subprocess.run(["adb", "-s", serial, "shell", query], capture_output=True, timeout=4)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0 and result.stdout.strip() == b"blocked"


def probe(serial, component, pid):
    if not re.fullmatch(r"[\w.$]+/[\w.$]+", component) or not re.fullmatch(r"[0-9]+(?: +[0-9]+)*", pid):
        return "unknown"
    try:
        response = subprocess.run(
            ["adb", "-s", serial, "shell", "dumpsys", "-t", "6", "activity", component],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=8, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return "probe-unavailable"

    # The system server prints the ACTIVITY header even if the app's UI
    # thread is stuck. Only the client prints the Local Activity section.
    candidates = {("pid=" + item).encode() for item in pid.split()}
    in_target = False
    responded = False
    for line in response.stdout.splitlines():
        fields = line.split()
        if fields[:1] == [b"ACTIVITY"]:
            in_target = (component.encode() in fields and bool(candidates.intersection(fields)))
        elif in_target:
            if b"Failure while dumping the activity" in line and b"Timeout" in line:
                return "client-timeout"
            if line.lstrip().startswith(b"Local Activity "):
                responded = True
    if responded and response.returncode == 0:
        if systemui_anr_has_focus(serial):
            return "blocked-by-systemui-anr"
        return "responding"
    return "unknown"


if __name__ == "__main__":
    print(probe(*sys.argv[1:]))
