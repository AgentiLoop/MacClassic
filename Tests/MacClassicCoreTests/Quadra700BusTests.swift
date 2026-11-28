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
    // SONIC silicon revision 6 in the low word of register $28; empty NuBus slot space bus-errors.
    #expect(try bus.readByte(at: 0x5000_A0A3) == 6)
    #expect(throws: Quadra700BusFault(faultAddress: 0xFEFF_FFFF, faultIsWrite: false)) { try bus.readByte(at: 0xFEFF_FFFF) }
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


@Test func quadra700SCSIReadsSectorThroughSelectionAndDMA() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    var image = [UInt8](repeating: 0, count: 4096)
    image[512] = 0x4C; image[513] = 0x4B
    bus.scsi.attach(try SCSIDisk(image: image), id: 0)
    let base: UInt32 = 0x50F0_F000
    // Non-DMA select with ATN: identify + READ(6) LBA 1, 1 block.
    for byte: UInt8 in [0x80, 0x08, 0, 0, 1, 1, 0] { try bus.writeByte(byte, at: base + 0x20) }
    try bus.writeByte(0x42, at: base + 0x30)
    #expect(try bus.readByte(at: base + 0x40) & 0x87 == 0x81) // IRQ, data in
    #expect(try bus.readByte(at: base + 0x50) == 0x18)
    #expect(try bus.readByte(at: base + 0x60) == 0) // sequence cleared by the interrupt read
    // DMA transfer of 512 bytes.
    try bus.writeByte(0x00, at: base + 0x00)
    try bus.writeByte(0x02, at: base + 0x10)
    try bus.writeByte(0x90, at: base + 0x30)
    #expect(try bus.readByte(at: 0x50F0_F100) == 0x4C)
    #expect(try bus.readByte(at: 0x50F0_F100) == 0x4B)
    for _ in 2..<512 { _ = try bus.readByte(at: 0x50F0_F100) }
    #expect(try bus.readByte(at: base + 0x40) & 0x97 == 0x93) // IRQ, TC0, status phase
    _ = try bus.readByte(at: base + 0x50)
    try bus.writeByte(0x11, at: base + 0x30) // initiator command complete
    #expect(try bus.readByte(at: base + 0x20) == 0) // GOOD
    #expect(try bus.readByte(at: base + 0x20) == 0) // COMMAND COMPLETE
    _ = try bus.readByte(at: base + 0x50)
    try bus.writeByte(0x12, at: base + 0x30)
    #expect(try bus.readByte(at: base + 0x50) == 0x20) // disconnect
}


@Test func quadra700DAFBRegistersPaletteAndTwoMegabyteVRAM() throws {
    var bus = try Quadra700Bus(rom: [UInt8](repeating: 0, count: Quadra700Bus.romSize))
    #expect(DAFB.vramSize == 2 * 1024 * 1024)
    try bus.writeLong(0x1234_5678, at: 0xF91F_FFFC)
    #expect(try bus.readLong(at: 0xF91F_FFFC) == 0x1234_5678)
    try bus.writeLong(0x80, at: 0xF980_0008) // stride 512 bytes
    #expect(try bus.readLong(at: 0xF980_0008) == 0x80 && bus.video.stride == 512)
    #expect(try bus.readLong(at: 0xF980_002C) >> 9 == 1) // DAFB version 1
    #expect(try bus.readLong(at: 0xF980_001C) == 1)    // Hi-Res monitor sense 6, inverted
    try bus.writeLong(5, at: 0xF980_0200)                // palette address 5
    for c: UInt32 in [0x11, 0x22, 0x33] { try bus.writeLong(c, at: 0xF980_0210) }
    #expect(bus.video.palette[5] == 0x112233)
    try bus.writeLong(0x1C, at: 0xF980_0220)             // 24-bit
    #expect(bus.video.bitsPerPixel == 32)
    try bus.writeLong(5, at: 0xF980_0104)                // VBL + cursor interrupt enable
    bus.frameTick()
    #expect(bus.video.interruptRequested && bus.via2.inputA & 0x40 == 0)
    #expect(try bus.readLong(at: 0xF980_0108) == 5)
    _ = try bus.readLong(at: 0xF980_0114)                // clear VBL
    _ = try bus.readLong(at: 0xF980_010C)                // clear cursor
    #expect(!bus.video.interruptRequested)
}
