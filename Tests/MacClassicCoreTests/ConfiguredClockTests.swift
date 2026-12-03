import Foundation
import Testing
@testable import MacClassicCore

private let clockQuery: [UInt8] = [0xC4] + Array(repeating: 0, count: 9)

@Test func configuredClockWireFormatAndValidation() throws {
    var disk = try SCSIDisk(image: Array(repeating: 0x5A, count: 512))
    #expect(disk.execute(clockQuery).data == Array("MCPU".utf8) + [0, 0, 0, 0])
    disk.configuredCPUClockHz = 25_000_000
    let reply = disk.execute(clockQuery)
    #expect(reply.status == 0)
    #expect(reply.data == Array("MCPU".utf8) + [1, 0x7D, 0x78, 0x40])
    disk.reset()
    #expect(disk.execute(clockQuery).data == reply.data)
    for index in 1..<10 {
        var invalid = clockQuery
        invalid[index] = 1
        #expect(disk.execute(invalid).status == 2)
    }
    #expect(disk.execute([0xC4]).status == 2)
    #expect(disk.bytesWritten == 0)
    #expect(disk.execute([0x08, 0, 0, 0, 1, 0]).data == Array(repeating: 0x5A, count: 512))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MACCLASSIC_CLOCK_ROM_DIR"] != nil))
func configuredClockFollowsMachineAndUpgrade() throws {
    let folder = try #require(ProcessInfo.processInfo.environment["MACCLASSIC_CLOCK_ROM_DIR"])
    func rom(_ name: String) throws -> [UInt8] {
        Array(try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name)))
    }
    let disk = try SCSIDisk(image: Array(repeating: 0, count: 512))
    var classic = try MacintoshClassic(rom: rom("1990-10 - A49F9914 - Mac Classic.rom"))
    var classicII = try MacintoshClassicII(rom: rom("1991-10 - 3193670E - Classic II.ROM"))
    let quadraROM = try rom("1991-10 - 420DBFF3 - Quadra 700&900 & PB140&170.ROM")
    var quadra = try Quadra700(rom: quadraROM)
    var sonnet = try Quadra700(rom: quadraROM, processor: .quadDoubler)
    func verify<M: MediaMachine>(_ machine: inout M, _ expected: UInt32) throws {
        machine.attachHardDisk(disk, id: 0)
        var attached = try #require(machine.hardDisk(id: 0))
        let response = attached.execute(clockQuery)
        #expect(response.status == 0)
        #expect(response.data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } == expected)
    }
    try verify(&classic, 7_833_600)
    try verify(&classicII, 16_000_000)
    try verify(&quadra, 25_000_000)
    try verify(&sonnet, 50_000_000)
    sonnet.takeMedia(from: quadra)
    #expect(sonnet.hardDisk(id: 0)?.configuredCPUClockHz == 50_000_000)
    quadra.takeMedia(from: sonnet)
    #expect(quadra.hardDisk(id: 0)?.configuredCPUClockHz == 25_000_000)
}