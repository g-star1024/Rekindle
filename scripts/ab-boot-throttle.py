#!/usr/bin/env python3
"""booting 降频 A/B 实测：不同 screendump 轮询频率下的冷启动耗时（启动 → sys.boot_completed=1）。

背景（W8 坑固化）：monitor `screendump` 在 QEMU 主循环同步执行，30fps 轮询挤占设备模拟，
冷启动从 20s（W7 无轮询基线）回归到 33s。本脚本以与 App RKFrameSource 完全一致的轮询模型
（HMP unix socket 单客户端、发命令后读至 "(qemu) " 回显、1s 超时重连）复现负载，
对比 30fps / 5fps / 无轮询 三种配置的冷启动耗时。

用法：python3 scripts/ab-boot-throttle.py [轮数]   （默认每组 2 轮，总耗时约 3-4 分钟）
"""
import os
import socket
import subprocess
import sys
import threading
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MON = os.path.join(REPO, "images", "m1-monitor.sock")
PIDFILE = os.path.join(REPO, "images", "m1-qemu.pid")
ADB = os.path.join(REPO, "tools", "platform-tools", "adb")
if not os.path.exists(ADB):
    ADB = "adb"
PPM = "/tmp/rekindle-ab-frame.ppm"
BOOT_TIMEOUT = 120.0


def sh(*args):
    return subprocess.run(args, capture_output=True, text=True).stdout.strip()


def alive_pid():
    try:
        pid = int(open(PIDFILE).read().strip())
        os.kill(pid, 0)
        return pid
    except Exception:
        return None


class Poller:
    """与 RKFrameSource.runLoop 同模型的 screendump 轮询线程。"""

    def __init__(self, fps):
        self.interval = 1.0 / fps
        self.stop = threading.Event()
        self.threads = []

    def _connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(1.0)
        s.connect(MON)
        try:
            s.recv(65536)  # 排空 banner
        except OSError:
            pass
        return s

    def _read_until_prompt(self, s):
        buf = b""
        for _ in range(64):
            d = s.recv(8192)
            if not d:
                return False
            buf += d
            if b"(qemu) " in buf:
                return True
        return False

    def _loop(self):
        s = None
        while not self.stop.is_set():
            t0 = time.time()
            if s is None:
                try:
                    s = self._connect()
                except OSError:
                    time.sleep(0.25)
                    continue
            try:
                s.sendall(f"screendump {PPM}\n".encode())
                ok = self._read_until_prompt(s)
            except OSError:
                ok = False
            if not ok:
                try:
                    s.close()
                except OSError:
                    pass
                s = None
            remain = self.interval - (time.time() - t0)
            if remain > 0:
                self.stop.wait(remain)
        if s is not None:
            try:
                s.close()
            except OSError:
                pass

    def start(self):
        t = threading.Thread(target=self._loop, daemon=True)
        t.start()
        self.threads.append(t)

    def shutdown(self):
        self.stop.set()


def run_once(fps):
    sh("bash", os.path.join(REPO, "scripts", "run.sh"), "boot")
    t0 = time.time()  # 以 QEMU 拉起为起点（run.sh 内 sleep 2 已含在启动窗口，各组一致）
    poller = None
    if fps > 0:
        for _ in range(30):
            if os.path.exists(MON):
                break
            time.sleep(0.1)
        poller = Poller(fps)
        poller.start()
    boot = None
    while time.time() - t0 < BOOT_TIMEOUT:
        sh(ADB, "connect", "127.0.0.1:15555")
        if sh(ADB, "-s", "127.0.0.1:15555", "shell", "getprop", "sys.boot_completed") == "1":
            boot = time.time() - t0
            break
        time.sleep(1)
    if poller:
        poller.shutdown()
    sh("bash", os.path.join(REPO, "scripts", "run.sh"), "stop")
    for _ in range(30):
        if alive_pid() is None:
            break
        time.sleep(0.5)
    time.sleep(2)
    return boot


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 2
    results = {}
    for fps in (30, 5, 0):
        vals = []
        for r in range(rounds):
            b = run_once(fps)
            print(f"fps={fps:<3} round{r + 1}: {b if b else 'TIMEOUT'}", flush=True)
            vals.append(b)
        ok = [v for v in vals if v]
        results[fps] = ok
    print("\n=== 汇总 ===")
    for fps, ok in results.items():
        if ok:
            label = "无轮询(W7 基线)" if fps == 0 else f"{fps}fps 轮询"
            print(f"{label:<16} avg {sum(ok) / len(ok):.1f}s  runs={['%.1f' % v for v in ok]}")
        else:
            print(f"{fps}fps: 全部超时")


if __name__ == "__main__":
    main()
