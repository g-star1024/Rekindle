#!/usr/bin/env python3
"""Start the game using the isolated Android 11 Metal candidate's shader cache format."""

import argparse
import fcntl
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys


SERIAL = "127.0.0.1:15654"
PACKAGE = "com.netease.dhxy.qihoo"
ACTIVITY = PACKAGE + "/com.netease.ntunisdk.external.protocol.ProtocolLauncher"


def require_candidate(bundle):
    owners = subprocess.run(["lsof", "-nP", "-t", "-iTCP@127.0.0.1:15654", "-sTCP:LISTEN"],
                            capture_output=True, text=True, timeout=5).stdout.strip().splitlines()
    if len(owners) != 1 or not owners[0].isdecimal():
        raise RuntimeError("Start this Android 11 candidate first")
    command = subprocess.check_output(["ps", "-p", owners[0], "-o", "command="], text=True, timeout=5)
    if not command.strip().startswith(str(bundle / "bin/qemu-system-x86_64") + " "):
        raise RuntimeError("Another Android 11 instance owns the candidate port")


def open_game(bundle, guest, boot_id):
    require_candidate(bundle)
    if guest(SERIAL, "cat /proc/sys/kernel/random/boot_id") != boot_id:
        raise RuntimeError("Guest restarted during game preparation")
    output = guest(SERIAL, "am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n " + ACTIVITY)
    if "Error" in output or "Exception" in output:
        raise RuntimeError("Android could not start the game launcher")


def start(bundle, prepare_only):
    require_candidate(bundle)
    helper = runpy.run_path(str(bundle / "bin/prepare-r11-game-shader-cache.py"))
    guest = helper["guest"]
    with (bundle / "state/game-start.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        require_candidate(bundle)
        identity = guest(SERIAL, "getprop ro.hardware; getprop ro.build.version.sdk; getprop sys.boot_completed; cat /proc/sys/kernel/random/boot_id").splitlines()
        if identity[:3] != ["rekindle", "30", "1"] or len(identity) != 4:
            raise RuntimeError("The Android 11 test guest is still starting")
        if guest(SERIAL, f"pidof {PACKAGE} || true"):
            if prepare_only:
                print("Game already running")
                return
            lookup_path = bundle / "bin/android11-resumed-activity.sh"
            if not lookup_path.is_file():
                lookup_path = Path(__file__).with_name("android11-resumed-activity.sh")
            resumed_lookup = lookup_path.read_text()
            activities = guest(SERIAL, resumed_lookup + "\nr11_resumed_activity " + PACKAGE + " || true")
            resumed = [line for line in activities.splitlines() if "mResumedActivity:" in line]
            if not resumed:
                raise RuntimeError("Could not confirm the foreground Activity")
            if any(" " + PACKAGE + "/" in line for line in resumed):
                print("Game already in foreground")
                return
            open_game(bundle, guest, identity[-1])
            print("Opened the existing game process")
            return
        source_helper = Path(__file__).with_name("prepare-r11-game-shader-cache.py")
        if "game_probe_abi" not in helper and source_helper.is_file():
            helper = runpy.run_path(str(source_helper))
        arch = helper["game_probe_abi"](SERIAL)[0] if "game_probe_abi" in helper else "x86"
        probe_name = "bin/android11-gles-probe-" + arch
        probe = bundle / probe_name
        manifest = json.loads((bundle / "sha256.json").read_text())
        if hashlib.sha256(probe.read_bytes()).hexdigest() != manifest[probe_name]:
            raise RuntimeError("Unexpected candidate GLES probe")
        temp = guest(SERIAL, "mktemp -d /data/local/tmp/r11-game-start.XXXXXX")
        if not re.fullmatch(r"/data/local/tmp/r11-game-start\.[A-Za-z0-9]+", temp):
            raise RuntimeError("Could not identify the guest probe directory")
        path = temp + "/probe"
        try:
            subprocess.run(["adb", "-s", SERIAL, "push", str(probe), path], capture_output=True, check=True, timeout=15)
            guest(SERIAL, "chmod 700 " + path)
            moved, backup = helper["prepare"](SERIAL, path)
            print("moved_shader_files=" + str(moved) + ((" backup=" + backup) if backup else ""))
        finally:
            require_candidate(bundle)
            if guest(SERIAL, "cat /proc/sys/kernel/random/boot_id") == identity[-1]:
                guest(SERIAL, "rm -f " + path + " && rmdir " + temp)
        if not prepare_only:
            open_game(bundle, guest, identity[-1])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--prepare-only", action="store_true")
    args = parser.parse_args()
    try:
        start(args.bundle.resolve(), args.prepare_only)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
