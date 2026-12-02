#!/usr/bin/env python3
"""Check or repair the classic HFS volume in a disk image (bare, or in an Apple partition map).

    repair_hfs.py IMAGE             list problems; exit status 1 if there are any
    repair_hfs.py IMAGE --repair    fix them in place; IMAGE.before-repair keeps the old bytes
    repair_hfs.py IMAGE --remove-stale-aliases
                                    delete Apple-menu aliases that point at other disks (and
                                    repair); IMAGE.before-alias-removal keeps the old bytes

Shut the guest down and quit the emulator first: a running emulator holds a lock on its
image and this tool refuses to read or write it. Standard library only.

Repair leaves every fork and the extents B-tree where they are. It rebuilds the catalog
B-tree from its leaf records with one root-directory record named after the volume, full
46-byte thread records and recounted folder valences, then rewrites the allocation bitmap
and the counts in both master directory blocks. Anything it cannot fix without guessing
(lost folders, overlapping files, a broken extents tree) stops it before a byte is written.

Why thread records matter: machfs stores a thread record only as long as the name in it.
Mac OS renames in place, assuming the full Str31 field. When something renames the volume
(with the QuickTime extension enabled, System 7.5.5 was traced renaming a machfs-built boot
volume to each Recent Items alias's volume name and back at startup), the root thread ends
up naming a directory that does not exist, and the Finder reports: The disk "Untitled"
cannot be used, because it cannot be found.

Why stale aliases matter: installing a system leaves aliases to the installer's disks in
System Folder:Apple Menu Items:Recent Applications and Recent Documents. When Apple Menu
Options finds its folder changed at startup (a volume never started up since the install,
or rebuilt by machfs) it resolves every alias there. For one whose disk is ejectable and
absent the Alias Manager, in a machine with a floppy drive, asks: Please insert the disk.
That early in startup the dialog can instead end in a system error named for whichever
extension is loading (General Controls). --remove-stale-aliases deletes those aliases.
"""
import argparse
import collections
import fcntl
import os
import pathlib
import shutil
import struct
import sys

# HFS catalog name ordering (case- and diacritic-insensitive Mac Roman), as in machfs.
ORDER = bytes.fromhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
                      "20222328292a2b2c2f303132333435363738393a3b3c3d3e3f40414243444546"
                      "4748585a5e6067696b6d737577797b7f8d8f919396989fa1a3a5a8aaabacadae"
                      "5448585a5e6067696b6d737577797b7f8d8f919396989fa1a3a5a8afb0b1b2b3"
                      "4c505c627d819a554a564c4e505c626465666f7071727d898a8b81839c9d9e9a"
                      "b4b5b6b7b8b9ba95bbbcbdbebfc05285c1c2c3c4c5c6c7c8c9cacb578ccc5285"
                      "cdcecfd0d1d2d32627d4204a4e838787d5d624252d2ed7d8a7d9dadbdcdddedf"
                      "e0e1e2e3e4e5e6e7e8e9eaebecedeeeff0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
MDB = ">2sLLHHHHHLLHLH28pLHLLLHLL32sHHHL12sL12s"
FIELDS = ("sig crdate lsmod atrb nmfls vbmst allocptr nmalblks alblksiz clpsiz alblst nxtcnid "
          "freebks vn volbkup vseqnum wrcnt xtclpsiz ctclpsiz nmrtdirs filcnt dircnt fndrinfo "
          "vcsize vbmcsize ctlcsize xtflsize xtextrec ctflsize ctextrec").split()


class Unrepairable(Exception):
    pass


def locate(image):
    """Byte offset and length of the HFS volume."""
    if image[:2] == b"ER":
        for index in range(1, struct.unpack_from(">I", image, 516)[0] + 1):
            offset = index * 512
            if image[offset:offset + 2] != b"PM":
                break
            if image[offset + 48:offset + 80].split(b"\0")[0] == b"Apple_HFS":
                start, length = struct.unpack_from(">II", image, offset + 8)
                return start * 512, length * 512
    elif image[1024:1026] == b"BD":
        return 0, len(image)
    raise Unrepairable("no HFS volume found")


def extents(record):
    values = struct.unpack(">6H", record)
    return [(values[i], values[i + 1]) for i in (0, 2, 4) if values[i + 1]]


def sort_key(key):
    """Catalog key (reserved byte, parent ID, Pascal name) in B-tree order."""
    return struct.unpack_from(">L", key, 1)[0], bytes(ORDER[c] for c in key[6:6 + key[5]])


def extent_key(key):
    kind, number, start = struct.unpack_from(">BLH", key)
    return number, kind, start


def node(tree, index):
    """(forward link, backward link, type, height, records) of one 512-byte node."""
    raw = tree[index * 512:(index + 1) * 512]
    if len(raw) < 512:
        raise Unrepairable(f"B-tree node {index} lies outside its file")
    forward, backward, kind, height, count = struct.unpack_from(">LLBBH", raw)
    if count > 249:
        raise Unrepairable(f"B-tree node {index} is not a node")
    offsets = struct.unpack_from(f">{count + 1}H", raw, 510 - 2 * count)[::-1]
    if offsets[0] != 14 or list(offsets) != sorted(offsets) or offsets[-1] > 510 - 2 * count:
        raise Unrepairable(f"B-tree node {index} has damaged record offsets")
    return forward, backward, kind, height, [raw[a:b] for a, b in zip(offsets, offsets[1:])]


def header(tree):
    records = node(tree, 0)[4]
    if node(tree, 0)[2] != 1 or len(records) != 3 or len(records[0]) < 30:
        raise Unrepairable("B-tree header node is damaged")
    return records


def split(record):
    return record[1:1 + record[0]], record[(record[0] + 2) & ~1:]


def leaves(tree):
    """Leaf (key, value) pairs in chain order, the way Mac OS enumerates them."""
    index = struct.unpack_from(">L", header(tree)[0], 10)[0]
    result, seen = [], set()
    while index:
        if index in seen:
            raise Unrepairable("B-tree leaf chain loops")
        seen.add(index)
        index, _, kind, _, records = node(tree, index)
        if kind != 0xFF:
            raise Unrepairable("B-tree leaf chain runs into a non-leaf node")
        result += [split(record) for record in records if record[0]]
    return result


class Volume:
    def __init__(self, data):
        self.mdb = m = dict(zip(FIELDS, struct.unpack_from(MDB, data, 1024)))
        if m["sig"] != b"BD":
            raise Unrepairable("no HFS master directory block")
        self.size, self.first = m["alblksiz"], m["alblst"] * 512
        if not self.size or self.size % 512 or self.first + m["nmalblks"] * self.size > len(data) - 1024:
            raise Unrepairable("master directory block describes an impossible volume")
        self.data = data
        self.extents_extents = extents(m["xtextrec"])
        self.extents_tree = self.fork(self.extents_extents, m["xtflsize"])
        self.overflow = collections.defaultdict(list)
        for key, value in leaves(self.extents_tree):
            number, kind, start = extent_key(key)
            self.overflow[number, kind].append((start, extents(value[:12])))
        if any(number == 3 for number, _ in self.overflow):
            raise Unrepairable("the extents file is fragmented into overflow extents")
        self.catalog_extents = extents(m["ctextrec"])
        # A catalog that has outgrown its three extents continues in the extents tree. It
        # can be read and checked; repair, which rewrites the catalog in place, declines.
        self.catalog_overflowed = (4, 0) in self.overflow
        for _, more in sorted(self.overflow.pop((4, 0), [])):
            self.catalog_extents += more
        self.catalog_tree = self.fork(self.catalog_extents, m["ctflsize"])
        self.catalog = leaves(self.catalog_tree)

    def fork(self, runs, length):
        return b"".join(bytes(self.data[self.first + a * self.size:self.first + (a + n) * self.size])
                        for a, n in runs)[:length]

    def file_forks(self):
        """(name, fork label, extents, physical length) for every fork in the catalog."""
        for key, value in self.catalog:
            if value[0] == 2:
                number, = struct.unpack_from(">L", value, 20)
                name = key[6:6 + key[5]].decode("mac_roman")
                for label, kind, length_at, record_at in (("data", 0, 30, 74), ("resource", 0xFF, 40, 86)):
                    runs = extents(value[record_at:record_at + 12])
                    for _, more in sorted(self.overflow.get((number, kind), [])):
                        runs += more
                    yield name, label, runs, struct.unpack_from(">L", value, length_at)[0]


def alias_target(resources):
    """(volume name, volume creation date) from the 'alis' resource of an alias file's resource fork."""
    try:
        data, map_at = struct.unpack_from(">LL", resources)
        types = map_at + struct.unpack_from(">H", resources, map_at + 24)[0]
        for index in range(struct.unpack_from(">H", resources, types)[0] + 1):
            kind, _, references = struct.unpack_from(">4sHH", resources, types + 2 + index * 8)
            if kind == b"alis":
                at = data + int.from_bytes(resources[types + references + 5:types + references + 8], "big") + 4
                return resources[at + 11:at + 11 + resources[at + 10]], struct.unpack_from(">L", resources, at + 38)[0]
    except (struct.error, IndexError):
        pass
    return None


def is_stale(resources, volume_name, created):
    """Whether an alias file points at a volume with another name and another creation date."""
    target = alias_target(resources)
    return target is not None and target[0] != volume_name and target[1] != created


def stale_aliases(volume):
    """(file number, path, target volume) of aliases to other volumes under Apple Menu Items."""
    m = volume.mdb
    system, = struct.unpack_from(">L", m["fndrinfo"])
    folders = {struct.unpack_from(">L", value, 6)[0]: (struct.unpack_from(">L", key, 1)[0], key[6:6 + key[5]])
               for key, value in volume.catalog if value[0] == 1}

    def path(number):
        names = []
        while number in folders and number != system and len(names) < 100:
            names.append(folders[number][1])
            number = folders[number][0]
        return names[::-1] if number == system else None

    result = []
    for key, value in volume.catalog:
        if value[0] != 2 or not struct.unpack_from(">H", value, 12)[0] & 0x8000:
            continue
        inside = path(struct.unpack_from(">L", key, 1)[0])
        if not inside or inside[0] != b"Apple Menu Items":
            continue
        number, = struct.unpack_from(">L", value, 20)
        runs = extents(value[86:98])
        for _, more in sorted(volume.overflow.get((number, 0xFF), [])):
            runs += more
        resources = volume.fork(runs, struct.unpack_from(">L", value, 36)[0])
        if is_stale(resources, m["vn"], m["crdate"]):
            where = b":".join(inside + [key[6:6 + key[5]]]).decode("mac_roman")
            result.append((number, where, alias_target(resources)[0].decode("mac_roman")))
    return result


def drop_stale_aliases(volume):
    """The same for a machfs volume that is about to be written; returns the paths deleted, as tuples of names."""
    dropped = []

    def visit(folder, path):
        for name, item in list(folder.items()):
            if hasattr(item, "items"):
                visit(item, path + [name])
            elif item.flags & 0x8000 and is_stale(item.rsrc, volume.name.encode("mac_roman"), volume.crdate):
                del folder[name]
                dropped.append((*path, name))

    menu = volume.get("System Folder", {}).get("Apple Menu Items")
    if menu is not None:
        visit(menu, ["System Folder", "Apple Menu Items"])
    return dropped


def tree_problems(tree, name, order):
    """Structural faults of one B-tree file."""
    problems = []
    total = len(tree) // 512
    depth, root, count, first, last, _, key_length, nodes, free = struct.unpack_from(">HLLLLHHLL", header(tree)[0])
    bitmap, maps, index = header(tree)[2], [], node(tree, 0)[0]
    while index and index not in maps:
        maps.append(index)
        index, _, _, _, records = node(tree, index)
        bitmap += records[0]
    used = {i for i in range(min(total, len(bitmap) * 8)) if bitmap[i // 8] >> (7 - i % 8) & 1}
    if nodes != total:
        problems.append(f"{name}: header says {nodes} nodes, file holds {total}")
    if total - len(used) != free:
        problems.append(f"{name}: header says {free} free nodes, map says {total - len(used)}")
    seen, found, chain = {0, *maps}, 0, []

    def descend(index, height, low):
        nonlocal found
        if index in seen:
            raise Unrepairable(f"{name}: node {index} is linked twice")
        seen.add(index)
        _, _, kind, level, records = node(tree, index)
        if level != height or kind != (0xFF if height == 1 else 0) or not records:
            problems.append(f"{name}: node {index} has the wrong type, height or no records")
        if height == 1:
            chain.append(index)
        for position, record in enumerate(records):
            key = record[1:1 + record[0]]
            this = order(key)
            if low is not None and (this < low if position == 0 else this <= low):
                problems.append(f"{name}: keys out of order in node {index}")
            low = this
            if height == 1:
                found += 1
            else:
                at = 1 + key_length if record[0] == key_length else (record[0] + 2) & ~1
                descend(struct.unpack_from(">L", record, at)[0], height - 1, this)

    if root:
        descend(root, depth, None)
    if found != count:
        problems.append(f"{name}: header says {count} records, leaves hold {found}")
    linked, index = [], first
    while index and len(linked) <= total:
        linked.append(index)
        index = node(tree, index)[0]
    if linked != chain or (chain and chain[-1] != last):
        problems.append(f"{name}: leaf chain disagrees with the index")
    if used - seen:
        problems.append(f"{name}: {len(used - seen)} nodes marked used but not in the tree")
    if seen - used:
        problems.append(f"{name}: {len(seen - used)} tree nodes marked free")
    return problems


def check(data):
    """Every inconsistency found, as text; an empty list means the volume is sound."""
    volume = Volume(data)
    m = volume.mdb
    problems = tree_problems(volume.extents_tree, "extents tree", extent_key)
    problems += tree_problems(volume.catalog_tree, "catalog tree", sort_key)
    folders, files, threads, children, short = {}, {}, {}, collections.Counter(), 0
    for key, value in volume.catalog:
        parent, name = struct.unpack_from(">L", key, 1)[0], key[6:6 + key[5]]
        if value[0] == 1:
            valence, number = struct.unpack_from(">HL", value, 4)
            folders.setdefault(number, []).append((parent, name, valence))
            children[parent] += 1
        elif value[0] == 2:
            files[struct.unpack_from(">L", value, 20)[0]] = (parent, name)
            children[parent] += 1
        elif value[0] in (3, 4):
            threads[parent] = (struct.unpack_from(">L", value, 10)[0], value[15:15 + value[14]])
            short += len(value) < 46
        else:
            problems.append(f"catalog record of unknown type {value[0]}")
    roots = [name for parent, name, _ in folders.get(2, []) if parent == 1]
    if roots != [m["vn"]]:
        listed = ", ".join(repr(name.decode("mac_roman")) for name in roots) or "nothing"
        problems.append(f"root directory is recorded as {listed}; the volume is named {m['vn'].decode('mac_roman')!r}")
    if short:
        problems.append(f"{short} thread records are shorter than 46 bytes; a volume or folder rename will corrupt them")
    for number, records in folders.items():
        for parent, name, valence in records:
            shown = name.decode("mac_roman")
            if threads.get(number) != (parent, name):
                problems.append(f"folder {shown!r} has no matching thread record")
            if valence != children[number]:
                problems.append(f"folder {shown!r} claims {valence} items, holds {children[number]}")
            if (parent == 1) != (number == 2) or parent != 1 and parent not in folders:
                problems.append(f"folder {shown!r} lies in a folder that does not exist")
        if len(records) > 1 and number != 2:
            problems.append(f"directory ID {number} is used by {len(records)} folders")
    for number, (parent, name) in files.items():
        if parent not in folders:
            problems.append(f"file {name.decode('mac_roman')!r} lies in a folder that does not exist")
        if number in threads and threads[number] != (parent, name):
            problems.append(f"file {name.decode('mac_roman')!r} has a stale thread record")
    stray = sum(number not in folders and number not in files for number in threads)
    if stray:
        problems.append(f"{stray} thread records belong to nothing")
    for field, actual in (("filcnt", len(files)), ("dircnt", len(folders) - 1),
                          ("nmfls", sum(parent == 2 for parent, _ in files.values())),
                          ("nmrtdirs", sum(parent == 2 for records in folders.values() for parent, _, _ in records))):
        if m[field] != actual:
            problems.append(f"master directory block {field} is {m[field]}, catalog holds {actual}")
    if m["nxtcnid"] <= max([*folders, *files, 15]):
        problems.append("master directory block would hand out a catalog ID already in use")
    owner = {}

    def claim(runs, who):
        for start, count in runs:
            for block in range(start, start + count):
                if block >= m["nmalblks"] or block in owner:
                    other = owner.get(block, "the end of the volume")
                    problems.append(f"{who} overlaps {other}")
                    return
                owner[block] = who

    claim(volume.extents_extents, "extents file")
    claim(volume.catalog_extents, "catalog file")
    for name, label, runs, length in volume.file_forks():
        if sum(count for _, count in runs) * volume.size != length:
            problems.append(f"{name!r} {label} fork extents do not match its length")
        claim(runs, f"{name!r} {label} fork")
    bitmap = data[m["vbmst"] * 512:m["vbmst"] * 512 + (m["nmalblks"] + 7) // 8]
    marked = {block for block in range(m["nmalblks"]) if bitmap[block // 8] >> (7 - block % 8) & 1}
    if set(owner) - marked:
        problems.append(f"{len(set(owner) - marked)} blocks in use are marked free")
    if marked - set(owner):
        problems.append(f"{len(marked - set(owner))} blocks are marked used but belong to nothing")
    if m["freebks"] != m["nmalblks"] - len(marked):
        problems.append(f"master directory block says {m['freebks']} free blocks, bitmap says {m['nmalblks'] - len(marked)}")
    return problems


def pack_node(forward, backward, kind, height, records):
    raw = bytearray(512)
    struct.pack_into(">LLBBH", raw, 0, forward, backward, kind, height, len(records))
    at = 14
    for index, record in enumerate(records):
        struct.pack_into(">H", raw, 510 - 2 * index, at)
        raw[at:at + len(record)] = record
        at += len(record)
    struct.pack_into(">H", raw, 510 - 2 * len(records), at)
    return raw


def build_catalog(records, minimum, per_block):
    """Serialise sorted (key, value) pairs as a catalog B-tree of whole allocation blocks."""
    level = []
    for key, value in records:
        record = bytes([len(key)]) + key + bytes(1 - len(key) % 2) + value + bytes(len(value) % 2)
        if not level or 14 + sum(map(len, level[-1])) + len(record) + 2 * (len(level[-1]) + 2) > 512:
            level.append([])
        level[-1].append(record)
    nodes, height, first = {}, 1, 1  # node number -> (links, type, height, records)
    while True:
        for offset, group in enumerate(level):
            number = first + offset
            nodes[number] = (number + 1 if offset + 1 < len(level) else 0, number - 1 if offset else 0,
                             0xFF if height == 1 else 0, height, group)
        if len(level) == 1:
            break
        # Eight pointers per index node, as machfs does, leaves room for later splits.
        level = [[b"\x25" + child[0][1:1 + child[0][0]].ljust(37, b"\0") + struct.pack(">L", first + at + i)
                  for i, child in enumerate(level[at:at + 8])] for at in range(0, len(level), 8)]
        first, height = len(nodes) + 1, height + 1
    used = len(nodes) + 1
    total = max(minimum, used)
    while True:
        maps = max(0, -(-(total - 2048) // 3952))
        need = -(-(used + maps) // per_block) * per_block
        if need <= total:
            break
        total = need
    bits = 2048 + 3952 * maps
    bitmap = (((1 << used + maps) - 1) << (bits - used - maps)).to_bytes(bits // 8, "big")
    last_leaf = max(number for number, entry in nodes.items() if entry[3] == 1)
    header = struct.pack(">HLLLLHHLL76x", height, first, len(records), 1, last_leaf, 512, 37,
                         total, total - used - maps)
    tree = bytearray(total * 512)
    tree[:512] = pack_node(used if maps else 0, 0, 1, 0, [header, bytes(128), bitmap[:256]])
    for number, entry in nodes.items():
        tree[number * 512:(number + 1) * 512] = pack_node(*entry)
    for index in range(maps):
        number = used + index
        tree[number * 512:(number + 1) * 512] = pack_node(
            number + 1 if index + 1 < maps else 0, 0, 2, 0, [bitmap[256 + 494 * index:750 + 494 * index]])
    return bytes(tree)


def repair(data, remove=()):
    """Return (repaired volume, list of changes); raise Unrepairable rather than guess.

    `remove` lists (file number, path, ...) entries, as `stale_aliases` returns them, of
    files to delete along the way.
    """
    data = bytearray(data)
    volume = Volume(data)
    if volume.catalog_overflowed:
        raise Unrepairable("the catalog file continues in overflow extents, which this tool checks but cannot rewrite")
    m, changes = volume.mdb, []
    numbers = {entry[0] for entry in remove}
    if any(number in numbers for number, _ in volume.overflow):
        raise Unrepairable("a file to remove has overflow extents, which this tool does not rewrite")
    volume.catalog = [(key, value) for key, value in volume.catalog
                      if not (value[0] in (2, 4) and struct.unpack_from(">L", value if value[0] == 2 else key,
                                                                         20 if value[0] == 2 else 1)[0] in numbers)]
    changes += [f"removed {entry[1]}" for entry in remove]
    folders, files, threaded, roots, short = {}, {}, set(), [], 0
    for key, value in volume.catalog:
        parent, name = struct.unpack_from(">L", key, 1)[0], key[6:6 + key[5]]
        if value[0] == 1:
            number, = struct.unpack_from(">L", value, 6)
            if parent == 1:
                roots.append((name, number, value))
                continue
            if number in folders:
                raise Unrepairable(f"directory ID {number} is used by two folders")
            folders[number] = [parent, name, bytearray(value)]
        elif value[0] == 2:
            files[struct.unpack_from(">L", value, 20)[0]] = [parent, name, bytearray(value)]
        elif value[0] in (3, 4):
            threaded.add(parent)
            short += len(value) < 46
        else:
            raise Unrepairable(f"catalog record of unknown type {value[0]}")
    candidates = [(name, value) for name, number, value in roots if number == 2]
    if not candidates or len(candidates) != len(roots):
        raise Unrepairable("the root directory record is missing or shares its level with another folder")
    _, value = next((c for c in candidates if c[0] == m["vn"]), candidates[0])
    folders[2] = [1, m["vn"], bytearray(value)]
    stale = [n.decode("mac_roman") for n, _ in candidates if n != m["vn"]]
    if stale:
        changes.append(f"root directory recorded as {', '.join(map(repr, stale))}: now only {m['vn'].decode('mac_roman')!r}")
    lost = [n.decode("mac_roman") for p, n, _ in [*folders.values(), *files.values()] if p != 1 and p not in folders]
    if lost:
        raise Unrepairable(f"{len(lost)} items lie in folders that no longer exist, such as {lost[0]!r}")
    children = collections.Counter(parent for parent, _, _ in [*folders.values(), *files.values()])
    records, recounted = [], 0
    for number, (parent, name, value) in folders.items():
        if struct.unpack_from(">H", value, 4)[0] != children[number]:
            struct.pack_into(">H", value, 4, children[number])
            recounted += 1
        records.append((b"\0" + struct.pack(">LB", parent, len(name)) + name, bytes(value)))
        records.append((b"\0" + struct.pack(">LB", number, 0), struct.pack(">B9xL32p", 3, parent, name)))
    for number, (parent, name, value) in files.items():
        value[2] = value[2] | 2 if number in threaded else value[2] & ~2
        records.append((b"\0" + struct.pack(">LB", parent, len(name)) + name, bytes(value)))
        if number in threaded:
            records.append((b"\0" + struct.pack(">LB", number, 0), struct.pack(">B9xL32p", 4, parent, name)))
    records.sort(key=lambda record: sort_key(record[0]))
    if any(sort_key(a[0]) == sort_key(b[0]) for a, b in zip(records, records[1:])):
        raise Unrepairable("two items in one folder share a name")
    if short:
        changes.append(f"{short} short thread records rewritten at full length")
    if folders.keys() - threaded:
        changes.append(f"{len(folders.keys() - threaded)} missing folder thread records added")
    if threaded - folders.keys() - files.keys():
        changes.append(f"{len(threaded - folders.keys() - files.keys())} thread records for deleted items dropped")
    if recounted:
        changes.append(f"item counts corrected in {recounted} folder(s)")

    used = {block for start, count in volume.extents_extents for block in range(start, start + count)}
    for _, _, runs, _ in volume.file_forks():
        used.update(block for start, count in runs for block in range(start, start + count))
    runs = list(volume.catalog_extents)
    have = sum(count for _, count in runs)
    tree = build_catalog(records, have * volume.size // 512, volume.size // 512)
    need = len(tree) // volume.size
    if need > have:
        start, count = runs[-1]
        taken = used | {block for a, n in runs for block in range(a, a + n)}
        if all(block < m["nmalblks"] and block not in taken for block in range(start + count, start + need - have + count)):
            runs[-1] = (start, count + need - have)
        else:
            free = 0
            for block in range(m["nmalblks"]):
                free = 0 if block in used else free + 1
                if free == need:
                    runs = [(block - need + 1, need)]
                    break
            else:
                raise Unrepairable("no contiguous free space large enough for the rebuilt catalog")
        changes.append(f"catalog file grown from {have} to {need} allocation blocks")
    at = 0
    for start, count in runs:
        data[volume.first + start * volume.size:volume.first + (start + count) * volume.size] = \
            tree[at:at + count * volume.size]
        at += count * volume.size
    used.update(block for start, count in runs for block in range(start, start + count))

    bitmap = bytearray((m["nmalblks"] + 7) // 8)
    for block in used:
        if block < m["nmalblks"]:
            bitmap[block // 8] |= 0x80 >> block % 8
    at = m["vbmst"] * 512
    if data[at:at + len(bitmap)] != bitmap:
        changes.append("allocation bitmap rewritten from the files' extents")
        data[at:at + len(bitmap)] = bitmap
    fixed = dict(m, atrb=(m["atrb"] | 0x0100) & ~0x4800, filcnt=len(files), dircnt=len(folders) - 1,
                 nmfls=sum(parent == 2 for parent, _, _ in files.values()),
                 nmrtdirs=sum(parent == 2 for parent, _, _ in folders.values()),
                 nxtcnid=max(m["nxtcnid"], max([*folders, *files]) + 1),
                 freebks=m["nmalblks"] - sum(block < m["nmalblks"] for block in used), ctflsize=len(tree),
                 ctextrec=struct.pack(">6H", *[x for run in runs + [(0, 0)] * (3 - len(runs)) for x in run]))
    wrong = [field for field in FIELDS if fixed[field] != m[field] and field not in ("ctflsize", "ctextrec")]
    if wrong:
        changes.append(f"master directory block fields corrected: {', '.join(wrong)}")
    struct.pack_into(MDB, data, 1024, *[fixed[field] for field in FIELDS])
    data[len(data) - 1024:len(data) - 512] = data[1024:1536]
    remaining = check(data)
    if remaining:
        raise Unrepairable("; ".join(remaining[:5]))
    return bytes(data), changes


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("image", type=pathlib.Path)
    parser.add_argument("--repair", action="store_true", help="fix the problems in place")
    parser.add_argument("--remove-stale-aliases", action="store_true",
                        help="delete Apple Menu Items aliases to other volumes, and repair")
    args = parser.parse_args()
    with args.image.open("r+b" if args.repair or args.remove_stale_aliases else "rb") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            sys.exit(f"{args.image} is locked by another program, usually a running emulator. "
                     "Shut the guest down and quit it first.")
        image = file.read()
        try:
            start, length = locate(image)
            problems = check(image[start:start + length])
            for problem in problems:
                print(" -", problem)
            stale = stale_aliases(Volume(image[start:start + length])) if args.remove_stale_aliases else []
            if args.remove_stale_aliases and not stale:
                print(f"{args.image}: no aliases to other volumes in Apple Menu Items.")
            if not problems and not stale:
                if not args.remove_stale_aliases:
                    print(f"{args.image}: no problems found.")
                return 0
            if not args.repair and not stale:
                print(f"{args.image}: {len(problems)} problem(s). Run again with --repair to fix them.")
                return 1
            for _, where, target in stale:
                print(f" - {where} points at the disk {target!r}")
            fixed, changes = repair(image[start:start + length], remove=stale)
        except Unrepairable as error:
            sys.exit(f"{args.image}: cannot be repaired by this tool: {error}")
        backup = args.image.with_name(args.image.name + (".before-alias-removal" if stale else ".before-repair"))
        shutil.copyfile(args.image, backup)
        file.seek(start)
        file.write(fixed)
        file.flush()
        os.fsync(file.fileno())
    print(f"{args.image}: repaired and verified. Previous contents kept in {backup}.")
    for change in changes:
        print(" *", change)
    return 0


if __name__ == "__main__":
    sys.exit(main())
