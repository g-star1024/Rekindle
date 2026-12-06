"""Build the Rekindle Android 11 GLES encoder from patched goldfish-opengl."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path, help="patched goldfish-opengl checkout")
    parser.add_argument("--headers", required=True, type=Path, help="parent of system-core and hardware-libhardware")
    parser.add_argument("--libcxx", required=True, type=Path, help="Android 11 platform libc++ include directory")
    parser.add_argument("--guest-libs", required=True, type=Path, help="target ABI libraries from the Android image")
    parser.add_argument("--compiler", required=True, type=Path, help="NDK Android 30 clang++ for the target ABI")
    parser.add_argument(
        "--libcxx-abi-namespace",
        default="",
        help="optional libc++ ABI namespace (for example __1 for the Android platform libc++)",
    )
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    source_root = args.source.resolve()
    encoder = source_root / "system/GLESv2_enc"
    includes = [
        args.libcxx, encoder, source_root / "shared/OpenglCodecCommon",
        source_root / "system/include", source_root / "host/include/libOpenglRender",
        args.headers / "system-core/liblog/include", args.headers / "system-core/libutils/include",
        args.headers / "system-core/libcutils/include", args.headers / "system-core/base/include",
        args.headers / "hardware-libhardware/include", args.headers / "system-core/libsystem/include",
        args.headers / "system-core/libsync/include",
    ]
    flags = [
        "-std=gnu++17", "-fPIC", "-Os", "-fno-exceptions", "-fno-rtti", "-nostdinc++",
        '-DLOG_TAG="emuglGLESv2_enc"', "-Wno-deprecated-declarations",
        *(f"-I{path}" for path in includes),
    ]
    if args.libcxx_abi_namespace:
        flags.extend([
            "-D_LIBCPP_ABI_VERSION=1",
            f"-D_LIBCPP_ABI_NAMESPACE={args.libcxx_abi_namespace}",
        ])
    sources = [
        "GL2EncoderUtils.cpp", "GL2Encoder.cpp", "GLESv2Validation.cpp",
        "gl2_client_context.cpp", "gl2_enc.cpp", "gl2_entry.cpp", "IOStream2.cpp",
    ]
    libraries = ["libOpenglCodecCommon.so", "libcutils.so", "libutils.so", "liblog.so", "libc++.so"]
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as work:
        objects = []
        for source in sources:
            obj = Path(work) / (source + ".o")
            subprocess.run([args.compiler, *flags, "-c", encoder / source, "-o", obj], check=True)
            objects.append(obj)
        library = Path(work) / "libGLESv2_enc.so"
        subprocess.run([
            args.compiler, "-shared", "-nostdlib++", "-Wl,-soname,libGLESv2_enc.so,-z,defs,--build-id",
            *sorted(objects), *(args.guest_libs / name for name in libraries),
            "-ldl", "-lm", "-o", library,
        ], check=True)
        library.replace(args.output)


if __name__ == "__main__":
    main()
