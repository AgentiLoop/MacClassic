import Testing
import MacClassicCore

@Test func diskValidationAndInquiry() throws {
    #expect(throws: SCSIDisk.ImageError.invalidSize(0)) { try SCSIDisk(image: []) }
    #expect(throws: SCSIDisk.ImageError.invalidSize(513)) { try SCSIDisk(image: [UInt8](repeating: 0, count: 513)) }
    var disk = try SCSIDisk(image: [UInt8](repeating: 0, count: 1024))
    #expect(disk.blockCount == 2)
    let inquiry = disk.execute([0x12, 0, 0, 0, 36, 0])
    #expect(inquiry.status == 0 && inquiry.data.count == 36)
    #expect(String(decoding: inquiry.data[8..<16], as: UTF8.self) == "AGENT   ")
    #expect(disk.execute([0x12, 0, 0, 0, 4, 0]).data == Array(inquiry.data.prefix(4)))
    #expect(disk.execute([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]).data == [0, 0, 0, 1, 0, 0, 2, 0])
}

@Test func diskReadsBoundsAndSense() throws {
    let image = (0..<(512 * 256)).map { UInt8(truncatingIfNeeded: $0 / 512) }
    var disk = try SCSIDisk(image: image)
    #expect(disk.execute([8, 0, 0, 0, 0, 0]).data == image)
    #expect(disk.execute([8, 0, 0, 255, 1, 0]).data == [UInt8](repeating: 255, count: 512))
    #expect(disk.execute([0x28, 0, 0, 0, 0, 254, 0, 0, 2, 0]).data == Array(image.suffix(1024)))
    #expect(disk.execute([0x28, 0, 0, 0, 1, 0, 0, 0, 0, 0]).status == 0)
    #expect(disk.execute([8, 0, 0, 255, 2, 0]).status == 2)
    let sense = disk.execute([3, 0, 0, 0, 18, 0]).data
    #expect(sense[2] == 5 && sense[12] == 0x21)
    #expect(disk.execute([3, 0, 0, 0, 18, 0]).data[2] == 0)
    #expect(disk.execute([8]).status == 2)
    #expect(disk.execute([3, 0, 0, 0, 18, 0]).data[12] == 0x24)
}

@Test func diskWriteProtectionAndReset() throws {
    var disk = try SCSIDisk(image: [UInt8](repeating: 0xA5, count: 512))
    #expect(disk.execute([0x0A, 0, 0, 0, 1, 0]).status == 2)
    let sense = disk.execute([3, 0, 0, 0, 18, 0]).data
    #expect(sense[2] == 7 && sense[12] == 0x27)
    #expect(disk.execute([0x1A, 8, 0, 0, 4, 0]).data == [3, 0, 0x80, 0])
    #expect(disk.execute([0x1A, 0, 0, 0, 12, 0]).data == [11, 0, 0x80, 8, 0, 0, 0, 1, 0, 0, 2, 0])
    #expect(disk.execute([0xFF, 0, 0, 0, 0, 0]).status == 2)
    disk.reset()
    #expect(disk.execute([3, 0, 0, 0, 18, 0]).data[2] == 0)
    #expect(disk.execute([8, 0, 0, 0, 1, 0]).data == [UInt8](repeating: 0xA5, count: 512))
}
