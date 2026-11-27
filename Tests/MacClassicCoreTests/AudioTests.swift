import Testing
import MacClassicCore

private func audioROM(stopped: Bool = false) -> [UInt8] {
    var rom = [UInt8](repeating: 0, count: MacintoshBus.romSize)
    for offset in stride(from: 0, to: rom.count, by: 2) {
        rom[offset] = 0x4E; rom[offset + 1] = 0x71
    }
    rom[0..<8] = [0, 0, 0x20, 0, 0, 0x40, 1, 0]
    if stopped { rom[0x100..<0x104] = [0x4E, 0x72, 0x20, 0] }
    return rom
}

@Test func audioBufferLaneVolumeAndEnable() throws {
    var bus = try MacintoshBus(rom: audioROM())
    let base = UInt32(MacintoshBus.ramSize - 0x300)
    try bus.writeWord(0xFF00, at: base)
    try bus.writeWord(0x00FF, at: base + 2)
    try bus.writeWord(0x8000, at: base + 738)
    #expect(bus.soundLevel(scanline: 0) == 0)
    bus.via.write(0x80, to: .ddrb)
    bus.via.write(0, to: .orb)
    bus.via.write(0xFF, to: .ddra)
    bus.via.write(7, to: .ora)
    #expect(abs(bus.soundLevel(scanline: 0) - 1) < 0.00001)
    #expect(abs(bus.soundLevel(scanline: 1) - 97.0 / 352) < 0.00001)
    #expect(abs(bus.soundLevel(scanline: 369) - 225.0 / 352) < 0.00001)
    // PA3 and PA6 must not select another sound buffer on SE/Classic.
    bus.via.write(0x4F, to: .ora)
    #expect(abs(bus.soundLevel(scanline: 0) - 1) < 0.00001)
    var last: Float = 0
    for volume in UInt8(0)...7 {
        bus.via.write(volume, to: .ora)
        let level = bus.soundLevel(scanline: 0)
        #expect(level > last)
        last = level
    }
    bus.via.write(0x80, to: .orb)
    #expect(bus.soundLevel(scanline: 0) == 0)
    bus.via.write(0, to: .orb)
    bus.resetDevices()
    #expect(bus.overlayEnabled)
    #expect(bus.soundLevel(scanline: 0) == 0)
    bus.via.write(0x80, to: .ddrb)
    bus.via.write(7, to: .ddra)
    bus.via.write(7, to: .ora)
    #expect(abs(bus.soundLevel(scanline: 0) - 1) < 0.00001)
}

@Test func audioScanlineTimingDrainAndReset() throws {
    var machine = try MacintoshClassic(rom: audioROM())
    #expect(abs(MacintoshClassic.audioSampleRate - 22254.5454545) < 0.0001)
    while machine.elapsedClocks < 348 { try machine.step() }
    #expect(machine.drainAudio().isEmpty)
    try machine.step()
    #expect(machine.drainAudio() == [0])
    while machine.elapsedClocks < 130240 { try machine.step() }
    #expect(machine.drainAudio() == [Float](repeating: 0, count: 369))
    #expect(machine.drainAudio().isEmpty)
    try machine.reset()
    #expect(machine.drainAudio().isEmpty)
    while machine.elapsedClocks < 352 { try machine.step() }
    #expect(machine.drainAudio() == [0])
}

@Test func audioDuringStopInterruptAndBoundedOverflow() throws {
    var machine = try MacintoshClassic(rom: audioROM(stopped: true))
    try machine.bus.writeLong(0x400200, at: 25 * 4)
    machine.bus.via.write(0x82, to: .ier)
    try machine.step()
    #expect(machine.cpu.isStopped)
    while machine.elapsedClocks < 130240 { try machine.step() }
    #expect(!machine.cpu.isStopped)
    #expect(machine.drainAudio().count == Int(machine.elapsedClocks / 352))
    // A stopped CPU still clocks audio; headless callers cannot grow the queue forever.
    var stopped = try MacintoshClassic(rom: audioROM(stopped: true))
    while stopped.elapsedClocks < 352 * 9000 { try stopped.step() }
    #expect(stopped.drainAudio().count == 8192)
    #expect(stopped.drainAudio().isEmpty)
}

@Test func audioPCMOrderingDCBlockAndSquareWave() throws {
    var machine = try MacintoshClassic(rom: audioROM())
    machine.bus.via.write(0x80, to: .ddrb)
    machine.bus.via.write(7, to: .ddra)
    machine.bus.via.write(7, to: .ora)
    for line in 0..<370 {
        try machine.bus.writeByte(UInt8(truncatingIfNeeded: line),
                                  at: UInt32(MacintoshBus.ramSize - 0x300 + line * 2))
    }
    while machine.elapsedClocks < 130240 { try machine.step() }
    let samples = machine.drainAudio()
    var previous: Float = 0
    var filtered: Float = 0
    for line in 0..<370 {
        let level = (Float(UInt8(truncatingIfNeeded: line)) + 97) / 352
        filtered = level - previous + 0.9944 * filtered
        previous = level
        #expect(abs(samples[line] - filtered) < 0.00001)
    }
    machine.bus.via.write(0x80, to: .orb)
    while machine.elapsedClocks < 130240 + 352 { try machine.step() }
    #expect(abs(machine.drainAudio()[0] - (-previous + 0.9944 * filtered)) < 0.00001)
    while machine.elapsedClocks < 130240 + 352 * 4000 { try machine.step() }
    #expect(abs(machine.drainAudio().last!) < 0.00001)
}
