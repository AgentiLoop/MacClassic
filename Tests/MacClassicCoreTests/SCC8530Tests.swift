import Testing
import MacClassicCore

private func configureSCC(_ scc: inout SCC8530, _ register: UInt8, _ value: UInt8,
                          channel: SCC8530.Channel = .a) throws {
    try scc.writeControl(register, channel: channel)
    try scc.writeControl(value, channel: channel)
}

private func readSCC(_ scc: inout SCC8530, _ register: UInt8,
                     channel: SCC8530.Channel = .a) throws -> UInt8 {
    try scc.writeControl(register, channel: channel)
    return scc.readControl(channel: channel)
}

@Test func sccIdleStatusAndReadAliases() throws {
    var scc = SCC8530()
    for channel: SCC8530.Channel in [.a, .b] {
        for register: UInt8 in [0, 4] { #expect(try readSCC(&scc, register, channel: channel) == 0x44) }
        for register: UInt8 in [1, 5] { #expect(try readSCC(&scc, register, channel: channel) == 7) }
        for register: UInt8 in [3, 7, 8, 10, 14] { #expect(try readSCC(&scc, register, channel: channel) == 0) }
        for register: UInt8 in [11, 15] { #expect(try readSCC(&scc, register, channel: channel) == 0xF8) }
        #expect(scc.readData(channel: channel) == 0)
    }
    try configureSCC(&scc, 12, 0xA5)
    try configureSCC(&scc, 13, 0x5A)
    #expect(try readSCC(&scc, 12) == 0xA5)
    #expect(try readSCC(&scc, 9) == 0x5A)
    #expect(try readSCC(&scc, 13) == 0x5A)
    #expect(try readSCC(&scc, 12, channel: .b) == 0)
    try configureSCC(&scc, 15, 0xFF)
    #expect(try readSCC(&scc, 15) == 0xFA)
}

@Test func sccPointerIsSharedAndConsumedOnlyByControl() throws {
    var scc = SCC8530()
    try scc.writeControl(12, channel: .a)
    #expect(scc.selectedRegister == 12)
    #expect(scc.readData(channel: .b) == 0)
    #expect(scc.selectedRegister == 12)
    try scc.writeControl(0x5A, channel: .b)
    #expect(scc.selectedRegister == 0)
    #expect(scc.configuration(12, channel: .b) == 0x5A)
    #expect(scc.configuration(12, channel: .a) == 0)
    try scc.writeControl(12, channel: .a)
    #expect(scc.readControl(channel: .b) == 0x5A)
    #expect(scc.readControl(channel: .b) == 0x44)
    try scc.writeControl(0x11, channel: .a) // reset status plus select RR1
    #expect(scc.readControl(channel: .a) == 7)
}

@Test func sccSharedVectorAndNoInterruptStatus() throws {
    var scc = SCC8530()
    try configureSCC(&scc, 2, 0xA1, channel: .b)
    #expect(scc.vector == 0xA1)
    #expect(try readSCC(&scc, 2) == 0xA1)
    #expect(try readSCC(&scc, 6, channel: .b) == 0xA7)
    try configureSCC(&scc, 9, 0x18)
    #expect(try readSCC(&scc, 2, channel: .b) == 0xE1)
    try configureSCC(&scc, 1, 1)
    #expect(try readSCC(&scc, 3) == 0) // enabling external IRQ does not invent an edge
}

@Test func sccChannelAndHardwareResetMasks() throws {
    var scc = SCC8530()
    try configureSCC(&scc, 1, 0xFF)
    try configureSCC(&scc, 3, 0xC0)
    try configureSCC(&scc, 4, 0x4C)
    try configureSCC(&scc, 5, 0xE2)
    try configureSCC(&scc, 10, 0xFF)
    try configureSCC(&scc, 11, 0x55)
    try configureSCC(&scc, 12, 0xA5)
    try configureSCC(&scc, 13, 0x5A)
    try configureSCC(&scc, 14, 2)
    try configureSCC(&scc, 15, 8)
    try configureSCC(&scc, 4, 0x44, channel: .b)
    try configureSCC(&scc, 2, 0xA0)
    try configureSCC(&scc, 9, 0xA8)
    #expect(scc.masterControl == 0x88)
    #expect(scc.configuration(1, channel: .a) == 0x24)
    #expect(scc.configuration(3, channel: .a) == 0)
    #expect(scc.configuration(4, channel: .a) == 4)
    #expect(scc.configuration(4, channel: .b) == 0x44)
    #expect(scc.configuration(5, channel: .a) == 0)
    #expect(scc.configuration(10, channel: .a) == 0x60)
    #expect(scc.configuration(11, channel: .a) == 0x55)
    #expect(scc.configuration(14, channel: .a) == 0x22)
    #expect(scc.configuration(15, channel: .a) == 0xF8)
    try configureSCC(&scc, 9, 0xDC)
    #expect(scc.masterControl == 0xDC)
    #expect(scc.configuration(4, channel: .b) == 4)
    #expect(scc.configuration(10, channel: .a) == 0)
    #expect(scc.configuration(11, channel: .a) == 8)
    #expect(scc.configuration(14, channel: .a) == 0x20)
    #expect(scc.configuration(12, channel: .a) == 0xA5)
    #expect(scc.configuration(13, channel: .a) == 0x5A)
    #expect(scc.vector == 0xA0)
    try scc.writeControl(12, channel: .a)
    scc.reset()
    #expect(scc.selectedRegister == 0)
}

@Test func sccActiveOperationsFailWithoutMutation() throws {
    let cases: [(UInt8, UInt8, SCC8530.UnsupportedOperation)] = [
        (0, 0x18, .command(0x18)), (14, 0x10, .loopback)
    ]
    for (register, value, error) in cases {
        var scc = SCC8530()
        try scc.writeControl(register, channel: .a)
        let before = scc
        #expect(throws: error) { try scc.writeControl(value, channel: .a) }
        #expect(scc == before)
    }
    // Of the synchronous modes only BRG-clocked SDLC can send.
    var synchronous = SCC8530()
    try configureSCC(&synchronous, 4, 0, channel: .b)
    let idle = synchronous
    #expect(throws: SCC8530.UnsupportedOperation.transfer) { try synchronous.writeData(0xAA, channel: .b) }
    #expect(synchronous == idle)
    try synchronous.writeControl(8, channel: .b)
    let selected = synchronous
    #expect(throws: SCC8530.UnsupportedOperation.transfer) { try synchronous.writeControl(0x55, channel: .b) }
    #expect(synchronous == selected)
    var scc = SCC8530()
    for command: UInt8 in [0x10, 0x20, 0x28, 0x30, 0x38] {
        try scc.writeControl(command, channel: .a)
        #expect(scc.selectedRegister == 0)
        #expect(scc.readControl(channel: .a) == 0x44)
    }
    try configureSCC(&scc, 14, 0x60) // disable DPLL, no clock generation
}

private func sdlcSCC() throws -> SCC8530 {
    var scc = SCC8530()
    for (register, value): (UInt8, UInt8) in [(4, 0x20), (3, 0xDD), (5, 0x6B),
                                             (11, 0x70), (12, 6), (13, 0), (14, 0x41)] {
        try configureSCC(&scc, register, value, channel: .b)
    }
    return scc
}

@Test func sccDisconnectedReceiverRemainsInHunt() throws {
    var scc = try sdlcSCC()
    for command: UInt8 in [0x20, 0x40, 0x60, 0x80, 0xA0, 0xC0, 0xE0] {
        try configureSCC(&scc, 14, command | 1, channel: .b)
        scc.advance(10000)
        #expect(scc.readControl(channel: .b) & 0x11 == 0x10)
        #expect(scc.readData(channel: .b) == 0)
    }
    #expect(scc.readControl(channel: .a) == 0x44)
    try configureSCC(&scc, 4, 0x4C, channel: .b)
    #expect(scc.readControl(channel: .b) & 0x10 == 0)
}

@Test func sccSDLCBufferDrainCRCAndReset() throws {
    var scc = try sdlcSCC()
    try scc.writeControl(0x80, channel: .b) // reset TX CRC
    try scc.writeData(0x81, channel: .b)
    #expect(scc.readControl(channel: .b) & 4 == 0)
    let full = scc
    #expect(throws: SCC8530.UnsupportedOperation.transfer) { try scc.writeData(0, channel: .b) }
    #expect(scc == full)
    scc.advance(1)
    #expect(scc.readControl(channel: .b) & 4 == 4)
    try configureSCC(&scc, 8, 0x82, channel: .b) // indirect data register
    try scc.writeControl(0xC0, channel: .b) // arm EOM
    #expect(scc.readControl(channel: .b) & 0x44 == 0)
    scc.advance(272) // first byte needs ceil(4096 / 15) CPU clocks
    #expect(scc.readControl(channel: .b) & 4 == 0)
    scc.advance(1)
    #expect(scc.readControl(channel: .b) & 0x44 == 4)
    scc.advance(272)
    #expect(scc.readControl(channel: .b) & 0x40 == 0)
    scc.advance(1)
    #expect(scc.readControl(channel: .b) & 0x44 == 0x40)
    scc.advance(545)
    #expect(scc.readControl(channel: .b) & 4 == 0)
    scc.advance(1)
    #expect(scc.readControl(channel: .b) & 0x44 == 0x44)
    #expect(scc.readControl(channel: .b) & 1 == 0)
    try scc.writeData(0x83, channel: .b)
    try configureSCC(&scc, 9, 0x40)
    scc.advance(10000)
    #expect(scc.readControl(channel: .b) == 0x44)
}

@Test func sccBRGDisablePausesTransmission() throws {
    var scc = try sdlcSCC()
    try scc.writeData(1, channel: .b)
    try scc.writeControl(0xC0, channel: .b)
    try configureSCC(&scc, 14, 0, channel: .b)
    scc.advance(10000)
    #expect(scc.readControl(channel: .b) & 0x44 == 0)
    try configureSCC(&scc, 14, 1, channel: .b)
    scc.advance(820)
    #expect(scc.readControl(channel: .b) & 0x44 == 0x44)
}

private func sccROM() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    bytes[2] = 0x20
    bytes[5] = 0x40
    bytes[6] = 1
    bytes[0x100] = 0x4E
    bytes[0x101] = 0x70 // RESET
    return bytes
}

@Test func sccBusLanesMirrorsAndSingleWordAccess() throws {
    var bus = try MacintoshBus(rom: sccROM())
    #expect(try bus.readByte(at: 0x9FFFF7) == 0)
    try bus.writeWord(0xFF0C, at: 0xBFFFF8) // lower byte selects WR12 on B, once
    #expect(bus.scc.selectedRegister == 12)
    try bus.writeByte(0x5A, at: 0xB00000) // even byte writes also reach SCC
    #expect(bus.scc.configuration(12, channel: .b) == 0x5A)
    try bus.writeByte(12, at: 0xB00003) // pointer shared with A
    #expect(try bus.readByte(at: 0x9FFFF9) == 0) // odd lane must not consume pointer
    #expect(bus.scc.selectedRegister == 12)
    #expect(try bus.readWord(at: 0xFF9FFFF8) == 0x5A00)
    #expect(bus.scc.selectedRegister == 0)
    #expect(try bus.readLong(at: 0x900000) == 0x44004400)
    try bus.writeLong(0xFF0CFFAB, at: 0xB00000) // select on B, write on A
    #expect(bus.scc.configuration(12, channel: .a) == 0xAB)
    try bus.writeByte(13, at: 0xB00001)
    #expect(try bus.readByte(at: 0x900004) == 0) // data does not consume pointer
    #expect(bus.scc.selectedRegister == 13)
    try bus.writeWord(0, at: 0xB00004) // one character for channel B, not two
    #expect(try bus.readByte(at: 0x900000) & 4 == 0)
    #expect(throws: MacintoshBusError.unmappedRead(0xB00000)) { try bus.readByte(at: 0xB00000) }
    #expect(throws: MacintoshBusError.unmappedWrite(0x900000, 0)) { try bus.writeByte(0, at: 0x900000) }
    bus.resetDevices()
    #expect(bus.scc.selectedRegister == 0)
    #expect(bus.scc.configuration(12, channel: .a) == 0xAB) // reset retains time constant
}

@Test func sccAcceptsROMInitializationSequence() throws {
    var bus = try MacintoshBus(rom: sccROM())
    let b: [UInt8] = [9, 0x40, 4, 0x4C, 2, 0, 3, 0xC0, 15, 8, 0, 0x10, 0, 0x10, 1, 1]
    let a: [UInt8] = [9, 0x80, 4, 0x4C, 3, 0xC0, 15, 8, 0, 0x10, 0, 0x10, 1, 1, 9, 0x0A]
    for value in b { try bus.writeByte(value, at: 0xBFFFF9) }
    for value in a { try bus.writeByte(value, at: 0xBFFFFB) }
    #expect(bus.scc.masterControl == 0x0A)
    for channel: SCC8530.Channel in [.a, .b] {
        #expect(bus.scc.configuration(1, channel: channel) == 1)
        #expect(bus.scc.configuration(3, channel: channel) == 0xC0)
        #expect(bus.scc.configuration(4, channel: channel) == 0x4C)
        #expect(bus.scc.configuration(15, channel: channel) == 8)
    }
}

@Test func sccCPUAndMachineReset() throws {
    var machine = try MacintoshClassic(rom: sccROM())
    try configureSCC(&machine.bus.scc, 4, 0x4C)
    try machine.bus.scc.writeControl(12, channel: .a)
    try machine.step()
    #expect(machine.cpu.programCounter == 0x400102)
    #expect(machine.bus.scc.configuration(4, channel: .a) == 4)
    #expect(machine.bus.scc.selectedRegister == 0)
    try configureSCC(&machine.bus.scc, 4, 0x44, channel: .b)
    try machine.reset()
    #expect(machine.bus.scc.configuration(4, channel: .b) == 4)
}

/// The Serial Driver's settings for 9600 baud, eight data bits, no parity and two stop
/// bits: x16 clock from the baud rate generator, time constant 10.
private func asynchronousSCC(_ channel: SCC8530.Channel) throws -> SCC8530 {
    var scc = SCC8530()
    for (register, value): (UInt8, UInt8) in [(9, 0x0A), (4, 0x4C), (3, 0xC0), (5, 0x6A),
                                             (11, 0x50), (12, 10), (13, 0), (14, 1), (1, 2)] {
        try configureSCC(&scc, register, value, channel: channel)
    }
    return scc
}

@Test func sccAsynchronousCharactersLeaveAtTheBaudRate() throws {
    var scc = try asynchronousSCC(.a)
    #expect(try readSCC(&scc, 1) == 7)
    try scc.writeData(0x41, channel: .a)
    #expect(scc.readControl(channel: .a) & 4 == 0)
    #expect(try readSCC(&scc, 1) == 6)
    #expect(!scc.interruptRequested)
    // The shifter is free: the character leaves the buffer at once.
    scc.advance(1)
    #expect(scc.readControl(channel: .a) & 4 == 4)
    #expect(scc.interruptRequested)
    #expect(try readSCC(&scc, 1) == 6)
    // The next one waits for it: eleven bits of sixteen BRG periods of 2 * (10 + 2)
    // SCC clocks, each 32/15 of a CPU clock.
    try scc.writeData(0x42, channel: .a)
    #expect(!scc.interruptRequested)
    let character = 11 * 16 * 2 * 12 * 32 / 15
    scc.advance(character - 2)
    #expect(scc.readControl(channel: .a) & 4 == 0)
    #expect(!scc.interruptRequested)
    scc.advance(2)
    #expect(scc.readControl(channel: .a) & 4 == 4)
    #expect(scc.interruptRequested)
    // A character written over one that is still waiting replaces it.
    try scc.writeData(0x43, channel: .a)
    try scc.writeData(0x44, channel: .a)
    scc.advance(character + 1)
    #expect(scc.readControl(channel: .a) & 4 == 4)
    #expect(try readSCC(&scc, 1) == 6)
    scc.advance(character)
    #expect(try readSCC(&scc, 1) == 7)
    // A break holds a line that nothing listens to; characters keep their timing.
    try configureSCC(&scc, 5, 0x7A)
    #expect(scc.configuration(5, channel: .a) == 0x7A)
    try scc.writeData(0x46, channel: .a)
    scc.advance(1)
    #expect(scc.readControl(channel: .a) & 4 == 4)
    // Nothing leaves while the transmitter is off or has no clock.
    for (register, value): (UInt8, UInt8) in [(5, 0x62), (14, 0), (11, 0x08)] {
        var stalled = try asynchronousSCC(.a)
        try configureSCC(&stalled, register, value)
        try stalled.writeData(0x45, channel: .a)
        stalled.advance(10 * character)
        #expect(stalled.readControl(channel: .a) & 4 == 0)
        #expect(!stalled.interruptRequested)
    }
}

@Test func sccTransmitInterruptStatusAndAcknowledgement() throws {
    for channel: SCC8530.Channel in [.a, .b] {
        var scc = try asynchronousSCC(channel)
        #expect(try readSCC(&scc, 2, channel: .b) == 6)
        #expect(try readSCC(&scc, 3) == 0)
        try scc.writeData(0x41, channel: channel)
        scc.advance(1)
        #expect(scc.interruptRequested)
        // Channel B's RR2 names the source; RR3 exists in channel A only.
        #expect(try readSCC(&scc, 2, channel: .b) == (channel == .a ? 8 : 0))
        #expect(try readSCC(&scc, 3) == (channel == .a ? 0x10 : 2))
        #expect(try readSCC(&scc, 3, channel: .b) == 0)
        #expect(try readSCC(&scc, 2) == 0)
        // Status High moves it to bits 6-4, reversed.
        try configureSCC(&scc, 9, 0x1A, channel: channel)
        #expect(try readSCC(&scc, 2, channel: .b) == (channel == .a ? 0x10 : 0))
        // Without the master enable the request stays inside the chip.
        try configureSCC(&scc, 9, 0x02, channel: channel)
        #expect(!scc.interruptRequested)
        #expect(try readSCC(&scc, 3) != 0)
        try configureSCC(&scc, 9, 0x0A, channel: channel)
        #expect(scc.interruptRequested)
        // Reset Tx Int Pending answers it, with no more to send.
        try scc.writeControl(0x28, channel: channel)
        #expect(!scc.interruptRequested)
        #expect(try readSCC(&scc, 2, channel: .b) == 6)
        #expect(try readSCC(&scc, 3) == 0)
        // So does turning the transmit interrupt off, and a channel reset.
        for (register, value): (UInt8, UInt8) in [(1, 0), (9, channel == .a ? 0x8A : 0x4A)] {
            var other = try asynchronousSCC(channel)
            try other.writeData(0x41, channel: channel)
            other.advance(1)
            #expect(other.interruptRequested)
            try configureSCC(&other, register, value, channel: channel)
            #expect(!other.interruptRequested)
            #expect(try readSCC(&other, 3) == 0)
        }
        // With its interrupt off the transmitter still sends, and asks for nothing.
        var polled = try asynchronousSCC(channel)
        try configureSCC(&polled, 1, 0, channel: channel)
        try polled.writeData(0x41, channel: channel)
        polled.advance(1)
        #expect(polled.readControl(channel: channel) & 4 == 4)
        #expect(!polled.interruptRequested)
    }
    // Channel A's transmitter comes before channel B's.
    var both = try asynchronousSCC(.a)
    for (register, value): (UInt8, UInt8) in [(4, 0x4C), (5, 0x6A), (11, 0x50), (12, 10), (14, 1), (1, 2)] {
        try configureSCC(&both, register, value, channel: .b)
    }
    try both.writeData(1, channel: .a)
    try both.writeData(2, channel: .b)
    both.advance(1)
    #expect(try readSCC(&both, 3) == 0x12)
    #expect(try readSCC(&both, 2, channel: .b) == 8)
    try both.writeControl(0x28, channel: .a)
    #expect(try readSCC(&both, 2, channel: .b) == 0)
    #expect(both.interruptRequested)
}

/// A ROM that stops with interrupts enabled at $100; the handler at $200 loads its
/// level into D7 and stops again.
private func interruptROM(size: Int, base: UInt32, level: UInt16) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: size)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            bytes[offset + index * 2] = UInt8(word >> 8)
            bytes[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, UInt16(base >> 16), 0x0100], at: 0)
    put([0x4E72, 0x2000], at: 0x100)
    put([0x7E00 | level, 0x4E72, 0x2700], at: 0x200)
    return bytes
}

@Test func sccTransmitInterruptWakesTheClassicAtLevel2() throws {
    var machine = try MacintoshClassic(rom: interruptROM(size: MacintoshBus.romSize, base: 0x40_0000, level: 2))
    try machine.bus.writeLong(0x40_0200, at: 26 * 4)
    try machine.step()
    #expect(machine.cpu.isStopped)
    machine.bus.scc = try asynchronousSCC(.a)
    try machine.step()
    #expect(machine.cpu.isStopped)
    try machine.bus.scc.writeData(0x41, channel: .a)
    try machine.step()
    #expect(machine.cpu.programCounter == 0x40_0200)
    #expect(machine.cpu.statusRegister & 0x0700 == 0x0200)
    try machine.step()
    #expect(machine.cpu[data: 7] == 2)
}

@Test func sccTransmitInterruptWakesTheQuadraAtLevel4() throws {
    var machine = try Quadra700(rom: interruptROM(size: Quadra700Bus.romSize, base: 0x4000_0000, level: 4))
    try machine.step()
    #expect(machine.cpu.isStopped)
    try machine.bus.writeLong(0x4000_0200, at: 28 * 4)
    machine.bus.scc = try asynchronousSCC(.b)
    try machine.run(instructions: 100)
    #expect(machine.cpu.isStopped)
    try machine.bus.scc.writeData(0x41, channel: .b)
    // The SCC advances with the VIAs, every 25 instructions.
    for _ in 0..<25 where machine.cpu.isStopped { try machine.step() }
    #expect(machine.cpu.programCounter == 0x4000_0200)
    #expect(machine.cpu.statusRegister & 0x0700 == 0x0400)
    try machine.step()
    #expect(machine.cpu[data: 7] == 4)
}
