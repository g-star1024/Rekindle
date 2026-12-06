#!/usr/bin/env python3
"""Convert NDK libc++ mangled names to Android 11 platform libc++ names.

The Android 11 system libraries export std::__1, while the current NDK emits
std::__ndk1.  This tool rewrites complete NUL-terminated entries only in the
ELF dynamic string table, preserving every table offset and padding the unused
tail with zeros.
"""

import argparse
import struct
from pathlib import Path


def dynstr_bounds(blob: bytes) -> tuple[int, int]:
    if blob[:4] != b"\x7fELF" or blob[5] != 1:
        raise ValueError("expected a little-endian ELF")
    if blob[4] == 1:
        shoff = struct.unpack_from("<I", blob, 0x20)[0]
        shentsize = struct.unpack_from("<H", blob, 0x2E)[0]
        shnum = struct.unpack_from("<H", blob, 0x30)[0]
        shstrndx = struct.unpack_from("<H", blob, 0x32)[0]
        section_bounds = "<II"
        section_bounds_offset = 0x10
    elif blob[4] == 2:
        shoff = struct.unpack_from("<Q", blob, 0x28)[0]
        shentsize = struct.unpack_from("<H", blob, 0x3A)[0]
        shnum = struct.unpack_from("<H", blob, 0x3C)[0]
        shstrndx = struct.unpack_from("<H", blob, 0x3E)[0]
        section_bounds = "<QQ"
        section_bounds_offset = 0x18
    else:
        raise ValueError("expected a 32-bit or 64-bit ELF")
    shstr = shoff + shstrndx * shentsize
    names_offset, names_size = struct.unpack_from(section_bounds, blob, shstr + section_bounds_offset)
    names = blob[names_offset:names_offset + names_size]
    for index in range(shnum):
        offset = shoff + index * shentsize
        name_offset = struct.unpack_from("<I", blob, offset)[0]
        name = names[name_offset:names.find(b"\0", name_offset)].decode()
        if name == ".dynstr":
            section_offset, section_size = struct.unpack_from(section_bounds, blob, offset + section_bounds_offset)
            return section_offset, section_size
    raise ValueError("ELF has no .dynstr section")


def patch(path: Path) -> int:
    blob = bytearray(path.read_bytes())
    start, size = dynstr_bounds(blob)
    table = bytes(blob[start:start + size])
    changes = 0
    cursor = 0
    while cursor < len(table):
        end = table.find(b"\0", cursor)
        if end < 0:
            break
        value = table[cursor:end]
        replacement = value.replace(b"St6__ndk1", b"St3__1")
        replacement = replacement.replace(b"libc++_shared.so", b"libc++.so")
        if replacement != value:
            if len(replacement) > len(value):
                raise ValueError("unexpected ABI replacement growth")
            position = start + cursor
            blob[position:position + len(replacement)] = replacement
            blob[position + len(replacement):start + end] = b"\0" * (len(value) - len(replacement))
            changes += 1
        cursor = end + 1
    path.write_bytes(blob)
    return changes


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("library", type=Path)
    arguments = parser.parse_args()
    print(f"{arguments.library}: patched {patch(arguments.library)} dynamic ABI symbols")
