#!/usr/bin/env python3
"""Build Desktop Import and install into a NEW, offline copy of a System 7 SCSI image.

Requires m68k-elf-gcc/binutils and Python machfs (which depends on macresources).
Never modify a mounted image. The source image is read-only and the output must not exist.
The existing Apple partition map and driver are retained; only the HFS partition is rebuilt.
"""
import argparse
import pathlib
import struct
import subprocess
import tempfile

import machfs
from macresources import Resource, make_file

from repair_hfs import repair


def build():
    source = pathlib.Path(__file__).with_name("DesktopImport.c")
    with tempfile.TemporaryDirectory() as temporary:
        directory = pathlib.Path(temporary)
        linker = directory / "import.ld"
        linker.write_text("SECTIONS { . = 0; .text : { *(.text.start) *(.text*) *(.rodata*) } .data : { *(.data*) *(.bss*) *(COMMON) } /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) } }\n")
        elf, binary = directory / "import.elf", directory / "import.bin"
        subprocess.run(["m68k-elf-gcc", "-m68000", "-mpcrel", "-Os", "-fomit-frame-pointer",
                        "-ffreestanding", "-fno-builtin", "-fno-jump-tables", "-nostdlib",
                        "-Wl,-T," + str(linker), str(source), "-o", str(elf)], check=True)
        subprocess.run(["m68k-elf-objcopy", "-O", "binary", "--only-section=.text", str(elf), str(binary)], check=True)
        code = binary.read_bytes()
    # One classic CODE segment; CODE 0's jump table loads CODE 1 at offset zero.
    code0 = struct.pack(">IIIIHHHH", 40, 0, 8, 32, 0, 0x3F3C, 1, 0xA9F0)
    code1 = struct.pack(">HH", 0, 1) + code
    app = machfs.File()
    app.type, app.creator = b"APPL", b"MCDP"
    app.rsrc = make_file([
        Resource(b"CODE", 0, data=code0),
        Resource(b"CODE", 1, data=code1),
        Resource(b"SIZE", -1, data=struct.pack(">HII", 0x14C0, 131072, 65536)),
    ])
    return app


def install(source, output, replace=False):
    if output.exists():
        raise FileExistsError(output)
    original = source.read_bytes()
    image = bytearray(original)
    if image[:2] != b"ER":
        raise ValueError("Expected an Apple-partitioned SCSI image")
    count = struct.unpack_from(">I", image, 516)[0]
    partitions = []
    for index in range(1, count + 1):
        offset = index * 512
        if image[offset:offset + 2] != b"PM":
            raise ValueError("Invalid partition map")
        if image[offset + 48:offset + 80].split(b"\0")[0] == b"Apple_HFS":
            start, length = struct.unpack_from(">II", image, offset + 8)
            partitions.append((start * 512, length * 512))
    if len(partitions) != 1:
        raise ValueError("Expected exactly one HFS partition")
    start, length = partitions[0]
    if start + length > len(image):
        raise ValueError("Truncated HFS partition")
    volume = machfs.Volume()
    volume.read(bytes(image[start:start + length]))
    system = volume["System Folder"]
    if "Startup Items" not in system:
        system["Startup Items"] = machfs.Folder()
    startup = system["Startup Items"]
    if "Desktop Import" in startup and not replace:
        raise FileExistsError("Desktop Import already installed; use --replace-helper for a new upgraded copy")
    app = build()
    startup["Desktop Import"] = app
    # machfs writes short thread records that Mac OS corrupts when the volume is renamed.
    result = repair(volume.write(size=length, bootable=True, desktopdb=False))[0]
    check = machfs.Volume()
    check.read(result)
    # Verify every ordinary file's forks and type/creator, not merely the new app.
    for path, file in volume.iter_paths():
        if isinstance(file, machfs.File) and file.aliastarget is None:
            restored = check[path]
            if (file.data, file.rsrc, file.type, file.creator) != (restored.data, restored.rsrc, restored.type, restored.creator):
                raise ValueError("File verification failed: " + ":".join(path))
    image[start:start + length] = result
    with output.open("xb") as destination:
        destination.write(image)
    print(f"Created {output}; Desktop Import installed in Startup Items. Source untouched.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    parser.add_argument("--replace-helper", action="store_true",
                        help="replace Desktop Import in the new output image; source remains untouched")
    args = parser.parse_args()
    install(args.source, args.output, replace=args.replace_helper)
