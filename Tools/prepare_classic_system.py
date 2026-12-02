#!/usr/bin/env python3
"""Copy a raw HFS system volume with failing startup extensions disabled.

Requires machfs. Preserves the original image and moves, rather than deletes,
Color SW CMM, Apple Photo Access, and QuickTime, which fail during startup. Aliases in
Apple Menu Items that point at other disks (the installer's, in the Recent folders) are
left out: in a machine with a floppy drive they stop startup (see repair_hfs.py).
"""
import argparse
import pathlib

import machfs

from repair_hfs import drop_stale_aliases, repair


EXTENSIONS = ("Color SW 2000 Series CMM", "Apple Photo Access", "QuickTime™")


def files(volume):
    result = {}
    paths = list(volume.iter_paths())
    for path, item in paths:
        if isinstance(item, machfs.File):
            if item.aliastarget is not None:
                target = next(p for p, obj in paths if obj is item.aliastarget)
                result[path] = ("alias", target, item.data)
            else:
                result[path] = (item.data, item.rsrc, item.type, item.creator)
    return result


def prepare(source, output):
    if output.exists():
        raise FileExistsError(output)
    original = source.read_bytes()
    volume = machfs.Volume()
    volume.read(original)
    expected = files(volume)
    system = volume["System Folder"]
    enabled = system["Extensions"]
    if "Extensions (Disabled)" not in system:
        system["Extensions (Disabled)"] = machfs.Folder()
    disabled = system["Extensions (Disabled)"]
    for extension in EXTENSIONS:
        if extension in disabled:
            raise ValueError(f"The destination already contains {extension}")
        disabled[extension] = enabled[extension]
        del enabled[extension]
        old = ("System Folder", "Extensions", extension)
        new = ("System Folder", "Extensions (Disabled)", extension)
        expected[new] = expected.pop(old)
    dropped = drop_stale_aliases(volume)
    for path in dropped:
        del expected[path]
    # machfs writes short thread records that Mac OS corrupts when the volume is renamed.
    image = repair(volume.write(size=len(original), bootable=True, desktopdb=False))[0]
    check = machfs.Volume()
    check.read(image)
    if files(check) != expected:
        raise ValueError("Image verification failed: file contents changed")
    with output.open("xb") as dest:
        dest.write(image)
    print(f"Created {output}; disabled {', '.join(EXTENSIONS)}; verified non-alias forks/type/creator and alias targets")
    for path in dropped:
        print("Left out the alias to another disk:", ":".join(path))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args()
    prepare(args.source, args.output)
