import Testing
import MacClassicCore

private func rasterROM(stopped: Bool = false) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    for offset in stride(from: 0, to: rom.count, by: 2) {
        rom[offset] = 0x4E; rom[offset + 1] = 0x71 // NOP, four clocks
    }
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            rom[offset + index * 2] = UInt8(word >> 8)
            rom[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, 0x40, 0x100], at: 0)
    if stopped {
        put([0x4E72, 0x2000], at: 0x100)
        put([0x7E01, 0x4E72, 0x2700], at: 0x200)
    }
    return rom
}

@Test func rasterEdgesHaveExactClockBoundariesAndNoDrift() throws {
    var machine = try MacintoshClassic(rom: rasterROM())
    #expect(MacintoshClassic.clocksPerFrame == 130240)
    #expect(MacintoshClassic.verticalBlankClocks == 9856)
    #expect(machine.isVerticalBlank)
    #expect(machine.bus.via.interruptFlags == 0)
    for frame in 0..<3 {
        machine.bus.via.write(1, to: .pcr) // rising edge at end of blank
        let endBlank = UInt64(frame * 130240 + 9856)
        while machine.elapsedClocks < endBlank - 4 { try machine.step() }
        #expect(machine.isVerticalBlank)
        #expect(machine.bus.via.interruptFlags & 2 == 0)
        try machine.step()
        #expect(machine.elapsedClocks == endBlank)
        #expect(!machine.isVerticalBlank)
        #expect(machine.bus.via.interruptFlags & 2 != 0)
        machine.bus.via.write(2, to: .ifr)
        machine.bus.via.write(0, to: .pcr) // falling edge at frame wrap
        let endFrame = UInt64((frame + 1) * 130240)
        while machine.elapsedClocks < endFrame - 4 { try machine.step() }
        #expect(!machine.isVerticalBlank)
        #expect(machine.bus.via.interruptFlags & 2 == 0)
        try machine.step()
        #expect(machine.elapsedClocks == endFrame)
        #expect(machine.isVerticalBlank)
        #expect(machine.bus.via.interruptFlags & 2 != 0)
        _ = machine.bus.via.read(.ora)
        #expect(machine.bus.via.interruptFlags & 2 == 0)
    }
}

@Test func rasterInterruptWakesStoppedCPU() throws {
    var machine = try MacintoshClassic(rom: rasterROM(stopped: true))
    try machine.bus.writeLong(0x400200, at: 25 * 4)
    machine.bus.via.write(0x82, to: .ier)
    try machine.step()
    #expect(machine.cpu.isStopped)
    while machine.elapsedClocks + 10 < 130240 { try machine.step() }
    #expect(machine.cpu.isStopped)
    let before = machine.elapsedClocks
    let clocks = try machine.step()
    #expect(clocks == 54) // ten idle clocks plus 44 interrupt clocks
    #expect(machine.elapsedClocks == before + 54)
    #expect(machine.isVerticalBlank)
    #expect(!machine.cpu.isStopped)
    #expect(machine.cpu.programCounter == 0x400200)
    #expect(try machine.bus.readWord(at: 0x1FFA) == 0x2000)
    #expect(try machine.bus.readLong(at: 0x1FFC) == 0x400104)
    _ = machine.bus.via.read(.ora)
    try machine.step()
    #expect(machine.cpu[data: 7] == 1)
}

@Test func rasterExternalResetRestartsPhaseWithoutSpuriousIRQ() throws {
    var machine = try MacintoshClassic(rom: rasterROM())
    while machine.elapsedClocks < 10000 { try machine.step() }
    #expect(!machine.isVerticalBlank)
    try machine.reset()
    #expect(machine.elapsedClocks == 0)
    #expect(machine.isVerticalBlank)
    #expect(machine.bus.via.interruptFlags == 0)
    machine.bus.via.write(1, to: .pcr)
    while machine.elapsedClocks < 9852 { try machine.step() }
    #expect(machine.bus.via.interruptFlags & 2 == 0)
    try machine.step()
    #expect(machine.bus.via.interruptFlags & 2 != 0)
}

@Test func rasterCPUResetDoesNotRestartOscillator() throws {
    var rom = rasterROM()
    // Execute RESET after the first blank interval has ended.
    let resetOffset = 0x100 + 2500 * 2
    rom[resetOffset] = 0x4E; rom[resetOffset + 1] = 0x70
    var machine = try MacintoshClassic(rom: rom)
    while machine.elapsedClocks < 10000 { try machine.step() }
    #expect(!machine.isVerticalBlank)
    try machine.step()
    #expect(machine.elapsedClocks > 10000)
    #expect(!machine.isVerticalBlank)
    while machine.elapsedClocks < 130240 { try machine.step() }
    #expect(machine.elapsedClocks == 130240)
    #expect(machine.isVerticalBlank)
    #expect(machine.bus.via.interruptFlags & 2 != 0)
}
