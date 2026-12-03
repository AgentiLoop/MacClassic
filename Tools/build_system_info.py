#!/usr/bin/env python3
"""Build the 68000 System Info app; no ROM, guest disk, or GUI is used.

Requires m68k-elf-gcc/binutils and Python machfs (including macresources).
Outputs a native macOS file with a resource fork, plus an HFS floppy image.
"""
import argparse
from pathlib import Path
import struct
import subprocess
import tempfile

import machfs
from macresources import Resource, make_file, parse_file


def pstring(text):
    raw = text.encode("mac_roman")
    assert len(raw) <= 255
    return bytes([len(raw)]) + raw


def item(rect, kind, text):
    data = bytes(4) + struct.pack(">4hB", *rect, kind) + pstring(text)
    return data + bytes(len(data) % 2)


def resources(code):
    # Item IDs match SystemInfo.c. The 480x290 content fits a compact Mac screen.
    items = [
        item((256, 374, 278, 460), 4, "Quit"),
        item((256, 18, 278, 180), 4, "Measure Speed"),
        item((256, 198, 278, 350), 4, "Refresh Info"),
    ]
    for index, label in enumerate([
        "CPU:", "FPU:", "MMU:", "Clock:", "Physical RAM:",
        "System:", "Machine ID:", "Addressing:", "Speed:  Click Measure Speed",
    ]):
        top = 10 + index * 22
        items.append(item((top, 16, top + 20, 466), 0x88, label))
    items.append(item((212, 16, 248, 466), 0x88,
                      "Clock: configured CPU MHz, not measured performance.\r"
                      "Benchmark: host-timed loop throughput; changes with Turbo."))
    dialog = struct.pack(">4hhBBBxIh", 40, 16, 330, 496, 1, 1, 0, 0, 0, 128)
    dialog += pstring("System Info")
    dialog += bytes(len(dialog) % 2)
    return make_file([
        Resource(b"CODE", 0, data=struct.pack(">IIIIHHHH", 40, 0, 8, 32, 0, 0x3F3C, 1, 0xA9F0)),
        Resource(b"CODE", 1, data=struct.pack(">HH", 0, 1) + code),
        Resource(b"SIZE", -1, data=struct.pack(">HII", 0x0080, 262144, 131072)),
        Resource(b"DLOG", 128, data=dialog),
        Resource(b"DITL", 128, data=struct.pack(">H", len(items) - 1) + b"".join(items)),
    ])


def build(output):
    output.mkdir(parents=True, exist_ok=True)
    source = Path(__file__).with_name("SystemInfo.c")
    with tempfile.TemporaryDirectory(prefix="system-info-") as temporary:
        directory = Path(temporary)
        linker = directory / "app.ld"
        linker.write_text(
            "SECTIONS { . = 0; .text : { *(.text.start) *(.text*) *(.rodata*) } "
            ".data : { *(.data*) } .bss : { *(.bss*) *(COMMON) } "
            "ASSERT(SIZEOF(.data) == 0, \"Unexpected initialized globals\") "
            "ASSERT(SIZEOF(.bss) == 0, \"Unexpected uninitialized globals\") "
            "/DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) } }\n")
        elf, binary = directory / "app.elf", directory / "app.bin"
        subprocess.run([
            "m68k-elf-gcc", "-m68000", "-mpcrel", "-Os", "-fomit-frame-pointer",
            "-ffreestanding", "-fno-builtin", "-fno-jump-tables", "-nostdlib",
            "-Wall", "-Wextra", "-Werror", "-Wl,-T," + str(linker),
            str(source), "-o", str(elf),
        ], check=True)
        subprocess.run(["m68k-elf-objcopy", "-O", "binary", "--only-section=.text",
                        str(elf), str(binary)], check=True)
        undefined = subprocess.check_output(["m68k-elf-nm", "-u", str(elf)])
        assert not undefined.strip(), undefined
        code = binary.read_bytes()
        assert len(code) < 32760, "CODE segment exceeds PC-relative addressing range"
        disassembly = subprocess.check_output(["m68k-elf-objdump", "-d", str(elf)], text=True)
        (output / "System Info.disassembly.txt").write_text(disassembly)
    fork = resources(code)
    parsed = {(r.type, r.id): bytes(r.data) for r in parse_file(fork)}
    assert parsed[b"CODE", 1][4:] == code
    assert set(parsed) == {(b"CODE", 0), (b"CODE", 1), (b"SIZE", -1), (b"DLOG", 128), (b"DITL", 128)}
    app = machfs.File()
    app.type, app.creator, app.rsrc = b"APPL", b"SInf", fork
    volume = machfs.Volume()
    volume.name = "System Info"
    volume["System Info"] = app
    image = volume.write(size=1440 * 1024, desktopdb=False)
    checked = machfs.Volume()
    checked.read(image)
    restored = checked["System Info"]
    assert (restored.data, restored.rsrc, restored.type, restored.creator) == (b"", fork, b"APPL", b"SInf")
    (output / "System Info.img").write_bytes(image)
    # The emulator's Desktop Import reads both forks and Finder type/creator.
    native = output / "System Info"
    native.write_bytes(b"")
    with open(str(native) + "/..namedfork/rsrc", "wb") as resource:
        resource.write(fork)
    metadata = b"APPLSInf" + bytes(24)
    subprocess.run(["/usr/bin/xattr", "-wx", "com.apple.FinderInfo", metadata.hex(), str(native)], check=True)
    assert Path(str(native) + "/..namedfork/rsrc").read_bytes() == fork
    actual = subprocess.check_output(["/usr/bin/xattr", "-px", "com.apple.FinderInfo", str(native)], text=True)
    assert bytes.fromhex(actual) == metadata
    print(f"Built {native} ({len(code)} bytes of 68000 code; {len(fork)}-byte resource fork)")
    print(f"Verified native resource fork, Finder metadata and HFS image: {output / 'System Info.img'}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path,
                        default=Path(__file__).resolve().parent.parent / "GuestTools" / "SystemInfo")
    build(parser.parse_args().output)
