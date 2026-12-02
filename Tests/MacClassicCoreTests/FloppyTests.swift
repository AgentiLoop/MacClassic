import Foundation
import Testing
@testable import MacClassicCore

private func temporaryFile(_ bytes: [UInt8], name: String = "floppy.img") throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macclassic-\(UUID().uuidString)-\(name)")
    try Data(bytes).write(to: url)
    return url
}

/// Sector `n` is filled with `n + 1`.
private func sectors(_ count: Int) -> [UInt8] {
    (0..<count).flatMap { [UInt8](repeating: UInt8(truncatingIfNeeded: $0 + 1), count: 512) }
}

private extension FloppyPort {
    mutating func readLong(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(read(offset + $1)) } }
    mutating func writeLong(_ value: UInt32, to offset: Int) {
        for index in 0..<4 { write(UInt8(truncatingIfNeeded: value >> UInt32(24 - index * 8)), to: offset + index) }
    }
    mutating func command(_ command: Command) -> Int32 {
        writeLong(command.rawValue, to: 0x0C)
        return Int32(bitPattern: readLong(0x0C))
    }
}

@Test func floppyPortMovesSectorsAndTracksTheDisk() throws {
    let url = try temporaryFile(sectors(8))
    defer { try? FileManager.default.removeItem(at: url) }
    var port = FloppyPort()
    #expect(port.readLong(0x14) == 0x4D43_4644 && port.readLong(0x00) == 0 && port.readLong(0x04) == 0)
    port.writeLong(0, to: 0x08)
    #expect(port.command(.read) == -65) // no disk
    port.insert(try FloppyDisk(url: url))
    #expect(port.readLong(0x00) == 5 && port.readLong(0x04) == 8 && !port.heldByGuest) // present, arrived
    #expect(port.command(.accept) == 0 && port.readLong(0x00) == 1 && port.heldByGuest)

    port.writeLong(3, to: 0x08)
    #expect(port.command(.read) == 0)
    #expect((0..<128).allSatisfy { _ in port.readLong(0x10) == 0x0404_0404 })
    #expect(port.readLong(0x10) == 0) // past the buffer
    port.writeLong(8, to: 0x08)
    #expect(port.command(.read) == -50)

    // Write sector 5 from the buffer, a byte at a time as the bus delivers it.
    #expect(port.command(.rewind) == 0)
    for index in 0..<128 { port.writeLong(0xA000_0000 | UInt32(index), to: 0x10) }
    port.writeLong(5, to: 0x08)
    #expect(port.command(.write) == 0 && port.sectorsWritten == 1 && port.sectorsRead == 1)
    port.writeLong(5, to: 0x08)
    #expect(port.command(.read) == 0 && port.readLong(0x10) == 0xA000_0000 && port.readLong(0x10) == 0xA000_0001)
    #expect(port.command(.rewind) == 0 && port.readLong(0x10) == 0xA000_0000)
    port.writeLong(99, to: 0x0C)
    #expect(Int32(bitPattern: port.readLong(0x0C)) == -17)

    // The guest ejects: the file is closed with the new sector in it.
    #expect(port.command(.eject) == 0 && port.disk == nil && port.guestEjects == 1 && !port.heldByGuest)
    let saved = try Data(contentsOf: url)
    #expect(saved.count == 8 * 512 && saved[5 * 512 + 3] == 0 && saved[5 * 512 + 7] == 1 && saved[4 * 512] == 5)
}

@Test func floppyPortHidesANewDiskUntilTheGuestLetsGoOfTheOld() throws {
    let first = try temporaryFile(sectors(4)), second = try temporaryFile(sectors(6))
    defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
    var port = FloppyPort()
    port.insert(try FloppyDisk(url: first))
    _ = port.command(.accept)
    // The host swaps disks under a guest that still holds the first.
    port.insert(try FloppyDisk(url: second))
    #expect(port.readLong(0x00) == 0 && port.readLong(0x04) == 0 && port.guestEjects == 0)
    port.writeLong(0, to: 0x08)
    #expect(port.command(.read) == -65)
    #expect(port.command(.release) == 0)
    #expect(port.readLong(0x00) == 5 && port.readLong(0x04) == 6)
    // A host eject of a disk the guest never accepted needs no release.
    port.eject()
    port.insert(try FloppyDisk(url: first))
    #expect(port.readLong(0x00) == 5)
}

@Test func floppyDiskLocksReadOnlyFilesAndRejectsOddSizes() throws {
    let url = try temporaryFile(sectors(4))
    defer { try? FileManager.default.removeItem(at: url) }
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
    var port = FloppyPort()
    port.insert(try FloppyDisk(url: url))
    #expect(port.readLong(0x00) == 7) // present, locked, arrived
    port.writeLong(1, to: 0x08)
    #expect(port.command(.write) == -44 && port.command(.read) == 0)
    port.eject()
    let odd = try temporaryFile([UInt8](repeating: 0, count: 1000))
    defer { try? FileManager.default.removeItem(at: odd) }
    #expect(throws: FloppyDisk.ImageError.notADisk(1000)) { try FloppyDisk(url: odd) }
    // A writable image is locked against a second user.
    let shared = try temporaryFile(sectors(2))
    defer { try? FileManager.default.removeItem(at: shared) }
    let holder = try FloppyDisk(url: shared)
    #expect(throws: MediaFile.MediaError.inUse) { try FloppyDisk(url: shared) }
    holder.close()
    #expect(try FloppyDisk(url: shared).blockCount == 2)
}

@Test func floppyDiskReadsAndUpdatesDiskCopyImages() throws {
    // Disk Copy 4.2: 84-byte header, data, then tags.
    let data = sectors(4), tags = [UInt8](repeating: 0x77, count: 48)
    func checksum(_ bytes: [UInt8]) -> UInt32 {
        var sum: UInt32 = 0
        for index in stride(from: 0, to: bytes.count, by: 2) {
            sum &+= UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            sum = sum >> 1 | sum << 31
        }
        return sum
    }
    func long(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - $0 * 8)) } }
    var header = [UInt8](repeating: 0, count: 84)
    header.replaceSubrange(0..<5, with: [4] + Array("Disk".utf8))
    header.replaceSubrange(0x40..<0x44, with: long(UInt32(data.count)))
    header.replaceSubrange(0x44..<0x48, with: long(UInt32(tags.count)))
    header.replaceSubrange(0x48..<0x4C, with: long(checksum(data)))
    header[0x52] = 0x01
    let url = try temporaryFile(header + data + tags, name: "disk.image")
    defer { try? FileManager.default.removeItem(at: url) }

    let disk = try FloppyDisk(url: url)
    #expect(disk.isDiskCopy && disk.blockCount == 4)
    var port = FloppyPort()
    port.insert(disk)
    port.writeLong(2, to: 0x08)
    #expect(port.command(.read) == 0 && port.readLong(0x10) == 0x0303_0303)
    _ = port.command(.rewind)
    for _ in 0..<128 { port.writeLong(0x1122_3344, to: 0x10) }
    port.writeLong(3, to: 0x08) // the last sector: nothing may spill into the tags
    #expect(port.command(.write) == 0)
    port.eject()
    let saved = Array(try Data(contentsOf: url))
    var expected = data
    expected.replaceSubrange(3 * 512..<4 * 512, with: (0..<128).flatMap { _ in [0x11, 0x22, 0x33, 0x44] as [UInt8] })
    #expect(Array(saved[84..<(84 + data.count)]) == expected && Array(saved[(84 + data.count)...]) == tags)
    #expect(Array(saved[0x48..<0x4C]) == long(checksum(expected)))
    #expect(Array(saved[..<0x48]) == Array(header[..<0x48]))
}

/// A ROM image holding only a resource list with a .Sony driver of `size` bytes.
private func romWithSony(size: Int) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: 0x2_0000)
    func put(_ value: Int, at offset: Int, bytes: Int = 4) {
        for index in 0..<bytes { rom[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
    }
    put(0x1_0000, at: 0x1A)                 // resource list header
    put(0x1_0100, at: 0x1_0000)             // first entry
    rom[0x1_0005] = 8                       // combo field size
    func entry(at offset: Int, next: Int, data: Int, type: String, id: Int, name: String) {
        put(next, at: offset + 8)
        put(data, at: offset + 12)
        rom.replaceSubrange((offset + 16)..<(offset + 20), with: Array(type.utf8))
        put(id, at: offset + 20, bytes: 2)
        rom[offset + 23] = UInt8(name.utf8.count)
        rom.replaceSubrange((offset + 24)..<(offset + 24 + name.utf8.count), with: Array(name.utf8))
    }
    entry(at: 0x1_0100, next: 0x1_0200, data: 0x400, type: "DRVR", id: 3, name: ".Sound")
    entry(at: 0x1_0200, next: 0, data: 0x1000, type: "DRVR", id: 4, name: ".Sony")
    put(size + 12, at: 0x1000 - 8)
    put(0x40 + 12, at: 0x400 - 8)
    for index in 0..<size { rom[0x1000 + index] = UInt8(truncatingIfNeeded: index &* 7 &+ 3) }
    return rom
}

@Test func floppyDriverReplacesSonyAndKeepsTheChecksum() throws {
    func wordSum(_ rom: [UInt8]) -> UInt32 {
        stride(from: 4, to: rom.count, by: 2).reduce(UInt32(0)) { $0 &+ (UInt32(rom[$1]) << 8 | UInt32(rom[$1 + 1])) }
    }
    let original = romWithSony(size: 0x3000)
    #expect(FloppyDriver.resource(type: "DRVR", named: ".Sony", in: original) == .init(data: 0x1000, capacity: 0x3000))
    #expect(FloppyDriver.resource(type: "DRVR", named: ".Sound", in: original) == .init(data: 0x400, capacity: 0x40))
    #expect(FloppyDriver.resource(type: "DRVR", named: ".EDisk", in: original) == nil)
    var patched = original
    #expect(FloppyDriver.install(in: &patched))
    #expect(Array(patched[0x1000..<(0x1000 + FloppyDriver.code.count)]) == FloppyDriver.code)
    #expect(wordSum(patched) == wordSum(original))
    #expect(Array(patched[..<0x1000]) == Array(original[..<0x1000]) && Array(patched[0x4000...]) == Array(original[0x4000...]))
    // The driver is a DRVR named .Sony that asks for time and has its five entry points inside itself.
    let code = FloppyDriver.code
    #expect(code[0] == 0x6F && code[1] == 0x00 && Array(code[18..<24]) == [5] + Array(".Sony".utf8))
    for entry in stride(from: 8, to: 18, by: 2) {
        let offset = Int(code[entry]) << 8 | Int(code[entry + 1])
        #expect(offset >= 24 && offset < code.count && offset % 2 == 0)
    }
    // Too little room, or no resource list at all: the ROM is left alone.
    var small = romWithSony(size: 0x100)
    let before = small
    #expect(!FloppyDriver.install(in: &small) && small == before)
    var blank = [UInt8](repeating: 0, count: 0x10_0000)
    #expect(!FloppyDriver.install(in: &blank))
    var garbage = [UInt8](repeating: 0xFF, count: 0x1000)
    #expect(!FloppyDriver.install(in: &garbage))
}

@Test func quadraBusReachesTheFloppyPort() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(!bus.hasFloppyDrive)
    #expect(try bus.readLong(at: 0x50F3_8014) == 0x4D43_4644 && bus.readLong(at: 0x50F3_8000) == 0)
    let url = try temporaryFile(sectors(4))
    defer { try? FileManager.default.removeItem(at: url) }
    bus.floppies[0].insert(try FloppyDisk(url: url))
    bus.needsAttention = false
    #expect(try bus.readLong(at: 0x50F3_8000) == 5 && bus.needsAttention)
    try bus.writeLong(1, at: 0x50F3_8008)
    try bus.writeLong(FloppyPort.Command.read.rawValue, at: 0x50F3_800C)
    #expect(try bus.readLong(at: 0x50F3_800C) == 0 && bus.readLong(at: 0x50F3_8010) == 0x0202_0202)

    // Drive 2 is a port of its own, 32 bytes on: empty until it gets a disk, with its
    // own buffer and sector register.
    #expect(bus.floppies.count == 2)
    #expect(try bus.readLong(at: 0x50F3_8034) == 0x4D43_4644 && bus.readLong(at: 0x50F3_8020) == 0 && bus.readLong(at: 0x50F3_8024) == 0)
    #expect(try bus.readLong(at: 0x50F3_8018) == 0 && bus.readLong(at: 0x50F3_8038) == 0 && bus.readLong(at: 0x50F3_8040) == 0)
    let second = try temporaryFile(sectors(6).reversed())
    defer { try? FileManager.default.removeItem(at: second) }
    bus.floppies[1].insert(try FloppyDisk(url: second))
    #expect(try bus.readLong(at: 0x50F3_8020) == 5 && bus.readLong(at: 0x50F3_8024) == 6 && bus.readLong(at: 0x50F3_8004) == 4)
    try bus.writeLong(0, at: 0x50F3_8028)
    try bus.writeLong(FloppyPort.Command.read.rawValue, at: 0x50F3_802C)
    #expect(try bus.readLong(at: 0x50F3_8030) == 0x0606_0606 && bus.readLong(at: 0x50F3_8010) == 0x0202_0202)
    #expect(try bus.readLong(at: 0x50F3_8008) == 1 && bus.readLong(at: 0x50F3_8028) == 0)
    // Accepting and ejecting one drive leaves the other alone; a reset forgets both.
    try bus.writeLong(FloppyPort.Command.accept.rawValue, at: 0x50F3_802C)
    #expect(bus.floppies[1].heldByGuest && !bus.floppies[0].heldByGuest)
    try bus.writeLong(FloppyPort.Command.accept.rawValue, at: 0x50F3_800C)
    try bus.writeLong(FloppyPort.Command.eject.rawValue, at: 0x50F3_800C)
    #expect(bus.floppies[0].disk == nil && bus.floppies[0].guestEjects == 1 && bus.floppies[1].disk != nil && bus.floppies[1].guestEjects == 0)
    bus.resetDevices()
    #expect(!bus.floppies[1].heldByGuest && bus.floppies[1].disk != nil)
    #expect(try bus.readLong(at: 0x50F3_8020) == 5)
}
