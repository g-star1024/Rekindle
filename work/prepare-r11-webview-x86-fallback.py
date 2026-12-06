#!/usr/bin/env python3
"""Prepare an offline Android 11 vendor copy with a selected x86 graphics driver."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def command(name):
    path = shutil.which(name)
    if path:
        return path
    for root in (Path("/usr/local/opt"), Path("/opt/homebrew/opt")):
        path = root / "e2fsprogs/sbin" / name
        if path.is_file():
            return str(path)
    raise SystemExit(f"{name} is required")


def prepare(source, destination, window_hal=None, abi="x86", encoder=None):
    if abi not in ("x86", "x86_64") or (encoder and not window_hal):
        raise ValueError("An encoder requires an emulation window HAL and a supported ABI")
    library_dir = "/lib64" if abi == "x86_64" else "/lib"
    elf_class, machine = (2, 62) if abi == "x86_64" else (1, 3)
    if destination.exists() or destination.is_symlink():
        raise SystemExit(f"Destination already exists: {destination}")
    open_files = subprocess.run(["lsof", "-t", str(source)], capture_output=True)
    if open_files.returncode != 1 or open_files.stderr:
        raise SystemExit("The source must be an offline Android 11 vendor image")

    debugfs, e2fsck = command("debugfs"), command("e2fsck")
    with tempfile.TemporaryDirectory(dir=destination.parent) as directory:
        staging = Path(directory).absolute()
        image = staging / "vendor.raw"
        for path, name in ((window_hal, "window.so"), (encoder, "encoder.so")):
            if path:
                library = path.read_bytes()
                if not (library.startswith(b"\x7fELF" + bytes((elf_class, 1)))
                        and library[16:20] == bytes((3, 0, machine, 0))):
                    raise ValueError(f"Expected a {abi} ELF shared library for {name}")
                (staging / name).write_bytes(library)
        subprocess.run(["cp", "-c", str(source), str(image)], check=True)

        def debug(instruction, write=False):
            args = [debugfs] + (["-w"] if write else []) + ["-R", instruction, str(image)]
            result = subprocess.run(args, cwd=staging, capture_output=True, text=True, check=True)
            errors = [line for line in result.stderr.splitlines() if not line.startswith("debugfs ")]
            if errors:
                raise RuntimeError("\n".join(errors))
            return result.stdout

        def check():
            return subprocess.run([e2fsck, "-fn", str(image)], stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True, env={**os.environ, "LC_ALL": "C"})

        def inode(path):
            stat = debug("stat " + path)
            return (int(re.search(r"Inode:\s+(\d+)", stat)[1]),
                    int(re.search(r"Links:\s+(\d+)", stat)[1]))

        def install(entry, name, label_source):
            debug(f"write {name} {entry}", write=True)
            debug(f"set_inode_field {entry} mode 0100644", write=True)
            debug(f"set_inode_field {entry} uid 0", write=True)
            debug(f"set_inode_field {entry} gid 0", write=True)
            debug(f"ea_get -f vendor-label {label_source} security.selinux")
            debug(f"ea_set -f vendor-label {entry} security.selinux", write=True)
            debug(f"ea_get -f installed-label {entry} security.selinux")
            debug(f"dump {entry} installed.so")
            if ((staging / "installed.so").read_bytes() != (staging / name).read_bytes() or
                (staging / "installed-label").read_bytes() != (staging / "vendor-label").read_bytes()):
                raise RuntimeError(f"Installed library or SELinux label differs for {entry}")

        before = check()
        if before.returncode == 4 and "Unattached inode 662\n" in before.stdout:
            # The retained 15652 vendor image has one allocated file without a name.
            # Reconnect it on the private copy and verify the whole filesystem.
            debug("ln <662> /lost+found/#662", write=True)
            before = check()
        if before.returncode:
            raise RuntimeError(before.stdout)

        for lib in ("libEGL", "libGLESv1_CM", "libGLESv2"):
            entry = library_dir + "/egl/" + lib + "_gfxstream.so"
            driver = library_dir + "/egl/" + lib + ("_emulation.so" if window_hal else "_swiftshader.so")
            backup = entry + ".native-zink"
            previous = inode(entry)
            target, links = inode(driver)
            if previous[0] == target:
                raise RuntimeError(f"Selected {abi} driver is already active for {lib}")
            # debugfs ln/unlink change directory entries but do not update the link count.
            debug(f"ln {entry} {backup}", write=True)
            debug(f"unlink {entry}", write=True)
            if window_hal and lib == "libEGL":
                install(entry, "window.so", driver)
            else:
                debug(f"ln {driver} {entry}", write=True)
                debug(f"set_inode_field {driver} links_count {links + 1}", write=True)
                if inode(entry) != (target, links + 1):
                    raise RuntimeError(f"Driver entry verification failed for {lib}")
            if inode(backup) != previous:
                raise RuntimeError(f"Driver entry verification failed for {lib}")

        if encoder:
            entry = library_dir + "/libGLESv2_enc.so"
            backup = entry + ".original"
            previous = inode(entry)
            debug(f"ln {entry} {backup}", write=True)
            debug(f"unlink {entry}", write=True)
            install(entry, "encoder.so", backup)
            if inode(backup) != previous:
                raise RuntimeError("Original encoder verification failed")

        after = check()
        if after.returncode:
            raise RuntimeError(after.stdout)
        # Publication is atomic and will fail if a concurrent run created the destination.
        os.link(image, destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--window-hal", type=Path,
                        help="use the corrected emulation EGL library and hardware GLES driver")
    parser.add_argument("--abi", choices=("x86", "x86_64"), default="x86")
    parser.add_argument("--encoder", type=Path, help="matching emulation GLES encoder")
    args = parser.parse_args()
    prepare(args.source.resolve(strict=True), args.destination.absolute(), args.window_hal,
            args.abi, args.encoder)
