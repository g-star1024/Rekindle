#!/usr/bin/env python3
"""Prepare the self-contained Android 11 gfxstream runtime without starting a VM."""

from __future__ import annotations

import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess

REPO = Path(__file__).resolve().parent.parent
QEMU_BUILD = Path(os.environ.get("QEMU_GFX_BUILD", "/tmp/qemu-src/build-gfx"))
RUTABAGA = Path(os.environ.get("RUTABAGA_GFX", "/tmp/gfxstream-host/prefix/lib/librutabaga_gfx_ffi.dylib"))
SDL3 = Path(os.environ.get("SDL3_LIBRARY", "/usr/local/opt/sdl3/lib/libSDL3.dylib"))
VULKAN_LOADER = Path(os.environ.get("VULKAN_LOADER", "/usr/local/opt/vulkan-loader/lib/libvulkan.1.dylib"))
MOLTEN_VK = Path(os.environ.get("MOLTEN_VK_LIBRARY", "/usr/local/opt/molten-vk/lib/libMoltenVK.dylib"))
MOLTEN_VK_ICD = Path(os.environ.get("MOLTEN_VK_ICD", "/usr/local/opt/molten-vk/etc/vulkan/icd.d/MoltenVK_icd.json"))
ANGLE_DIR = REPO / "tools/qemu/lib"
ANGLE_NAMES = ("libEGL.dylib", "libGLESv2.dylib", "libGLESv1_CM.dylib")
TOOL_DIR = REPO / "tools/qemu-gfxstream"
BIN_DIR = TOOL_DIR / "bin"
LIB_DIR = TOOL_DIR / "lib"
VULKAN_DIR = BIN_DIR / "lib64/vulkan"
RUNTIME_DIR = REPO / "images/runtime/api30"
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
RUNTIME_NAMES = (
    "ramdisk-rekindle.img",
    "system-work.img",
    "vendor-work.img",
    "product.img",
    "system_ext-work.img",
    "userdata-rekindle.img",
)


def run(*args: str) -> str:
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(8 * 1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def copy_file(source: Path, destination: Path) -> None:
    if not source.is_file():
        raise FileNotFoundError(source)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        destination.chmod(destination.stat().st_mode | stat.S_IWUSR)
    shutil.copy2(source, destination)
    destination.chmod(destination.stat().st_mode | stat.S_IWUSR)


def write_text(path: Path, content: str) -> None:
    if path.exists():
        path.chmod(path.stat().st_mode | stat.S_IWUSR)
    path.write_text(content)


def otool_dependencies(path: Path) -> list[str]:
    result = []
    for line in run("otool", "-L", str(path)).splitlines():
        line = line.strip()
        if "(compatibility version" in line:
            result.append(line.split(" (compatibility version", 1)[0])
    return result


def rpaths(path: Path) -> list[str]:
    lines = run("otool", "-l", str(path)).splitlines()
    result = []
    for index, line in enumerate(lines):
        if line.strip() == "cmd LC_RPATH":
            for following in lines[index + 1:index + 5]:
                following = following.strip()
                if following.startswith("path "):
                    result.append(following[5:].split(" (offset ", 1)[0])
                    break
    return result


def resolve_dependency(dependency: str, owner: Path) -> Path | None:
    if dependency.startswith(SYSTEM_PREFIXES):
        return None
    if dependency.startswith("/"):
        return Path(dependency)
    if dependency.startswith("@loader_path/"):
        return owner.parent / dependency.removeprefix("@loader_path/")
    if dependency.startswith("@executable_path/"):
        return QEMU_BUILD / dependency.removeprefix("@executable_path/")
    if dependency.startswith("@rpath/"):
        suffix = dependency.removeprefix("@rpath/")
        if suffix == owner.name:
            return owner
        for rpath in rpaths(owner):
            if rpath.startswith("@loader_path/"):
                base = owner.parent / rpath.removeprefix("@loader_path/")
            elif rpath.startswith("@executable_path/"):
                base = QEMU_BUILD / rpath.removeprefix("@executable_path/")
            else:
                base = Path(rpath)
            candidate = base / suffix
            if candidate.exists():
                return candidate.resolve()
    raise RuntimeError(f"Cannot resolve {dependency!r} referenced by {owner}")


def bundle_macho() -> dict[str, str]:
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    LIB_DIR.mkdir(parents=True, exist_ok=True)
    queue: list[tuple[Path, Path]] = []
    for name in ("qemu-system-x86_64", "qemu-img"):
        source = QEMU_BUILD / name
        destination = BIN_DIR / name
        copy_file(source, destination)
        queue.append((source.resolve(), destination))
    rutabaga_destination = LIB_DIR / RUTABAGA.name
    copy_file(RUTABAGA, rutabaga_destination)
    queue.append((RUTABAGA.resolve(), rutabaga_destination))
    # sdl2-compat discovers SDL3 with dlopen, so otool cannot discover this dependency.
    sdl3_destination = LIB_DIR / "libSDL3.dylib"
    copy_file(SDL3, sdl3_destination)
    queue.append((SDL3.resolve(), sdl3_destination))
    # gfxstream discovers ANGLE and Vulkan with dlopen, so otool cannot discover them.
    for name in ANGLE_NAMES:
        source = ANGLE_DIR / name
        destination = LIB_DIR / name
        copy_file(source, destination)
        queue.append((source.resolve(), destination))
    # Keep the exact Vulkan layout QEMU probes.
    for source, name in ((VULKAN_LOADER, "libvulkan.dylib"), (MOLTEN_VK, "libMoltenVK.dylib")):
        destination = VULKAN_DIR / name
        copy_file(source, destination)
        queue.append((source.resolve(), destination))

    owners: dict[Path, Path] = {destination: source for source, destination in queue}
    destinations = {source: destination for source, destination in queue}
    rewrites: dict[Path, dict[str, str]] = {}
    processed: set[Path] = set()
    while queue:
        source, destination = queue.pop(0)
        if destination in processed:
            continue
        processed.add(destination)
        changes: dict[str, str] = {}
        for dependency in otool_dependencies(source):
            dependency_source = resolve_dependency(dependency, source)
            if dependency_source is None:
                continue
            dependency_source = dependency_source.resolve()
            dependency_destination = destinations.get(dependency_source)
            if dependency_destination is None:
                dependency_destination = LIB_DIR / dependency_source.name
                # Keep one implementation per SONAME; loading two GLib copies deadlocks QEMU.
                if dependency_destination not in owners:
                    copy_file(dependency_source, dependency_destination)
                    owners[dependency_destination] = dependency_source
                    queue.append((dependency_source, dependency_destination))
                destinations[dependency_source] = dependency_destination
            changes[dependency] = f"@rpath/{dependency_destination.name}"
        rewrites[destination] = changes

    for destination, source in owners.items():
        destination.chmod(destination.stat().st_mode | stat.S_IWUSR)
        command = ["install_name_tool"]
        for old, new in rewrites.get(destination, {}).items():
            if old != new:
                command.extend(("-change", old, new))
        if destination.parent in (LIB_DIR, VULKAN_DIR):
            command.extend(("-id", f"@rpath/{destination.name}"))
        for rpath in dict.fromkeys(rpaths(destination)):
            command.extend(("-delete_rpath", rpath))
        local_rpath = "@executable_path/../lib" if destination.parent == BIN_DIR else "@loader_path"
        command.extend(("-add_rpath", local_rpath, str(destination)))
        if len(command) > 1:
            subprocess.run(command, check=True)

    entitlements = TOOL_DIR / "entitlements.plist"
    write_text(entitlements,
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>'
        '<key>com.apple.security.hypervisor</key><true/>'
        '</dict></plist>\n'
    )
    for destination in owners:
        command = ["codesign", "--force", "--sign", "-"]
        if destination.name == "qemu-system-x86_64":
            command.extend(("--entitlements", str(entitlements)))
        command.append(str(destination))
        subprocess.run(command, check=True, stdout=subprocess.DEVNULL)

    for destination in owners:
        for dependency in otool_dependencies(destination):
            if dependency.startswith(SYSTEM_PREFIXES):
                continue
            if not dependency.startswith("@rpath/"):
                raise RuntimeError(f"Non-bundle dependency in {destination}: {dependency}")
            dependency_name = dependency.removeprefix("@rpath/")
            candidates = [LIB_DIR / dependency_name]
            if destination.parent == VULKAN_DIR:
                candidates.insert(0, VULKAN_DIR / dependency_name)
            if not any(candidate.is_file() for candidate in candidates):
                raise RuntimeError(f"Missing bundled dependency in {destination}: {dependency}")
        expected_rpath = "@executable_path/../lib" if destination.parent == BIN_DIR else "@loader_path"
        if rpaths(destination) != [expected_rpath]:
            raise RuntimeError(f"Unexpected rpaths in {destination}: {rpaths(destination)}")
        subprocess.run(["codesign", "--verify", "--strict", str(destination)], check=True)
    return {str(path.relative_to(REPO)): sha256(path) for path in sorted(owners)}


def smoke_angle() -> None:
    for name in ANGLE_NAMES:
        try:
            ctypes.CDLL(str(LIB_DIR / name))
        except OSError as error:
            raise RuntimeError(f"Bundled ANGLE dlopen failed for {name}: {error}") from error


def smoke_vulkan(icd_path: Path) -> None:
    """Load only the bundled loader/ICD and create a real Vulkan instance."""
    os.environ["VK_ICD_FILENAMES"] = str(icd_path)
    os.environ["MVK_CONFIG_USE_MTLHEAP"] = "2"
    loader = ctypes.CDLL(str(VULKAN_DIR / "libvulkan.dylib"))

    class VkApplicationInfo(ctypes.Structure):
        _fields_ = [
            ("sType", ctypes.c_uint32), ("pNext", ctypes.c_void_p),
            ("pApplicationName", ctypes.c_char_p), ("applicationVersion", ctypes.c_uint32),
            ("pEngineName", ctypes.c_char_p), ("engineVersion", ctypes.c_uint32),
            ("apiVersion", ctypes.c_uint32),
        ]

    class VkInstanceCreateInfo(ctypes.Structure):
        _fields_ = [
            ("sType", ctypes.c_uint32), ("pNext", ctypes.c_void_p), ("flags", ctypes.c_uint32),
            ("pApplicationInfo", ctypes.POINTER(VkApplicationInfo)),
            ("enabledLayerCount", ctypes.c_uint32), ("ppEnabledLayerNames", ctypes.POINTER(ctypes.c_char_p)),
            ("enabledExtensionCount", ctypes.c_uint32), ("ppEnabledExtensionNames", ctypes.POINTER(ctypes.c_char_p)),
        ]

    app = VkApplicationInfo(sType=0, apiVersion=1 << 22)
    extensions = (ctypes.c_char_p * 1)(b"VK_KHR_portability_enumeration")
    create_info = VkInstanceCreateInfo(
        sType=1,
        flags=1,  # VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR
        pApplicationInfo=ctypes.pointer(app),
        enabledExtensionCount=1,
        ppEnabledExtensionNames=extensions,
    )
    instance = ctypes.c_void_p()
    loader.vkCreateInstance.argtypes = [ctypes.POINTER(VkInstanceCreateInfo), ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    loader.vkCreateInstance.restype = ctypes.c_int32
    result = loader.vkCreateInstance(ctypes.byref(create_info), None, ctypes.byref(instance))
    if result != 0:
        raise RuntimeError(f"Bundled Vulkan vkCreateInstance failed: {result}")
    try:
        count = ctypes.c_uint32()
        loader.vkEnumeratePhysicalDevices.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32), ctypes.c_void_p]
        loader.vkEnumeratePhysicalDevices.restype = ctypes.c_int32
        result = loader.vkEnumeratePhysicalDevices(instance, ctypes.byref(count), None)
        if result != 0 or count.value == 0:
            raise RuntimeError(f"Bundled Vulkan found no physical device: result={result}, count={count.value}")
    finally:
        loader.vkDestroyInstance.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        loader.vkDestroyInstance(instance, None)


def main() -> None:
    for directory in (TOOL_DIR, RUNTIME_DIR):
        directory.mkdir(parents=True, exist_ok=True)
    hashes = bundle_macho()
    smoke_angle()
    icd = json.loads(MOLTEN_VK_ICD.read_text())
    icd["ICD"]["library_path"] = "./libMoltenVK.dylib"
    icd_path = VULKAN_DIR / "MoltenVK_icd.json"
    write_text(icd_path, json.dumps(icd, indent=2) + "\n")
    icd_path.chmod(0o444)
    hashes[str(icd_path.relative_to(REPO))] = sha256(icd_path)
    smoke_vulkan(icd_path)

    firmware_source = REPO / "tools/qemu/share/qemu"
    firmware_destination = TOOL_DIR / "share/qemu"
    for source in firmware_source.rglob("*"):
        if source.is_file():
            destination = firmware_destination / source.relative_to(firmware_source)
            copy_file(source, destination)
            destination.chmod(0o444)

    kernel_source = REPO / "kernel/bzImage-6.1.190-rekindle"
    kernel_destination = RUNTIME_DIR / kernel_source.name
    copy_file(kernel_source, kernel_destination)
    for name in RUNTIME_NAMES:
        path = RUNTIME_DIR / name
        if not path.is_file():
            raise FileNotFoundError(path)
        hashes[str(path.relative_to(REPO))] = sha256(path)
        path.chmod(0o444)
    hashes[str(kernel_destination.relative_to(REPO))] = sha256(kernel_destination)
    kernel_destination.chmod(0o444)

    for path in sorted(BIN_DIR.iterdir()):
        path.chmod(0o555)
    for path in sorted(LIB_DIR.iterdir()):
        path.chmod(0o555)
    for path in sorted(VULKAN_DIR.glob("*.dylib")):
        path.chmod(0o555)
    entitlements = TOOL_DIR / "entitlements.plist"
    entitlements.chmod(0o444)
    hashes[str(entitlements.relative_to(REPO))] = sha256(entitlements)

    provenance = {
        "schema": 1,
        "scope": "Android 11 API 30 gfxstream assets; static/no-VM preparation only",
        "validation_claim": "Bundle load paths, signatures, ANGLE dlopen, and a real host Vulkan instance/physical-device smoke verified; no Android VM or GFX-01/GFX-02 acceptance claim",
        "source_rebuild": {
            "status": "blocked_missing_source_and_build_metadata",
            "missing": [
                path for path in (
                    "/tmp/qemu-src/meson.build",
                    "/tmp/qemu-src/build-gfx/build.ninja",
                    "/tmp/gfxstream-host/rutabaga_gfx-repo/meson.build",
                    "/tmp/gfxstream-host/rutabaga_gfx-repo/build-rekindle/build.ninja",
                ) if not Path(path).exists()
            ],
        },
        "sources": {
            "qemu_system": str(QEMU_BUILD / "qemu-system-x86_64"),
            "qemu_img": str(QEMU_BUILD / "qemu-img"),
            "rutabaga": str(RUTABAGA),
            "sdl3_for_sdl2_compat": str(SDL3),
            "vulkan_loader_for_gfxstream_dlopen": str(VULKAN_LOADER),
            "moltenvk_for_gfxstream_dlopen": str(MOLTEN_VK),
            "angle_for_gfxstream_dlopen": str(ANGLE_DIR),
            "moltenvk_icd_template": str(MOLTEN_VK_ICD),
            "firmware": str(firmware_source.relative_to(REPO)),
            "kernel": str(kernel_source.relative_to(REPO)),
            "raw_backing_and_ramdisk": "pre-existing images/runtime/api30 files; verified in place",
        },
        "sha256": hashes,
    }
    manifest = TOOL_DIR / "provenance.json"
    write_text(manifest, json.dumps(provenance, indent=2, ensure_ascii=False) + "\n")
    manifest.chmod(0o444)
    print(f"Prepared self-contained Android 11 assets in {TOOL_DIR}")
    print(f"Runtime kernel and six existing images verified in {RUNTIME_DIR}")


if __name__ == "__main__":
    main()
