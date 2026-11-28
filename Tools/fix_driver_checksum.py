#!/usr/bin/env python3
"""Repair the Apple_Driver43 partition entry of an image made by prepare_scsi_disk.py.

Rewrites pmBootCksum with the Apple driver checksum and pmProcessor as "68000", which the
Quadra 700 ROM requires before it will load the driver. Only those two fields change.
"""
import pathlib
import struct
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from prepare_scsi_disk import driver_checksum

path = pathlib.Path(sys.argv[1])
with path.open("r+b") as image:
    for index in range(1, 64):
        image.seek(index * 512)
        entry = image.read(512)
        if entry[:2] != b"PM":
            break
        if not entry[48:80].rstrip(b"\0").startswith(b"Apple_Driver"):
            continue
        start, size = struct.unpack_from(">I", entry, 8)[0], struct.unpack_from(">I", entry, 96)[0]
        image.seek(start * 512)
        checksum = driver_checksum(image.read(size))
        image.seek(index * 512 + 116)
        image.write(struct.pack(">I", checksum) + b"68000" + bytes(11))
        print(f"{path}: entry {index} checksum 0x{checksum:04X}, processor 68000")
