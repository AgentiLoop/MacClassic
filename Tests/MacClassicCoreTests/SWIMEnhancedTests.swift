import Testing
import MacClassicCore

private func enhancedSWIM() throws -> SWIM {
    var swim = SWIM()
    for value: UInt8 in [0x40, 0, 0x40, 0x40] { try swim.write(value, to: 15) }
    return swim
}

@Test func swimEnhancedParametersWrapAndModeClearRewinds() throws {
    var swim = try enhancedSWIM()
    for value: UInt8 in 0..<16 { try swim.write(value + 0x80, to: 3) }
    for value: UInt8 in 0..<16 { #expect(try swim.read(11) == value + 0x80) }
    try swim.write(0x55, to: 3)
    #expect(try swim.read(3) == 0x81) // Reads and writes share one cursor.
    try swim.write(0, to: 6) // Even clearing no bits rewinds the cursor.
    #expect(try swim.read(3) == 0x55)
    try swim.write(0x22, to: 7) // Set mode bits without rewinding.
    #expect(try swim.read(3) == 0x81)
    try swim.write(0x40, to: 6)
    for value: UInt8 in [0x40, 0, 0x40, 0x40] { try swim.write(value, to: 15) }
    #expect(try swim.read(6) == 0x62) // Other ISM mode bits survive reentry.
    #expect(try swim.read(3) == 0x55)
}

@Test func swimEnhancedRegisterAliasesAndModeMasks() throws {
    var swim = try enhancedSWIM()
    try swim.write(0xA5, to: 4)
    try swim.write(0x96, to: 5)
    try swim.write(0x37, to: 7)
    #expect(try swim.read(12) == 0xA5)
    #expect(try swim.read(13) == 0x96)
    #expect(try swim.read(14) == 0x77)
    #expect(try swim.read(15) == 0xCC) // Empty write FIFO and absent-drive sense.
    let before = swim
    for register: UInt8 in 8..<16 { try swim.write(0xFF, to: register) }
    #expect(swim == before) // Upper bank reads alias; writes do not.
    try swim.write(0x17, to: 6)
    #expect(try swim.read(6) == 0x60)
    #expect(try swim.read(7) == 0x0C)
}

@Test func swimEnhancedEmptyFIFOAndErrorAcknowledgement() throws {
    var swim = try enhancedSWIM()
    #expect(try swim.read(7) == 0x0C)
    for register: UInt8 in [0, 1, 8, 9] {
        #expect(try swim.read(register) == 0xFF)
        #expect(try swim.read(7) == 0x2C)
        try swim.write(1, to: 7) // FIFO clear does not acknowledge the error.
        #expect(try swim.read(10) == 4)
        #expect(try swim.read(2) == 0)
        #expect(try swim.read(15) == 0x0C)
    }
}

@Test func swimEnhancedNoDriveEnableAndSelection() throws {
    for selection: UInt8 in [0, 2, 4, 6] {
        var swim = try enhancedSWIM()
        try swim.write(0xAA, to: 3)
        try swim.write(selection | 0x20, to: 7)
        try swim.write(0x80, to: 7)
        #expect(try swim.read(14) == 0xE0 | selection)
        #expect(try swim.read(3) == 0) // Enable does not rewind parameters.
        #expect(try swim.read(7) == 0x0C)
        #expect(try swim.read(0) == 0xFF) // No selected drive supplies data.
        #expect(try swim.read(7) == 0x2C)
        #expect(try swim.read(2) == 4)
        try swim.write(0x80, to: 6)
        #expect(try swim.read(6) == 0x60 | selection)
        #expect(try swim.read(3) == 0xAA) // Mode clear still rewinds.
        try swim.write(0x90, to: 7)
        #expect(try swim.read(7) == 0xCC) // Empty write FIFO, no data transfer.
        try swim.write(0x86, to: 6)
        #expect(try swim.read(6) == 0x70)
        swim.reset()
        #expect(swim == SWIM())
    }
}

@Test func swimEnhancedUnsupportedOperationsAreAtomic() throws {
    for enabled: UInt8 in [0, 0x80, 0x86] {
        var swim = try enhancedSWIM()
        try swim.write(enabled, to: 7)
        try swim.write(0xAA, to: 3)
        let before = swim
        for value: UInt8 in [0x08, 0x18, 0x3F, 0x88, 0xFF] {
            #expect(throws: SWIM.UnsupportedOperation.activeTransfer) { try swim.write(value, to: 7) }
            #expect(swim == before)
        }
        for register: UInt8 in 0...2 {
            #expect(throws: SWIM.UnsupportedOperation.fifoWrite) { try swim.write(0xAA, to: register) }
            #expect(swim == before)
        }
        #expect(try swim.read(3) == 0) // Rejected writes preserve the parameter cursor.
    }
}

@Test func swimEnhancedBusLanesAndResetPaths() throws {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    rom[2] = 0x20
    rom[5] = 0x40
    rom[6] = 1
    rom[0x100] = 0x4E
    rom[0x101] = 0x70 // RESET
    var machine = try MacintoshClassic(rom: rom)
    for resetPath in 0..<3 {
        for value: UInt8 in [0x40, 0, 0x40, 0x40] {
            try machine.bus.writeByte(value, at: 0xD01E00)
        }
        try machine.bus.writeWord(0xAB12, at: 0xD00600)
        try machine.bus.writeWord(0xCD34, at: 0xD00600)
        try machine.bus.writeByte(0, at: 0xD00C00)
        #expect(try machine.bus.readWord(at: 0xFFDFF600) == 0x1212)
        #expect(try machine.bus.readWord(at: 0xD00600) == 0x3434)
        try machine.bus.writeWord(0xAB96, at: 0xD00A00)
        #expect(try machine.bus.readWord(at: 0xD01A00) == 0x9696)
        _ = try machine.bus.readByte(at: 0xD00000) // Set FIFO underrun.
        switch resetPath {
        case 0: machine.bus.resetDevices()
        case 1: try machine.step()
        default: try machine.reset()
        }
        #expect(machine.bus.swim == SWIM())
    }
}
