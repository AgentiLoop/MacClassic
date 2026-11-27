import Testing
import MacClassicCore

private typealias R = VIA6522.Register

@Test func timer1OneShotFlagsAfterNPlusTwoTicksAndReloads() {
    var via = VIA6522()
    via.write(0x03, to: .t1cl)
    #expect(via.timer1Counter == 0) // the low write only fills the latch
    via.write(0x00, to: .t1ch)
    #expect(via.timer1Counter == 3)
    var seen: [UInt16] = []
    for _ in 0..<5 { via.tick(); seen.append(via.timer1Counter) }
    #expect(seen == [3, 2, 1, 0, 0xFFFF])
    #expect(via.interruptFlags & VIA6522.Interrupt.timer1 != 0)
    via.tick()
    #expect(via.timer1Counter == 3) // reloads in one-shot mode too…
    _ = via.read(.t1cl)
    #expect(via.interruptFlags == 0)
    via.tick(count: 4)
    #expect(via.timer1Counter == 0xFFFF)
    #expect(via.interruptFlags == 0) // …but does not interrupt again
}

@Test func timer1FreeRunInterruptsEveryNPlusTwoTicks() {
    var via = VIA6522()
    via.write(0x40, to: .acr)
    via.write(0x02, to: .t1ll)
    via.write(0x00, to: .t1ch)
    var flaggedAt: [Int] = []
    for tick in 1...12 {
        via.tick()
        if via.interruptFlags & VIA6522.Interrupt.timer1 != 0 {
            flaggedAt.append(tick)
            via.write(VIA6522.Interrupt.timer1, to: .ifr)
        }
    }
    #expect(flaggedAt == [4, 8, 12])
}

@Test func timer2OneShotKeepsCounting() {
    var via = VIA6522()
    via.write(0x01, to: .t2cl)
    via.write(0x00, to: .t2ch)
    via.tick(count: 3)
    #expect(via.timer2Counter == 0xFFFF)
    #expect(via.interruptFlags & VIA6522.Interrupt.timer2 != 0)
    _ = via.read(.t2cl)
    via.tick(count: 0x10000)
    #expect(via.timer2Counter == 0xFFFF)
    #expect(via.interruptFlags == 0)
    #expect(via.read(.t2ch) == 0xFF)
}

@Test func interruptEnableAndFlagRegisters() {
    var via = VIA6522()
    via.write(0x00, to: .t2cl)
    via.write(0x00, to: .t2ch)
    via.tick(count: 2)
    #expect(via.read(.ifr) == 0x20) // flagged but not enabled: bit 7 clear
    #expect(!via.interruptRequested)
    via.write(0xA0, to: .ier)
    #expect(via.read(.ier) == 0xA0)
    #expect(via.read(.ifr) == 0xA0)
    #expect(via.interruptRequested)
    via.write(0x20, to: .ier) // bit 7 clear: disable
    #expect(via.read(.ier) == 0x80)
    #expect(!via.interruptRequested)
    via.write(0xA0, to: .ier)
    via.write(0x20, to: .ifr) // writing a one clears the flag
    #expect(via.read(.ifr) == 0)
}

@Test func portsMixOutputsAndInputs() {
    var via = VIA6522()
    via.inputA = 0x81
    via.write(0x7E, to: .ora)
    #expect(via.read(.ora) == 0x81) // all inputs
    via.write(0x18, to: .ddra)
    #expect(via.read(.ora) == 0x99)
    #expect(via.read(.oraNoHandshake) == 0x99)
    via.inputB = 0x08
    via.write(0x07, to: .ddrb)
    via.write(0xFF, to: .orb)
    #expect(via.read(.orb) == 0x0F)
}

@Test func controlLineEdgesFollowPCRAndPortAccessClearsThem() {
    var via = VIA6522()
    via.setLine(.ca1, high: false) // negative edge, the PCR default
    #expect(via.interruptFlags == VIA6522.Interrupt.ca1)
    _ = via.read(.oraNoHandshake)
    #expect(via.interruptFlags == VIA6522.Interrupt.ca1)
    _ = via.read(.ora)
    #expect(via.interruptFlags == 0)
    via.write(0x01, to: .pcr) // CA1 positive edge
    via.setLine(.ca1, high: true)
    #expect(via.interruptFlags == VIA6522.Interrupt.ca1)
    via.write(0x02, to: .ifr)
    via.setLine(.ca2, high: false) // CA2 input, negative edge
    #expect(via.interruptFlags == VIA6522.Interrupt.ca2)
    via.write(0x02 | 0x01, to: .pcr) // CA2 independent: port access keeps its flag
    _ = via.read(.ora)
    #expect(via.interruptFlags == VIA6522.Interrupt.ca2)
}

@Test func resetClearsControlButKeepsCounters() {
    var via = VIA6522()
    via.write(0xFF, to: .ddra)
    via.write(0x55, to: .ora)
    via.write(0xC0, to: .ier)
    via.write(0x40, to: .acr)
    via.write(0x10, to: .t1cl)
    via.write(0x00, to: .t1ch)
    via.reset()
    #expect(via.directionA == 0 && via.outputA == 0 && via.auxiliaryControl == 0)
    #expect(via.read(.ier) == 0x80)
    #expect(via.timer1Counter == 0x10)
    via.tick(count: 0x20)
    #expect(via.interruptFlags == 0)
}

private func romBytes() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            bytes[offset + index * 2] = UInt8(word >> 8)
            bytes[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0x0000, 0x2000, 0x0040, 0x0100], at: 0)       // SSP $2000, PC $400100
    put([
        0x43F9, 0x00EF, 0xE1FE,                         // lea $EFE1FE,a1 (vBase)
        0x137C, 0x00C0, 0x1C00,                         // move.b #$C0,vIER(a1): enable T1
        0x137C, 0x0005, 0x0800,                         // move.b #5,vT1C(a1)
        0x137C, 0x0000, 0x0A00,                         // move.b #0,vT1CH(a1): start
        0x4E72, 0x2000                                  // stop #$2000
    ], at: 0x100)
    put([0x7E01, 0x4E72, 0x2700], at: 0x200)           // moveq #1,d7; stop #$2700
    return bytes
}

@Test func busDecodesVIARegistersOnA9ToA12() throws {
    var bus = try MacintoshBus(rom: romBytes())
    try bus.writeByte(0x3C, at: 0xEFE1FE + 0x0600)    // vDirA
    #expect(bus.via.directionA == 0x3C)
    try bus.writeWord(0x1234, at: 0xEFE1FE + 0x0400)  // vDirB: upper byte only
    #expect(bus.via.directionB == 0x12)
    #expect(try bus.readWord(at: 0xE80000 + 0x0600) == 0x3C3C)
    #expect(try bus.readByte(at: 0xFFEFE7FF) == 0x3C)  // odd byte, 24-bit mirror
    bus.resetDevices()
    #expect(bus.via.directionA == 0)
    #expect(try bus.readByte(at: 0xEFFFFE) == 0x81)    // vBufA (no handshake): PA inputs
}

@Test func timer1InterruptReachesTheCPUAtLevel1() throws {
    var machine = try MacintoshClassic(rom: romBytes())
    // The exception frame is written to RAM, which ends the overlay, so the vector
    // must be in RAM as the Mac OS puts it there.
    try machine.bus.writeLong(0x400200, at: 25 * 4)    // level 1 autovector
    var steps = 0
    while machine.cpu[data: 7] == 0 && steps < 100 {
        try machine.step()
        steps += 1
    }
    #expect(machine.cpu[data: 7] == 1, "steps \(steps) PC \(machine.cpu.programCounter) SR \(machine.cpu.statusRegister) IER \(machine.bus.via.interruptEnable) IFR \(machine.bus.via.interruptFlags) T1 \(machine.bus.via.timer1Counter) d7 \(machine.cpu[data: 7])")
    #expect(try machine.bus.readWord(at: 0x2000 - 6) == 0x2000) // stacked SR
    #expect(try machine.bus.readLong(at: 0x2000 - 4) == 0x40011C) // after STOP
    try machine.step() // stop #$2700 in the handler
    #expect(machine.cpu.isStopped)
    #expect(machine.cpu.statusRegister == 0x2700)
}
