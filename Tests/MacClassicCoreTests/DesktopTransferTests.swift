import Foundation
import Testing
@testable import MacClassicCore

private func transferCommand(_ opcode: UInt8, _ argument: UInt32 = 0, length: Int = 0) -> [UInt8] {
    [opcode, 0, UInt8(truncatingIfNeeded: argument >> 24), UInt8(truncatingIfNeeded: argument >> 16),
     UInt8(truncatingIfNeeded: argument >> 8), UInt8(truncatingIfNeeded: argument), 0,
     UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length), 0]
}

@Test func desktopTransferCopiesHierarchyAndAcknowledges() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder/Empty"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("Folder/Hello")
    try Data([1, 2, 3]).write(to: file)
    var disk = try SCSIDisk(image: [UInt8](repeating: 0, count: 512), writable: true)
    #expect(!disk.desktopTransfer.ready)
    let poll = disk.execute(transferCommand(0xC0))
    #expect(Array(poll.data.prefix(4)) == Array("MCDP".utf8))
    #expect(disk.desktopTransfer.ready)
    try disk.desktopTransfer.enqueue([root.appendingPathComponent("Folder")])
    #expect(!disk.desktopTransfer.ready)
    #expect(throws: DesktopTransfer.TransferError.self) { try disk.desktopTransfer.enqueue([file]) }
    let header = disk.execute(transferCommand(0xC0)).data
    #expect(header[11] == 1 && header[15] == 3)
    let response = disk.execute(transferCommand(0xC1, length: 843))
    #expect(response.status == 0)
    #expect(response.data[3] == 1)
    #expect(response.data[283] == 1)
    #expect(response.data[563] == 0)
    #expect(Array(response.data.suffix(3)) == [1, 2, 3])
    #expect(String(bytes: response.data[585..<597], encoding: .macOSRoman) == "Folder:Hello")
    #expect(disk.execute(transferCommand(0xC1, 840, length: 4)).status == 2)
    #expect(disk.execute(transferCommand(0xC2, 2)).status == 2)
    disk.reset()
    #expect(disk.execute(transferCommand(0xC0)).data[11] == 1)
    #expect(disk.execute(transferCommand(0xC2, 1)).status == 0)
    #expect(disk.desktopTransfer.takeMessage()?.contains("Copied 3") == true)
    #expect(disk.execute(transferCommand(0xC0)).data[11] == 0)
    #expect(disk.bytesWritten == 0)
    #expect(try Data(contentsOf: file) == Data([1, 2, 3]))
}

@Test func desktopTransferRejectsUnsafeInputsAndReadOnlyDisk() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    var disk = try SCSIDisk(image: [UInt8](repeating: 0, count: 512))
    #expect(disk.execute(transferCommand(0xC0)).status == 2)
    #expect(!disk.desktopTransfer.ready)
    let transfer = DesktopTransfer()
    #expect(throws: DesktopTransfer.TransferError.self) { try transfer.enqueue([root]) }
    _ = transfer.execute(transferCommand(0xC0))
    #expect(throws: DesktopTransfer.TransferError.self) { try transfer.enqueue([link]) }
    #expect(transfer.ready)
    let longName = root.appendingPathComponent(String(repeating: "a", count: 32))
    try Data().write(to: longName)
    #expect(throws: DesktopTransfer.TransferError.self) { try transfer.enqueue([longName]) }
    let component = String(repeating: "b", count: 31)
    let nested = (0..<7).reduce(root) { url, _ in url.appendingPathComponent(component) }
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let accepted = nested.appendingPathComponent(String(repeating: "c", count: 30))
    try Data().write(to: accepted)
    let top = root.appendingPathComponent(component)
    try transfer.enqueue([top]) // Seven 31-byte names, separators, and 30 bytes = 254.
    _ = transfer.execute(transferCommand(0xC2, 1))
    try Data().write(to: nested.appendingPathComponent(String(repeating: "c", count: 31)))
    #expect(throws: DesktopTransfer.TransferError.self) { try transfer.enqueue([top]) }
    #expect(transfer.ready)
    #expect(transfer.execute([0xC0]).status == 2)
    #expect(SCSIDisk.commandLength(0xC0) == 10)
    #expect(SCSIDisk.commandLength(0xC1) == 10)
    #expect(SCSIDisk.commandLength(0xC2) == 10)
}
