#!/usr/bin/env python3
"""用最终 .config 核验指定 FCM 矩阵的精确内核版本块。"""

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def load_config(path):
    values = {}
    for line in Path(path).read_text().splitlines():
        match = re.match(r"^(CONFIG_[A-Z0-9_]+)=(.*)$", line)
        if match:
            value = match.group(2)
            if len(value) >= 2 and value[0] == value[-1] == '"':
                value = value[1:-1]
            values[match.group(1)] = value
            continue
        match = re.match(r"^# (CONFIG_[A-Z0-9_]+) is not set$", line)
        if match:
            values[match.group(1)] = "n"
    return values


def xml_config(node):
    return (
        node.findtext("key", default="").strip(),
        node.findtext("value", default="").strip(),
    )


def actual_or_absent(values, key):
    return values.get(key, "absent")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, help="最终内核 .config")
    parser.add_argument("--matrix", required=True, help="原始 compatibility_matrix XML")
    parser.add_argument("--kernel-version", default="6.1.190")
    parser.add_argument("--level", default="5")
    args = parser.parse_args()

    values = load_config(args.config)
    root = ET.parse(args.matrix).getroot()
    indexed_kernels = list(enumerate(root.findall("kernel")))
    selected = [
        (index, kernel)
        for index, kernel in indexed_kernels
        if kernel.get("version") == args.kernel_version
        and kernel.get("level") == args.level
    ]
    if not selected:
        raise SystemExit(
            f"FCM5: 矩阵中找不到 version={args.kernel_version} level={args.level} 的 kernel 块"
        )
    if sum(not kernel.findall("./conditions/config") for _, kernel in selected) != 1:
        raise SystemExit("FCM5: 精确版本的无条件基础块数量不是 1，拒绝猜测适用矩阵")

    failures = []
    checks = 0
    active_blocks = 0
    for index, kernel in selected:
        conditions = [xml_config(node) for node in kernel.findall("./conditions/config")]
        condition_results = []
        for key, expected in conditions:
            actual = values.get(key, "n" if expected == "n" else "absent")
            condition_results.append(actual == expected)
        if conditions and not all(condition_results):
            continue

        active_blocks += 1
        requirements = [xml_config(node) for node in kernel.findall("config")]
        block_failures = []
        for key, expected in requirements:
            checks += 1
            if not key.startswith("CONFIG_"):
                block_failures.append(
                    f"{key}: 矩阵专用键 expected={expected}，不能伪造成内核配置；"
                    "必须使对应条件块未激活并交由原生 libvintf 复核"
                )
                continue
            actual = actual_or_absent(values, key)
            passed = actual in ("n", "absent") if expected == "n" else actual == expected
            if not passed:
                block_failures.append(f"{key}: expected={expected}, actual={actual}")

        condition_text = ", ".join(f"{key}={value}" for key, value in conditions) or "unconditional"
        print(
            f"[FCM5] block {index}: {condition_text}; "
            f"requirements={len(requirements)}, failures={len(block_failures)}"
        )
        failures.extend(f"block {index}: {failure}" for failure in block_failures)

    if failures:
        print(f"FCM5 FAILED: {len(failures)} failures in {active_blocks} active blocks", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1

    print(f"FCM5 PASS: {checks} requirements in {active_blocks} active blocks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
