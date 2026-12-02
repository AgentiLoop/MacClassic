import Foundation
import Testing
@testable import MacClassicCore

private func word(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
private func long(_ bytes: [UInt8], _ at: Int) -> Int { word(bytes, at) << 16 | word(bytes, at + 2) }

/// Checks what every empty volume must satisfy and returns (allocation blocks, tree nodes).
private func verify(_ volume: [UInt8], name: String, sourceLocation: SourceLocation = #_sourceLocation) -> (blocks: Int, nodes: Int) {
    let sectors = volume.count / 512, mdb = 1024
    let blocks = word(volume, mdb + 18), blockSize = long(volume, mdb + 20), first = word(volume, mdb + 28) * 512
    #expect(word(volume, mdb) == 0x4244 && word(volume, mdb + 10) == 0x0100 && word(volume, mdb + 14) == 3, sourceLocation: sourceLocation)
    #expect(Array(volume[(mdb + 36)..<(mdb + 37 + name.utf8.count)]) == [UInt8(name.utf8.count)] + Array(name.utf8), sourceLocation: sourceLocation)
    #expect(long(volume, mdb + 30) == 16 && long(volume, mdb + 84) == 0 && long(volume, mdb + 88) == 0, sourceLocation: sourceLocation)
    #expect(long(volume, mdb + 2) > 3_800_000_000 && long(volume, mdb + 2) == long(volume, mdb + 6), sourceLocation: sourceLocation)
    // The allocation area fits in front of the alternate MDB, which is a copy.
    #expect(blockSize % 512 == 0 && first + blocks * blockSize <= (sectors - 2) * 512, sourceLocation: sourceLocation)
    #expect((sectors - 2) * 512 - (first + blocks * blockSize) < blockSize, sourceLocation: sourceLocation)
    #expect(Array(volume[((sectors - 2) * 512)..<((sectors - 1) * 512)]) == Array(volume[mdb..<(mdb + 512)]), sourceLocation: sourceLocation)
    // Two B-tree files of one clump each at the start, and nothing else, are allocated.
    let treeBytes = long(volume, mdb + 130), treeBlocks = treeBytes / blockSize, nodes = treeBytes / 512
    #expect(treeBytes % blockSize == 0 && long(volume, mdb + 146) == treeBytes && long(volume, mdb + 74) == treeBytes, sourceLocation: sourceLocation)
    #expect(word(volume, mdb + 134) == 0 && word(volume, mdb + 136) == treeBlocks, sourceLocation: sourceLocation)
    #expect(word(volume, mdb + 150) == treeBlocks && word(volume, mdb + 152) == treeBlocks, sourceLocation: sourceLocation)
    #expect(word(volume, mdb + 34) == blocks - 2 * treeBlocks && word(volume, mdb + 16) == 2 * treeBlocks, sourceLocation: sourceLocation)
    let bitmap = volume[(3 * 512)..<first]
    #expect(bitmap.reduce(0) { $0 + $1.nonzeroBitCount } == 2 * treeBlocks, sourceLocation: sourceLocation)
    #expect((0..<(2 * treeBlocks)).allSatisfy { volume[3 * 512 + $0 / 8] & (0x80 >> UInt8($0 % 8)) != 0 }, sourceLocation: sourceLocation)
    #expect(bitmap.count * 8 >= blocks, sourceLocation: sourceLocation)

    // Both trees: header node, map nodes chained from it for nodes past 2,048, counts that agree.
    let maps = nodes > 2048 ? (nodes - 2048 + 3951) / 3952 : 0
    for (tree, keyLength, leaves) in [(first, 7, 0), (first + treeBytes, 37, 1)] {
        #expect(volume[tree + 8] == 1 && word(volume, tree + 10) == 3, sourceLocation: sourceLocation)
        #expect(word(volume, tree + 14) == leaves && long(volume, tree + 16) == leaves && long(volume, tree + 20) == 2 * leaves, sourceLocation: sourceLocation)
        #expect(long(volume, tree + 24) == leaves && long(volume, tree + 28) == leaves, sourceLocation: sourceLocation)
        #expect(word(volume, tree + 32) == 512 && word(volume, tree + 34) == keyLength && long(volume, tree + 36) == nodes, sourceLocation: sourceLocation)
        #expect(long(volume, tree + 40) == nodes - 1 - leaves - maps, sourceLocation: sourceLocation)
        #expect((0..<4).map { word(volume, tree + 510 - 2 * $0) } == [14, 120, 248, 504], sourceLocation: sourceLocation)
        #expect(volume[(tree + 248)..<(tree + 504)].reduce(0) { $0 + $1.nonzeroBitCount } == 1 + leaves + maps, sourceLocation: sourceLocation)
        var node = long(volume, tree), chain = 0
        while node != 0 && chain <= maps {
            let at = tree + node * 512
            #expect(node == 1 + leaves + chain && volume[at + 8] == 2 && word(volume, at + 10) == 1, sourceLocation: sourceLocation)
            #expect(word(volume, at + 510) == 14 && word(volume, at + 508) == 508, sourceLocation: sourceLocation)
            #expect(volume[(at + 14)..<(at + 508)].allSatisfy { $0 == 0 }, sourceLocation: sourceLocation)
            node = long(volume, at)
            chain += 1
        }
        #expect(chain == maps && 2048 + 3952 * maps >= nodes, sourceLocation: sourceLocation)
    }
    // The catalog's one leaf: the root directory under the volume's name, then its thread.
    let leaf = first + treeBytes + 512, length = name.utf8.count
    #expect(volume[leaf + 8] == 0xFF && volume[leaf + 9] == 1 && word(volume, leaf + 10) == 2 && long(volume, leaf) == 0, sourceLocation: sourceLocation)
    let directory = word(volume, leaf + 510), thread = word(volume, leaf + 508), end = word(volume, leaf + 506)
    #expect(directory == 14 && thread % 2 == 0 && end - thread == 8 + 46, sourceLocation: sourceLocation)
    #expect(Array(volume[(leaf + 14)..<(leaf + 21 + length)]) == [UInt8(6 + length), 0, 0, 0, 0, 1, UInt8(length)] + Array(name.utf8), sourceLocation: sourceLocation)
    let record = leaf + thread - 70
    #expect(Array(volume[record..<(record + 10)]) == [1, 0, 0, 0, 0, 0, 0, 0, 0, 2] && long(volume, record + 10) == long(volume, mdb + 2), sourceLocation: sourceLocation)
    #expect(Array(volume[(leaf + thread)..<(leaf + thread + 8)]) == [6, 0, 0, 0, 0, 2, 0, 0], sourceLocation: sourceLocation)
    let value = leaf + thread + 8
    #expect(volume[value] == 3 && long(volume, value + 10) == 1, sourceLocation: sourceLocation)
    #expect(Array(volume[(value + 14)..<(value + 46)]) == [UInt8(length)] + Array(name.utf8) + [UInt8](repeating: 0, count: 31 - length), sourceLocation: sourceLocation)
    return (blocks, nodes)
}

@Test func hfsFormatWritesFloppySizesAsMacOSDoes() throws {
    let large = try HFSFormat.emptyVolume(named: "New Floppy", sectors: 2880)
    #expect(large.count == 1_474_560)
    #expect(verify(large, name: "New Floppy") == (2874, 23))
    #expect(word(large, 1024 + 28) == 4 && long(large, 1024 + 20) == 512)
    let double = try HFSFormat.emptyVolume(named: "A", sectors: 1600)
    #expect(verify(double, name: "A").blocks == 1594)
    #expect(verify(try HFSFormat.emptyVolume(named: "Twenty-seven characters !!!", sectors: 800), name: "Twenty-seven characters !!!").blocks == 794)
    // The boot blocks are empty: not a startup disk.
    #expect(large[..<1024].allSatisfy { $0 == 0 })
    // The same instant gives the same bytes.
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(try HFSFormat.emptyVolume(named: "X", sectors: 1600, date: date) == HFSFormat.emptyVolume(named: "X", sectors: 1600, date: date))
}

@Test func hfsFormatScalesAllocationBlocksAndMapsLargeTrees() throws {
    // 65,536 sectors is the first size that needs 1K allocation blocks.
    #expect(long(try HFSFormat.emptyVolume(named: "Edge", sectors: 65_535), 1024 + 20) == 512)
    let edge = try HFSFormat.emptyVolume(named: "Edge", sectors: 65_536)
    #expect(long(edge, 1024 + 20) == 1024 && verify(edge, name: "Edge").blocks <= 65_535)
    // 320 MB: 5.5K blocks and trees of more than 2,048 nodes, so with one map node each.
    let big = try HFSFormat.emptyVolume(named: "Big Disk", sectors: 320 * 2048)
    let (blocks, nodes) = verify(big, name: "Big Disk")
    #expect(long(big, 1024 + 20) == 11 * 512 && blocks > 59_000 && nodes > 2048 && nodes < 2048 + 3952)
    // 1 GB needs two map nodes.
    let huge = try HFSFormat.emptyVolume(named: "Huge", sectors: 1024 * 2048)
    #expect(verify(huge, name: "Huge").nodes > 2048 + 3952)
}

@Test func hfsFormatRejectsBadNamesAndSizes() throws {
    #expect(HFSFormat.nameBytes("Caf\u{E9} \u{2122}") == [0x43, 0x61, 0x66, 0x8E, 0x20, 0xAA]) // Mac OS Roman
    for name in ["", "a:b", String(repeating: "x", count: 28), "disk \u{1F4BE}"] {
        #expect(HFSFormat.nameBytes(name) == nil)
        #expect(throws: HFSFormat.FormatError.invalidName) { try HFSFormat.emptyVolume(named: name, sectors: 2880) }
    }
    #expect(throws: HFSFormat.FormatError.invalidSize(799)) { try HFSFormat.emptyVolume(named: "x", sectors: 799) }
    #expect(throws: HFSFormat.FormatError.invalidSize(4_194_305)) { try HFSFormat.emptyVolume(named: "x", sectors: 4_194_305) }
}

/// A partitioned image whose driver partition sits at `start` and holds recognisable bytes.
private func sourceImage(driverStart start: Int, driverSectors: Int, type: String = "Apple_Driver43") throws -> URL {
    var image = [UInt8](repeating: 0, count: (start + driverSectors + 900) * 512)
    func put(_ value: Int, at offset: Int, bytes: Int) {
        for index in 0..<bytes { image[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
    }
    put(0x4552, at: 0, bytes: 2); put(512, at: 2, bytes: 2); put(image.count / 512, at: 4, bytes: 4)
    put(1, at: 16, bytes: 2); put(start, at: 18, bytes: 4); put(9, at: 22, bytes: 2); put(0x0701, at: 24, bytes: 2)
    for (index, entry) in [(1, 63, "Apple_partition_map"), (start + driverSectors, 900, "Apple_HFS"), (start, driverSectors, type)].enumerated() {
        let at = (index + 1) * 512
        put(0x504D, at: at, bytes: 2); put(3, at: at + 4, bytes: 4); put(entry.0, at: at + 8, bytes: 4); put(entry.1, at: at + 12, bytes: 4)
        image.replaceSubrange((at + 48)..<(at + 48 + entry.2.utf8.count), with: entry.2.utf8)
    }
    // The driver's entry is the third: boot size, checksum, processor.
    put(4321, at: 3 * 512 + 96, bytes: 4); put(0xBEEF, at: 3 * 512 + 116, bytes: 4)
    image.replaceSubrange((3 * 512 + 120)..<(3 * 512 + 125), with: "68000".utf8)
    for index in 0..<(driverSectors * 512) { image[start * 512 + index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macclassic-hd-\(UUID().uuidString).img")
    try Data(image).write(to: url)
    return url
}

@Test func hardDiskImageCopiesTheDriverAndWrapsAVolume() throws {
    let url = try sourceImage(driverStart: 200, driverSectors: 32)
    defer { try? FileManager.default.removeItem(at: url) }
    let source = try MediaFile(url: url)
    let driver = try HardDiskImage.driver(from: source)
    #expect(driver.sectors == 32 && driver.descriptorSize == 9 && driver.descriptorType == 0x0701)
    let image = try HardDiskImage.make(volumeName: "New Disk", megabytes: 20, driver: driver)
    #expect(image.count == 20 * 1_048_576)
    // Driver descriptor map.
    #expect(word(image, 0) == 0x4552 && word(image, 2) == 512 && long(image, 4) == 40_960 && word(image, 16) == 1)
    #expect(long(image, 18) == 64 && word(image, 22) == 9 && word(image, 24) == 0x0701)
    // Three entries: the map, the driver at its new place with its checked fields, the volume.
    func type(_ entry: Int) -> String { String(decoding: image[(entry * 512 + 48)..<(entry * 512 + 80)].prefix { $0 != 0 }, as: UTF8.self) }
    #expect((1...3).map(type) == ["Apple_partition_map", "Apple_Driver43", "Apple_HFS"])
    #expect((1...3).allSatisfy { word(image, $0 * 512) == 0x504D && long(image, $0 * 512 + 4) == 3 } && word(image, 4 * 512) == 0)
    #expect(long(image, 512 + 8) == 1 && long(image, 512 + 12) == 63)
    #expect(long(image, 1024 + 8) == 64 && long(image, 1024 + 12) == 32 && long(image, 1024 + 96) == 4321 && long(image, 1024 + 116) == 0xBEEF)
    #expect(String(decoding: image[(1024 + 120)..<(1024 + 125)], as: UTF8.self) == "68000")
    #expect(long(image, 1536 + 8) == 96 && long(image, 1536 + 12) == 40_960 - 96 && long(image, 1536 + 84) == 40_960 - 96)
    #expect(Array(image[(64 * 512)..<(96 * 512)]) == (try source.read(at: 200 * 512, count: 32 * 512)))
    // The volume fills the rest, and the disk attaches as cleanly unmounted.
    let volume = Array(image[(96 * 512)...])
    #expect(verify(volume, name: "New Disk").blocks > 40_000)
    #expect(try SCSIDisk(image: image, writable: true).canEject)

    // No partition map, or one without a driver: nothing to copy.
    let bare = FileManager.default.temporaryDirectory.appendingPathComponent("macclassic-hd-\(UUID().uuidString).img")
    try Data(volume).write(to: bare)
    defer { try? FileManager.default.removeItem(at: bare) }
    #expect(throws: HFSFormat.FormatError.noDriver) { try HardDiskImage.driver(from: MediaFile(url: bare)) }
    let other = try sourceImage(driverStart: 64, driverSectors: 8, type: "Apple_Free")
    defer { try? FileManager.default.removeItem(at: other) }
    #expect(throws: HFSFormat.FormatError.noDriver) { try HardDiskImage.driver(from: MediaFile(url: other)) }
    #expect(throws: HFSFormat.FormatError.invalidName) { try HardDiskImage.make(volumeName: "", megabytes: 20, driver: driver) }
}
