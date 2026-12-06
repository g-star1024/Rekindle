#!/usr/bin/env python3
"""从原始 Android 11 FCM5 派生 Rekindle 6.1.190 内核兼容声明。"""

import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SOURCE_VERSION = "5.4.42"
TARGET_VERSION = "6.1.190"


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit(f"用法: {sys.argv[0]} <原始 compatibility_matrix.5.xml> <输出.xml>")
    source, output = map(Path, sys.argv[1:])
    text = source.read_text()
    if f'<kernel version="{TARGET_VERSION}"' in text:
        raise SystemExit("FAIL: 输入已包含 6.1.190，拒绝重复追加")
    pattern = re.compile(
        rf'    <kernel version="{re.escape(SOURCE_VERSION)}" level="5">.*?\n    </kernel>\n',
        re.DOTALL,
    )
    blocks = pattern.findall(text)
    if len(blocks) != 9:
        raise SystemExit(f"FAIL: 预期 9 个 FCM5 5.4 条目，实际 {len(blocks)}")
    additions = "".join(
        block.replace(f'version="{SOURCE_VERSION}"', f'version="{TARGET_VERSION}"', 1)
        for block in blocks
    )
    marker = "</compatibility-matrix>"
    if text.count(marker) != 1:
        raise SystemExit("FAIL: compatibility-matrix 结束标记异常")
    patched = text.replace(marker, additions + marker)
    ET.fromstring(patched)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(patched)
    print(f"已生成 {output}：保留原条目，新增 {len(blocks)} 个 {TARGET_VERSION} 条目")


if __name__ == "__main__":
    main()
