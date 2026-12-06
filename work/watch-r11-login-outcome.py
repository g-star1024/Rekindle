#!/usr/bin/env python3
"""Record lifecycle and explicit login outcome markers for an isolated Android 11 game."""
import argparse
import json
from pathlib import Path
import re
import runpy
import subprocess
import time

PACKAGE = "com.netease.dhxy.qihoo"
LINE = re.compile(r"^\s*(\d+\.\d+)\s+(\d+)\s+\d+\s+[VDIWEF]\s+([^:]+):\s?(.*)$")
LOGIN_MARKERS = {
    "client_reported_verification_success": re.compile(r"验证成功|校验成功|滑块验证通过|captcha(?: verification)? succeeded", re.I),
    "client_reported_login_success": re.compile(r"(?<![A-Za-z])(?:onLoginSuccess|login succeeded)\b|登录成功", re.I),
    "client_reported_login_failure": re.compile(r"(?<![A-Za-z])(?:onLoginFail(?:ure)?|login failed)\b|登录失败", re.I),
    "verification_requested_5010a": re.compile(r"(?<![a-z0-9])5010a(?![a-z0-9])", re.I),
    "javascript_exception": re.compile(r"Uncaught (?:TypeError|ReferenceError|SyntaxError)"),
    "network_error": re.compile(r"net::ERR_(?:TIMED_OUT|CONNECTION_RESET|NAME_NOT_RESOLVED|CERT_[A-Z_]+)\b"),
}
SDK_TAGS = ("chromium", "SDKJsHandler", "QihooSDK", "QihooAccount", "QHSDK")
SYSTEM_TAGS = ("am_proc_start", "am_proc_died", "am_kill", "am_crash", "am_anr")


def events(line, game, children):
    match = LINE.match(line)
    if not match:
        return []
    timestamp, source_pid, tag, msg = match.groups()
    tag = tag.strip()
    if tag in SYSTEM_TAGS:
        fields = msg.strip("[]").split(",")
        if len(fields) < 3 or not fields[1].isascii() or not fields[1].isdecimal():
            return []
        pid = fields[1]
        if tag == "am_proc_start":
            if len(fields) < 6 or "sandboxedprocessservice" not in fields[3].lower():
                return []
            if not any(value == PACKAGE or value.startswith(PACKAGE + "/") for value in (field.strip(" {}") for field in fields[4:])):
                return []
            children.add(pid)
            stage = "game_webview_renderer_started"
        elif pid in children:
            if tag == "am_proc_died":
                children.discard(pid)
            stage = "game_webview_" + tag.removeprefix("am_")
            if tag == "am_kill" and "isolated not needed" in msg.lower():
                stage = "game_webview_released_unused"
        elif pid == game and tag in ("am_anr", "am_crash", "am_proc_died"):
            stage = "game_" + tag.removeprefix("am_")
        else:
            return []
        return [{"epoch": float(timestamp), "stage": stage, "pid": int(pid)}]
    if tag not in SDK_TAGS or (source_pid != game and source_pid not in children):
        return []
    return [{"epoch": float(timestamp), "stage": stage, "pid": int(source_pid)}
            for stage, pattern in LOGIN_MARKERS.items() if pattern.search(msg)]


def track(bundle, minutes, output):
    launcher = runpy.run_path(str(bundle / "start-game"))
    serial = launcher["SERIAL"]
    if serial not in ("127.0.0.1:15654", "127.0.0.1:15655") or launcher["PACKAGE"] != PACKAGE:
        raise RuntimeError("Expected an isolated Android 11 game launcher")
    guard = launcher["require_candidate"]
    adb = ["/usr/local/bin/adb", "-s", serial]
    pid_lookup = Path(__file__).with_name("android11-game-pid.sh").read_text()
    identity_cmd = pid_lookup + "\ngetprop ro.build.version.sdk; cat /proc/sys/kernel/random/boot_id; pidof system_server; r11_game_pid " + PACKAGE + "\n"

    def identity():
        guard(bundle)
        proc = subprocess.run(adb + ["shell", "-T", "sh"], input=identity_cmd + "date +%s.%N\n",
                              capture_output=True, text=True, check=True, timeout=12)
        rows = proc.stdout.strip().splitlines()
        if (len(rows) != 5 or rows[0] != "30" or not re.fullmatch("[a-f0-9-]{36}", rows[1])
                or not all(row.isdecimal() for row in rows[2:4])
                or not re.fullmatch(r"\d+[.]\d+", rows[4])):
            raise RuntimeError("Game or framework identity unavailable")
        return rows[1:4], float(rows[4])

    initial, start = identity()
    boot, framework, game = initial
    children = set()
    deadline = time.monotonic() + minutes * 60
    cursor = start
    seen = set()
    gap = False
    with output.open("x", encoding="utf-8") as out:
        def record(row):
            out.write(json.dumps(row, separators=(",", ":")) + "\n")
            out.flush()

        def retained(buffers, tags, since=None):
            command = adb + ["logcat", "-d", "-v", "epoch"]
            for buffer in buffers:
                command.extend(["-b", buffer])
            if since is not None:
                command.extend(["-T", f"{since:.6f}"])
            command.extend(["-s", *tags])
            return subprocess.run(command, capture_output=True, text=True, errors="replace",
                                  check=True, timeout=12).stdout.splitlines()

        def consume(lines, floor):
            for line in lines:
                if not (parsed := LINE.match(line)) or float(parsed[1]) < floor:
                    continue
                for row in events(line, game, children):
                    key = (row["epoch"], row["pid"], row["stage"])
                    if key not in seen:
                        seen.add(key)
                        record(row)

        record({"epoch": start, "stage": "observer_start", "pid": int(game), "boot": boot,
                "system_server": int(framework)})
        reason = "time_limit"
        while time.monotonic() < deadline:
            try:
                current, now = identity()
                if current != initial:
                    reason = "identity_changed"
                    break
                if now + 1 < cursor:
                    record({"epoch": now, "stage": "observation_gap", "reason": "guest_clock_reversed"})
                    cursor = start = now
                    seen.clear()
                if cursor == start or gap:
                    # A renderer may already exist when the observer attaches.
                    # Reconstruct lifetimes without reporting historic user activity.
                    children.clear()
                    for line in retained(["events"], SYSTEM_TAGS):
                        if parsed := LINE.match(line):
                            if float(parsed[1]) >= cursor:
                                continue
                            events(line, game, children)
                floor = max(start, cursor - 1)
                lines = retained(["events", "main"], [*SYSTEM_TAGS, *SDK_TAGS], floor)
                confirmed, _ = identity()
                if confirmed != initial:
                    reason = "identity_changed"
                    break
                if gap:
                    record({"epoch": now, "stage": "observer_reattached"})
                gap = False
                consume(lines, floor)
                # Use the guest time read before collecting. The next read overlaps
                # the boundary, including when the previous snapshot returned no hits.
                cursor = now
                seen = {key for key in seen if key[0] >= cursor - 1}
            except (OSError, RuntimeError, subprocess.SubprocessError):
                if not gap:
                    record({"epoch": time.time(), "stage": "observation_gap", "reason": "reader_unavailable"})
                gap = True
            time.sleep(min(4, max(0, deadline - time.monotonic())))
        record({"epoch": time.time(), "stage": "observer_end", "reason": reason})


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("bundle", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("--minutes", type=int, default=60, choices=range(1, 121), metavar="1-120")
    args = cli.parse_args()
    track(args.bundle.resolve(), args.minutes, args.output)
