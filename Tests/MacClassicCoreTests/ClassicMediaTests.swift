import Foundation
import Testing
@testable import MacClassicCore

private func temporaryFile(_ bytes: [UInt8]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macclassic-classic-\(UUID().uuidString).img")
    try Data(bytes).write(to: url)
    return url
}

/// Selects `id` on the 53C80 and runs one command with programmed I/O, as the SE/Classic
/// SCSI Manager does. Returns the data read and the status byte, or nil if nothing answered.
private func command(_ cdb: [UInt8], id: Int, dataOut: [UInt8] = [], on scsi: inout NCR53C80) throws -> (data: [UInt8], status: UInt8)? {
    try scsi.write(0x80 | UInt8(1 << id), to: .data)
    try scsi.write(0x05, to: .initiatorCommand) // SEL with the data bus driven
    guard scsi.read(.busStatus) & 0x40 != 0 else {
        try scsi.write(0, to: .initiatorCommand)
        return nil
    }
    try scsi.write(0, to: .initiatorCommand)
    func phase() -> UInt8 { (scsi.read(.busStatus) >> 2) & 7 }
    func send(_ byte: UInt8) throws {
        try scsi.write(phase(), to: .targetCommand)
        try scsi.write(byte, to: .data)
        try scsi.write(0x11, to: .initiatorCommand) // data bus and ACK
        try scsi.write(0x00, to: .initiatorCommand)
    }
    func receive() throws -> UInt8 {
        try scsi.write(phase(), to: .targetCommand)
        let byte = scsi.read(.data)
        try scsi.write(0x10, to: .initiatorCommand)
        try scsi.write(0x00, to: .initiatorCommand)
        return byte
    }
    for byte in cdb { try send(byte) }
    var data: [UInt8] = []
    for byte in dataOut where phase() == 0 { try send(byte) }
    while phase() == 1 { data.append(try receive()) }
    let status = try receive()
    _ = try receive() // command complete
    return (data, status)
}

@Test func ncr53C80AddressesDisksAndTheCDROMDriveByID() throws {
    var scsi = NCR53C80()
    try scsi.attachDisk([UInt8](repeating: 0x11, count: 1024))
    #expect(scsi.disk?.blockCount == 2 && scsi.targets[0] != nil)
    scsi.attach(try SCSIDisk(image: [UInt8](repeating: 0x22, count: 2048), writable: true), id: 1)
    scsi.cdrom = SCSICDROM()
    let disc = try temporaryFile((0..<3).flatMap { [UInt8](repeating: UInt8($0 + 1), count: 2048) })
    defer { try? FileManager.default.removeItem(at: disc) }
    scsi.cdrom!.insert(try MediaFile(url: disc))

    #expect(try command([0x08, 0, 0, 1, 1, 0], id: 0, on: &scsi)?.data == [UInt8](repeating: 0x11, count: 512))
    #expect(try command([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], id: 1, on: &scsi)?.data == [0, 0, 0, 3, 0, 0, 2, 0])
    // A write goes to the disk that was selected, not to ID 0.
    #expect(try command([0x0A, 0, 0, 2, 1, 0], id: 1, dataOut: [UInt8](repeating: 0x77, count: 512), on: &scsi)?.status == 0)
    #expect(scsi.targets[1]?.bytesWritten == 512 && scsi.targets[0]?.bytesWritten == 0)
    #expect(try command([0x08, 0, 0, 2, 1, 0], id: 1, on: &scsi)?.data == [UInt8](repeating: 0x77, count: 512))
    // The CD-ROM drive at ID 3: identity, the unit attention after a disc change, a read.
    let inquiry = try #require(try command([0x12, 0, 0, 0, 36, 0], id: NCR53C80.cdromID, on: &scsi))
    #expect(inquiry.data[0] == 5 && String(decoding: inquiry.data[8..<24], as: UTF8.self) == "SONY    CD-ROM C")
    #expect(try command([0x00, 0, 0, 0, 0, 0], id: 3, on: &scsi)?.status == 2)
    #expect(try command([0x03, 0, 0, 0, 18, 0], id: 3, on: &scsi)?.data[2] == 6)
    #expect(try command([0x28, 0, 0, 0, 0, 1, 0, 0, 1, 0], id: 3, on: &scsi)?.data == [UInt8](repeating: 2, count: 2048))
    // MODE SELECT's parameter list reaches the drive.
    #expect(try command([0x15, 0, 0, 0, 12, 0], id: 3, dataOut: [0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 2, 0], on: &scsi)?.status == 0)
    #expect(scsi.cdrom?.blockSize == 512)
    // Nothing at ID 2 or 5; nothing at 3 without a drive. A bus reset keeps what is attached.
    #expect(try command([0x00, 0, 0, 0, 0, 0], id: 2, on: &scsi) == nil)
    #expect(try command([0x00, 0, 0, 0, 0, 0], id: 5, on: &scsi) == nil)
    scsi.reset()
    #expect(scsi.targets[1] != nil && scsi.cdrom?.media != nil && scsi.cdrom?.blockSize == 2048)
    #expect(scsi.detach(id: 1) != nil && scsi.targets[1] == nil)
    #expect(try command([0x00, 0, 0, 0, 0, 0], id: 1, on: &scsi) == nil)
    scsi.cdrom = nil
    #expect(try command([0x00, 0, 0, 0, 0, 0], id: 3, on: &scsi) == nil)
}

/// A 512 KiB ROM holding only a resource map of the 68000 ROMs' kind, with a .Sony driver
/// of `size` bytes and one other driver.
private func classicROM(sonySize size: Int) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ value: Int, at offset: Int, bytes: Int) {
        for index in 0..<bytes { rom[offset + index] = UInt8(truncatingIfNeeded: value >> ((bytes - 1 - index) * 8)) }
    }
    let base = 0x1_0000, map = base + 4
    put(base, at: 0x1A, bytes: 4)
    put(28, at: map + 24, bytes: 2)          // type list
    put(0x80, at: map + 26, bytes: 2)        // name list
    let types = map + 28
    put(1, at: types, bytes: 2)              // two types
    rom.replaceSubrange((types + 2)..<(types + 6), with: Array("CDEF".utf8))
    put(0, at: types + 6, bytes: 2); put(0x20, at: types + 8, bytes: 2)
    rom.replaceSubrange((types + 10)..<(types + 14), with: Array("DRVR".utf8))
    put(1, at: types + 14, bytes: 2); put(0x30, at: types + 16, bytes: 2)
    func reference(_ at: Int, id: Int, name: Int, data: Int) {
        put(id, at: at, bytes: 2); put(name, at: at + 2, bytes: 2); rom[at + 4] = 0x58; put(data, at: at + 5, bytes: 3)
    }
    reference(types + 0x20, id: 0, name: 0xFFFF, data: 0x800)
    reference(types + 0x30, id: 3, name: 0, data: 0x900)
    reference(types + 0x3C, id: 4, name: 7, data: 0x2000)
    let names = map + 0x80
    rom.replaceSubrange(names..<(names + 13), with: [6] + Array(".Sound".utf8) + [5] + Array(".Sony".utf8))
    for (data, length) in [(0x800, 0x40), (0x900, 0x40), (0x2000, size)] {
        rom[data - 8] = 0xC0
        put(length + 8, at: data - 7, bytes: 3)
        for index in 0..<length { rom[data + index] = UInt8(truncatingIfNeeded: index &* 5 &+ 1) }
    }
    return rom
}

@Test func floppyDriverInstallsIntoA68000ROMResourceMap() throws {
    func wordSum(_ rom: [UInt8]) -> UInt32 {
        stride(from: 4, to: rom.count, by: 2).reduce(UInt32(0)) { $0 &+ (UInt32(rom[$1]) << 8 | UInt32(rom[$1 + 1])) }
    }
    let original = classicROM(sonySize: 0x2608)
    #expect(FloppyDriver.resource(type: "DRVR", named: ".Sony", in: original) == .init(data: 0x2000, capacity: 0x2608))
    #expect(FloppyDriver.resource(type: "DRVR", named: ".Sound", in: original) == .init(data: 0x900, capacity: 0x40))
    #expect(FloppyDriver.resource(type: "DRVR", named: ".MPP", in: original) == nil)
    #expect(FloppyDriver.resource(type: "PACK", named: ".Sony", in: original) == nil)
    var patched = original
    #expect(FloppyDriver.install(in: &patched))
    #expect(Array(patched[0x2000..<(0x2000 + FloppyDriver.code.count)]) == FloppyDriver.code && wordSum(patched) == wordSum(original))
    #expect(Array(patched[..<0x2000]) == Array(original[..<0x2000]) && Array(patched[0x4608...]) == Array(original[0x4608...]))
    // The size correction in the block's tag byte shortens the room.
    var corrected = original
    corrected[0x2000 - 8] = 0xC3
    #expect(FloppyDriver.resource(type: "DRVR", named: ".Sony", in: corrected) == .init(data: 0x2000, capacity: 0x2605))
    // Too small a block leaves the ROM alone.
    var small = classicROM(sonySize: 0x200)
    let before = small
    #expect(!FloppyDriver.install(in: &small) && small == before)

    // A bus built on such a ROM has floppy drives and a CD-ROM drive; one on a ROM without has only the latter.
    var bus = try MacintoshBus(rom: original)
    #expect(bus.hasFloppyDrive && bus.floppies.count == 2 && bus.scsi.cdrom != nil)
    #expect(try bus.readLong(at: 0x40_2000) == FloppyDriver.code[0..<4].reduce(0) { $0 << 8 | UInt32($1) })
    #expect(try !MacintoshBus(rom: [UInt8](repeating: 0, count: MacintoshBus.romSize)).hasFloppyDrive)

    // The ports: drive 1 at $F38000, drive 2 at $F38020, also through the Quadra's 32-bit address.
    let image = try temporaryFile((0..<4).flatMap { [UInt8](repeating: UInt8($0 + 1), count: 512) })
    defer { try? FileManager.default.removeItem(at: image) }
    #expect(try bus.readLong(at: 0xF3_8014) == 0x4D43_4644 && bus.readLong(at: 0xF3_8034) == 0x4D43_4644)
    #expect(try bus.readLong(at: 0xF3_8020) == 0 && bus.readLong(at: 0xF3_8040) == 0)
    bus.floppies[1].insert(try FloppyDisk(url: image))
    #expect(try bus.readLong(at: 0x50F3_8020) == 5 && bus.readLong(at: 0xF3_8024) == 4 && bus.readLong(at: 0xF3_8000) == 0)
    try bus.writeLong(2, at: 0xF3_8028)
    try bus.writeLong(FloppyPort.Command.read.rawValue, at: 0xF3_802C)
    #expect(try bus.readLong(at: 0xF3_8030) == 0x0303_0303)
    try bus.writeLong(FloppyPort.Command.accept.rawValue, at: 0xF3_802C)
    #expect(bus.floppies[1].heldByGuest)
    bus.resetDevices()
    #expect(!bus.floppies[1].heldByGuest && bus.floppies[1].disk != nil && bus.scsi.cdrom != nil)
}

@Test func mediaCommandsApplyToEitherMachine() throws {
    let floppy = try temporaryFile([UInt8](repeating: 1, count: 1024)), disc = try temporaryFile([UInt8](repeating: 2, count: 4096))
    defer { try? FileManager.default.removeItem(at: floppy); try? FileManager.default.removeItem(at: disc) }
    func exercise<M: MediaMachine>(_ machine: inout M) throws {
        #expect(machine.floppyDrives.count == 2 && machine.cdromDrive != nil && machine.hardDisks.isEmpty)
        machine.apply(.insertFloppy(try FloppyDisk(url: floppy), drive: 1))
        #expect(machine.floppyDrives[1].disk?.blockCount == 2 && machine.floppyDrives[0].disk == nil)
        machine.apply(.insertCD(try MediaFile(url: disc)))
        #expect(machine.cdromDrive?.sectorCount == 2)
        machine.apply(.attachHardDisk(try SCSIDisk(image: [UInt8](repeating: 0, count: 512)), id: 0))
        machine.apply(.changeHardDisk(try SCSIDisk(image: [UInt8](repeating: 0, count: 1024)), id: 1))
        #expect(machine.hardDisks.map(\.blockCount) == [1, 2] && machine.hardDisk(id: 1) != nil)
        machine.apply(.changeHardDisk(nil, id: 1))
        #expect(machine.hardDisks.count == 1 && machine.floppyDrives[1].disk != nil) // a restart keeps the media
        machine.apply(.ejectFloppy(drive: 1))
        machine.apply(.ejectCD)
        #expect(machine.floppyDrives[1].disk == nil && machine.cdromDrive?.media == nil)
        machine.apply(.insertFloppy(try FloppyDisk(url: floppy), drive: 0))
        machine.apply(.insertCD(try MediaFile(url: disc)))
        machine.apply(.closeRemovableMedia)
        #expect(machine.floppyDrives[0].disk == nil && machine.cdromDrive?.media == nil && machine.cdromDrive != nil)
        machine.apply(.reset)
    }
    // Reset vectors at the start of each ROM: stack pointer, then a program counter inside the ROM.
    var classicROM = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    classicROM.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
    var classic = try MacintoshClassic(rom: classicROM)
    try exercise(&classic)
    var quadraROM = [UInt8](repeating: 0, count: Quadra700Bus.romSize)
    quadraROM.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0x40, 0x80, 0, 0x10])
    var quadra = try Quadra700(rom: quadraROM)
    try exercise(&quadra)
}

@Test func machineRebuiltAroundAnotherROMTakesTheDisks() throws {
    let floppy = try temporaryFile([UInt8](repeating: 1, count: 1024)), disc = try temporaryFile([UInt8](repeating: 2, count: 4096))
    defer { try? FileManager.default.removeItem(at: floppy); try? FileManager.default.removeItem(at: disc) }
    var withDrives = classicROM(sonySize: 0x2608), without = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    withDrives.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
    without.replaceSubrange(0..<8, with: [0, 0, 0x20, 0, 0, 0x40, 0, 0x10])
    var old = try MacintoshClassic(rom: withDrives)
    old.apply(.attachHardDisk(try SCSIDisk(image: [UInt8](repeating: 0, count: 512)), id: 0))
    old.apply(.attachHardDisk(try SCSIDisk(image: [UInt8](repeating: 0, count: 1024)), id: 1))
    old.apply(.insertFloppy(try FloppyDisk(url: floppy), drive: 1))
    old.apply(.insertCD(try MediaFile(url: disc)))
    try old.bus.writeLong(FloppyPort.Command.accept.rawValue, at: 0xF3_802C)
    #expect(old.floppyDrives[1].heldByGuest)

    // Same drives in the new machine, and its driver has yet to see the floppy disk.
    var new = try MacintoshClassic(rom: withDrives)
    new.takeMedia(from: old)
    #expect(new.hardDisks.map(\.blockCount) == [1, 2] && new.hardDisk(id: 1)?.blockCount == 2)
    #expect(new.cdromDrive?.sectorCount == 2)
    #expect(new.floppyDrives[1].disk != nil && new.floppyDrives[1].disk == old.floppyDrives[1].disk)
    #expect(!new.floppyDrives[1].heldByGuest && new.floppyDrives[0].disk == nil)
    #expect(try new.bus.readLong(at: 0xF3_8020) == 5) // present, arrived and not yet accepted

    // A ROM without the floppy driver: the hard disks and the disc move, the floppy disk is taken out.
    var bare = try MacintoshClassic(rom: without)
    bare.takeMedia(from: new)
    #expect(!bare.hasFloppyDrive && bare.floppyDrives.allSatisfy { $0.disk == nil })
    #expect(bare.hardDisks.count == 2 && bare.cdromDrive?.sectorCount == 2)
}
