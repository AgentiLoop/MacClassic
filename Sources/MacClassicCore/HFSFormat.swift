import Foundation

/// Writes empty HFS volumes, for new floppy and hard disk images. The layout is that of
/// Inside Macintosh: Files, chapter 2 ("Data Organization on Volumes"): boot blocks, the
/// master directory block, the volume bitmap, then allocation blocks holding the extents
/// and catalog B-trees, with a copy of the master directory block in the second-to-last
/// sector. Thread records are written at their full 46 bytes; see Tools/repair_hfs.py
/// for what short ones lead to.
public enum HFSFormat {
    public enum FormatError: Error, Equatable, LocalizedError {
        case invalidName, invalidSize(Int), noDriver

        public var errorDescription: String? {
            switch self {
            case .invalidName: return "A volume name has 1 to 27 characters of the Mac OS Roman set and no colon."
            case .invalidSize(let sectors): return "A volume of \(sectors) sectors is outside the 400K to 2 GB this formatter writes."
            case .noDriver: return "The image has no Apple partition map with a disk driver partition to copy."
            }
        }
    }

    /// A volume name in Mac OS Roman, or nil if Mac OS could not use it.
    public static func nameBytes(_ name: String) -> [UInt8]? {
        guard !name.contains(":"), let data = name.data(using: .macOSRoman), (1...27).contains(data.count) else { return nil }
        return Array(data)
    }

    /// Seconds since January 1, 1904, local time, as Mac OS keeps dates.
    static func macDate(_ date: Date) -> UInt32 {
        UInt32(truncatingIfNeeded: Int(date.timeIntervalSince1970) + 2_082_844_800 + TimeZone.current.secondsFromGMT(for: date))
    }

    /// An empty volume of `sectors` 512-byte sectors: 1,594 allocation blocks on an 800K
    /// disk and 2,874 on a 1.4 MB one, as Mac OS itself lays them out. Larger volumes
    /// get larger allocation blocks, since HFS counts them in 16 bits.
    public static func emptyVolume(named name: String, sectors: Int, date: Date = Date()) throws -> [UInt8] {
        guard let nameBytes = nameBytes(name) else { throw FormatError.invalidName }
        guard (800...4_194_304).contains(sectors) else { throw FormatError.invalidSize(sectors) }
        let perBlock = sectors / 65_536 + 1
        let blockSize = perBlock * 512
        let bitmapSectors = (sectors / perBlock + 4095) / 4096
        let firstSector = 3 + bitmapSectors
        let blocks = (sectors - firstSector - 2) / perBlock
        // Each B-tree file starts at one clump: 1/128 of the volume, in whole allocation blocks.
        let treeBlocks = (sectors * 4 + blockSize - 1) / blockSize
        let treeBytes = treeBlocks * blockSize
        let now = macDate(date)

        var volume = [UInt8](repeating: 0, count: sectors * 512)
        func put(_ value: Int, at offset: Int, bytes: Int) {
            for index in 0..<bytes { volume[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
        }
        let mdb = 1024
        put(0x4244, at: mdb, bytes: 2)                     // drSigWord
        put(Int(now), at: mdb + 2, bytes: 4)               // drCrDate
        put(Int(now), at: mdb + 6, bytes: 4)               // drLsMod
        put(0x0100, at: mdb + 10, bytes: 2)                // drAtrb: unmounted cleanly
        put(3, at: mdb + 14, bytes: 2)                     // drVBMSt
        put(2 * treeBlocks, at: mdb + 16, bytes: 2)        // drAllocPtr
        put(blocks, at: mdb + 18, bytes: 2)                // drNmAlBlks
        put(blockSize, at: mdb + 20, bytes: 4)             // drAlBlkSiz
        put(4 * blockSize, at: mdb + 24, bytes: 4)         // drClpSiz
        put(firstSector, at: mdb + 28, bytes: 2)           // drAlBlSt
        put(16, at: mdb + 30, bytes: 4)                    // drNxtCNID
        put(blocks - 2 * treeBlocks, at: mdb + 34, bytes: 2) // drFreeBks
        volume[mdb + 36] = UInt8(nameBytes.count)          // drVN
        volume.replaceSubrange((mdb + 37)..<(mdb + 37 + nameBytes.count), with: nameBytes)
        put(treeBytes, at: mdb + 74, bytes: 4)             // drXTClpSiz
        put(treeBytes, at: mdb + 78, bytes: 4)             // drCTClpSiz
        put(treeBytes, at: mdb + 130, bytes: 4)            // drXTFlSize
        put(treeBlocks, at: mdb + 136, bytes: 2)           // drXTExtRec: blocks 0 ..< treeBlocks
        put(treeBytes, at: mdb + 146, bytes: 4)            // drCTFlSize
        put(treeBlocks, at: mdb + 150, bytes: 2)           // drCTExtRec: the next treeBlocks
        put(treeBlocks, at: mdb + 152, bytes: 2)
        volume.replaceSubrange(((sectors - 2) * 512)..<((sectors - 1) * 512), with: volume[mdb..<(mdb + 512)])
        for block in 0..<(2 * treeBlocks) { volume[3 * 512 + block / 8] |= 0x80 >> UInt8(block % 8) }

        // The catalog holds the root directory, named after the volume, and its thread.
        func long(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - $0 * 8)) } }
        var directory: [UInt8] = [UInt8(6 + nameBytes.count), 0, 0, 0, 0, 1, UInt8(nameBytes.count)] + nameBytes
        if directory.count % 2 != 0 { directory.append(0) }
        directory += [1, 0, 0, 0, 0, 0, 0, 0, 0, 2] + long(now) + long(now) + [UInt8](repeating: 0, count: 52)
        let thread: [UInt8] = [6, 0, 0, 0, 0, 2, 0, 0] + [3, 0] + [UInt8](repeating: 0, count: 8) + [0, 0, 0, 1]
            + [UInt8(nameBytes.count)] + nameBytes + [UInt8](repeating: 0, count: 31 - nameBytes.count)
        let start = firstSector * 512
        volume.replaceSubrange(start..<(start + treeBytes), with: tree(nodes: treeBytes / 512, keyLength: 7, leaf: []))
        volume.replaceSubrange((start + treeBytes)..<(start + 2 * treeBytes),
                               with: tree(nodes: treeBytes / 512, keyLength: 37, leaf: [directory, thread]))
        return volume
    }

    /// A B-tree file of `nodes` 512-byte nodes: the header node, one leaf holding `leaf`
    /// (none for an empty tree), and map nodes for the nodes beyond the 2,048 that the
    /// header's own map record covers.
    private static func tree(nodes: Int, keyLength: Int, leaf: [[UInt8]]) -> [UInt8] {
        var tree = [UInt8](repeating: 0, count: nodes * 512)
        func put(_ value: Int, at offset: Int, bytes: Int) {
            for index in 0..<bytes { tree[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
        }
        let leaves = leaf.isEmpty ? 0 : 1
        let maps = nodes > 2048 ? (nodes - 2048 + 3951) / 3952 : 0
        let used = 1 + leaves + maps
        put(maps > 0 ? 1 + leaves : 0, at: 0, bytes: 4)   // ndFLink: the first map node
        tree[8] = 1                                       // ndType: header
        put(3, at: 10, bytes: 2)                          // header, reserved and map records
        put(leaves, at: 14, bytes: 2)                     // bthDepth
        put(leaves, at: 16, bytes: 4)                     // bthRoot
        put(leaf.count, at: 20, bytes: 4)                 // bthNRecs
        put(leaves, at: 24, bytes: 4)                     // bthFNode
        put(leaves, at: 28, bytes: 4)                     // bthLNode
        put(512, at: 32, bytes: 2)                        // bthNodeSize
        put(keyLength, at: 34, bytes: 2)                  // bthKeyLen
        put(nodes, at: 36, bytes: 4)                      // bthNNodes
        put(nodes - used, at: 40, bytes: 4)               // bthFree
        for node in 0..<used { tree[248 + node / 8] |= 0x80 >> UInt8(node % 8) }
        for (index, offset) in [14, 120, 248, 504].enumerated() { put(offset, at: 510 - 2 * index, bytes: 2) }
        if leaves == 1 {
            let base = 512
            tree[base + 8] = 0xFF                         // ndType: leaf
            tree[base + 9] = 1                            // ndNHeight
            put(leaf.count, at: base + 10, bytes: 2)
            var offset = 14
            for (index, record) in leaf.enumerated() {
                put(offset, at: base + 510 - 2 * index, bytes: 2)
                tree.replaceSubrange((base + offset)..<(base + offset + record.count), with: record)
                offset += record.count
            }
            put(offset, at: base + 510 - 2 * leaf.count, bytes: 2)
        }
        for index in 0..<maps {
            let base = (1 + leaves + index) * 512
            put(index + 1 < maps ? 2 + leaves + index : 0, at: base, bytes: 4)
            tree[base + 8] = 2                            // ndType: map
            put(1, at: base + 10, bytes: 2)
            put(14, at: base + 510, bytes: 2)             // one 494-byte map record
            put(508, at: base + 508, bytes: 2)
        }
        return tree
    }
}

/// Builds a SCSI hard disk image around an empty volume: driver descriptor map, Apple
/// partition map, a disk driver and one HFS partition, laid out as
/// Tools/prepare_scsi_disk.py lays out its disks. The driver is Apple's code and is not
/// part of this project, so it is copied from an image that already has one.
public enum HardDiskImage {
    public struct Driver: Equatable, Sendable {
        /// The driver's partition map entry, with its boot size, checksum and processor.
        var entry: [UInt8]
        /// The whole driver partition.
        var partition: [UInt8]
        /// Size in sectors and type from the driver descriptor map.
        var descriptorSize: Int
        var descriptorType: Int
        public var sectors: Int { partition.count / 512 }
    }

    /// The disk driver of a partitioned hard disk image.
    public static func driver(from media: MediaFile) throws -> Driver {
        func long(_ bytes: [UInt8], _ at: Int) -> Int { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        func word(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        let head = try media.read(at: 0, count: 1024)
        guard word(head, 0) == 0x4552, word(head, 2) == 512, word(head, 512) == 0x504D,
              case let count = long(head, 516), (1...62).contains(count) else { throw HFSFormat.FormatError.noDriver }
        for index in 1...count {
            let entry = try media.read(at: index * 512, count: 512)
            guard word(entry, 0) == 0x504D else { break }
            let start = long(entry, 8), length = long(entry, 12)
            guard entry[48..<80].starts(with: "Apple_Driver".utf8), (1...2048).contains(length),
                  (start + length) * 512 <= media.size else { continue }
            // The descriptor that points at this partition says how much of it is code.
            var size = max(1, (long(entry, 96) + 511) / 512), type = 1
            for descriptor in 0..<min(word(head, 16), 8) where long(head, 18 + descriptor * 8) == start {
                size = word(head, 22 + descriptor * 8)
                type = word(head, 24 + descriptor * 8)
            }
            return Driver(entry: entry, partition: try media.read(at: start * 512, count: length * 512),
                          descriptorSize: size, descriptorType: type)
        }
        throw HFSFormat.FormatError.noDriver
    }

    /// An image of `megabytes` MiB: the partition map in sectors 1–63, the driver from
    /// sector 64 and an empty volume named `volumeName` in the rest.
    public static func make(volumeName: String, megabytes: Int, driver: Driver, date: Date = Date()) throws -> [UInt8] {
        let total = megabytes * 2048
        let driverStart = 64, volumeStart = driverStart + driver.sectors
        guard megabytes >= 1, total - volumeStart >= 800 else { throw HFSFormat.FormatError.invalidSize(total) }
        let volume = try HFSFormat.emptyVolume(named: volumeName, sectors: total - volumeStart, date: date)
        var image = [UInt8](repeating: 0, count: volumeStart * 512)
        func put(_ value: Int, at offset: Int, bytes: Int) {
            for index in 0..<bytes { image[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
        }
        func text(_ string: String, at offset: Int) { image.replaceSubrange(offset..<(offset + string.utf8.count), with: string.utf8) }
        // Driver descriptor map: 512-byte blocks, one driver.
        put(0x4552, at: 0, bytes: 2)
        put(512, at: 2, bytes: 2)
        put(total, at: 4, bytes: 4)
        put(1, at: 8, bytes: 2)
        put(1, at: 10, bytes: 2)
        put(1, at: 16, bytes: 2)
        put(driverStart, at: 18, bytes: 4)
        put(driver.descriptorSize, at: 22, bytes: 2)
        put(driver.descriptorType, at: 24, bytes: 2)
        func entry(_ index: Int, start: Int, length: Int, name: String, type: String, status: Int) {
            let at = index * 512
            put(0x504D, at: at, bytes: 2)
            put(3, at: at + 4, bytes: 4)
            put(start, at: at + 8, bytes: 4)
            put(length, at: at + 12, bytes: 4)
            text(name, at: at + 16)
            text(type, at: at + 48)
            put(length, at: at + 84, bytes: 4)
            put(status, at: at + 88, bytes: 4)
        }
        entry(1, start: 1, length: 63, name: "Apple", type: "Apple_partition_map", status: 0x37)
        // The driver's entry keeps everything the ROM checks; only its place changes.
        image.replaceSubrange(1024..<1536, with: driver.entry)
        put(3, at: 1024 + 4, bytes: 4)
        put(driverStart, at: 1024 + 8, bytes: 4)
        entry(3, start: volumeStart, length: total - volumeStart, name: "MacOS", type: "Apple_HFS", status: 0xB7)
        image.replaceSubrange((driverStart * 512)..<(volumeStart * 512), with: driver.partition)
        return image + volume
    }
}
