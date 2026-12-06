#!/usr/bin/env python3
"""serial-bridge.py — 双向 serial 桥（QEMU unix serial ↔ 日志文件 + FIFO 命令通道）

QEMU `-serial unix:m1-serial.sock,server=on,wait=off` 只接受单客户端，本桥常驻：
  guest 输出 → 追加写 images/m1-serial.log
  images/m1-serial.in (FIFO) → 写入 guest shell

用法：
  nohup python3 scripts/serial-bridge.py >/dev/null 2>&1 &   # 常驻（flock 防重）
  echo "stop adbd" > images/m1-serial.in                     # 向 guest shell 发命令
  tail -f images/m1-serial.log                               # 读 guest 输出

QEMU 重启后 socket 重建，桥自动重连，无需重启本进程。
"""
import fcntl
import os
import select
import socket
import sys
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IMG = os.path.join(REPO, "images")
SOCK = os.path.join(IMG, "m1-serial.sock")
LOG = os.path.join(IMG, "m1-serial.log")
FIFO = os.path.join(IMG, "m1-serial.in")
LOCK = os.path.join(IMG, "m1-serial-bridge.lock")


def single_instance():
    fd = os.open(LOCK, os.O_CREAT | os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit("serial-bridge 已在运行")
    return fd


def connect():
    while True:
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(SOCK)
            return s
        except OSError:
            time.sleep(1)


def main():
    single_instance()
    os.makedirs(IMG, exist_ok=True)
    if not os.path.exists(FIFO):
        os.mkfifo(FIFO)
    fifo_fd = os.open(FIFO, os.O_RDWR)  # O_RDWR：自身兼作 writer，read 永不 EOF
    while True:
        conn = connect()
        with open(LOG, "ab", buffering=0) as log:
            while True:
                try:
                    r, _, _ = select.select([conn, fifo_fd], [], [], 5)
                except OSError:
                    break
                if fifo_fd in r:
                    try:
                        data = os.read(fifo_fd, 4096)
                    except OSError:
                        data = b""
                    if data:
                        try:
                            conn.sendall(data)
                        except OSError:
                            break
                if conn in r:
                    try:
                        data = conn.recv(4096)
                    except OSError:
                        break
                    if not data:
                        break  # QEMU 关闭 → 外层重连
                    log.write(data)
        conn.close()
        time.sleep(1)


if __name__ == "__main__":
    main()
