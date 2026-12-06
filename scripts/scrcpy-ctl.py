#!/usr/bin/env python3
"""scrcpy-ctl.py — scrcpy 纯控制通道一次性会话客户端（video=false, control=true）

每次调用自动：拉起 guest scrcpy server → 等待就绪 → 连接 → 执行动作 → 断开
（server 单会话制：客户端断开即退出，故动作尽量批量传入）。
jar 放在 /system/framework/ 防 360 SDK 清理 /data/local/tmp。

用法：
  scrcpy-ctl.py tap X Y [X Y ...]        依次点击（每点 = down+up，间隔 80ms）
  scrcpy-ctl.py drag X1 Y1 X2 Y2 [ms]    拖拽（滑块验证码用，默认 600ms）
  scrcpy-ctl.py probe                    只握手并打印设备名
协议（scrcpy v2+，INJECT_TOUCH_EVENT type=2，共 32 字节）：
  u8 action | u64be pointer_id | u32be x | u32be y |
  u16be video_w | u16be video_h | u16be pressure | u32be action_button | u32be buttons
"""
import socket
import struct
import subprocess
import sys
import time

ADB = ["adb", "-s", "127.0.0.1:15555"]
JAR = "/system/framework/scrcpy-server.jar"
HOST, PORT = "127.0.0.1", 27183
SCREEN_W, SCREEN_H = 1024, 768
PTR_FINGER = 0xFFFFFFFFFFFFFFFE  # POINTER_ID_GENERIC_FINGER (-2) → toolType=FINGER

ACTION_DOWN, ACTION_UP, ACTION_MOVE = 0, 1, 2

SERVER_CMD = (
    "CLASSPATH={jar} app_process -Djava.class.path={jar} / "
    "com.genymobile.scrcpy.Server 5.0.1 "
    "tunnel_forward=true control=true video=false audio=false "
    "cleanup=false log_level=verbose 2>&1"
).format(jar=JAR)

SERVER_LOG = "/tmp/scrcpy-server-host.log"


def start_server():
    f = open(SERVER_LOG, "w")
    return subprocess.Popen(
        ADB + ["shell", SERVER_CMD],
        stdout=f, stderr=subprocess.STDOUT)


def connect(timeout=15):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            s = socket.create_connection((HOST, PORT), timeout=3)
        except OSError as e:
            last = e
            time.sleep(0.5)
            continue
        # tunnel_forward 握手：1 dummy byte + 64 字节设备名（在首个 socket 上）
        hs = b""
        try:
            while len(hs) < 65:
                chunk = s.recv(65 - len(hs))
                if not chunk:
                    break
                hs += chunk
        except OSError as e:
            last = e
            s.close()
            time.sleep(0.5)
            continue
        if len(hs) == 65:
            name = hs[1:].split(b"\0", 1)[0].decode(errors="replace")
            return s, name
        s.close()
        last = RuntimeError("握手被截断: %r" % hs)
        time.sleep(0.5)
    raise RuntimeError("连接 scrcpy server 失败: %r" % last)


def touch_msg(action, x, y, pressure):
    return struct.pack(
        ">BQIIHHHII", action, PTR_FINGER, int(x), int(y),
        SCREEN_W, SCREEN_H, pressure, 0, 0)


def tap(s, x, y):
    s.sendall(touch_msg(ACTION_DOWN, x, y, 0xFFFF))
    time.sleep(0.08)
    s.sendall(touch_msg(ACTION_UP, x, y, 0))


def drag(s, x1, y1, x2, y2, ms):
    s.sendall(touch_msg(ACTION_DOWN, x1, y1, 0xFFFF))
    steps = max(10, ms // 20)
    for i in range(1, steps + 1):
        t = i / steps
        s.sendall(touch_msg(ACTION_MOVE, x1 + (x2 - x1) * t,
                            y1 + (y2 - y1) * t, 0xFFFF))
        time.sleep(ms / 1000 / steps)
    s.sendall(touch_msg(ACTION_UP, x2, y2, 0))


def main():
    cmd = sys.argv[1]
    server = start_server()
    try:
        s, name = connect()
    except Exception:
        server.terminate()
        raise
    print("connected:", name)
    try:
        if cmd == "probe":
            return
        if cmd == "tap":
            pts = [int(v) for v in sys.argv[2:]]
            assert len(pts) >= 2 and len(pts) % 2 == 0
            for i in range(0, len(pts), 2):
                tap(s, pts[i], pts[i + 1])
                print("tap", pts[i], pts[i + 1])
                time.sleep(0.3)
        elif cmd == "drag":
            x1, y1, x2, y2 = (int(v) for v in sys.argv[2:6])
            ms = int(sys.argv[6]) if len(sys.argv) > 6 else 600
            drag(s, x1, y1, x2, y2, ms)
            print("drag", (x1, y1), "->", (x2, y2), f"{ms}ms")
        elif cmd == "hold":
            x, y, ms = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
            s.sendall(touch_msg(ACTION_DOWN, x, y, 0xFFFF))
            print(f"holding at {(x, y)} for {ms}ms ...")
            time.sleep(ms / 1000)
            s.sendall(touch_msg(ACTION_UP, x, y, 0))
            print("released")
        else:
            sys.exit(__doc__)
    finally:
        s.close()
        server.wait(timeout=10)
        try:
            with open(SERVER_LOG) as f:
                out = f.read().strip()
            if out:
                print("--- server log ---")
                print(out[-3000:])
        except OSError:
            pass


if __name__ == "__main__":
    main()
