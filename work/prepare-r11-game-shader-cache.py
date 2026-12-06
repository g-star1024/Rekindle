"""Preserve compiled NeoX shaders for another GLES driver before starting the game."""

import hashlib
import re
import shlex
import struct
import subprocess
import sys


PACKAGE = "com.netease.dhxy.qihoo"
DIRECTORY = f"/data/media/0/Android/data/{PACKAGE}/files/NeoX/Documents/res/shader/cross_compiled_essl_android"
NAME = re.compile(r"[0-9]+_[0-9]+\.(?:binary|nxsc|cache)")


def shader_driver(header):
    """The observed NXSC headers start with length-prefixed build and GLES strings."""
    if len(header) < 14 or header[:4] != b"NXSC":
        return None
    if struct.unpack_from("<I", header, 4)[0] not in (0, 1) or header[8:10] != b"\x03\x02":
        return None
    offset = 10
    for _ in range(2):
        if offset + 4 > len(header):
            return None
        size, = struct.unpack_from("<I", header, offset)
        offset += 4
        end = offset + size
        if size < 2 or end > len(header) or header[end - 1] != 0:
            return None
        field = header[offset:end - 1]
        offset = end
    if not re.fullmatch(rb"OpenGL ES [0-9]+\.[0-9]+[ -~]*", field):
        return None
    return field.decode("ascii")


# The observed v1 NeoX .binary files end with a length-prefixed GL program
# followed by a 68-byte trailer. A wrapped binary also contains the native
# format number internally. Only the outer record ends at the trailer.
ANGLE_FORMAT = 0x93A6
ENCODER_FORMAT = 0x523131
MAX_INSPECT_BYTES = 32 * 1024 * 1024


def stored_program_format(data):
    if not shader_driver(data[:512]) or data[4:8] != struct.pack("<I", 1):
        return None
    end = len(data) - 68
    matches = []
    for fmt in (ANGLE_FORMAT, ENCODER_FORMAT):
        marker = struct.pack("<I", fmt)
        pos = data.find(marker, 10, end)
        while pos != -1:
            payload = pos + 8
            if payload < end and struct.unpack_from("<I", data, pos + 4)[0] == end - payload:
                if fmt == ANGLE_FORMAT or data[payload:payload + 4] == b"RGB1":
                    matches.append(fmt)
            pos = data.find(marker, pos + 1, end)
    return matches[0] if len(matches) == 1 else None


def read_binary(serial, name, size):
    if not 0 < size <= MAX_INSPECT_BYTES:
        return None
    # name is constrained to numeric cache names by the caller. The extra byte
    # distinguishes a replaced, larger file from a complete read.
    result = subprocess.run(
        ["adb", "-s", serial, "exec-out", "su", "0", "head", "-c", str(size + 1), f"{DIRECTORY}/{name}"],
        capture_output=True, timeout=30,
    )
    return result.stdout if result.returncode == 0 and len(result.stdout) == size else None


def guest(serial, script, root=False):
    command = ["adb", "-s", serial, "shell", "-T"]
    if root:
        command.extend(["su", "0"])
    result = subprocess.run(command + ["sh"], input="set -eu\n" + script + "\n",
                            capture_output=True, text=True, timeout=45)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"Guest command exited {result.returncode}")
    return result.stdout.strip()


def game_probe_abi(serial):
    info = guest(serial, f"dumpsys -t 4 package {PACKAGE} | grep 'primaryCpuAbi='")
    abis = set(re.findall(r"^\s*primaryCpuAbi=(\S+)\s*$", info, re.MULTILINE))
    if len(abis) == 1:
        abi = abis.pop()
        if abi in ("arm64-v8a", "x86_64"):
            return "x86_64", 2
        if abi in ("armeabi-v7a", "armeabi", "x86"):
            return "x86", 1
    raise RuntimeError("Could not identify the installed game's native ABI")


def prepare(serial, probe):
    identity = guest(serial, "getprop ro.build.version.sdk; getprop ro.hardware; getprop sys.boot_completed")
    if identity.splitlines() != ["30", "rekindle", "1"]:
        raise RuntimeError("Expected a booted Rekindle Android 11 instance")
    quoted_probe = shlex.quote(probe)
    elf = guest(serial, f"head -c 5 {quoted_probe} | od -An -v -tx1")
    _, elf_class = game_probe_abi(serial)
    if bytes.fromhex(elf) != b"\x7fELF" + bytes([elf_class]):
        raise RuntimeError("The GLES probe must match the installed game's native ABI")
    report = guest(serial, quoted_probe)
    versions = re.findall(r"^GL_VERSION=(OpenGL ES [^\r\n]+)$", report, re.MULTILINE)
    if len(versions) != 1:
        raise RuntimeError("Could not identify the game's GLES driver")

    native_formats = re.findall(r"^GL_SOLE_PROGRAM_BINARY_FORMAT=(0x[0-9a-fA-F]+)$", report, re.MULTILINE)
    uses_wrapped_programs = len(native_formats) == 1 and int(native_formats[0], 16) == ENCODER_FORMAT
    stopped = f'if pidof {PACKAGE} >/dev/null; then echo "Game already running" >&2; exit 1; fi'
    records = guest(serial, f"""
{stopped}
[ -d {DIRECTORY} ] || exit 0
cd {DIRECTORY}
for f in *.binary *.nxsc *.cache; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    printf '\\nFILE %s %s\\n' "$f" "$(stat -c '%i:%s:%Y' "$f")"
    head -c 512 "$f" | od -An -v -tx1
done
""", root=True)
    foreign = []
    for record in re.split(r"(?m)^FILE ", records)[1:]:
        description, _, data = record.partition("\n")
        name, _, stamp = description.rpartition(" ")
        if not NAME.fullmatch(name) or not re.fullmatch(r"[0-9]+:[0-9]+:[0-9]+", stamp):
            continue
        recorded = shader_driver(bytes.fromhex(data))
        if recorded and recorded != versions[0]:
            foreign.append((name, stamp, ""))
        elif recorded and uses_wrapped_programs and name.endswith(".binary"):
            data = read_binary(serial, name, int(stamp.split(":")[1]))
            if data is not None and stored_program_format(data) == ANGLE_FORMAT:
                foreign.append((name, stamp, hashlib.sha256(data).hexdigest()))
    if not foreign:
        return 0, None

    # Each rename is on the same volume. A retry sees only the remaining files,
    # and a unique backup directory keeps earlier runs available for rollback.
    moves = [f"cd {DIRECTORY}", "{", f"""
flock -x 0
backup=
moved=0
move_shader() {{
    {stopped}
    [ -e "$1" ] || return 0
    [ ! -L "$1" ] && [ "$(stat -c '%i:%s:%Y' "$1")" = "$2" ] || {{
        echo "Shader cache changed during preparation" >&2
        exit 1
    }}
    if [ -n "$3" ]; then
        digest=$(sha256sum "$1")
        [ "${{digest%% *}}" = "$3" ] || {{ echo "Shader binary changed" >&2; exit 1; }}
    fi
    if [ -z "$backup" ]; then
        backup=$(mktemp -d ../.rekindle-shaders.XXXXXX)
        echo "Shader recovery directory: $backup" >&2
    fi
    mv "$1" "$backup/"
    moved=$((moved + 1))
}}
"""]
    for name, stamp, digest in foreign:
        moves.append(f"move_shader {name} {stamp} {shlex.quote(digest)}")
    moves.extend(['printf "%s %s\\n" "$moved" "$backup"', "} <."])
    count, _, backup = guest(serial, "\n".join(moves), root=True).partition(" ")
    return int(count), backup or None


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: prepare-r11-game-shader-cache.py ADB_SERIAL GUEST_GLES_PROBE")
    try:
        count, directory = prepare(*sys.argv[1:])
        print(f"foreign_shader_files={count}" + (f" backup={directory}" if directory else ""))
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
