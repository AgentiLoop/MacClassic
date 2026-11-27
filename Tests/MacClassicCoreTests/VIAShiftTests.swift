import Testing
import MacClassicCore

private func clockBit(_ via: inout VIA6522, high: Bool) {
    via.setLine(.cb1, high: false)
    via.setLine(.cb2, high: high)
    via.setLine(.cb1, high: true)
}

@Test func externalShiftInputEdgesAndInterrupt() {
    var via = VIA6522()
    via.write(0x0C, to: .acr)
    via.write(0x10, to: .pcr) // PCR edge selection does not change serial sampling.
    via.write(0, to: .sr)
    for bit in 0..<8 {
        let before = via.shiftRegister
        via.setLine(.cb1, high: false)
        via.setLine(.cb2, high: UInt8(0xA6) & (0x80 >> bit) != 0)
        #expect(via.shiftRegister == before)
        via.setLine(.cb1, high: true)
        let sampled = via.shiftRegister
        via.setLine(.cb1, high: true) // unchanged level is not another edge
        #expect(via.shiftRegister == sampled)
        #expect((via.interruptFlags & 4 != 0) == (bit == 7))
    }
    #expect(via.shiftRegister == 0xA6)
    #expect(!via.interruptRequested)
    via.write(0x84, to: .ier)
    #expect(via.interruptRequested)
    #expect(via.read(.sr) == 0xA6)
    #expect(!via.interruptRequested)
    #expect(via.interruptFlags & 0x10 != 0) // SR access leaves CB1 flag alone
}

@Test func externalShiftOutputRotatesAndContinues() {
    var via = VIA6522()
    via.write(0x1C, to: .acr)
    via.write(0x96, to: .sr)
    var bits: [Bool] = []
    for bit in 0..<16 {
        via.setLine(.cb1, high: false)
        bits.append(via.serialOutput)
        #expect((via.interruptFlags & 4 != 0) == (bit % 8 == 7))
        let before = via.shiftRegister
        via.setLine(.cb1, high: false)
        via.setLine(.cb1, high: true)
        #expect(via.shiftRegister == before)
        if bit % 8 == 7 {
            #expect(via.shiftRegister == 0x96)
            via.write(4, to: .ifr)
        }
    }
    let expected = [true, false, false, true, false, true, true, false]
    #expect(bits == expected + expected)
}

@Test func externalShiftAccessRestartsCountButIFRDoesNot() {
    for mode: UInt8 in [0x0C, 0x1C] {
        var via = VIA6522()
        via.write(mode, to: .acr)
        via.write(0xA5, to: .sr)
        for _ in 0..<3 { clockBit(&via, high: true) }
        _ = via.read(.sr)
        for _ in 0..<7 { clockBit(&via, high: true) }
        #expect(via.interruptFlags & 4 == 0)
        clockBit(&via, high: true)
        #expect(via.interruptFlags & 4 != 0)
        via.write(0, to: .sr)
        #expect(via.interruptFlags & 4 == 0)
        for _ in 0..<3 { clockBit(&via, high: true) }
        via.write(4, to: .ifr)
        for _ in 0..<5 { clockBit(&via, high: true) }
        #expect(via.interruptFlags & 4 != 0)
    }
}

@Test func externalShiftDisabledAndInternalModes() {
    var via = VIA6522()
    via.write(0, to: .sr)
    for bit in 0..<8 { clockBit(&via, high: UInt8(0x5A) & (0x80 >> bit) != 0) }
    #expect(via.shiftRegister == 0x5A) // disabled still samples, without SR IRQ
    #expect(via.interruptFlags & 4 == 0)
    for mode: UInt8 in [4, 8, 0x10, 0x14, 0x18] {
        via.write(mode, to: .acr)
        via.write(0xA5, to: .sr)
        for _ in 0..<8 { clockBit(&via, high: false) }
        #expect(via.shiftRegister == 0xA5)
        #expect(via.interruptFlags & 4 == 0)
    }
    via.write(0x1C, to: .acr)
    via.tick(count: 100)
    #expect(via.shiftRegister == 0xA5) // E clocks cannot clock an external mode
}

@Test func externalShiftResetAndInputRelease() {
    var via = VIA6522()
    via.write(0x1C, to: .acr)
    via.write(0, to: .sr)
    via.setLine(.cb1, high: false)
    #expect(!via.serialOutput)
    via.write(0x0C, to: .acr)
    #expect(via.serialOutput)
    via.write(0x1C, to: .acr)
    via.setLine(.cb1, high: true)
    via.setLine(.cb1, high: false)
    #expect(!via.serialOutput)
    via.reset()
    #expect(via.serialOutput)
    #expect(via.auxiliaryControl == 0)
    #expect(via.interruptFlags == 0)
    via.write(0x1C, to: .acr)
    via.write(0xFF, to: .sr)
    via.setLine(.cb1, high: true)
    for _ in 0..<7 { clockBit(&via, high: false) }
    #expect(via.interruptFlags & 4 == 0)
    clockBit(&via, high: false)
    #expect(via.interruptFlags & 4 != 0)
}

@Test func externalShiftInterruptWakesStoppedCPU() throws {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            rom[offset + index * 2] = UInt8(word >> 8)
            rom[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, 0x40, 0x100], at: 0)
    put([0x4E72, 0x2000], at: 0x100)
    put([0x7E01, 0x4E72, 0x2700], at: 0x200)
    var machine = try MacintoshClassic(rom: rom)
    try machine.bus.writeLong(0x400200, at: 25 * 4)
    try machine.bus.writeByte(0x0C, at: 0xEFF7FE)
    try machine.bus.writeByte(0x84, at: 0xEFFDFE)
    try machine.bus.writeByte(0, at: 0xEFF5FE)
    try machine.step()
    #expect(machine.cpu.isStopped)
    for _ in 0..<7 { clockBit(&machine.bus.via, high: true) }
    try machine.step()
    #expect(machine.cpu.isStopped)
    clockBit(&machine.bus.via, high: true)
    try machine.step()
    #expect(!machine.cpu.isStopped)
    #expect(machine.cpu.programCounter == 0x400200)
    #expect(try machine.bus.readWord(at: 0x1FFA) == 0x2000)
    #expect(try machine.bus.readLong(at: 0x1FFC) == 0x400104)
    #expect(try machine.bus.readWord(at: 0xEFF5FE) == 0xFFFF)
    #expect(!machine.bus.via.interruptRequested)
    try machine.step()
    #expect(machine.cpu[data: 7] == 1)
}
