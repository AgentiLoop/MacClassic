import Foundation
import Testing
import MacClassicCore

private func ejectionImage(attributes: UInt16 = 0x0100) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 4096)
    bytes[1024] = 0x42
    bytes[1025] = 0x44
    bytes[1034] = UInt8(attributes >> 8)
    bytes[1035] = UInt8(truncatingIfNeeded: attributes)
    return bytes
}

@Test func ejectionRequiresRecognizedUnmountFlags() throws {
    for flags: UInt16 in [0, 0x0800, 0x0900, 0x4100, 0x4900] {
        let disk = try SCSIDisk(image: ejectionImage(attributes: flags), writable: true)
        #expect(!disk.canEject)
        #expect(throws: SCSIDisk.ImageError.guestVolumeMounted) { try disk.eject() }
    }
    #expect(try SCSIDisk(image: ejectionImage(), writable: true).canEject)
    #expect(try SCSIDisk(image: ejectionImage(attributes: 0), writable: false).canEject)
    for size in [512, 1024, 1536] {
        #expect(try !SCSIDisk(image: [UInt8](repeating: 0, count: size), writable: true).canEject)
    }
    var embedded = ejectionImage()
    embedded[1148] = 0x48
    embedded[1149] = 0x2B
    #expect(try !SCSIDisk(image: embedded, writable: true).canEject)
}

@Test func ejectionWaitsForCompleteWrite() throws {
    var disk = try SCSIDisk(image: ejectionImage(), writable: true)
    #expect(disk.canEject)
    #expect(disk.execute([0x0A, 0, 0, 0, 1, 0]).dataOutCount == 512)
    #expect(!disk.canEject)
    #expect(throws: SCSIDisk.ImageError.guestVolumeMounted) { try disk.eject() }
    #expect(try disk.completeWrite([UInt8](repeating: 0, count: 512)).status == 0)
    #expect(disk.canEject)
    _ = disk.execute([0x0A, 0, 0, 2, 1, 0])
    var mountedMDB = Array(ejectionImage()[1024..<1536])
    mountedMDB[10] = 0
    #expect(try disk.completeWrite(mountedMDB).status == 0)
    #expect(!disk.canEject)
    _ = disk.execute([0x0A, 0, 0, 2, 1, 0])
    #expect(try disk.completeWrite(Array(ejectionImage()[1024..<1536])).status == 0)
    #expect(disk.canEject)
}

@Test func ejectionChecksEveryHFSPartitionAndBounds() throws {
    var bytes = [UInt8](repeating: 0, count: 512 * 32)
    func word(_ at: Int, _ value: Int) {
        bytes[at] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[at + 1] = UInt8(truncatingIfNeeded: value)
    }
    func long(_ at: Int, _ value: Int) {
        word(at, value >> 16)
        word(at + 2, value)
    }
    word(0, 0x4552)
    word(2, 512)
    for (entry, start) in [(1, 8), (2, 16)] {
        let at = entry * 512
        word(at, 0x504D)
        long(at + 4, 2)
        long(at + 8, start)
        long(at + 12, 8)
        bytes.replaceSubrange((at + 48)..<(at + 57), with: Array("Apple_HFS".utf8))
        bytes.replaceSubrange((start * 512)..<((start + 8) * 512), with: ejectionImage())
    }
    #expect(try SCSIDisk(image: bytes, writable: true).canEject)
    word(16 * 512 + 1034, 0)
    #expect(try !SCSIDisk(image: bytes, writable: true).canEject)
    word(16 * 512 + 1034, 0x0100)
    long(1024 + 12, 33)
    #expect(try !SCSIDisk(image: bytes, writable: true).canEject)
    long(1024 + 12, 8)
    long(1024 + 8, 0xFFFFFFFF)
    #expect(try !SCSIDisk(image: bytes, writable: true).canEject)
    long(516, 0xFFFFFFFF)
    #expect(try !SCSIDisk(image: bytes, writable: true).canEject)
}

@Test func ejectionPersistsReleasesLockAndClosesSharedCopies() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(ejectionImage()).write(to: url)
    var disk = try SCSIDisk(writableImageAt: url)
    var copy = disk
    #expect(throws: SCSIDisk.ImageError.imageInUse) { try SCSIDisk(writableImageAt: url) }
    let payload = [UInt8](repeating: 0xA5, count: 512)
    _ = disk.execute([0x0A, 0, 0, 3, 1, 0])
    #expect(try disk.completeWrite(payload).status == 0)
    try disk.eject()
    try disk.eject()
    #expect(disk.isEjected && copy.isEjected)
    #expect(copy.execute([8, 0, 0, 3, 1, 0]).status == 2)
    #expect(copy.execute([0x0A, 0, 0, 3, 1, 0]).status == 2)
    var reopened = try SCSIDisk(writableImageAt: url)
    #expect(reopened.execute([8, 0, 0, 3, 1, 0]).data == payload)
    try reopened.eject()
    #expect(Array(try Data(contentsOf: url)[1536..<2048]) == payload)
}

@Test func forcedEjectionPreservesDirtyFlagsAndRejectsPendingWrite() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let original = Data(ejectionImage(attributes: 0))
    try original.write(to: url)
    var disk = try SCSIDisk(writableImageAt: url)
    _ = disk.execute([0x0A, 0, 0, 3, 1, 0])
    #expect(throws: SCSIDisk.ImageError.guestVolumeMounted) { try disk.eject() }
    #expect(!disk.isEjected)
    try disk.eject(force: true)
    #expect(disk.isEjected)
    #expect(throws: SCSIDisk.ImageError.imageClosed) {
        try disk.completeWrite([UInt8](repeating: 0xFF, count: 512))
    }
    #expect(try Data(contentsOf: url) == original)
    let reopened = try SCSIDisk(writableImageAt: url)
    #expect(!reopened.canEject)
    try reopened.eject(force: true)
}
