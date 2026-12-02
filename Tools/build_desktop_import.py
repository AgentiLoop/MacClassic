#!/usr/bin/env python3
"""Build Desktop Import and install into a NEW, offline copy of a System 7 SCSI image.

    build_desktop_import.py SOURCE OUTPUT [--replace-helper]   new image, volume rebuilt
    build_desktop_import.py IMAGE --in-place                   upgrade the helper in IMAGE

Requires m68k-elf-gcc/binutils and Python machfs (which depends on macresources).
Never modify a mounted image. Without --in-place the source image is read-only, the output
must not exist, the existing Apple partition map and driver are retained and only the HFS
partition is rebuilt. Aliases in Apple Menu Items that point at other disks are left out of
the new image: after a rebuild they stop startup in a machine with a floppy drive (see
repair_hfs.py).

--in-place is for an image that already has the helper: it overwrites the helper's code
where it lies and changes nothing else on the volume, so file IDs, aliases and the
Desktop stay as they are. The previous bytes are kept in IMAGE.before-helper-upgrade.
"""
import argparse
import fcntl
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile

import machfs
from macresources import Resource, make_file

import repair_hfs
from repair_hfs import drop_stale_aliases, repair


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
    dropped = drop_stale_aliases(volume)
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
    for path in dropped:
        print("Left out the alias to another disk:", ":".join(path))


def upgrade(path):
    """Overwrite the resource fork of System Folder:Startup Items:Desktop Import in place."""
    new = build().rsrc
    with path.open("r+b") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            sys.exit(f"{path} is locked by another program, usually a running emulator. "
                     "Shut the guest down and quit it first.")
        image = file.read()
        start, length = repair_hfs.locate(image)
        volume = repair_hfs.Volume(image[start:start + length])
        before = repair_hfs.check(image[start:start + length])
        folders = {struct.unpack_from(">L", value, 6)[0]: key[6:6 + key[5]] for key, value in volume.catalog if value[0] == 1}
        found = [(key, value) for key, value in volume.catalog
                 if value[0] == 2 and key[6:6 + key[5]] == b"Desktop Import"
                 and folders.get(struct.unpack_from(">L", key, 1)[0]) == b"Startup Items"]
        if len(found) != 1:
            sys.exit(f"{path}: Desktop Import is not in a Startup Items folder. Install it into a new image instead.")
        key, value = found[0]
        number, = struct.unpack_from(">L", value, 20)
        old_length, physical = struct.unpack_from(">LL", value, 36)
        runs = repair_hfs.extents(value[86:98])
        for _, more in sorted(volume.overflow.get((number, 0xFF), [])):
            runs += more
        if sum(count for _, count in runs) * volume.size != physical or old_length > physical:
            sys.exit(f"{path}: the helper's resource fork is damaged. Run Tools/repair_hfs.py on the image first.")
        if len(new) > physical:
            sys.exit(f"{path}: the new helper needs {len(new)} bytes and the old one has room for {physical}. "
                     "Install it into a new image instead.")
        # Where the catalog record's resource-fork length lies on the disk.
        record = bytes([len(key)]) + key + bytes(1 - len(key) % 2) + value
        if volume.catalog_tree.count(record) != 1:
            sys.exit(f"{path}: the helper's catalog record could not be located.")
        at, position = volume.catalog_tree.index(record) + len(record) - len(value) + 36, None
        for first, count in volume.catalog_extents:
            if at < count * volume.size:
                position = start + volume.first + first * volume.size + at
                break
            at -= count * volume.size
        if position is None or image[position:position + 4] != struct.pack(">L", old_length):
            sys.exit(f"{path}: the helper's catalog record could not be located.")
        backup = path.with_name(path.name + ".before-helper-upgrade")
        shutil.copyfile(path, backup)
        padded, written = new + bytes(physical - len(new)), 0
        for first, count in runs:
            file.seek(start + volume.first + first * volume.size)
            file.write(padded[written:written + count * volume.size])
            written += count * volume.size
        file.seek(position)
        file.write(struct.pack(">L", len(new)))
        file.flush()
        os.fsync(file.fileno())
        file.seek(0)
        image = file.read()
        check = repair_hfs.Volume(image[start:start + length])
        if check.fork(runs, len(new)) != new or repair_hfs.check(image[start:start + length]) != before:
            sys.exit(f"{path}: verification failed after writing. The previous image is in {backup}.")
    print(f"{path}: Desktop Import upgraded in place ({old_length} to {len(new)} bytes). Previous image kept in {backup}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path, nargs="?")
    parser.add_argument("--replace-helper", action="store_true",
                        help="replace Desktop Import in the new output image; source remains untouched")
    parser.add_argument("--in-place", action="store_true",
                        help="upgrade the helper inside SOURCE itself, leaving the rest of the volume alone")
    args = parser.parse_args()
    if args.in_place:
        if args.output or args.replace_helper:
            parser.error("--in-place takes the image alone")
        upgrade(args.source)
    elif not args.output:
        parser.error("an output image is required unless --in-place is given")
    else:
        install(args.source, args.output, replace=args.replace_helper)
