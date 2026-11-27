import Foundation
import Testing
import MacClassicCore

@Test func writableDiskCommandsAndBounds() throws {
    let original = [UInt8](repeating: 0xA5, count: 512 * 256)
    var disk = try SCSIDisk(image: original, writable: true)
    #expect(disk.execute([0x1A, 8, 0, 0, 4, 0]).data == [3, 0, 0, 0])
    #expect(disk.execute([0x1A, 0, 0, 0, 12, 0]).data[2] == 0)
    let full = [UInt8](repeating: 0x3C, count: original.count)
    #expect(disk.execute([0x0A, 0, 0, 0, 0, 0]).dataOutCount == full.count)
    #expect(try disk.completeWrite(full).status == 0)
    #expect(disk.execute([8, 0, 0, 0, 0, 0]).data == full)
    let tail = [UInt8](repeating: 0x5A, count: 1024)
    #expect(disk.execute([0x2A, 0, 0, 0, 0, 254, 0, 0, 2, 0]).dataOutCount == 1024)
    #expect(try disk.completeWrite(tail).status == 0)
    #expect(disk.execute([0x28, 0, 0, 0, 0, 254, 0, 0, 2, 0]).data == tail)
    let written = disk.bytesWritten
    let zero = disk.execute([0x2A, 0, 0, 0, 1, 0, 0, 0, 0, 0])
    #expect(zero.status == 0 && zero.dataOutCount == 0)
    #expect(disk.bytesWritten == written)
    for cdb: [UInt8] in [[0x0A, 0, 0, 255, 2, 0], [0x2A, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 1, 0]] {
        let result = disk.execute(cdb)
        #expect(result.status == 2 && result.dataOutCount == 0)
        let sense = disk.execute([3, 0, 0, 0, 18, 0]).data
        #expect(sense[2] == 5 && sense[12] == 0x21)
    }
    #expect(disk.execute([8, 0, 0, 254, 2, 0]).data == tail)
}

@Test func writableDiskIncompleteAndResetAreAtomic() throws {
    let original = [UInt8](repeating: 0xA5, count: 1024)
    var disk = try SCSIDisk(image: original, writable: true)
    for length in [0, 511, 513] {
        _ = disk.execute([0x0A, 0, 0, 1, 1, 0])
        #expect(try disk.completeWrite([UInt8](repeating: 1, count: length)).status == 2)
        #expect(disk.execute([8, 0, 0, 0, 2, 0]).data == original)
    }
    _ = disk.execute([0x0A, 0, 0, 0, 1, 0])
    disk.reset()
    #expect(try disk.completeWrite([UInt8](repeating: 1, count: 512)).status == 2)
    #expect(disk.bytesWritten == 0)
    #expect(disk.execute([8, 0, 0, 0, 2, 0]).data == original)
    var protected = try SCSIDisk(image: original)
    #expect(protected.execute([0x2A, 0, 0, 0, 0, 0, 0, 0, 1, 0]).status == 2)
    #expect(try protected.completeWrite([UInt8](repeating: 1, count: 512)).status == 2)
    #expect(protected.execute([8, 0, 0, 0, 2, 0]).data == original)
}

@Test func writableDiskPersistsAndLocksWorkingCopy() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("original.img")
    let working = directory.appendingPathComponent("working.img")
    let original = Data(repeating: 0xA5, count: 1536)
    try original.write(to: source)
    try FileManager.default.copyItem(at: source, to: working)
    let payload = [UInt8](repeating: 0x3C, count: 512)
    do {
        var disk = try SCSIDisk(writableImageAt: working)
        #expect(throws: SCSIDisk.ImageError.imageInUse) { try SCSIDisk(writableImageAt: working) }
        _ = disk.execute([0x0A, 0, 0, 1, 1, 0])
        #expect(try disk.completeWrite(payload).status == 0)
        var expected = original
        expected.replaceSubrange(512..<1024, with: payload)
        #expect(try Data(contentsOf: working) == expected) // before close, not exit-only saving
        disk.reset()
        #expect(disk.bytesWritten == 512)
        #expect(disk.execute([8, 0, 0, 1, 1, 0]).data == payload)
    }
    var reopened = try SCSIDisk(writableImageAt: working)
    #expect(reopened.execute([8, 0, 0, 1, 1, 0]).data == payload)
    #expect(try Data(contentsOf: source) == original)
    #expect(throws: (any Error).self) { try SCSIDisk(writableImageAt: directory.appendingPathComponent("missing.img")) }
    let invalid = directory.appendingPathComponent("invalid.img")
    try Data([1]).write(to: invalid)
    #expect(throws: SCSIDisk.ImageError.invalidSize(1)) { try SCSIDisk(writableImageAt: invalid) }
}

private func selectWritableTarget(_ scsi: inout NCR53C80) throws {
    try scsi.write(0x81, to: .data)
    try scsi.write(5, to: .initiatorCommand)
    try scsi.write(1, to: .initiatorCommand)
    try scsi.write(2, to: .targetCommand)
}

private func sendPIO(_ byte: UInt8, to scsi: inout NCR53C80) throws {
    try scsi.write(byte, to: .data)
    try scsi.write(0x11, to: .initiatorCommand)
    #expect(scsi.read(.busStatus) & 0x20 == 0)
    try scsi.write(1, to: .initiatorCommand)
}

private func completePIO(_ scsi: inout NCR53C80, status: UInt8 = 0) throws {
    try scsi.write(0, to: .initiatorCommand)
    for phase: UInt8 in [3, 7] {
        try scsi.write(phase, to: .targetCommand)
        #expect(scsi.read(.data) == (phase == 3 ? status : 0))
        try scsi.write(0x10, to: .initiatorCommand)
        try scsi.write(0, to: .initiatorCommand)
    }
    #expect(scsi.read(.busStatus) == 0)
}

@Test func writableControllerPIOAndResetAbort() throws {
    var scsi = NCR53C80()
    try scsi.attachDisk([UInt8](repeating: 0xA5, count: 1024), writable: true)
    let payload = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
    try selectWritableTarget(&scsi)
    for byte: UInt8 in [0x0A, 0, 0, 1, 1, 0] { try sendPIO(byte, to: &scsi) }
    #expect(scsi.read(.busStatus) == 0x60)
    try scsi.write(0, to: .targetCommand)
    for byte in payload.dropLast() { try sendPIO(byte, to: &scsi) }
    #expect(scsi.disk?.bytesWritten == 0)
    scsi.reset()
    var unchanged = try #require(scsi.disk)
    #expect(unchanged.execute([8, 0, 0, 1, 1, 0]).data == [UInt8](repeating: 0xA5, count: 512))
    try selectWritableTarget(&scsi)
    for byte: UInt8 in [0x0A, 0, 0, 1, 1, 0] { try sendPIO(byte, to: &scsi) }
    try scsi.write(0, to: .targetCommand)
    for byte in payload { try sendPIO(byte, to: &scsi) }
    #expect(scsi.read(.busStatus) == 0x6C)
    #expect(scsi.disk?.bytesWritten == 512)
    try completePIO(&scsi)
    try selectWritableTarget(&scsi)
    for byte: UInt8 in [8, 0, 0, 1, 1, 0] { try sendPIO(byte, to: &scsi) }
    try scsi.write(0, to: .initiatorCommand)
    try scsi.write(1, to: .targetCommand)
    for byte in payload {
        #expect(scsi.read(.data) == byte)
        try scsi.write(0x10, to: .initiatorCommand)
        try scsi.write(0, to: .initiatorCommand)
    }
    try completePIO(&scsi)
}

@Test func writableControllerDMAWordLanesAndProtection() throws {
    var bus = try MacintoshBus(rom: [UInt8](repeating: 0, count: MacintoshBus.romSize))
    try bus.scsi.attachDisk([UInt8](repeating: 0, count: 1536), writable: true)
    try selectWritableTarget(&bus.scsi)
    try bus.scsi.write(2, to: .mode)
    try bus.scsi.write(0, to: .busAndStatus)
    for byte: UInt8 in [0x2A, 0, 0, 0, 0, 1, 0, 0, 2, 0] { try bus.scsi.writeDMA(byte) }
    #expect(bus.scsi.read(.busStatus) == 0x60)
    #expect(bus.scsi.read(.busAndStatus) & 0x40 == 0)
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) { try bus.scsi.writeDMA(1) }
    try bus.scsi.write(0, to: .targetCommand)
    let payload = (0..<1024).map { UInt8(truncatingIfNeeded: $0) }
    for byte in payload { try bus.writeWord(UInt16(byte) << 8 | 0xEE, at: 0x580200) }
    #expect(bus.scsi.read(.busStatus) == 0x6C)
    #expect(bus.scsi.disk?.bytesWritten == 1024)
    #expect(throws: NCR53C80.UnsupportedOperation.dmaTransfer) { try bus.scsi.writeDMA(1) }
    try bus.scsi.write(0, to: .mode)
    try completePIO(&bus.scsi)
    var disk = try #require(bus.scsi.disk)
    #expect(disk.execute([8, 0, 0, 1, 2, 0]).data == payload)
    #expect(disk.execute([8, 0, 0, 0, 1, 0]).data == [UInt8](repeating: 0, count: 512))
    bus.scsi.reset()
    try selectWritableTarget(&bus.scsi)
    for byte: UInt8 in [0x2A, 0, 0, 0, 0, 0, 0, 0, 0, 0] { try sendPIO(byte, to: &bus.scsi) }
    #expect(bus.scsi.read(.busStatus) == 0x6C) // zero blocks: no DATA OUT
    try completePIO(&bus.scsi)
    try bus.scsi.attachDisk([UInt8](repeating: 0, count: 512))
    try selectWritableTarget(&bus.scsi)
    for byte: UInt8 in [0x0A, 0, 0, 0, 1, 0] { try sendPIO(byte, to: &bus.scsi) }
    #expect(bus.scsi.read(.busStatus) == 0x6C)
    try completePIO(&bus.scsi, status: 2)
}
