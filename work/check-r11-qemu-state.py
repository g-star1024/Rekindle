#!/usr/bin/env python3
"""Read QEMU's run state from the socket belonging to the supplied macOS process."""

import json
import os
from pathlib import Path
import socket
import sys


def state(socket_name, expected_pid):
    if sys.platform != "darwin" or expected_pid <= 0:
        return "unknown"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(1.5)
        client.connect(socket_name)
        # Darwin sys/un.h: SOL_LOCAL, LOCAL_PEERPID. Compare to the owner of the ADB port.
        if client.getsockopt(0, 2) != expected_pid:
            return "unknown"
        with client.makefile("rwb") as stream:
            if "QMP" not in json.loads(stream.readline(65536)):
                return "unknown"
            for command in ("qmp_capabilities", "query-status"):
                request = json.dumps({"execute": command, "id": command}) + "\n"
                stream.write(request.encode())
                stream.flush()
                for _ in range(16):
                    reply = json.loads(stream.readline(65536))
                    if reply.get("id") == command:
                        break
                else:
                    return "unknown"
                if "return" not in reply:
                    return "unknown"
            return reply["return"].get("status", "unknown")


if __name__ == "__main__":
    try:
        path = Path(sys.argv[1])
        # A macOS Unix socket address can be shorter than its enclosing bundle path.
        os.chdir(path.parent)
        print(state(path.name, int(sys.argv[2])))
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        print("unknown")
