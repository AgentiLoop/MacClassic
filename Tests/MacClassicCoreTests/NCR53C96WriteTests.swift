import Foundation
import Testing
@testable import MacClassicCore

/// One-block WRITE(6) through the 53C96 with non-DMA transfer-information commands.
private func writeBlock(_ lba: UInt8, fill: UInt8, to scsi: inout NCR53C96) throws {
    try scsi.write(0, to: 4)                       // destination ID 0
    try scsi.write(0x01, to: 3)                    // flush FIFO
    for byte: UInt8 in [0x0A, 0, 0, lba, 1, 0] { try scsi.write(byte, to: 2) }
    try scsi.write(0x41, to: 3)                    // select without ATN
    _ = scsi.read(5)
    #expect(scsi.phase == .dataOut)
    for _ in 0..<512 {
        try scsi.write(fill, to: 2)
        try scsi.write(0x10, to: 3)                // transfer information
        _ = scsi.read(5)
    }
    #expect(scsi.phase == .status)
    try scsi.write(0x11, to: 3)                    // initiator command complete
    _ = scsi.read(5); _ = scsi.read(2); _ = scsi.read(2)
    try scsi.write(0x12, to: 3)                    // message accepted
    _ = scsi.read(5)
}

@Test func ncr53C96WriteCommitsToTheAttachedDisk() throws {
    var scsi = NCR53C96()
    scsi.attach(try SCSIDisk(image: [UInt8](repeating: 0, count: 64 * 512), writable: true), id: 0)
    try writeBlock(3, fill: 0xA5, to: &scsi)
    try writeBlock(5, fill: 0x5A, to: &scsi)
    #expect(scsi.targets[0]?.bytesWritten == 1024)
    var disk = try #require(scsi.targets[0])
    #expect(disk.execute([0x08, 0, 0, 3, 1, 0]).data == [UInt8](repeating: 0xA5, count: 512))
    #expect(disk.execute([0x08, 0, 0, 4, 1, 0]).data == [UInt8](repeating: 0, count: 512))
    #expect(disk.execute([0x08, 0, 0, 5, 1, 0]).data == [UInt8](repeating: 0x5A, count: 512))
}
