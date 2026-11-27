import Testing
import MacClassicCore

@Test func swimPhaseAndDriveSwitchesOnReadsAndWrites() throws {
    var swim = SWIM()
    for phase: UInt8 in 0..<4 {
        #expect(try swim.read(phase * 2 + 1) == 0xFF)
    }
    #expect(swim.phases == 15)
    for phase: UInt8 in 0..<4 {
        try swim.write(0xFF, to: phase * 2)
    }
    #expect(swim.phases == 0)
    try swim.write(0, to: 0x11) // register number wraps to four bits
    #expect(swim.phases == 1)
    _ = try swim.read(11)
    #expect(swim.control == 0x20)
    try swim.write(0xFF, to: 10)
    #expect(swim.control == 0)
}

@Test func swimIdlePortsAndModeWriteSideEffects() throws {
    var swim = SWIM()
    #expect(try swim.read(0) == 0xFF)
    #expect(try swim.read(13) == 0x80) // Q6 high: absent-drive sense
    try swim.write(0x9B, to: 15) // Q6 + Q7 high: mode
    #expect(swim.mode == 0x9B)
    #expect(try swim.read(14) == 0x9B) // status includes only low five mode bits
    #expect(try swim.read(15) == 0xFF) // read supplies zero to mode-write path
    #expect(swim.mode == 0)
    #expect(try swim.read(12) == 0xBF) // Q6 low, Q7 high: idle handshake
    #expect(try swim.read(14) == 0xFF)
    try swim.write(0x1F, to: 15) // Q6 low: not a mode write
    #expect(swim.mode == 0)
    try swim.write(0x1F, to: 13)
    #expect(swim.mode == 0x1F)
    try swim.write(0x12, to: 1) // any odd switch writes mode when Q6/Q7 high
    #expect(swim.mode == 0x12 && swim.phases == 1)
    try swim.write(0xAA, to: 0) // even switches do not write mode
    #expect(swim.mode == 0x12 && swim.phases == 0)
}

@Test func swimNoDriveMotorStatusAndDelayedShutdown() throws {
    var swim = SWIM()
    #expect(try swim.read(9) == 0)
    #expect(swim.motorActive && swim.control == 0x10)
    #expect(try swim.read(13) == 0xA0)
    #expect(try swim.read(8) == 0xA0)
    #expect(swim.control == 0x40)
    swim.advance(SWIM.motorOffDelayClocks - 1)
    #expect(try swim.read(8) == 0xA0) // Repeated off must not restart the timer.
    swim.advance(1)
    #expect(!swim.motorActive)
    #expect(try swim.read(13) == 0x80)
    #expect(try swim.read(12) == 0xFF)
}

@Test func swimImmediateShutdownAndReenable() throws {
    var swim = SWIM()
    try swim.write(0, to: 13)
    try swim.write(4, to: 15)
    _ = try swim.read(14)
    #expect(try swim.read(9) == 0xA4)
    #expect(try swim.read(8) == 0x84)
    #expect(!swim.motorActive)
    swim.reset()
    try swim.write(0, to: 9)
    try swim.write(0, to: 8)
    swim.advance(SWIM.motorOffDelayClocks - 1)
    try swim.write(0, to: 9)
    swim.advance(SWIM.motorOffDelayClocks)
    #expect(swim.motorActive)
    try swim.write(0, to: 8)
    swim.advance(SWIM.motorOffDelayClocks)
    #expect(!swim.motorActive)
    try swim.write(0, to: 9)
    try swim.write(0, to: 8)
    swim.reset()
    swim.advance(SWIM.motorOffDelayClocks)
    #expect(swim == SWIM())
}

@Test func swimActiveWriteRejectionIsAtomic() throws {
    var swim = SWIM()
    try swim.write(0, to: 9)
    let active = swim
    #expect(throws: SWIM.UnsupportedOperation.activeTransfer) { try swim.read(15) }
    #expect(swim == active)
    try swim.write(0, to: 8)
    let delayed = swim
    #expect(throws: SWIM.UnsupportedOperation.activeTransfer) { try swim.write(0, to: 15) }
    #expect(swim == delayed)
    swim.reset()
    try swim.write(0, to: 15)
    let idle = swim
    #expect(throws: SWIM.UnsupportedOperation.activeTransfer) { try swim.write(0, to: 9) }
    #expect(swim == idle)
}

@Test func swimEnhancedUnlockAndCancellation() throws {
    var swim = SWIM()
    try swim.write(0, to: 13)
    try swim.write(0x40, to: 15)
    _ = try swim.read(15) // Read supplies the second unlock bit.
    try swim.write(0x40, to: 15)
    #expect(!swim.isEnhanced)
    try swim.write(0x40, to: 15)
    #expect(swim.isEnhanced)
    #expect(try swim.read(6) == 0x40)
    try swim.write(0x40, to: 6) // Return to IWM without resetting its registers.
    #expect(!swim.isEnhanced && swim.mode == 0x40)
    for value: UInt8 in [0x40, 0, 0x40] { try swim.write(value, to: 15) }
    _ = try swim.read(0) // Intervening switch cancels the sequence.
    try swim.write(0x40, to: 15)
    try swim.write(0x40, to: 15) // Wrong second bit cancels, not a new first bit.
    try swim.write(0, to: 15)
    try swim.write(0x40, to: 15)
    try swim.write(0x40, to: 15)
    #expect(!swim.isEnhanced)
    swim.reset()
    #expect(swim == SWIM())
    for value: UInt8 in [0x40, 0, 0x40, 0x40] { try swim.write(value, to: 15) }
    #expect(swim.isEnhanced) // Q6 need not be high.
}

private func swimROM() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    bytes[2] = 0x20 // SSP $2000
    bytes[5] = 0x40 // PC $400100
    bytes[6] = 1
    bytes[0x100] = 0x4E // RESET
    bytes[0x101] = 0x70
    return bytes
}

@Test func swimBusDecodingMirrorsAndLanes() throws {
    var bus = try MacintoshBus(rom: swimROM())
    #expect(try bus.readByte(at: 0xDFFDFF) == 0xFF) // ROM's first floppy access
    try bus.writeByte(0, at: 0xD01A00) // Q6 high; both Q bits now high
    try bus.writeByte(0x17, at: 0xD01E01)
    #expect(bus.swim.mode == 0x17)
    try bus.writeWord(0xAA1B, at: 0xD01E00)
    #expect(bus.swim.mode == 0x1B) // lower lane, not upper
    #expect(try bus.readWord(at: 0xFFDFFC00) == 0x9B9B) // Q7 low, 24-bit mirror
    #expect(try bus.readByte(at: 0xD01A01) == 0x9B)
    try bus.writeByte(0, at: 0xD00200)
    #expect(bus.swim.phases == 1)
    _ = try bus.readByte(at: 0xDFE1FF) // mirrored phase zero clear
    #expect(bus.swim.phases == 0)
    #expect(bus.overlayEnabled)
    #expect(throws: MacintoshBusError.unmappedRead(0xCFFFFF)) { try bus.readByte(at: 0xCFFFFF) }
    #expect(throws: MacintoshBusError.unmappedRead(0xE00000)) { try bus.readByte(at: 0xE00000) }
}

@Test func swimWordAccessOperatesSwitchOnlyOnce() throws {
    var bus = try MacintoshBus(rom: swimROM())
    try bus.writeWord(0x0040, at: 0xD01E00)
    #expect(try bus.readWord(at: 0xD01E00) == 0xBFBF) // second unlock bit, once only
    try bus.writeWord(0x0040, at: 0xD01E00)
    try bus.writeWord(0x0040, at: 0xD01E00)
    #expect(bus.swim.isEnhanced)
    bus.resetDevices()
    #expect(bus.swim == SWIM())
    #expect(try bus.readWord(at: 0xD01200) == 0)
    #expect(bus.swim.motorActive)
    #expect(try bus.readWord(at: 0xD01A00) == 0xA0A0)
    try bus.writeWord(0, at: 0xD01000)
    bus.swim.advance(SWIM.motorOffDelayClocks)
    #expect(try bus.readWord(at: 0xD01A00) == 0x8080)
}

@Test func swimBusAndMachineResetClearStateAndUnlock() throws {
    var machine = try MacintoshClassic(rom: swimROM())
    try machine.bus.writeByte(0, at: 0xD01A00)
    for value: UInt8 in [0x40, 0, 0x40] { try machine.bus.writeByte(value, at: 0xD01E00) }
    try machine.bus.writeByte(0xA5, at: 0x1000)
    try machine.reset()
    #expect(machine.bus.swim == SWIM())
    #expect(machine.bus.overlayEnabled)
    try machine.bus.writeByte(0x40, at: 0xD01E00) // reset cleared pending unlock
    machine.bus.resetDevices()
    #expect(machine.bus.swim == SWIM())
    try machine.bus.writeByte(0, at: 0x2000) // reveal preserved RAM
    #expect(try machine.bus.readByte(at: 0x1000) == 0xA5)
}

@Test func swimCPUResetInstructionResetsController() throws {
    var machine = try MacintoshClassic(rom: swimROM())
    try machine.bus.writeByte(0, at: 0xD00200)
    try machine.bus.writeByte(0, at: 0xD01A00)
    try machine.bus.writeByte(0x1B, at: 0xD01E00)
    #expect(machine.bus.swim.phases == 1 && machine.bus.swim.mode == 0x1B)
    try machine.step()
    #expect(machine.cpu.programCounter == 0x400102)
    #expect(machine.bus.swim == SWIM())
}

@Test func swimShutdownAdvancesDuringInstructionsStopAndInterruptEntry() throws {
    var bytes = swimROM()
    bytes[0x101] = 0x71 // NOP
    bytes[0x102] = 0x4E // STOP #$2000
    bytes[0x103] = 0x72
    bytes[0x104] = 0x20
    var machine = try MacintoshClassic(rom: bytes)
    try machine.bus.swim.write(0, to: 9)
    try machine.bus.swim.write(0, to: 8)
    machine.bus.swim.advance(SWIM.motorOffDelayClocks - 4)
    #expect(try machine.step() == 4)
    #expect(!machine.bus.swim.motorActive)
    try machine.step()
    #expect(machine.cpu.isStopped)
    try machine.bus.swim.write(0, to: 9)
    try machine.bus.swim.write(0, to: 8)
    machine.bus.swim.advance(SWIM.motorOffDelayClocks - 11)
    #expect(try machine.step() == 10)
    #expect(machine.bus.swim.motorActive)
    try machine.bus.writeLong(0x400100, at: 0x64) // Level-one vector.
    machine.bus.via.write(0x82, to: .ier)
    machine.bus.via.setLine(.ca1, high: true)
    machine.bus.via.setLine(.ca1, high: false)
    // Leave eleven clocks: STOP's ten alone cannot expire the countdown.
    try machine.bus.swim.write(0, to: 9)
    try machine.bus.swim.write(0, to: 8)
    machine.bus.swim.advance(SWIM.motorOffDelayClocks - 11)
    #expect(try machine.step() == 54)
    #expect(!machine.bus.swim.motorActive)
    #expect(!machine.cpu.isStopped)
}
