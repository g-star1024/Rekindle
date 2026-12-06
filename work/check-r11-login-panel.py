#!/usr/bin/env python3
"""Report native login-panel geometry and visible color diversity on the Android 11 test guest."""

import argparse
import json
import re
import struct
import subprocess
import sys
import time
from xml.etree import ElementTree

PACKAGE = "com.netease.dhxy.qihoo"
TITLE_ID = "com.qihoo.gamecenter.pluginapk:id/dialog_webview_title"
BOUND = re.compile(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]")


class IncompleteFrame(ValueError):
    pass


def layout(xml):
    nodes = [n for n in xml.iter("node") if n.get("package") == PACKAGE]
    title = any(n.get("resource-id") == TITLE_ID and n.get("text") == "验证码" for n in nodes)
    if not title:
        controls = {n.get("resource-id", "").rsplit("/", 1)[-1]: n for n in nodes}
        if ("lp_regsms_input_code" in controls and "lp_regsms_get_phone_tv" in controls
                and controls.get("lp_regsms_hint_name_tv", {}).get("text") == "短信验证码登录"):
            return "sms_login_form", None
        if ("lp_pwd_input_edit" in controls and "lpid_ap_login_btn" in controls
                and controls.get("lpid_hint_name_tv", {}).get("text") == "360账号登录"):
            return "password_login_form", None
        return "no_verification_dialog", None
    # The web page can have its own refresh control while the puzzle is healthy.
    native_nodes = []
    pending = [xml]
    while pending:
        node = pending.pop()
        if node.get("class") == "android.webkit.WebView":
            continue
        if node.get("package") == PACKAGE:
            native_nodes.append(node)
        pending.extend(node)
    native_error = any(
        n.get("text", "").strip() in {"您访问的页面无法显示", "您访问的页面无法显示。"}
        for n in native_nodes
    )
    refresh = any(
        n.get("clickable") == "true" and "刷新" in (n.get("text"), n.get("content-desc"))
        for n in native_nodes
    )
    if native_error or refresh:
        return "error_or_refresh_control_visible", None
    views = {n.get("bounds", "") for n in nodes if n.get("class") == "android.webkit.WebView"}
    if len(views) != 1:
        return "webview_geometry_unavailable", None
    match = BOUND.fullmatch(views.pop())
    if not match:
        return "webview_geometry_unavailable", None
    bounds = tuple(map(int, match.groups()))
    if bounds[2] <= bounds[0] or bounds[3] <= bounds[1]:
        return "webview_empty", None
    return "webview_visible", bounds


def sample(frame, bounds):
    if len(frame) < 16:
        raise IncompleteFrame("incomplete frame")
    width, height, fmt = struct.unpack_from("<III", frame)
    header = len(frame) - width * height * 4
    left, top, right, bottom = bounds
    if fmt not in (1, 2):
        raise ValueError("unsupported frame format")
    if header not in (12, 16):
        raise IncompleteFrame("incomplete frame")
    if not (0 <= left < right <= width and 0 <= top < bottom <= height):
        raise ValueError("WebView outside the captured display")
    w, h = right - left, bottom - top
    # Exclude the outer frame and controls. Only whole-region summaries leave this process.
    colors, levels = set(), []
    for y in range(top + h // 10, bottom - h // 4, max(1, h // 75)):
        for x in range(left + w // 14, right - w // 14, max(1, w // 100)):
            i = header + 4 * (y * width + x)
            r, g, b = frame[i:i + 3]
            colors.add((r, g, b))
            levels.append((54 * r + 183 * g + 19 * b) // 256)
    levels.sort()
    return dict(webview_px=[w, h], sampled_colors=len(colors),
                luminance_p10=levels[len(levels) // 10], luminance_p90=levels[9 * len(levels) // 10])


def check(serial):
    def adb(*args, seconds=12):
        return subprocess.check_output(["adb", "-s", serial, *args],
                                       stderr=subprocess.DEVNULL, timeout=seconds)

    def foreground_game():
        lines = adb("shell", "dumpsys", "-t", "3", "activity", "-p", PACKAGE, "activities")
        return any(line.lstrip().startswith(b"ResumedActivity:") and (PACKAGE + "/").encode() in line
                   for line in lines.splitlines())

    identity = adb("shell", "getprop ro.hardware; getprop ro.build.version.sdk; getprop sys.boot_completed")
    if identity.decode().splitlines() != ["rekindle", "30", "1"]:
        raise ValueError("expected a booted Android 11 Rekindle test guest")
    if not foreground_game():
        return {"state": "game_not_foreground"}
    deadline = time.monotonic() + 24
    for attempt in range(3):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("UI hierarchy unavailable")
        raw = adb("exec-out", "uiautomator", "dump", "/dev/tty", seconds=min(22, remaining))
        start, end = raw.find(b"<hierarchy"), raw.find(b"</hierarchy>")
        if 0 <= start < end:
            xml = ElementTree.fromstring(raw[start:end + len(b"</hierarchy>")])
            break
        if attempt == 2:
            raise ValueError("UI hierarchy unavailable")
        if not foreground_game():
            return {"state": "game_foreground_changed"}
    state, bounds = layout(xml)
    if bounds is None:
        return {"state": state}
    for attempt in range(2):
        frame = adb("exec-out", "timeout", "12", "screencap", seconds=15)
        try:
            metrics = sample(frame, bounds)
            break
        except IncompleteFrame:
            if attempt:
                raise
            if not foreground_game():
                return {"state": "game_foreground_changed"}
    if not foreground_game():
        return {"state": "game_foreground_changed"}
    return {"state": state, **metrics}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial", choices=["127.0.0.1:15653", "127.0.0.1:15654", "127.0.0.1:15655"])
    try:
        print(json.dumps(check(parser.parse_args().serial)))
    except (OSError, subprocess.SubprocessError, ValueError, ElementTree.ParseError) as exc:
        sys.exit("Unable to measure the login panel: " + type(exc).__name__)
