import Foundation
import Testing
import MacClassicCore

@Test func hostBenchmarkClockAdvancesWithoutGuestExecution() throws {
    var disk = try SCSIDisk(image: [UInt8](repeating: 0x5A, count: 512))
    let command: [UInt8] = [0xC3] + Array(repeating: 0, count: 9)
    let first = disk.execute(command)
    #expect(first.status == 0)
    #expect(first.data.count == 8)
    #expect(first.data.prefix(4).elementsEqual("MCLK".utf8))
    let before = first.data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    Thread.sleep(forTimeInterval: 0.02)
    let second = disk.execute(command)
    let after = second.data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    #expect(after &- before >= 10_000)
    #expect(second.status == 0)
    #expect(second.dataOutCount == 0)
    #expect(disk.bytesWritten == 0)
    #expect(!disk.desktopTransfer.ready)
    #expect(disk.desktopTransfer.takeMessage() == nil)
    let read = disk.execute([0x08, 0, 0, 0, 1, 0])
    #expect(read.data == Array(repeating: 0x5A, count: 512))
}

@Test func hostBenchmarkClockRejectsMalformedCommands() throws {
    var disk = try SCSIDisk(image: [UInt8](repeating: 0, count: 512))
    #expect(disk.execute([0xC3]).status == 2)
    for index in 1..<10 {
        var command: [UInt8] = [0xC3] + Array(repeating: 0, count: 9)
        command[index] = 1
        #expect(disk.execute(command).status == 2)
    }
    #expect(SCSIDisk.commandLength(0xC3) == 10)
    #expect(disk.execute([0xC0] + Array(repeating: 0, count: 9)).status == 2)
    #expect(disk.execute([0xC3] + Array(repeating: 0, count: 9)).status == 0)
}