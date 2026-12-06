"""Measure three landscape screen regions and discard the frame."""

from pathlib import Path
import re
import shlex
import struct
import subprocess
import sys


REGIONS = ((0.16, 0.30, 0.29, 0.66), (0.72, 0.86, 0.29, 0.66), (0.34, 0.66, 0.16, 0.27))


def measure(frame):
    if len(frame) < 12:
        raise ValueError("incomplete header")
    width, height, pixel_format = struct.unpack_from("<III", frame)
    offset = len(frame) - width * height * 4
    if pixel_format not in (1, 2) or offset not in (12, 16) or width <= height or height < 100:
        raise ValueError("unsupported landscape frame")
    stride = max(1, round(height * 7 / 1080))
    fields = []
    all_dark = True
    for x0, x1, y0, y1 in REGIONS:
        colors = set()
        lit = 0
        points = 0
        for y in range(int(y0 * height), int(y1 * height), stride):
            for x in range(int(x0 * width), int(x1 * width), stride):
                pos = offset + 4 * (y * width + x)
                r, g, b = frame[pos:pos + 3]
                colors.add((r >> 3, g >> 3, b >> 3))
                lit += max(r, g, b) > 28
                points += 1
        all_dark = all_dark and lit == 0
        fields.extend((f"{lit / points:.4f}", str(len(colors))))
    return ["yes" if all_dark else "no", *fields]


def capture(serial, package, boot, game_pid):
    if (serial == "127.0.0.1:15555" or not re.fullmatch(r"[a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)+", package)
            or not re.fullmatch(r"[a-f0-9-]{36}", boot) or not game_pid.isdecimal()):
        raise ValueError("invalid instance or sample identity")
    pid_lookup = Path(__file__).with_name("android11-game-pid.sh").read_text()
    check = (pid_lookup + "\n" +
        'test "$(getprop ro.build.version.sdk)" = 30 && test "$(getprop ro.hardware)" = rekindle'
        f' && test "$(cat /proc/sys/kernel/random/boot_id)" = {shlex.quote(boot)}'
        f' && test "$(r11_game_pid {shlex.quote(package)})" = {shlex.quote(game_pid)}'
        ' && exec timeout 7 screencap'
    )
    raw = subprocess.run(["adb", "-s", serial, "exec-out", check], capture_output=True,
                         timeout=10, check=True).stdout
    return measure(raw)


if __name__ == "__main__":
    try:
        print("\t".join(capture(*sys.argv[1:])))
    except (OSError, ValueError, subprocess.SubprocessError):
        print("\t".join(["unknown"] + [""] * 6))
