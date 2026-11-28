#!/usr/bin/env python3
"""Wrap a raw HFS volume and supplied 68000 SCSI driver in a new Apple-partitioned disk.

The source volume is copied unchanged. Output must not already exist.
Driver descriptor/APM field layout: Storage/MassStorage/Encodings/ApplePartitionMap.hpp
in Clock Signal; the driver must implement the classic Macintosh disk-driver ABI.
"""
import argparse
import hashlib
import pathlib
import shutil
import struct


def driver_checksum(code):
    """Apple partition-map driver checksum: add each byte, rotate the 16-bit sum left 1.

    The Quadra ROM verifies pmBootCksum and pmProcessor ("68000") before running the
    driver; the Classic ROM does not, so an older simple word sum went unnoticed there.
    """
    total = 0
    for byte in code:
        total = (total + byte) & 0xFFFF
        total = ((total << 1) | (total >> 15)) & 0xFFFF
    return total or 0xFFFF


def prepare(volume, driver, output):
    size = volume.stat().st_size
    if not size or size % 512 or size // 512 > 0xFFFFFFFF - 128:
        raise ValueError("Volume size must be a positive, representable multiple of 512")
    with volume.open("rb") as source:
        source.seek(1024)
        if source.read(2) != b"BD":
            raise ValueError("Expected a raw HFS volume (BD signature at byte 1024)")
    code = driver.read_bytes()
    if not code or len(code) > 64 * 512:
        raise ValueError("Driver must occupy 1 through 64 sectors")
    blocks = size // 512
    prefix = bytearray(128 * 512)
    struct.pack_into(">HHIHHIH IHH", prefix, 0, 0x4552, 512, blocks + 128,
                     1, 1, 0, 1, 64, (len(code) + 511) // 512, 1)
    entries = [(1, 63, "Apple", "Apple_partition_map", 0x37),
               (64, 64, "Macintosh", "Apple_Driver43", 0x7F),
               (128, blocks, "Macintosh HD", "Apple_HFS", 0xB7)]
    for index, (start, length, name, kind, status) in enumerate(entries, 1):
        offset = index * 512
        struct.pack_into(">HHIII", prefix, offset, 0x504D, 0, 3, start, length)
        prefix[offset + 16:offset + 16 + len(name)] = name.encode("ascii")
        prefix[offset + 48:offset + 48 + len(kind)] = kind.encode("ascii")
        struct.pack_into(">III", prefix, offset + 80, 0, length, status)
        if index == 2:
            struct.pack_into(">I", prefix, offset + 96, len(code))
            struct.pack_into(">I", prefix, offset + 116, driver_checksum(code))
            prefix[offset + 120:offset + 125] = b"68000"
    prefix[64 * 512:64 * 512 + len(code)] = code
    with output.open("xb") as dest, volume.open("rb") as source:
        dest.write(prefix)
        shutil.copyfileobj(source, dest)
    print(f"Created {output}: {blocks + 128} sectors; original volume starts at LBA 128")
    print(f"Driver SHA-256: {hashlib.sha256(code).hexdigest()}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("volume", type=pathlib.Path)
    parser.add_argument("driver", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args()
    prepare(args.volume, args.driver, args.output)
