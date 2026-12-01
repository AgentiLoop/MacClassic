import Foundation
import Testing
@testable import MacClassicCore

/// A temporary file holding `sectors` 2048-byte sectors, each filled with its own number.
private func discImage(sectors: Int, extraBytes: Int = 0) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macclassic-cd-\(UUID().uuidString).iso")
    var bytes: [UInt8] = []
    for sector in 0..<sectors { bytes += [UInt8](repeating: UInt8(truncatingIfNeeded: sector + 1), count: 2048) }
    bytes += [UInt8](repeating: 0xEE, count: extraBytes)
    try Data(bytes).write(to: url)
    return url
}

@Test func cdromIdentifiesAsAppleDriveAndReportsNoDisc() throws {
    var drive = SCSICDROM()
    let inquiry = drive.execute([0x12, 0, 0, 0, 54, 0])
    #expect(inquiry.status == 0 && inquiry.data.count == 54 && inquiry.data[0] == 5 && inquiry.data[1] == 0x80)
    #expect(String(decoding: inquiry.data[8..<36], as: UTF8.self) == "SONY    CD-ROM CDU-8002 1.8g")
    #expect(drive.execute([0x12, 0x20, 0, 0, 5, 0]).data == [0x7F, 0x80, 1, 1, 0x31])
    // No disc: NOT READY with Apple's vendor code, on every command that needs one.
    for cdb: [UInt8] in [[0, 0, 0, 0, 0, 0], [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0],
                         [0xC1, 0, 0, 0, 0, 0, 0, 0, 4, 0]] {
        #expect(drive.execute(cdb).status == 2)
        let sense = drive.execute([0x03, 0, 0, 0, 18, 0]).data
        #expect(sense[2] == 2 && sense[12] == 0xB0)
    }
    // Sense is cleared once read; mode sense works without a disc.
    #expect(drive.execute([0x03, 0, 0, 0, 18, 0]).data[2] == 0)
    let mode = drive.execute([0x1A, 0, 0x30, 0, 255, 0]).data
    #expect(mode.count == 36 && mode[0] == 35 && mode[2] == 0x80 && mode[3] == 8 && mode[12] == 0x30 && mode[13] == 0x16)
    #expect(String(decoding: mode[14...], as: UTF8.self) == "APPLE COMPUTER, INC   ")
    #expect(drive.execute([0x1A, 0, 0x05, 0, 255, 0]).status == 2)
    #expect(drive.execute([0x2A, 0, 0, 0, 0, 0, 0, 0, 1, 0]).status == 2) // no writing
    #expect(drive.execute([0x03, 0, 0, 0, 18, 0]).data[12] == 0x20)
}

@Test func cdromReadsInBothBlockSizesAfterMediaChange() throws {
    let url = try discImage(sectors: 4, extraBytes: 100)
    defer { try? FileManager.default.removeItem(at: url) }
    var drive = SCSICDROM()
    drive.insert(try MediaFile(url: url))
    #expect(drive.sectorCount == 5) // a partial last sector counts and reads as zeros
    // INQUIRY and REQUEST SENSE do not consume the unit attention; the next command does.
    #expect(drive.execute([0x12, 0, 0, 0, 5, 0]).status == 0)
    #expect(drive.execute([0x00, 0, 0, 0, 0, 0]).status == 2)
    let sense = drive.execute([0x03, 0, 0, 0, 18, 0]).data
    #expect(sense[2] == 6 && sense[12] == 0x28)
    #expect(drive.execute([0x00, 0, 0, 0, 0, 0]).status == 0)
    #expect(drive.execute([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]).data == [0, 0, 0, 4, 0, 0, 8, 0])
    let second = drive.execute([0x28, 0, 0, 0, 0, 1, 0, 0, 2, 0]).data
    #expect(second.count == 4096 && second[0] == 2 && second[2047] == 2 && second[2048] == 3)
    let tail = drive.execute([0x08, 0, 0, 4, 1, 0]).data
    #expect(tail.count == 2048 && tail[99] == 0xEE && tail[100] == 0)
    #expect(drive.execute([0x28, 0, 0, 0, 0, 5, 0, 0, 1, 0]).status == 2)
    #expect(drive.execute([0x03, 0, 0, 0, 18, 0]).data[12] == 0x21)
    #expect(drive.bytesRead == 6144)

    // MODE SELECT with a 512-byte block descriptor, as Apple's driver sends.
    #expect(drive.execute([0x15, 0, 0, 0, 12, 0]).dataOutCount == 12)
    #expect(drive.completeWrite([0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 2, 0]).status == 0 && drive.blockSize == 512)
    #expect(drive.execute([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]).data == [0, 0, 0, 19, 0, 0, 2, 0])
    let block = drive.execute([0x28, 0, 0, 0, 0, 7, 0, 0, 2, 0]).data // the last 512 of sector 1, the first of sector 2
    #expect(block.count == 1024 && block[0] == 2 && block[512] == 3)
    #expect(drive.execute([0x15, 0, 0, 0, 12, 0]).dataOutCount == 12)
    #expect(drive.completeWrite([0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 4, 0]).status == 2 && drive.blockSize == 512)
    drive.reset()
    #expect(drive.blockSize == 2048)

    // Table of contents: one data track, lead-out after the last sector.
    #expect(drive.execute([0xC1, 0, 0, 0, 0, 0, 0, 0, 4, 0x00]).data == [1, 1, 0, 0])
    #expect(drive.execute([0xC1, 0, 0, 0, 0, 0, 0, 0, 4, 0x40]).data == [0x00, 0x02, 0x05, 0])
    #expect(drive.execute([0xC1, 0, 0, 0, 0, 1, 0, 0, 8, 0x80]).data == [0x14, 0x00, 0x02, 0x00, 0x14, 0x00, 0x02, 0x05])
    let toc = drive.execute([0x43, 0, 0, 0, 0, 0, 0, 0, 20, 0]).data
    #expect(toc == [0, 18, 1, 1, 0, 0x14, 1, 0, 0, 0, 0, 0, 0, 0x14, 0xAA, 0, 0, 0, 0, 5])
    #expect(drive.execute([0xCE, 0, 0, 0, 0, 0, 0, 0, 4, 0]).dataOutCount == 4)
    #expect(drive.completeWrite([255, 255, 0, 0]).status == 0)
}

@Test func cdromEjectsFromGuestAndHost() throws {
    let url = try discImage(sectors: 2)
    defer { try? FileManager.default.removeItem(at: url) }
    var drive = SCSICDROM()
    let disc = try MediaFile(url: url)
    drive.insert(disc)
    _ = drive.execute([0x00, 0, 0, 0, 0, 0])
    // PREVENT keeps the disc in against the guest's own eject commands.
    #expect(drive.execute([0x1E, 0, 0, 0, 1, 0]).status == 0)
    #expect(drive.execute([0xC0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).status == 2 && drive.media != nil)
    #expect(drive.execute([0x1E, 0, 0, 0, 0, 0]).status == 0)
    #expect(drive.execute([0x1B, 0, 0, 0, 1, 0]).status == 0 && drive.media != nil) // start, not eject
    #expect(drive.execute([0xC0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).status == 0)
    #expect(drive.media == nil && drive.guestEjects == 1 && disc.isClosed)
    #expect(drive.execute([0x00, 0, 0, 0, 0, 0]).status == 2)

    drive.insert(try MediaFile(url: url))
    _ = drive.execute([0x00, 0, 0, 0, 0, 0])
    #expect(drive.execute([0x1B, 0, 0, 0, 2, 0]).status == 0 && drive.media == nil && drive.guestEjects == 2)
    // The host can always take the disc, and that is not counted as a guest eject.
    drive.insert(try MediaFile(url: url))
    _ = drive.execute([0x1E, 0, 0, 0, 1, 0])
    drive.eject()
    #expect(drive.media == nil && drive.guestEjects == 2)
}

@Test func cdromAnswersThroughTheController() throws {
    let url = try discImage(sectors: 3)
    defer { try? FileManager.default.removeItem(at: url) }
    var scsi = NCR53C96()
    scsi.cdrom = SCSICDROM()
    scsi.cdrom!.insert(try MediaFile(url: url))
    func command(_ cdb: [UInt8], dataOut: [UInt8] = []) throws -> (data: [UInt8], status: UInt8) {
        try scsi.write(UInt8(NCR53C96.cdromID), to: 4)
        try scsi.write(0x01, to: 3)
        for byte in cdb { try scsi.write(byte, to: 2) }
        try scsi.write(0x41, to: 3)
        _ = scsi.read(5)
        var data: [UInt8] = []
        while scsi.phase == .dataIn {
            try scsi.write(0x10, to: 3)
            _ = scsi.read(5)
            data.append(scsi.read(2))
        }
        for byte in dataOut where scsi.phase == .dataOut {
            try scsi.write(byte, to: 2)
            try scsi.write(0x10, to: 3)
            _ = scsi.read(5)
        }
        #expect(scsi.phase == .status)
        try scsi.write(0x11, to: 3)
        _ = scsi.read(5)
        let status = scsi.read(2)
        _ = scsi.read(2)
        try scsi.write(0x12, to: 3)
        _ = scsi.read(5)
        return (data, status)
    }
    #expect(try command([0x00, 0, 0, 0, 0, 0]).status == 2) // unit attention
    #expect(try command([0x03, 0, 0, 0, 18, 0]).data[2] == 6)
    #expect(try command([0x15, 0, 0, 0, 12, 0], dataOut: [0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 2, 0]).status == 0)
    #expect(scsi.cdrom?.blockSize == 512)
    let read = try command([0x28, 0, 0, 0, 0, 4, 0, 0, 1, 0])
    #expect(read.status == 0 && read.data == [UInt8](repeating: 2, count: 512))
    // A ten-byte Apple vendor command.
    #expect(try command([0xC1, 0, 0, 0, 0, 0, 0, 0, 4, 0x40]).data == [0x00, 0x02, 0x03, 0])
    // Without a drive, ID 3 does not answer.
    scsi.cdrom = nil
    try scsi.write(UInt8(NCR53C96.cdromID), to: 4)
    try scsi.write(0x41, to: 3)
    #expect(scsi.read(5) == 0x20)
}
