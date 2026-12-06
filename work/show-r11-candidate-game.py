#!/usr/bin/env python3
"""Show the existing 15654 game window, or open one viewer for the running candidate."""
import ctypes
import fcntl
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys


def viewers(serial):
    processes = subprocess.run(["pgrep", "-x", "scrcpy"], capture_output=True, text=True, timeout=5)
    if processes.returncode not in (0, 1):
        raise RuntimeError("Could not list existing game windows")
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    for pid in processes.stdout.split():
        path = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(int(pid), path, len(path)) <= 0:
            continue
        command = subprocess.run(["ps", "-ww", "-p", pid, "-o", "command="], capture_output=True, text=True, timeout=5).stdout
        attached = re.search(r"(?:^|\s)(?:-s\s+|--serial(?:=|\s+))" + re.escape(serial) + r"(?:\s|$)", command)
        if not any(flag in command.split() for flag in ("--no-video-playback", "--no-playback", "--no-window")):
            yield pid, Path(os.fsdecode(path.value)), bool(attached)


def show(bundle):
    guard = runpy.run_path(str(bundle / "start-game"))["require_candidate"]
    guard(bundle)
    serial = "127.0.0.1:15654"
    viewer = bundle / "state/viewer/大话西游 Android 11.app"
    with (bundle / "state/show-game.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        guard(bundle)
        all_viewers = list(viewers(serial))
        matches = [(pid, path) for pid, path, attached in all_viewers if attached]
        for pid, path in matches:
            app = next((parent for parent in path.parents if parent.suffix == ".app"), None)
            if app is not None and sum(binary == path for _, binary, _ in all_viewers) == 1:
                subprocess.run(["/usr/bin/open", "-a", str(app)], check=True, timeout=10)
                print("Opened the existing Android 11 viewer, PID", pid)
                return
        if matches:
            print("Android 11 already has an interactive viewer, PID", matches[0][0])
            return
        if not viewer.exists():
            raise RuntimeError("The candidate viewer is missing")
        display_args = ["--turn-screen-off"] if (viewer.parent / "mirror-only").is_file() else []
        subprocess.run(["/usr/bin/open", "-a", str(viewer), "--args", "-s", serial,
                        "--window-title=Android 11 · 大话西游 · 15654", "--max-size=960",
                        "--max-fps=30", "--video-bit-rate=3M", "--no-audio", "--no-mouse-hover",
                        *display_args], check=True, timeout=10)
        # LaunchServices can return before the executable has published its argv.
        import time
        for _ in range(30):
            if any(attached and viewer in path.parents for _, path, attached in viewers(serial)):
                print("Opened the Android 11 viewer")
                return
            time.sleep(0.3)
        raise RuntimeError("The Android 11 viewer did not start")


if __name__ == "__main__":
    try:
        show(Path(__file__).resolve().parent)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
