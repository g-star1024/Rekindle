#!/usr/bin/env python3
"""Check unresolved ELF symbols across an isolated Android 11 guest EGL set.

This is intentionally offline: it reads only the supplied .so files and never
mounts or modifies a guest image.  A linker failure in one dependency can be
reported by Android as a generic "couldn't find an OpenGL ES implementation",
so this check must run before an injected candidate is booted.
"""

from __future__ import annotations

import argparse
import re
import subprocess
from pathlib import Path


def readelf(binary: str, path: Path) -> list[str]:
    result = subprocess.run(
        [binary, "-Ws", str(path)], check=True, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return result.stdout.splitlines()


def symbols(binary: str, path: Path) -> tuple[set[str], set[str]]:
    defined: set[str] = set()
    undefined: set[str] = set()
    for line in readelf(binary, path):
        fields = line.split()
        if len(fields) < 8 or not re.fullmatch(r"\d+", fields[0]):
            continue
        name = fields[-1]
        if not name or name == "UND":
            continue
        ndx = fields[6]
        if ndx == "UND":
            undefined.add(name)
        else:
            defined.add(name)
    return defined, undefined


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--llvm-readelf", required=True)
    parser.add_argument("libraries", nargs="+", type=Path)
    args = parser.parse_args()

    all_defined: set[str] = set()
    pending: dict[Path, set[str]] = {}
    for library in args.libraries:
        defined, undefined = symbols(args.llvm_readelf, library)
        all_defined |= defined
        pending[library] = undefined

    failures = 0
    for library, undefined in pending.items():
        unresolved = sorted(undefined - all_defined)
        if unresolved:
            failures += len(unresolved)
            print(f"{library}: unresolved={len(unresolved)}")
            for name in unresolved[:20]:
                print(f"  {name}")
            if len(unresolved) > 20:
                print(f"  ... {len(unresolved) - 20} more")
        else:
            print(f"{library}: closure-ok")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
