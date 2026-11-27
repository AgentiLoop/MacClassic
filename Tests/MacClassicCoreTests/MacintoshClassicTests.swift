import Testing
import MacClassicCore

private func rom(program: [UInt16] = [0x7007, 0x4E72, 0x2700]) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    let vectors: [UInt8] = [0x00, 0x00, 0x20, 0x00, 0x00, 0x40, 0x01, 0x00]
    bytes.replaceSubrange(0..<8, with: vectors)
    for (index, word) in program.enumerated() {
        bytes[0x100 + index * 2] = UInt8(word >> 8)
        bytes[0x101 + index * 2] = UInt8(truncatingIfNeeded: word)
    }
    return bytes
}

@Test func rejectsInvalidROMSize() {
    #expect(throws: MacintoshBusError.invalidROMSize(8)) {
        try MacintoshBus(rom: [UInt8](repeating: 0, count: 8))
    }
}

@Test func resetLoadsVectorsAndExecutesThroughSharedCPU() throws {
    var machine = try MacintoshClassic(rom: rom())
    #expect(machine.cpu.programCounter == 0x400100)
    #expect(machine.cpu.supervisorStackPointer == 0x2000)
    #expect(machine.cpu.statusRegister == 0x2700)
    #expect(try machine.step() == 4)
    #expect(machine.cpu[data: 0] == 7)
    #expect(try machine.step() == 4)
    #expect(machine.cpu.isStopped)
    #expect(machine.executedInstructions == 2)
    #expect(machine.elapsedClocks == 8)
    #expect(try machine.step() == MacintoshClassic.stoppedStepClocks) // time passes while stopped
    #expect(machine.executedInstructions == 2)
    #expect(machine.elapsedClocks == 8 + 10)
    try machine.reset()
    #expect(!machine.cpu.isStopped)
    #expect(machine.cpu.programCounter == 0x400100)
    #expect(machine.elapsedClocks == 0)
    #expect(machine.executedInstructions == 0)
}

@Test func lowWriteRevealsRAMAndResetPreservesIt() throws {
    var bus = try MacintoshBus(rom: rom())
    #expect(bus.overlayEnabled)
    #expect(try bus.readLong(at: 0) == 0x2000)
    try bus.writeLong(0x12345678, at: 0)
    #expect(!bus.overlayEnabled)
    #expect(try bus.readLong(at: 0) == 0x12345678)
    #expect(try bus.readByte(at: 0) == 0x12)
    #expect(try bus.readByte(at: 3) == 0x78)
    #expect(try bus.readLong(at: 0x400000) == 0x2000)
    bus.resetDevices()
    #expect(bus.overlayEnabled)
    #expect(try bus.readLong(at: 0) == 0x2000)
    try bus.writeByte(1, at: 8)
    #expect(try bus.readLong(at: 0) == 0x12345678)
}

@Test func addressesAre24BitAndROMIsMirroredReadOnly() throws {
    var bus = try MacintoshBus(rom: rom())
    #expect(try bus.readLong(at: 0xFF400004) == 0x400100)
    #expect(try bus.readLong(at: 0x480004) == 0x400100)
    #expect(try bus.readLong(at: 0x380004) == 0x400100)
    try bus.writeLong(0, at: 0x400004)
    #expect(try bus.readLong(at: 0x400004) == 0x400100)
    #expect(bus.overlayEnabled)
    try bus.writeWord(0xABCD, at: 0xFF000100)
    #expect(try bus.readWord(at: 0x100) == 0xABCD)
    try bus.writeWord(0x9876, at: 0x3FFFFE)
    #expect(try bus.readWord(at: 0x3FFFFE) == 0x9876)
}

@Test func unimplementedHardwareReportsTheActualAccess() throws {
    var bus = try MacintoshBus(rom: rom())
    #expect(throws: MacintoshBusError.unmappedRead(0xE7FFFF)) {
        try bus.readByte(at: 0xFFE7FFFF)
    }
    #expect(throws: MacintoshBusError.unmappedRead(0xFFFFF0)) {
        try bus.readByte(at: 0xFFFFF0)
    }
    #expect(throws: MacintoshBusError.unmappedWrite(0xE00000, 0x42)) {
        try bus.writeByte(0x42, at: 0xE00000)
    }
    #expect(throws: MacintoshBusError.unmappedWrite(0xFFFFF0, 0x42)) {
        try bus.writeByte(0x42, at: 0xFFFFF0)
    }
}

@Test func absentHighMemoryReadsZeroAndIgnoresWrites() throws {
    var bus = try MacintoshBus(rom: rom())
    #expect(try bus.readByte(at: 0xF00000) == 0)
    #expect(try bus.readByte(at: 0xFFFFEF) == 0)
    #expect(try bus.readWord(at: 0xFFF80000) == 0)
    #expect(try bus.readLong(at: 0xF80000) == 0)
    #expect(try bus.readLong(at: 0xFFFFEC) == 0)
    try bus.writeLong(0xFFFF_FFFF, at: 0xF80000)
    try bus.writeWord(0xFFFF, at: 0xFFFFEE)
    #expect(try bus.readLong(at: 0xF80000) == 0)
    #expect(bus.overlayEnabled) // no side effect on low memory
    #expect(try bus.readLong(at: 0) == 0x2000)
}

@Test func ROMSignatureProbeOfAbsentHighMemoryTakesTheNormalBranch() throws {
    // The Classic ROM at $401BEA: move.l #$55AAAA55,d1; move.l $F80000,d0;
    // cmp.l d1,d0; bne.s +10. No signature at $F80000, so the branch is taken.
    var machine = try MacintoshClassic(rom: rom(program: [
        0x223C, 0x55AA, 0xAA55, 0x2039, 0x00F8, 0x0000, 0xB081, 0x660A,
        0x7401, 0x4E72, 0x2700
    ]))
    for _ in 0..<4 { try machine.step() }
    #expect(machine.cpu[data: 0] == 0)
    #expect(machine.cpu.programCounter == 0x400110 + 10)
}

@Test func CPUWritesRAMThroughTheMachineBus() throws {
    // MOVE.L #$12345678,$1000.L; STOP #$2700
    var machine = try MacintoshClassic(rom: rom(program: [
        0x23FC, 0x1234, 0x5678, 0x0000, 0x1000, 0x4E72, 0x2700
    ]))
    try machine.step()
    #expect(!machine.bus.overlayEnabled)
    #expect(try machine.bus.readLong(at: 0x1000) == 0x12345678)
    try machine.step()
    #expect(machine.cpu.isStopped)
}
