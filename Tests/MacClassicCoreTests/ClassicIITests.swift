import Foundation
import Testing
@testable import MacClassicCore
@testable import Classic

/// The Macintosh's side of the Egret conversation, as the ROM's polled routine conducts
/// it (SendEgretCmd in Apple's Egret Manager): a VIA and the three port B lines.
private struct EgretHost {
    var via = VIA6522()
    var egret = Egret()

    init() {
        via.inputB = 0x08
        egret.reset(via: &via)
        via.write(0x30, to: .ddrb)
        portB(0)
    }

    /// PB4 is VIA full, PB5 system session.
    mutating func portB(_ value: UInt8) {
        via.write(value, to: .orb)
        egret.lines(portB: via.outputB & via.directionB, via: &via)
    }

    /// Lets time pass until the shift register has moved a byte.
    mutating func shifted(within ticks: Int = 5_000) -> Bool {
        for _ in 0..<ticks {
            via.tick()
            egret.tick(via: &via)
            if via.interruptFlags & VIA6522.Interrupt.shiftRegister != 0 { return true }
        }
        return false
    }

    var transceiverSession: Bool { via.portB & 0x08 == 0 }

    mutating func send(_ packet: [UInt8]) throws {
        via.write(0x1C, to: .acr)
        portB(0x20)
        for byte in packet {
            via.write(byte, to: .sr)
            portB(0x30)
            try #require(shifted(), "The Egret did not take a byte")
            _ = via.read(.sr)
            portB(0x20)
        }
        via.write(0x0C, to: .acr)
        portB(0)
    }

    /// Takes the packet the Egret offers: all of it, or `count` bytes of an open-ended one.
    mutating func receive(_ count: Int? = nil, within ticks: Int = 5_000) throws -> [UInt8] {
        try #require(shifted(within: ticks), "The Egret sent no attention byte")
        #expect(transceiverSession)
        _ = via.read(.sr)
        portB(0x20)
        var packet: [UInt8] = []
        while true {
            try #require(shifted(), "The Egret stopped after \(packet.count) bytes")
            portB(0x30)
            packet.append(via.read(.sr))
            if packet.count == count {
                portB(0x10)
                #expect(!transceiverSession, "Ending system session ends an open-ended reply")
                break
            }
            if !transceiverSession { break }
            portB(0x20)
        }
        portB(0)
        return packet
    }

    mutating func transact(_ packet: [UInt8], reading count: Int? = nil) throws -> [UInt8] {
        try send(packet)
        return try receive(count)
    }

    /// Sends `packet` and expects `reply`.
    mutating func expect(_ packet: [UInt8], reading count: Int? = nil, _ reply: [UInt8],
                         sourceLocation: SourceLocation = #_sourceLocation) throws {
        let answer = try transact(packet, reading: count)
        #expect(answer == reply, sourceLocation: sourceLocation)
    }

    /// Expects the Egret to offer `packet` by itself.
    mutating func expectUnasked(_ packet: [UInt8], within ticks: Int = 20_000,
                                sourceLocation: SourceLocation = #_sourceLocation) throws {
        let offered = try receive(within: ticks)
        #expect(offered == packet, sourceLocation: sourceLocation)
    }

    mutating func expectSilence(for ticks: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        let moved = shifted(within: ticks)
        #expect(!moved, sourceLocation: sourceLocation)
    }
}

@Test func egretAnswersPseudoCommandsAndKeepsParameterRAM() throws {
    var host = EgretHost()
    host.egret.seconds = 0x1234_5678
    try host.expect([1, 0x03], [1, 0, 0x03, 0x12, 0x34, 0x56, 0x78])
    try host.expect([1, 0x09, 0xA0, 0xB0, 0xC0, 0xD0], [1, 0, 0x09])
    #expect(host.egret.seconds == 0xA0B0_C0D0)
    // Parameter RAM by its own address, and as the 68HC05's memory from $0100.
    try host.expect([1, 0x0C, 0, 0x10, 0xA8, 0x55], [1, 0, 0x0C])
    try host.expect([1, 0x07, 0, 0x10], reading: 5, [1, 0, 0x07, 0xA8, 0x55])
    try host.expect([1, 0x08, 0x01, 0x0C, 0x4E, 0x75, 0x4D, 0x63], [1, 0, 0x08])
    #expect(Array(host.egret.parameterRAM[0x0C..<0x12]) == [0x4E, 0x75, 0x4D, 0x63, 0xA8, 0x55])
    try host.expect([1, 0x02, 0x01, 0x0C], reading: 7, [1, 0, 0x02, 0x4E, 0x75, 0x4D, 0x63])
    // The last byte of the parameter RAM ends the reply by itself.
    try host.expect([1, 0x07, 0, 0xFF], [1, 0, 0x07, 0])
    try host.expect([1, 0x11], [1, 0, 0x11])
    #expect(host.egret.resetRequested)
}

@Test func egretCarriesADBCommandsAndAutopolls() throws {
    var host = EgretHost()
    // Talk register 3: the keyboard at 2 and the mouse at 3 answer, address 5 times out.
    try host.expect([0, 0x2F], [0, 0, 0x2F, 0x62, 0x01])
    try host.expect([0, 0x3F], [0, 0, 0x3F, 0x63, 0x01])
    try host.expect([0, 0x5F], [0, 0x02, 0x5F])
    // Listen register 3 moves the mouse to address 9.
    try host.expect([0, 0x3B, 0x09, 0xFE], [0, 0, 0x3B])
    try host.expect([0, 0x3F], [0, 0x02, 0x3F])
    try host.expect([0, 0x9F], [0, 0, 0x9F, 0x69, 0x01])
    // Nothing is volunteered until autopoll is on.
    host.egret.devices.key(0x24, down: true)
    host.expectSilence(for: 20_000)
    try host.expect([1, 0x01, 1], [1, 0, 0x01])
    try host.expectUnasked([0, 0x40, 0x2C, 0x24, 0xFF])
    host.egret.devices.mouse(dx: 3, dy: -2, down: true)
    try host.expectUnasked([0, 0x40, 0x9C, 0x7E, 0x83])
    host.egret.devices.releaseInput()
    try host.expectUnasked([0, 0x40, 0x2C, 0xA4, 0xFF])
    try host.expectUnasked([0, 0x40, 0x9C, 0x80, 0x80])
}

@Test func egretTicksOnceASecondWhenAsked() throws {
    var host = EgretHost()
    let start = host.egret.seconds
    host.expectSilence(for: 800_000)
    #expect(host.egret.seconds == start &+ 1)
    try host.expect([1, 0x1B, 3], [1, 0, 0x1B])
    // The time once, then a packet of the type alone each second.
    let time = try host.receive(within: 800_000)
    #expect(time.prefix(3) == [1, 0, 3] && time.count == 7)
    try host.expectUnasked([3], within: 800_000)
    try host.expect([1, 0x00], [1, 0, 0x00])
    host.expectSilence(for: 800_000)
}

@Test func eagleSoundFIFOReportsHalfAndFull() {
    var sound = EagleSound()
    func status() -> UInt8 { sound.read(0x804) }
    let (version, mode) = (sound.read(0x800), sound.read(0x801))
    #expect(version == 0xE8 && mode == 1)
    var read = status()
    #expect(read == 2)
    var early = 0
    for _ in 0..<0x3FF {
        sound.write(0xFF, to: 0)
        if sound.count < 0x3FF && status() & 2 != 0 { early += 1 }
    }
    #expect(early == 0, "Not full before 1,023 bytes")
    read = status()
    #expect(read == 2, "Full: the startup sound's loop ends on this bit")
    sound.sample()
    read = status()
    #expect(read == 0 && !sound.interruptRequested)
    for _ in 0..<0x200 { sound.sample() }
    read = status()
    #expect(read == 1 && sound.interruptRequested, "Less than half full asks for more")
    for _ in 0..<0x200 { sound.sample() }
    read = status()
    #expect(sound.count == 0 && read == 3)
    let samples = sound.drain()
    #expect(samples.count == 0x401 && samples[0] > 0.9 && samples.last == 0)
}

@Test func classicIIDecodesRAMBanksROMAndOverlay() throws {
    var rom = [UInt8](repeating: 0, count: ClassicIIBus.romSize)
    rom[0x100] = 0x5A
    var bus = try ClassicIIBus(rom: rom)
    func byte(_ address: UInt32) throws -> UInt8 { try bus.readByte(at: address) }
    func long(_ address: UInt32) throws -> UInt32 { try bus.readLong(at: address) }
    // From reset the ROM answers at 0 and RAM takes no writes.
    try bus.writeByte(0x11, at: 0x100)
    var read = try byte(0x100)
    #expect(read == 0x5A)
    read = try byte(0x40A0_0100)
    #expect(read == 0x5A && !bus.overlayEnabled)
    read = try byte(0xA8_0100)
    #expect(read == 0, "The second half of the ROM's megabyte is empty")
    // 8 MiB of SIMMs below the soldered 2 MiB.
    try bus.writeByte(0xC4, at: 0x50F2_6001)
    read = try byte(0xF26001)
    #expect(bus.configuration == 0xC4 && read == 0xC4)
    let values: [(UInt32, UInt32)] = [(0, 0x0102_0304), (0x7F_FFFC, 0x0506_0708), (0x80_0000, 0x090A_0B0C), (0x9F_FFFC, 0x0D0E_0F10)]
    for (address, value) in values { try bus.writeLong(value, at: address) }
    for (address, value) in values {
        let stored = try long(address)
        #expect(stored == value, "At \(address)")
    }
    #expect(bus.ramIndex(0) == 2 * 1024 * 1024 && bus.ramIndex(0x80_0000) == 0)
    // No SIMMs: the soldered bank at 0, and nothing above its 4 MiB.
    try bus.writeByte(0x00, at: 0xF26001)
    #expect(bus.ramIndex(0) == 0 && bus.ramIndex(0x40_0000) == nil)
    let board = try long(0)
    #expect(board == 0x090A_0B0C)
    read = try byte(0x8000_0000)
    #expect(read == 0, "Nothing answers with A31 set")
    // The screen is the last 21,888 bytes but 4 KiB of the soldered bank.
    try bus.writeByte(0xFF, at: 0x9F_9A80)
    let frame = bus.packedFramebuffer()
    #expect(frame.bytes[0] == 0xFF && frame.bytes.count == 512 * 342 / 8)
}

@Test func classicIIROMIsKnownByItsChecksumAndPatched() {
    let head: [UInt8] = [0x31, 0x93, 0x67, 0x0E]
    #expect(MachineModel(romSize: 512 * 1024, head: head) == .classicII)
    #expect(MachineModel(romSize: 512 * 1024, head: [0xA4, 0x9F, 0x99, 0x14]) == .classic)
    #expect(MachineModel(romSize: 1024 * 1024, head: head) == .quadra700)
    #expect(MachineModel(romSize: 4096, head: head) == nil)
    #expect(MachineModel(rawValue: "classic2") == .classicII && MachineModel.classicII.name == "Macintosh Classic II")
    var rom = [UInt8](repeating: 0, count: ClassicIIBus.romSize)
    #expect(ClassicIIBus.prepareROM(rom) == rom)
    rom.replaceSubrange(0..<4, with: head)
    rom.replaceSubrange(0x43B6E..<0x43B70, with: [0x4E, 0xFB])
    let patched = ClassicIIBus.prepareROM(rom)
    #expect(Array(patched[0..<4]) == [0x31, 0x93, 0x66, 0x88] && Array(patched[0x43B6E..<0x43B70]) == [0x4E, 0x75])
    // The word sum of the ROM past its checksum still equals the checksum.
    func sum(_ bytes: [UInt8]) -> UInt32 {
        stride(from: 4, to: bytes.count, by: 2).reduce(0) { $0 &+ (UInt32(bytes[$1]) << 8 | UInt32(bytes[$1 + 1])) }
    }
    #expect(sum(rom) &- sum(patched) == 0x670E - 0x6688)
}

/// Opt-in: MACCLASSIC_CLASSIC2_ROM (checksum 3193670E) and MACCLASSIC_CLASSIC2_DISK, a
/// System 7 image whose driver partition a universal ROM accepts (as the Quadra images
/// are; `Tools/fix_driver_checksum.py`). Read from memory; the file is not written.
@Test func classicIIStartsSystem7AndTakesKeysAndMouse() throws {
    let env = ProcessInfo.processInfo.environment
    guard let romPath = env["MACCLASSIC_CLASSIC2_ROM"], let diskPath = env["MACCLASSIC_CLASSIC2_DISK"] else { return }
    var machine = try MacintoshClassicII(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))))
    machine.bus.scsi.attach(try SCSIDisk(image: Array(Data(contentsOf: URL(fileURLWithPath: diskPath)))), id: 0)
    func changed(_ a: PackedFramebuffer, _ b: PackedFramebuffer) -> Int { zip(a.bytes, b.bytes).filter { $0 != $1 }.count }
    // The Finder's desktop is mostly white; the gray of the startup screen is half black.
    func black(_ frame: PackedFramebuffer) -> Int { frame.bytes.reduce(0) { $0 + $1.nonzeroBitCount } }
    var booted = false
    var loudest: Float = 0
    for _ in 0..<60 where !booted {
        for _ in 0..<250 {
            try machine.run(instructions: 40_000)
            loudest = max(loudest, machine.bus.sound.drain().map(abs).max() ?? 0)
        }
        booted = machine.bus.scsi.targets[0]!.commandCount > 500 && black(machine.bus.packedFramebuffer()) < 60_000
    }
    #expect(loudest > 0.05, "The startup sound was played: peak \(loudest)")
    try #require(booted, "No desktop after \(machine.executedInstructions) instructions")
    try machine.run(instructions: 40_000_000)
    let desktop = machine.bus.packedFramebuffer()
    // Return answers whatever alert is up (an improper shutdown, on a read-only image).
    machine.bus.egret.devices.key(0x24, down: true)
    try machine.run(instructions: 1_000_000)
    machine.bus.egret.devices.key(0x24, down: false)
    try machine.run(instructions: 60_000_000)
    let afterKey = machine.bus.packedFramebuffer()
    #expect(changed(desktop, afterKey) > 2_000, "Return dismissed the alert: \(changed(desktop, afterKey)) bytes changed")
    // The pointer moves with the mouse.
    machine.bus.egret.devices.mouse(dx: 60, dy: 40, down: false)
    try machine.run(instructions: 5_000_000)
    let afterMouse = machine.bus.packedFramebuffer()
    #expect((1...200).contains(changed(afterKey, afterMouse)), "The pointer moved: \(changed(afterKey, afterMouse)) bytes changed")
    if let path = env["MACCLASSIC_CLASSIC2_FRAME"] { try machine.saveScreen(to: path) }
}
