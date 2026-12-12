"""Build the SafeOff StockOS package on a PC."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parent
APP = ROOT / "BrickPro-IRQ-Split"
BUILD = ROOT / "build"
INSTALLED = "Apps/" + APP.name
HOOK = "System/starts/BrickProIRQReport.sh"
CORE = ("irq-panel", "irq-split.sh", "reboot-report.sh", "panel.bmp", "states.bmp",
        "switches.bmp", "report-font.bmp", "console-guard.sh", "safe-shutdown.sh", "protection-policy.sh", "sftp-control.sh", "safeoff.id")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def check_elf(path):
    data = path.read_bytes()
    if data[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", data, 18)[0] != 183:
        raise ValueError("Panel is not Linux ARM64")
    tags = {}
    header = struct.unpack_from("<16sHHIQQQIHHHHHH", data)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, header[6] + i * header[11])
                for i in range(header[12])]
    dynamic = next(sec for sec in sections if sec[1] == 6)
    strings = sections[dynamic[6]]
    strtab = data[strings[4]:strings[4] + strings[5]]
    for tag, value in struct.iter_unpack("<QQ", data[dynamic[4]:dynamic[4] + dynamic[5]]):
        if tag in (1, 14, 15, 29):
            tags.setdefault(tag, []).append(strtab[value:strtab.index(0, value)].decode())
    needed = tags.get(1, [])
    if set(needed) != {"libc.so.6", "libSDL2-2.0.so.0"} or tags.keys() & {15, 29}:
        raise ValueError(f"Unexpected dynamic dependencies: {tags}")
    versions = []
    version_info = next(sec for sec in sections if sec[1] == 0x6ffffffe)
    offset = version_info[4]
    for _ in range(version_info[7]):
        _, count, _, aux, next_entry = struct.unpack_from("<HHIII", data, offset)
        pos = offset + aux
        for _ in range(count):
            _, _, _, name, next_aux = struct.unpack_from("<IHHII", data, pos)
            versions.append(strtab[name:strtab.index(0, name)].decode())
            pos += next_aux
        offset += next_entry
    if versions != ["GLIBC_2.17"]:
        raise ValueError(f"Unexpected symbol versions: {versions}")
    return {"machine": "AArch64", "needed": needed, "symbol_versions": versions}


def package(destination):
    (APP / "CORE-SHA256SUMS").write_text(
        "".join(f"{sha((APP / file).read_bytes())}  {file}\n" for file in CORE),
        encoding="ascii", newline="\n")
    app_files = (*CORE, "launch.sh", "config.json", "icon.png", "CORE-SHA256SUMS", "DejaVu-LICENSE.txt")
    delivery = {f"{INSTALLED}/{file}": (APP / file).read_bytes() for file in app_files}
    delivery[HOOK] = (ROOT / HOOK).read_bytes()
    delivery["SAFEOFF-0.8-README.md"] = (ROOT / "SAFEOFF-0.8-README.md").read_bytes()
    delivery["CUSTOMIZE.md"] = (ROOT / "CUSTOMIZE.md").read_bytes()
    sums = "".join(f"{sha(data)}  {name}\n" for name, data in sorted(delivery.items()))
    delivery["PACKAGE-SHA256SUMS"] = sums.encode("ascii")
    with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, data in sorted(delivery.items()):
            entry = zipfile.ZipInfo(name, (2026, 11, 27, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = (0o100755 if name.endswith((".sh", "/irq-panel")) else 0o100644) << 16
            archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with zipfile.ZipFile(destination) as archive:
        assert archive.testzip() is None
        assert set(archive.namelist()) == set(delivery)
        for name, data in delivery.items():
            assert archive.read(name) == data
        delivery = {name: archive.read(name) for name in archive.namelist()}
    config = json.loads(delivery[f"{INSTALLED}/config.json"])
    assert f"{INSTALLED}/{config['launch']}" in delivery and f"{INSTALLED}/{config['icon']}" in delivery
    return delivery


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig", help="Zig executable")
    parser.add_argument("--include", type=Path, required=True, help="Directory containing SDL.h")
    parser.add_argument("--sdl", type=Path, required=True, help="StockOS ARM64 libSDL2-2.0.so.0")
    parser.add_argument("--fonts", type=Path, required=True, help="Directory containing DejaVu TTFs")
    args = parser.parse_args()
    BUILD.mkdir(exist_ok=True)
    subprocess.run([sys.executable, str(ROOT / "render-panel.py"), str(args.fonts.resolve())],
                   check=True)
    subprocess.run([args.zig, "cc", "-target", "aarch64-linux-gnu.2.17",
                    "-O2", "-s", "-Wall", "-Wextra", "-Werror", "-I", str(args.include),
                    str(ROOT / "irq-panel.c"), str(ROOT / "reboot-ui.c"),
                    str(args.sdl), "-Wl,-z,now", "-o", str(APP / "irq-panel")],
                   check=True)
    print(check_elf(APP / "irq-panel"))
    target = BUILD / "SafeOff-StockOS.zip"
    candidate = BUILD / "SafeOff-StockOS.tmp"
    package(candidate)
    candidate.replace(target)
    print(sha(target.read_bytes()), target)


if __name__ == "__main__":
    main()
