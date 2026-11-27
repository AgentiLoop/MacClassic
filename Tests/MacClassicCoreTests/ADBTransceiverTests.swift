import Testing
import MacClassicCore

@Test func adbCommandBitOrderAndCompletionBoundary() {
    for command in UInt16(0)...255 {
        var adb = ADBTransceiver()
        var via = VIA6522()
        via.write(0x1C, to: .acr)
        via.write(0x84, to: .ier)
        via.write(UInt8(command), to: .sr)
        adb.select(0)
        adb.advance(ADBTransceiver.byteClocks - 1, via: &via)
        #expect(adb.isTransferring)
        #expect(!via.interruptRequested)
        adb.advance(1, via: &via)
        #expect(!adb.isTransferring)
        #expect(adb.lastCommand == UInt8(command))
        #expect(via.shiftRegister == UInt8(command))
        #expect(via.interruptRequested)
        #expect(adb.statusHigh)
        #expect(via.read(.sr) == UInt8(command))
        #expect(!via.interruptRequested)
        adb.select(0)
        adb.advance(ADBTransceiver.byteClocks * 2, via: &via)
        #expect(!via.interruptRequested) // Same state cannot request another byte.
    }
}

@Test func adbEmptyTalkReplyAndIdleRelease() {
    var adb = ADBTransceiver()
    var via = VIA6522()
    via.inputB = 0xA5
    via.write(0x1C, to: .acr)
    via.write(0x2C, to: .sr)
    adb.select(0)
    adb.advance(ADBTransceiver.byteClocks, via: &via)
    #expect(adb.lastCommand == 0x2C)
    _ = via.read(.sr)
    via.write(0x0C, to: .acr)
    for state: UInt8 in [1, 2] {
        adb.select(state)
        adb.driveStatus(via: &via)
        #expect(via.inputB == 0xAD)
        adb.advance(ADBTransceiver.byteClocks - 1, via: &via)
        #expect(adb.statusHigh)
        #expect(via.interruptFlags & 4 == 0)
        adb.advance(1, via: &via)
        #expect(!adb.statusHigh)
        #expect(via.inputB == 0xA5) // Only PB3 changes.
        #expect(via.interruptFlags & 4 != 0)
        #expect(via.read(.sr) == 0xFF)
        #expect(!adb.statusHigh) // SR acknowledgement does not release PB3.
    }
    adb.select(3)
    adb.advance(ADBTransceiver.byteClocks, via: &via)
    #expect(via.inputB == 0xAD)
    #expect(!adb.isTransferring)
    #expect(via.interruptFlags & 4 == 0)
}

@Test func adbListenBytesAndNewCommand() {
    var adb = ADBTransceiver()
    var via = VIA6522()
    via.write(0x1C, to: .acr)
    via.write(0x2B, to: .sr)
    adb.select(0)
    adb.advance(ADBTransceiver.byteClocks, via: &via)
    for (state, byte): (UInt8, UInt8) in [(1, 0xA5), (2, 0x5A), (1, 0x81)] {
        via.write(byte, to: .sr)
        adb.select(state)
        adb.advance(ADBTransceiver.byteClocks, via: &via)
        #expect(adb.lastHostByte == byte)
        #expect(adb.statusHigh)
        #expect(via.interruptFlags & 4 != 0)
    }
    via.write(0x2C, to: .sr)
    adb.select(0)
    adb.advance(ADBTransceiver.byteClocks, via: &via)
    _ = via.read(.sr)
    via.write(0x0C, to: .acr)
    adb.select(1)
    adb.advance(ADBTransceiver.byteClocks, via: &via)
    #expect(via.read(.sr) == 0xFF)
    #expect(!adb.statusHigh)
}

@Test func adbClockChunkingAndCancellation() {
    var whole = ADBTransceiver()
    var via = VIA6522()
    via.write(0x1C, to: .acr)
    via.write(0x96, to: .sr)
    whole.select(0)
    var split = whole
    var splitVIA = via
    whole.advance(ADBTransceiver.byteClocks + 500, via: &via)
    for _ in 0..<(ADBTransceiver.byteClocks + 500) {
        split.advance(1, via: &splitVIA)
    }
    #expect(whole == split)
    #expect(via == splitVIA)
    _ = via.read(.sr)
    whole.select(1)
    whole.advance(ADBTransceiver.turnaroundClocks + 3 * ADBTransceiver.clocksPerBit, via: &via)
    whole.select(3)
    whole.advance(ADBTransceiver.byteClocks, via: &via)
    #expect(!whole.isTransferring)
    #expect(via.interruptFlags & 4 == 0)
    via.write(0x3C, to: .sr)
    whole.select(0)
    whole.advance(ADBTransceiver.byteClocks, via: &via)
    #expect(whole.lastCommand == 0x3C)
}

@Test func adbBusDirectionLanesAndReset() throws {
    var bus = try MacintoshBus(rom: [UInt8](repeating: 0, count: MacintoshBus.romSize))
    try bus.writeByte(0, at: 0xEFE1FE)
    #expect(bus.adb.state == 3) // Input state pins are assumed pulled high.
    try bus.writeByte(0x30, at: 0xEFE1FF)
    try bus.writeByte(0x30, at: 0xEFE5FE)
    #expect(bus.adb.state == 3)
    try bus.writeWord(0x1C00, at: 0xEFF7FE)
    try bus.writeWord(0x2C00, at: 0xEFF5FE)
    try bus.writeWord(0x0030, at: 0xEFE1FE) // Upper lane alone selects command.
    bus.advanceADB(ADBTransceiver.byteClocks)
    #expect(bus.adb.lastCommand == 0x2C)
    #expect(try bus.readWord(at: 0xEFF5FE) == 0x2C2C)
    try bus.writeByte(0x0C, at: 0xEFF7FE)
    try bus.writeByte(0x10, at: 0xEFE1FE)
    bus.advanceADB(ADBTransceiver.byteClocks)
    #expect(try bus.readByte(at: 0xEFE1FE) & 8 == 0)
    #expect(try bus.readWord(at: 0xEFF5FE) == 0xFFFF)
    try bus.writeByte(0, at: 0xEFE5FE) // Releasing DDR pins returns to idle.
    #expect(bus.adb.state == 3)
    #expect(bus.adb.statusHigh)
    try bus.writeByte(0, at: 0xEFE1FE)
    try bus.writeByte(0x30, at: 0xEFE5FE)
    bus.advanceADB(ADBTransceiver.turnaroundClocks + 128)
    #expect(bus.adb.isTransferring)
    bus.resetDevices()
    #expect(bus.adb == ADBTransceiver())
    #expect(bus.via.interruptFlags == 0)
    #expect(bus.via.inputB & 8 != 0)
    bus.advanceADB(ADBTransceiver.byteClocks)
    #expect(bus.via.interruptFlags == 0)
}

private func adbROM(program: [UInt16]) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            rom[offset + 2 * index] = UInt8(word >> 8)
            rom[offset + 2 * index + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, 0x0040, 0x0100], at: 0)
    put(program, at: 0x100)
    put([0x7E01, 0x4E72, 0x2700], at: 0x200)
    return rom
}

private func startADBCommand(_ bus: inout MacintoshBus) throws {
    try bus.writeByte(0x30, at: 0xEFE1FE)
    try bus.writeByte(0x30, at: 0xEFE5FE)
    try bus.writeByte(0x1C, at: 0xEFF7FE)
    try bus.writeByte(0x84, at: 0xEFFDFE)
    try bus.writeByte(0x2C, at: 0xEFF5FE)
    try bus.writeByte(0, at: 0xEFE1FE)
}

@Test func adbCompletionWakesStoppedCPU() throws {
    var machine = try MacintoshClassic(rom: adbROM(program: [0x4E72, 0x2000]))
    try machine.bus.writeLong(0x00400200, at: 25 * 4)
    try machine.step()
    #expect(machine.cpu.isStopped)
    try startADBCommand(&machine.bus)
    let start = machine.elapsedClocks
    for _ in 0..<(ADBTransceiver.byteClocks / 10 - 1) {
        #expect(try machine.step() == 10)
    }
    #expect(machine.cpu.isStopped)
    #expect(try machine.step() == 54)
    #expect(machine.elapsedClocks - start == UInt64(ADBTransceiver.byteClocks + 44))
    #expect(!machine.cpu.isStopped)
    #expect(machine.cpu.programCounter == 0x00400200)
    #expect(machine.bus.adb.lastCommand == 0x2C)
    #expect(try machine.bus.readWord(at: 0x1FFA) == 0x2000)
    #expect(try machine.bus.readLong(at: 0x1FFC) == 0x00400104)
    _ = machine.bus.via.read(.sr)
    try machine.step()
    #expect(machine.cpu[data: 7] == 1)
}

@Test func adbExternalAndCPUResetCancelTransfer() throws {
    var machine = try MacintoshClassic(rom: adbROM(program: [0x4E70, 0x4E71]))
    try startADBCommand(&machine.bus)
    machine.bus.advanceADB(ADBTransceiver.turnaroundClocks + 128)
    try machine.step() // CPU RESET.
    #expect(machine.bus.adb == ADBTransceiver())
    #expect(machine.bus.via.interruptFlags == 0)
    try startADBCommand(&machine.bus)
    machine.bus.advanceADB(ADBTransceiver.turnaroundClocks + 128)
    try machine.reset()
    #expect(machine.bus.adb == ADBTransceiver())
    #expect(machine.bus.via.interruptFlags == 0)
    #expect(machine.elapsedClocks == 0)
}
