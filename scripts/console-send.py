#!/usr/bin/env python3
"""console-send.py — HMP sendkey 控制台打字工具（无头 VM 远程驱动客系统）

单条 nc -U 连接流式写入 monitor sock，逐键 0.09s。
用法：
  console-send.py key alt-f1            # 单键/组合键
  console-send.py type "svc wifi enable"  # 打字（不回车）
  console-send.py run  "svc wifi enable"  # 打字 + 回车
  console-send.py resume-net            # 预置：断网恢复一条龙（alt-f1 → wifi enable →
                                        #   stop/start adbd → alt-f7），随后 host 自行 adb connect
环境变量 MON_SOCK 可覆盖 monitor sock 路径（默认 <repo>/images/m1-monitor.sock）。
"""
import os
import socket
import sys
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOCK = os.environ.get("MON_SOCK", os.path.join(REPO, "images", "m1-monitor.sock"))

KEYMAP = {
    " ": "spc", ".": "dot", "/": "slash", ";": "semicolon",
    "-": "minus", "_": "shift-minus", ":": "shift-semicolon",
    "=": "equal", ",": "comma",
    ">": "shift-dot", "<": "shift-comma", "|": "shift-backslash",
    "*": "shift-8", "?": "shift-slash", "'": "apostrophe",
}


class Monitor:
    """单连接复用，流式发 sendkey。"""

    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(path)
        self.s.settimeout(2)
        time.sleep(0.3)
        self._drain()

    def _drain(self):
        try:
            while self.s.recv(4096):
                pass
        except socket.timeout:
            pass

    def cmd(self, line):
        self.s.sendall((line + "\n").encode())
        time.sleep(0.05)

    def key(self, name, hold=0.09):
        self.cmd(f"sendkey {name}")
        time.sleep(hold)

    def type_str(self, text, interval=0.09):
        for ch in text:
            if ch.isupper():
                name = "shift-" + ch.lower()
            elif ch.isalnum():
                name = ch
            elif ch in KEYMAP:
                name = KEYMAP[ch]
            else:
                raise ValueError(f"无键名映射: {ch!r}（请在 KEYMAP 补充）")
            self.key(name, interval)

    def run_line(self, text, enter_delay=0.6):
        self.type_str(text)
        self.key("ret")
        time.sleep(enter_delay)


def resume_net(m):
    """断网冷却后的恢复一条龙。控制台每条命令执行需时间，节奏已按四轮实证调校。"""
    m.key("alt-f1", hold=1.0)            # 进控制台
    m.run_line("svc wifi enable", 4.0)   # Wi-Fi 起 + DHCP
    m.run_line("stop adbd", 1.5)
    m.run_line("start adbd", 2.5)        # adbd 重绑 0.0.0.0:5555
    m.key("alt-f7", hold=0.5)            # 回 GUI


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    op = sys.argv[1]
    m = Monitor(SOCK)
    if op == "key":
        m.key(sys.argv[2], hold=0.5)
    elif op == "type":
        m.type_str(sys.argv[2])
    elif op == "run":
        m.run_line(sys.argv[2], enter_delay=float(sys.argv[3]) if len(sys.argv) > 3 else 0.6)
    elif op == "resume-net":
        resume_net(m)
    else:
        print(f"未知操作: {op}")
        sys.exit(2)
    print("OK")


if __name__ == "__main__":
    main()
