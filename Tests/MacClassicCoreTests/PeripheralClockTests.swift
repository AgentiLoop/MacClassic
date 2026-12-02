import Testing
import MacClassicCore

private func peripheralClockROM(stopped: Bool = false) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    func put(_ words: [UInt16], at offset: Int) {
        for (index, word) in words.enumerated() {
            rom[offset + index * 2] = UInt8(word >> 8)
            rom[offset + index * 2 + 1] = UInt8(truncatingIfNeeded: word)
        }
    }
    put([0, 0x2000, 0x40, 0x100], at: 0)
    put(stopped ? [0x4E72, 0x2000] : [0x60FE], at: 0x100)
    put([0x4E71, 0x60FC], at: 0x200)
    return rom
}

@Test func rtcCA2EdgesRepeatEverySecondAndResetPhase() throws {
    var machine = try MacintoshClassic(rom: peripheralClockROM())
    let half = UInt64(MacintoshClassic.clocksPerRTCHalfSecond)
    #expect(half == 3_916_800)
    #expect(machine.bus.via.interruptFlags & 1 == 0)
    for cycle in 0..<3 {
        let falling = UInt64(cycle * 2 + 1) * half
        while machine.elapsedClocks < falling - 10 { try machine.step() }
        #expect(machine.bus.via.interruptFlags & 1 == 0)
        try machine.step()
        #expect(machine.elapsedClocks == falling)
        #expect(machine.bus.via.interruptFlags & 1 != 0)
        machine.bus.via.write(1, to: .ifr)
        let rising = falling + half
        while machine.elapsedClocks < rising { try machine.step() }
        #expect(machine.bus.via.interruptFlags & 1 == 0)
    }
    machine.bus.via.write(4, to: .pcr) // CA2 rising-edge input
    while machine.elapsedClocks < 8 * half - 10 { try machine.step() }
    #expect(machine.bus.via.interruptFlags & 1 == 0)
    try machine.step()
    #expect(machine.bus.via.interruptFlags & 1 != 0)
    try machine.reset()
    #expect(machine.elapsedClocks == 0)
    #expect(machine.bus.via.interruptFlags == 0)
    while machine.elapsedClocks < half - 10 { try machine.step() }
    #expect(machine.bus.via.interruptFlags & 1 == 0)
    try machine.step()
    #expect(machine.bus.via.interruptFlags & 1 != 0)
}

@Test func classicRTCSecondsStartFromHostClockAndAdvance() throws {
    var machine = try MacintoshClassic(rom: peripheralClockROM())
    let port: UInt32 = 0xEFE1FE, direction: UInt32 = 0xEFE5FE
    func seconds(_ bus: inout MacintoshBus) throws -> UInt32 {
        var result: UInt32 = 0
        for index in 0..<4 {
            try bus.writeByte(7, at: port)
            try bus.writeByte(7, at: direction)
            try bus.writeByte(3, at: port)
            let command = UInt8(0x81 | index << 2)
            for bit in (0..<8).reversed() {
                let data = (command >> bit) & 1
                try bus.writeByte(2 | data, at: port)
                try bus.writeByte(data, at: port)
            }
            try bus.writeByte(6, at: direction)
            var byte: UInt32 = 0
            for _ in 0..<8 {
                try bus.writeByte(2, at: port)
                try bus.writeByte(0, at: port)
                byte = byte << 1 | UInt32(try bus.readByte(at: port) & 1)
            }
            try bus.writeByte(7, at: port)
            result |= byte << (index * 8)
        }
        return result
    }
    let start = try seconds(&machine.bus)
    #expect(start > 3_800_000_000) // Seeded from the host clock, not left at 1904.
    let half = UInt64(MacintoshClassic.clocksPerRTCHalfSecond)
    while machine.elapsedClocks < half - 10 { try machine.step() }
    #expect(try seconds(&machine.bus) == start)
    try machine.step()
    #expect(try seconds(&machine.bus) == start + 1)
    while machine.elapsedClocks < 3 * half { try machine.step() }
    #expect(try seconds(&machine.bus) == start + 2)
    try machine.reset() // The clock is battery-backed.
    #expect(try seconds(&machine.bus) == start + 2)
}

@Test func rtcInterruptWakesStoppedCPUAndAccountsForEntry() throws {
    var machine = try MacintoshClassic(rom: peripheralClockROM(stopped: true))
    try machine.bus.writeLong(0x400200, at: 25 * 4)
    machine.bus.via.write(0x81, to: .ier)
    try machine.step()
    #expect(machine.cpu.isStopped)
    let half = UInt64(MacintoshClassic.clocksPerRTCHalfSecond)
    while machine.elapsedClocks + 10 < half { try machine.step() }
    #expect(machine.cpu.isStopped)
    #expect(machine.bus.via.interruptFlags & 1 == 0)
    let before = machine.elapsedClocks
    #expect(try machine.step() == 54)
    #expect(machine.elapsedClocks == before + 54)
    #expect(machine.cpu.programCounter == 0x400200)
    #expect(!machine.cpu.isStopped)
    #expect(machine.bus.via.interruptFlags & 1 != 0)
}

private func configureTimedSCC(_ machine: inout MacintoshClassic) throws {
    for (register, value): (UInt8, UInt8) in [(4, 0x20), (5, 0x6B), (11, 0x70),
                                             (12, 6), (13, 0), (14, 0x41)] {
        try machine.bus.scc.writeControl(register, channel: .b)
        try machine.bus.scc.writeControl(value, channel: .b)
    }
    try machine.bus.scc.writeData(0x81, channel: .b)
    try machine.bus.scc.writeControl(0xC0, channel: .b)
}

@Test func sccClockAdvancesDuringSTOPAndInterruptEntry() throws {
    var machine = try MacintoshClassic(rom: peripheralClockROM(stopped: true))
    try machine.bus.writeLong(0x400200, at: 25 * 4)
    try configureTimedSCC(&machine)
    try machine.step()
    #expect(machine.cpu.isStopped)
    #expect(machine.bus.scc.readControl(channel: .b) & 4 != 0)
    while machine.elapsedClocks < 240 { try machine.step() }
    #expect(machine.bus.scc.readControl(channel: .b) & 0x40 == 0)
    machine.bus.via.write(0x81, to: .ier)
    machine.bus.via.setLine(.ca2, high: false)
    #expect(try machine.step() == 54)
    #expect(machine.bus.scc.readControl(channel: .b) & 0x44 == 0x40)
    #expect(machine.cpu.programCounter == 0x400200)
    while machine.elapsedClocks < 820 { try machine.step() }
    #expect(machine.bus.scc.readControl(channel: .b) & 0x44 == 0x44)
    try machine.reset()
    #expect(machine.bus.scc.readControl(channel: .b) == 0x44)
}
