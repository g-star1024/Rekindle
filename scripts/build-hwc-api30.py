#!/usr/bin/env python3
"""Reproduce the Android 11 minigbm HWC library and verify its ELF ABI."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile

REPO = Path(__file__).resolve().parent.parent
NDK_DEFAULT = Path.home() / "Library/Android/sdk/ndk/26.3.11579264"
HWC_COMMIT = "8666dc9c58e41bab871b97bdfc5a050f08017671"
PATCH = REPO / "images/patches/api30/hwc-set-active-config-with-constraints.patch"
ORIGINAL_SHA256 = "09490dedf3490a4f260d45d73bae744c7d4a20421ade4f69407efa85b17b3971"

SOURCES = [
    "DrmHwcTwo.cpp",
    "bufferinfo/BufferInfoGetter.cpp",
    "bufferinfo/BufferInfoMapperMetadata.cpp",
    "compositor/DrmDisplayComposition.cpp",
    "compositor/DrmDisplayCompositor.cpp",
    "compositor/Planner.cpp",
    "drm/DrmConnector.cpp",
    "drm/DrmCrtc.cpp",
    "drm/DrmDevice.cpp",
    "drm/DrmEncoder.cpp",
    "drm/DrmEventListener.cpp",
    "drm/DrmFbImporter.cpp",
    "drm/DrmMode.cpp",
    "drm/DrmPlane.cpp",
    "drm/DrmProperty.cpp",
    "drm/ResourceManager.cpp",
    "drm/VSyncWorker.cpp",
    "utils/autolock.cpp",
    "utils/hwcutils.cpp",
    "backend/Backend.cpp",
    "backend/BackendClient.cpp",
    "backend/BackendManager.cpp",
    "backend/BackendRCarDu.cpp",
    "bufferinfo/legacy/BufferInfoMinigbm.cpp",
    "utils/Worker.cpp",
]

EXPECTED_ORIGINAL_ONLY = set()
EXPECTED_NEW_ONLY = {
    "_ZN7android15ResourceManager18GetTimeMonotonicNsEv",
    "_ZN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTracker8CallbackEil",
    "_ZN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerD0Ev",
    "_ZN7android9DrmHwcTwo10HwcDisplay23SetActiveConfigInternalEjl",
    "_ZN7android9DrmHwcTwo10HwcDisplay33SendVsyncPeriodTimingChangedEventE32hwc_vsync_period_change_timeline",
    "_ZN7android9DrmHwcTwo10HwcDisplay40RegisterVsyncPeriodTimingChangedCallbackEPvPFvvE",
    "_ZNSt3__120__shared_ptr_emplaceIN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerENS_9allocatorIS4_EEE16__on_zero_sharedEv",
    "_ZNSt3__120__shared_ptr_emplaceIN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerENS_9allocatorIS4_EEE21__on_zero_shared_weakEv",
    "_ZNSt3__120__shared_ptr_emplaceIN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerENS_9allocatorIS4_EEED0Ev",
    "_ZNSt3__120__shared_ptr_emplaceIN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerENS_9allocatorIS4_EEED2Ev",
    "_ZTVN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerE",
    "_ZTVNSt3__120__shared_ptr_emplaceIN7android9DrmHwcTwo10HwcDisplay18VsyncPeriodTrackerENS_9allocatorIS4_EEEE",
}

SYSROOT_SHA256 = {
    "vendor/lib64/libdrm.so": "fc6bf5efe18bdd0fae10faf9fb261cd5e1a13f15b038dfd0b18e3f3d2a981465",
    "system/lib64/libc++.so": "69cce8c983b16a08715d2c49cbc286a7f0ae7e6c17938edb2742cda093afc0bd",
    "system/lib64/libcutils.so": "ebb6fad9eeda513f0dc95e091d7d2137cfcd8fb9c958deb017e5e807d2645f24",
    "system/lib64/libhardware.so": "fb5183e042a8f93fc67dd5987cffb7f0e58da6270a9247deb4bcd87f49027c89",
    "system/lib64/libhidlbase.so": "718731cd5a9cae3f7fd8527510a36de9b1cbe9286f6bfc4fc833a63a7ddea431",
    "system/lib64/liblog.so": "b0054c71f7fa63227496dc16c664f7d2d581e7124a0132c975c7d49a51fd8f71",
    "system/lib64/libsync.so": "d4c00e722e5021d3221ca0462618f18b19858a5509241ea4d3eb3b148b0815e0",
    "system/lib64/libui.so": "96c4f094a38e6e6bcf4e667e0c885364993613799c286a906e3cb1961951ee47",
    "system/lib64/libutils.so": "66a4086d6e251cbec8405622ec186a456b47c75aaa54c7ad3a4dad4ccfe15c0e",
}


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


class Build:
    def __init__(self, args):
        self.args = args
        self.work = args.work_dir.resolve()
        self.root = args.build_root or self.work / "repro"
        self.downloads = self.work / "downloads"
        self.tools = self.work / "tools"
        self.evidence = args.evidence_dir.resolve()
        self.log_path = self.evidence / "build.log"
        self.log_stream = None
        self.manifest = {
            "created": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "hwc_commit": HWC_COMMIT,
            "ndk": "26.3.11579264",
            "target": "x86_64-linux-android30",
            "sources": SOURCES,
            "source_archives": {},
            "host_tools": {},
            "sysroot_sha256": {},
        }

    def log(self, message):
        print(message, flush=True)
        if self.log_stream:
            self.log_stream.write(message + "\n")
            self.log_stream.flush()

    def run(self, command, **kwargs):
        printable = " ".join(str(part) for part in command)
        self.log("+ " + printable)
        result = subprocess.run(
            [str(part) for part in command],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            **kwargs,
        )
        if result.stdout:
            self.log(result.stdout.rstrip())
        if result.returncode:
            raise RuntimeError(f"command failed with exit code {result.returncode}: {printable}")
        return result.stdout

    def fetch(self, name, url, expected=None, github_blob=False):
        destination = self.downloads / name
        if destination.exists():
            actual = sha256(destination)
            if expected and actual != expected:
                raise RuntimeError(f"cached {name} SHA-256 mismatch: {actual}")
            self.log(f"Using cached {name}: {actual}")
        else:
            self.log(f"Downloading {url}")
            headers = {"User-Agent": "rekindle-hwc-api30"}
            if github_blob:
                headers["Accept"] = "application/vnd.github.raw+json"
            temporary = destination.with_suffix(destination.suffix + ".part")
            command = [
                "curl", "-fL", "--silent", "--show-error", "--connect-timeout", "20",
                "--max-time", "300", "-H", f"User-Agent: {headers['User-Agent']}",
            ]
            if github_blob:
                command.extend(["-H", f"Accept: {headers['Accept']}"])
            command.extend([url, "-o", temporary])
            self.run(command)
            actual = sha256(temporary)
            if expected and actual != expected:
                temporary.unlink()
                raise RuntimeError(f"downloaded {name} SHA-256 mismatch: {actual}")
            temporary.replace(destination)
            self.log(f"Downloaded {name}: {actual}")
        self.manifest["source_archives" if not github_blob else "host_tools"][name] = {
            "url": url,
            "sha256": sha256(destination),
        }
        return destination

    def extract(self, archive, destination, paths=None):
        if destination.exists():
            shutil.rmtree(destination)
        destination.mkdir(parents=True)
        with tarfile.open(archive) as stream:
            root = stream.getmembers()[0].name.split("/")[0]
        command = ["tar", "-xf", archive, "-C", destination, "--strip-components=1"]
        if paths:
            command.extend(f"{root}/{path}" for path in paths)
        self.run(command)

    def prepare(self):
        self.root.mkdir(parents=True)
        self.downloads.mkdir(parents=True, exist_ok=True)
        self.tools.mkdir(parents=True, exist_ok=True)

        hwc_archive = self.fetch(
            "drm-hwcomposer-8666dc9.tar.gz",
            f"https://codeload.github.com/projectceladon/drm-hwcomposer/tar.gz/{HWC_COMMIT}",
            "7c9d8cd69a1510c2cc2d7bfa6d0ba84321c79a6a79809245d3cad7eea72c0f78",
        )
        core_archive = self.fetch(
            "system-core-84e2bf5.tar.gz",
            "https://codeload.github.com/aosp-mirror/platform_system_core/tar.gz/84e2bf511377c53d8d7512b55295265d53820f57",
            "5eaa9ed49a03caa8603292725ac9486738849ca9be70b83c7b28792d5cbffcec",
        )
        native_archive = self.fetch(
            "frameworks-native-f5ec83a.tar.gz",
            "https://codeload.github.com/LineageOS/android_frameworks_native/tar.gz/f5ec83a6c94c7e9af63df520405c40fc4ca646d3",
            "9df6b7b9efcd06001ca5bb0b167b8de0cfa68605f3d6b98db946b542493b768e",
        )
        interfaces_archive = self.fetch(
            "hardware-interfaces-787abcd.tar.gz",
            "https://codeload.github.com/LineageOS/android_hardware_interfaces/tar.gz/787abcd502b39d2b112fc5c9931881db4a57c0ea",
            "17801309795fb690f743bd489ad19a5149c8237b26cc41af35b2c14a0cdd90cc",
        )
        hidl_archive = self.fetch(
            "system-libhidl-e03dfa9.tar.gz",
            "https://codeload.github.com/LineageOS/android_system_libhidl/tar.gz/e03dfa9f62027bc0d8284b5d028e3f13b24c5eae",
            "b833108144b5069036c10b172473d8c1fc53fa72197f5b2aeca9199fe7505367",
        )
        libdrm_archive = self.fetch(
            "libdrm-2.4.123.tar.xz",
            "https://dri.freedesktop.org/libdrm/libdrm-2.4.123.tar.xz",
            "a2b98567a149a74b0f50e91e825f9c0315d86e7be9b74394dae8b298caadb79e",
        )

        # Host tool blobs are pinned by both Git blob ID and the actual file SHA-256.
        hidl_gen = self.fetch(
            "hidl-gen",
            "https://api.github.com/repos/LineageOS/android_prebuilts_build-tools/git/blobs/98a6f6712f415993cfb926a78df06d2f7f010113",
            "b68c90e2c764a1ad19698404a4dc5ff24635e32bd5d0d092be0a9b6e8f554802",
            github_blob=True,
        )
        aidl = self.fetch(
            "aidl-android11",
            "https://api.github.com/repos/LineageOS/android_prebuilts_build-tools/git/blobs/2f909085618c16d91bf9ab85ea1cfa84578b66e2",
            "78bcf35b468836aacd31d29f8b7814f553af042b3ffff2d1dc726bfb95fa4225",
            github_blob=True,
        )
        hidl_gen.chmod(0o755)
        aidl.chmod(0o755)
        self.manifest["host_tools"]["hidl-gen"]["git_blob"] = "98a6f6712f415993cfb926a78df06d2f7f010113"
        self.manifest["host_tools"]["hidl-gen"]["source_commit"] = "f61cfbcb609173e1040753a2b9e8fbe8517343f9"
        self.manifest["host_tools"]["aidl-android11"]["git_blob"] = "2f909085618c16d91bf9ab85ea1cfa84578b66e2"
        self.manifest["host_tools"]["aidl-android11"]["source_commit"] = "4ccb71c99a09ab343b9a17b36fd07f16c027e618"

        src = self.root / "src"
        hwc = src / "drm-hwc2"
        core = src / "system-core"
        native = src / "frameworks-native"
        interfaces = src / "hardware-interfaces"
        hidl = src / "system-libhidl"
        libdrm = src / "libdrm"
        self.extract(hwc_archive, hwc)
        self.extract(core_archive, core, ["include", "liblog/include", "libcutils/include", "libsync/include", "libutils/include"])
        self.extract(native_archive, native, ["libs/ui/include", "libs/nativebase/include", "libs/gralloc/types/include"])
        self.extract(interfaces_archive, interfaces, [
            "common/aidl", "graphics/common/aidl", "graphics/common/1.0",
            "graphics/common/1.1", "graphics/common/1.2", "graphics/mapper/4.0",
            "graphics/allocator/4.0",
        ])
        self.extract(hidl_archive, hidl, ["base/include", "transport"])
        self.extract(libdrm_archive, libdrm)
        self.run(["patch", "-p1", "-d", hwc, "-i", PATCH])
        if self.args.diagnostic_patch:
            self.run(["patch", "-p1", "-d", hwc, "-i", self.args.diagnostic_patch.resolve()])
        return hwc, core, native, interfaces, hidl, libdrm, hidl_gen, aidl

    def generate_headers(self, interfaces, hidl, hidl_gen, aidl):
        generated_hidl = self.root / "generated-hidl"
        generated_ndk = self.root / "generated-ndk"
        generated_hidl.mkdir()
        generated_ndk.mkdir()
        packages = [
            "android.hardware.graphics.common@1.0",
            "android.hardware.graphics.common@1.1",
            "android.hardware.graphics.common@1.2",
            "android.hardware.graphics.mapper@4.0",
            "android.hardware.graphics.allocator@4.0",
            "android.hidl.base@1.0",
            "android.hidl.manager@1.0",
        ]
        self.run([
            hidl_gen, "-R", "-Lc++-headers", "-o", generated_hidl,
            f"-randroid.hardware:{interfaces}", f"-randroid.hidl:{hidl / 'transport'}",
            *packages,
        ])
        aidl_files = sorted((interfaces / "graphics/common/aidl/android/hardware/graphics/common").glob("*.aidl"))
        self.run([
            aidl, "--structured", "--stability=vintf", "--lang=ndk",
            "-I", interfaces / "graphics/common/aidl", "-I", interfaces / "common/aidl",
            "-h", generated_ndk / "include", "-o", generated_ndk / "cpp", *aidl_files,
        ])
        return generated_hidl, generated_ndk / "include"

    def convert_ndk_abi(self, objects, nm, objcopy):
        def symbols(obj):
            output = subprocess.check_output([str(nm), "--format=posix", str(obj)], text=True)
            return {line.split()[0] for line in output.splitlines() if line.strip()}

        renamed = 0
        for obj in objects:
            mapping = {name: name.replace("6__ndk1", "3__1") for name in symbols(obj) if "6__ndk1" in name}
            if not mapping:
                continue
            command = [objcopy]
            for old, new in sorted(mapping.items()):
                command.append(f"--redefine-sym={old}={new}")
            command.append(obj)
            self.run(command)
            renamed += len(mapping)
        remaining = {name for obj in objects for name in symbols(obj) if "6__ndk1" in name}
        if remaining:
            raise RuntimeError(f"unconverted NDK ABI symbols: {sorted(remaining)}")
        if renamed == 0:
            raise RuntimeError("no NDK ABI symbols were converted")
        self.log(f"Converted {renamed} symbol references; no std::__ndk1 symbols remain")
        self.manifest["abi_symbols_converted"] = renamed

    def compile_and_link(self, hwc, core, native, hidl, libdrm, generated_hidl, generated_ndk):
        bin_dir = self.args.ndk / "toolchains/llvm/prebuilt/darwin-x86_64/bin"
        compiler = bin_dir / "x86_64-linux-android30-clang++"
        nm = bin_dir / "llvm-nm"
        objcopy = bin_dir / "llvm-objcopy"
        readelf = bin_dir / "llvm-readelf"
        for tool in [compiler, nm, objcopy, readelf]:
            if not tool.is_file():
                raise RuntimeError(f"missing NDK tool: {tool}")

        headers = self.root / "headers"
        headers.mkdir()
        shutil.copyfile(hwc / "tests/test_include/cros_gralloc_handle.h", headers / "cros_gralloc_handle.h")
        includes = [
            hwc, hwc / "include", headers, generated_hidl, generated_ndk,
            core / "liblog/include", core / "libcutils/include", core / "libsync/include",
            core / "include", core / "libutils/include",
            native / "libs/ui/include", native / "libs/nativebase/include",
            native / "libs/gralloc/types/include", hidl / "base/include", hidl / "transport/include",
            libdrm / "include/drm", libdrm, hwc / ".ci/android_headers",
        ]
        flags = [
            "-std=gnu++17", "-O2", "-g0", "-fPIC", "-fno-rtti", "-fno-exceptions",
            "-DANDROID=1", "-DUSE_MINIGBM=1", "-DPLATFORM_SDK_VERSION=30",
            # Candidate-only quiet build: compile out ALOGV paths in DrmHwcTwo
            # and related HWC components to avoid logd contention on the
            # present/fence thread. Release/formal builds keep their defaults.
            "-DLOG_NDEBUG=1",
            "-DHWC2_USE_CPP11", "-DHWC2_INCLUDE_STRINGIFICATION",
            f"-ffile-prefix-map={self.root}=/rekindle-hwc",
            "-include", "hardware/hwcomposer2.h",
        ]
        for include in includes:
            flags.extend(["-I", str(include)])
        self.manifest["compile_flags"] = flags

        obj_dir = self.root / "obj"
        obj_dir.mkdir()
        objects = []
        for source in SOURCES:
            obj = obj_dir / (source.replace("/", "_") + ".o")
            self.run([compiler, *flags, "-c", hwc / source, "-o", obj])
            objects.append(obj)
        self.convert_ndk_abi(objects, nm, objcopy)

        library = self.root / "hwcomposer.drm_minigbm.so"
        link_flags = [
            "-shared", "-nostdlib++", "-Wl,--no-undefined", "-Wl,-z,now",
            "-L", self.args.sysroot / "vendor/lib64", "-L", self.args.sysroot / "system/lib64",
        ]
        self.run([
            compiler, *link_flags, "-o", library, *objects,
            "-lcutils", "-ldrm", "-lhardware", "-lhidlbase", "-llog", "-lsync",
            "-lui", "-lutils", "-lc++",
        ])
        return library, nm, readelf

    def symbols(self, nm, library, defined):
        flag = "--defined-only" if defined else "--undefined-only"
        output = subprocess.check_output([str(nm), "-D", "--format=posix", flag, str(library)], text=True)
        return {line.split()[0] for line in output.splitlines() if line.strip()}

    def verify(self, library, original, nm, readelf):
        dynamic_original = subprocess.check_output([str(readelf), "--dynamic", str(original)], text=True)
        dynamic_new = subprocess.check_output([str(readelf), "--dynamic", str(library)], text=True)
        needed_re = re.compile(r"\(NEEDED\).*Shared library: \[(.*?)\]")
        original_needed = needed_re.findall(dynamic_original)
        new_needed = needed_re.findall(dynamic_new)
        if original_needed != new_needed or len(new_needed) != 12:
            raise RuntimeError(f"DT_NEEDED mismatch: original={original_needed}, new={new_needed}")
        if "(SONAME)" in dynamic_new or "(SONAME)" in dynamic_original:
            raise RuntimeError("unexpected SONAME")
        for output in [dynamic_original, dynamic_new]:
            if "(FLAGS)        BIND_NOW" not in output or "(FLAGS_1)      NOW" not in output:
                raise RuntimeError("BIND_NOW/NOW mismatch")
            if not re.search(r"\(VERNEEDNUM\)\s+3\b", output):
                raise RuntimeError("VERNEEDNUM mismatch")

        original_undefined = self.symbols(nm, original, False)
        new_undefined = self.symbols(nm, library, False)
        if original_undefined != new_undefined or len(original_undefined) != 166:
            raise RuntimeError("undefined dynamic symbol mismatch")
        original_defined = self.symbols(nm, original, True)
        new_defined = self.symbols(nm, library, True)
        original_only = original_defined - new_defined
        new_only = new_defined - original_defined
        if "HMI" not in new_defined:
            raise RuntimeError("HMI is not exported")
        if original_only != EXPECTED_ORIGINAL_ONLY:
            raise RuntimeError(f"unexpected original-only symbols: {sorted(original_only)}")
        if new_only != EXPECTED_NEW_ONLY:
            raise RuntimeError(f"unexpected new-only symbols: {sorted(new_only)}")

        report = {
            "needed": new_needed,
            "soname": False,
            "bind_now": True,
            "verneednum": 3,
            "hmi_exported": True,
            "undefined_count": len(new_undefined),
            "original_defined_count": len(original_defined),
            "new_defined_count": len(new_defined),
            "original_only": sorted(original_only),
            "new_only": sorted(new_only),
            "original_sha256": sha256(original),
            "new_sha256": sha256(library),
        }
        self.manifest["abi"] = report
        self.log(json.dumps(report, indent=2, sort_keys=True))
        return report

    def main(self):
        original = self.args.original.resolve()
        if not original.is_file() or sha256(original) != ORIGINAL_SHA256:
            raise RuntimeError("original HWC library is missing or has the wrong SHA-256")
        for relative, expected in SYSROOT_SHA256.items():
            path = self.args.sysroot / relative
            if not path.is_file():
                raise RuntimeError(f"missing sysroot library: {path}")
            actual = sha256(path)
            if actual != expected:
                raise RuntimeError(f"sysroot SHA-256 mismatch for {relative}: {actual}")
            self.manifest["sysroot_sha256"][relative] = actual
        self.manifest["patch_sha256"] = sha256(PATCH)
        if self.args.diagnostic_patch:
            diagnostic_patch = self.args.diagnostic_patch.resolve()
            if not diagnostic_patch.is_file():
                raise RuntimeError(f"missing diagnostic patch: {diagnostic_patch}")
            if self.args.output.resolve() == (REPO / "images/staging/hwcomposer.drm_minigbm.so").resolve():
                raise RuntimeError("diagnostic builds require a non-production --output")
            self.manifest["diagnostic_patch"] = {
                "path": str(diagnostic_patch),
                "sha256": sha256(diagnostic_patch),
            }

        if self.args.verify_only:
            bin_dir = self.args.ndk / "toolchains/llvm/prebuilt/darwin-x86_64/bin"
            self.verify(self.args.output.resolve(), original, bin_dir / "llvm-nm", bin_dir / "llvm-readelf")
            return

        self.evidence.mkdir(parents=True, exist_ok=True)
        if self.root.exists():
            shutil.rmtree(self.root)
        with self.log_path.open("w") as stream:
            self.log_stream = stream
            try:
                hwc, core, native, interfaces, hidl, libdrm, hidl_gen, aidl = self.prepare()
                generated_hidl, generated_ndk = self.generate_headers(interfaces, hidl, hidl_gen, aidl)
                library, nm, readelf = self.compile_and_link(hwc, core, native, hidl, libdrm, generated_hidl, generated_ndk)
                self.verify(library, original, nm, readelf)
                self.args.output.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(library, self.args.output)
                self.manifest["output"] = {
                    "path": str(self.args.output),
                    "sha256": sha256(self.args.output),
                }
                self.manifest["status"] = "passed"
                (self.evidence / "manifest.json").write_text(json.dumps(self.manifest, indent=2, sort_keys=True) + "\n")
                self.log(f"PASS: {self.args.output} ({self.manifest['output']['sha256']})")
            except Exception:
                self.manifest["status"] = "failed"
                (self.evidence / "manifest.json").write_text(json.dumps(self.manifest, indent=2, sort_keys=True) + "\n")
                raise


def main():
    default_work = Path("/tmp/guest-stack/hwc-build")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", type=Path, default=default_work)
    parser.add_argument("--build-root", type=Path)
    parser.add_argument("--ndk", type=Path, default=NDK_DEFAULT)
    parser.add_argument("--original", type=Path, default=default_work / "hwcomposer.drm_minigbm.original.so")
    parser.add_argument("--sysroot", type=Path, default=default_work / "sysroot")
    parser.add_argument("--output", type=Path, default=REPO / "images/staging/hwcomposer.drm_minigbm.so")
    parser.add_argument("--evidence-dir", type=Path, default=REPO.parent / "Rekindle-验收证据/GFX-01/hwc-build")
    parser.add_argument("--diagnostic-patch", type=Path)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    try:
        Build(args).main()
    except Exception as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
