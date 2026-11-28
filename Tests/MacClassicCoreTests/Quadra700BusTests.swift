import Testing
@testable import MacClassicCore

@Test func quadra700IODecodesVIAsMirrorsAndUnmappedSpace() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    // VIA1 DDRA at register 3 ($600), reachable through the $50F00000 mirror.
    try bus.writeByte(0x5A, at: 0x50F0_0600)
    #expect(try bus.readByte(at: 0x5000_0600) == 0x5A)
    #expect(bus.via1.directionA == 0x5A)
    // VIA2 is separate; word reads return the register on both lanes.
    try bus.writeWord(0x00A5, at: 0x5000_2600)
    #expect(bus.via2.directionA == 0xA5)
    #expect(try bus.readWord(at: 0x5004_2600) == 0xA5A5)
    // VIA2 port B input reports no NuBus error; VIA1 PA has diagnostic mode disabled.
    #expect(try bus.readByte(at: 0x5000_2000) == 0xCF)
    #expect(try bus.readByte(at: 0x5000_1E00) & 0x81 == 0x81) // PA6 is driven low by DDRA $5A
    // Beyond $50FFFFFF the I/O space is unmapped: reads 0, writes ignored.
    #expect(try bus.readByte(at: 0x5100_1C00) == 0)
    try bus.writeByte(0xFF, at: 0x5100_1C00)
    #expect(bus.via1.interruptEnable == 0)
    // Ethernet PROM: XOR of bytes 0–5 and byte 7 is $FF.
    var check: UInt8 = 0
    for index: UInt32 in [0, 1, 2, 3, 4, 5, 7] { check ^= try bus.readByte(at: 0x5000_8000 + index) }
    #expect(check == 0xFF)
    // Unimplemented devices report themselves.
    #expect(throws: Quadra700BusError.unimplementedDevice("NCR 53C96 SCSI", 0x5000_F000)) { try bus.readByte(at: 0x5000_F000) }
}

@Test func quadra700SilentEASCIdentifiesItself() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(try bus.readByte(at: 0x50F1_4800) == 0xB0)
    #expect(try bus.readByte(at: 0x5001_4807) == 3)
    try bus.writeByte(1, at: 0x5001_4801)
    #expect(try bus.readByte(at: 0x5001_4801) == 1)
    #expect(try bus.readByte(at: 0x5001_4804) & 0x0F == 0x0F)
    #expect(try bus.readByte(at: 0x5001_5000) == 0xFF)
}

@Test func quadra700RAMBanksDecodeSixtyFourMiBWindows() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    _ = try bus.readByte(at: 0x4000_0000) // release the overlay
    try bus.writeByte(0x55, at: 0x0000_1000)
    #expect(try bus.readByte(at: 0x0040_1000) == 0x55) // bank A repeats every 4 MiB
    try bus.writeByte(0x66, at: 0x0400_2000)
    #expect(try bus.readByte(at: 0x0600_2000) == 0x66) // bank B repeats every 32 MiB
    #expect(try bus.readByte(at: 0x0000_2000) == 0)
    try bus.writeByte(0x77, at: 0x0800_0000)
    #expect(try bus.readByte(at: 0x0800_0000) == 0) // no third bank
}

@Test func quadra700MCUSwitchesBanksToContiguousDecode() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    _ = try bus.readByte(at: 0x4000_0000)
    try bus.writeByte(0x99, at: 0x0400_0000) // bank B base in windowed mode
    try bus.writeLong(1, at: 0x5000_E000)     // MCU register 0 bit 0
    #expect(bus.mcu.contiguous)
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.bankASize)) == 0x99)
    #expect(try bus.readByte(at: 0x5000_E003) == 1)
    try bus.writeByte(0x11, at: UInt32(Quadra700Bus.ramSize - 1))
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.ramSize - 1)) == 0x11)
    #expect(try bus.readByte(at: UInt32(Quadra700Bus.ramSize)) == 0)
}

@Test func quadra700SCCRegistersReachChannelsOnTheUpperLane() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    try bus.writeByte(0x02, at: 0x50F0_C000) // channel B control: select WR2
    try bus.writeByte(0x5A, at: 0x50F0_C000) // interrupt vector
    #expect(bus.scc.vector == 0x5A)
    #expect(try bus.readByte(at: 0x5000_C001) == 0)
}
